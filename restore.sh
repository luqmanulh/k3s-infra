#!/bin/bash
# Script Restore untuk K3s (Single Node)
# Harus dijalankan dengan akses root (sudo)
# PENGGUNAAN: sudo ./restore.sh /path/ke/k3s-full-backup-TANGGAL.tar.gz

set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Gagal: Jalankan script ini dengan sudo / root."
    exit 1
fi

BACKUP_FILE="${1:-}"

if [ -z "$BACKUP_FILE" ]; then
    echo "Gagal: Anda harus menyertakan file backup!"
    echo "Contoh: sudo ./restore.sh /root/k3s-backups/k3s-full-backup-2026-07-07_12-00-00.tar.gz"
    exit 1
fi

if [ ! -f "$BACKUP_FILE" ]; then
    echo "Gagal: File $BACKUP_FILE tidak ditemukan!"
    exit 1
fi

if ! command -v sqlite3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
        echo "0. Menginstall dependensi yang kurang (sqlite3/curl)..."
        apt-get update -qq && apt-get install -y -qq sqlite3 curl
    fi
fi

# Gunakan /var/tmp (disk) alih-alih /tmp (tmpfs RAM di Ubuntu 24.10+/26.04) agar tidak kehabisan ruang saat ekstrak backup besar
RESTORE_TMP_BASE="${RESTORE_TMP_BASE:-/var/tmp}"
mkdir -p "$RESTORE_TMP_BASE"
TEMP_DIR=$(mktemp -d "$RESTORE_TMP_BASE/k3s-restore.XXXXXX")
cleanup() {
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

echo "1. Mengekstrak file utama ke folder sementara ($TEMP_DIR)..."
tar -xzf "$BACKUP_FILE" -C "$TEMP_DIR"
EXTRACTED_DIR=$(ls -1 "$TEMP_DIR" | head -n 1)
BACKUP_ROOT="$TEMP_DIR/$EXTRACTED_DIR"

SAVED_NODE_NAME=""
if [ -f "$BACKUP_ROOT/k3s-meta/node-name" ]; then
    SAVED_NODE_NAME=$(tr -d '[:space:]' < "$BACKUP_ROOT/k3s-meta/node-name")
fi
SAVED_K3S_VERSION=""
if [ -f "$BACKUP_ROOT/k3s-meta/k3s-version" ]; then
    SAVED_K3S_VERSION=$(tr -d '[:space:]' < "$BACKUP_ROOT/k3s-meta/k3s-version")
fi

if ! command -v k3s >/dev/null 2>&1; then
    echo "1b. K3s belum terpasang, menginstall K3s (${SAVED_K3S_VERSION:-latest}, skip-start, --disable=traefik)..."
    if [ -n "$SAVED_K3S_VERSION" ]; then
        curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$SAVED_K3S_VERSION" INSTALL_K3S_SKIP_START=true INSTALL_K3S_EXEC="--disable=traefik" sh -
    else
        curl -sfL https://get.k3s.io | INSTALL_K3S_SKIP_START=true INSTALL_K3S_EXEC="--disable=traefik" sh -
    fi
fi

echo "2. Mematikan service K3s (mencegah data korup saat restore)..."
if systemctl is-active --quiet k3s; then
    systemctl stop k3s
fi

echo "3. Me-restore Kubernetes State Database..."
if [ -d "$BACKUP_ROOT/k3s-db-state" ]; then
    mkdir -p /var/lib/rancher/k3s/server/db
    rm -rf /var/lib/rancher/k3s/server/db/*
    cp -a "$BACKUP_ROOT/k3s-db-state/"* /var/lib/rancher/k3s/server/db/
else
    echo "Peringatan: K3s DB State tidak ditemukan di file backup."
fi

echo "4. Me-restore K3s server TLS, cred, token, node password, & node-name..."
if [ -d "$BACKUP_ROOT/k3s-server-creds" ]; then
    mkdir -p /var/lib/rancher/k3s/server
    for item in tls cred token; do
        if [ -e "$BACKUP_ROOT/k3s-server-creds/$item" ]; then
            rm -rf "/var/lib/rancher/k3s/server/$item"
            cp -a "$BACKUP_ROOT/k3s-server-creds/$item" /var/lib/rancher/k3s/server/
        fi
    done
fi

if [ -f "$BACKUP_ROOT/k3s-meta/node-password" ]; then
    mkdir -p /etc/rancher/node
    cp -a "$BACKUP_ROOT/k3s-meta/node-password" /etc/rancher/node/password
    chmod 600 /etc/rancher/node/password
fi

mkdir -p /etc/rancher/k3s/config.yaml.d
{
    echo "disable:"
    echo "  - traefik"
    if [ -n "$SAVED_NODE_NAME" ]; then
        echo "node-name: \"$SAVED_NODE_NAME\""
    fi
} > /etc/rancher/k3s/config.yaml.d/10-restore.yaml
chmod 644 /etc/rancher/k3s/config.yaml.d/10-restore.yaml
if [ -n "$SAVED_NODE_NAME" ]; then
    echo "   -> Mempertahankan node-name: $SAVED_NODE_NAME (untuk kecocokan local-path PV)"
fi

echo "5. Me-restore Application Data (Persistent Volumes)..."
mkdir -p /var/lib/rancher/k3s/storage
if [ -f "$BACKUP_ROOT/app-data.tar" ]; then
    rm -rf /var/lib/rancher/k3s/storage/*
    tar -xf "$BACKUP_ROOT/app-data.tar" -C /var/lib/rancher/k3s/
elif [ -f "$BACKUP_ROOT/app-data.tar.gz" ]; then
    # Kompatibel dengan format backup lama
    rm -rf /var/lib/rancher/k3s/storage/*
    tar -xzf "$BACKUP_ROOT/app-data.tar.gz" -C /var/lib/rancher/k3s/
else
    echo "Peringatan: app-data.tar(.gz) tidak ditemukan di file backup."
fi

if [ -d "$BACKUP_ROOT/pv-sqlite" ]; then
    echo "6. Menimpa database SQLite PV dengan snapshot konsisten..."
    while IFS= read -r -d '' snap_db; do
        rel_path="${snap_db#$BACKUP_ROOT/pv-sqlite/}"
        target_db="/var/lib/rancher/k3s/storage/$rel_path"
        if [ -f "$target_db" ]; then
            uid_gid=$(stat -c "%u:%g" "$target_db")
            cp -f "$snap_db" "$target_db"
            chown "$uid_gid" "$target_db"
        else
            mkdir -p "$(dirname "$target_db")"
            cp -f "$snap_db" "$target_db"
        fi
        # Hapus file WAL/SHM lama agar SQLite memakai snapshot bersih
        rm -f "${target_db}-wal" "${target_db}-shm"
    done < <(find "$BACKUP_ROOT/pv-sqlite" -type f -name "*.db" -print0)
fi

TARGET_USER="${SUDO_USER:-$USER}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
INFRA_DIR="${INFRA_DIR:-$TARGET_HOME/dev/k3s-infra}"
if [ -d "$BACKUP_ROOT/config" ]; then
    echo "7. Me-restore file konfigurasi & environment..."
    if [ ! -d "$INFRA_DIR" ]; then
        mkdir -p "$INFRA_DIR"
        cp -a "$BACKUP_ROOT/config/." "$INFRA_DIR/"
    else
        # Jika repo sudah di-clone, salin file .env yang belum ada
        for env_file in "$BACKUP_ROOT/config/"*.env "$BACKUP_ROOT/config/".env*; do
            [ -e "$env_file" ] || continue
            base_name=$(basename "$env_file")
            if [ ! -e "$INFRA_DIR/$base_name" ]; then
                cp -a "$env_file" "$INFRA_DIR/"
            fi
        done
    fi
    chown -R "$TARGET_USER:$TARGET_USER" "$INFRA_DIR"
fi

echo "8. Menyalakan kembali service K3s..."
systemctl start k3s

for _ in $(seq 1 30); do
    [ -f /etc/rancher/k3s/k3s.yaml ] && break
    sleep 1
done
if [ -f /etc/rancher/k3s/k3s.yaml ] && [ -n "${TARGET_HOME:-}" ]; then
    mkdir -p "$TARGET_HOME/.kube"
    cp /etc/rancher/k3s/k3s.yaml "$TARGET_HOME/.kube/config"
    chmod 600 "$TARGET_HOME/.kube/config"
    chown -R "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/.kube"
    echo "   -> kubeconfig disalin ke $TARGET_HOME/.kube/config"
fi

echo "=== Restore Selesai! ==="
echo "Mohon tunggu beberapa menit hingga Kubernetes selesai booting dan mengaktifkan kembali semua Pod."
echo "Catatan: Jalankan 'export KUBECONFIG=~/.kube/config' sebelum memakai kubectl tanpa sudo."
