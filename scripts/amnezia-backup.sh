#!/bin/bash
# =====================================================================
#  amnezia-backup.sh
#  Бэкап всей конфигурации каскада с SERVER-A:
#  локально в /root/amnezia-backups и (если настроен SSH-ключ) на SERVER-B.
#  Хранит последние 7 копий с каждой стороны. Запускается по cron.
# =====================================================================
set -euo pipefail

BACKUP_DIR="/root/amnezia-backups"
KEEP=7
CASCADE_ENV="/etc/amnezia-cascade.env"
AWG_DIR="/etc/amnezia/amneziawg"

[[ $EUID -ne 0 ]] && { echo "Ошибка: запускать от root (sudo $0)"; exit 1; }
command -v flock >/dev/null || { echo "Ошибка: не найден flock (util-linux)"; exit 1; }
exec 9>/run/amnezia-backup.lock
flock -w 300 9 || { echo "Ошибка: другой бэкап не завершился за 300 секунд" >&2; exit 1; }
mkdir -p /root/.ssh && chmod 700 /root/.ssh
touch /root/.ssh/known_hosts && chmod 600 /root/.ssh/known_hosts

SERVER_B_IP=""; SERVER_B_PORT="22"; SERVER_B_USER="root"
BACKUP_HOST=""; BACKUP_PORT="22"; BACKUP_USER="root"
[[ -f "$CASCADE_ENV" ]] && source "$CASCADE_ENV"
# Цель для копии: новые обобщённые BACKUP_* (приоритет) или старые SERVER_B_*
BK_HOST="${BACKUP_HOST:-$SERVER_B_IP}"
BK_PORT="${BACKUP_PORT:-$SERVER_B_PORT}"
BK_USER="${BACKUP_USER:-$SERVER_B_USER}"

mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"
TS=$(date +%Y%m%d-%H%M%S-%N)
ARCHIVE="$BACKUP_DIR/amnezia-backup-$TS.tar.gz"
TMP_ARCHIVE=$(mktemp "$BACKUP_DIR/.amnezia-backup-XXXXXX.tar.gz")
trap '[[ -z "${TMP_ARCHIVE:-}" ]] || rm -f "$TMP_ARCHIVE"' EXIT

# === Список файлов (только существующие) ===
FILES=()
for f in \
    "$AWG_DIR/awg0.conf" "$AWG_DIR/awg1.conf" \
    "$AWG_DIR/private.key" "$AWG_DIR/public.key" \
    "$AWG_DIR/awg1_private.key" "$AWG_DIR/awg1_public.key" \
    "$AWG_DIR/awg0-de.conf.copy" \
    "$CASCADE_ENV" \
    /etc/amnezia-panel.conf \
    /etc/amnezia-stealth.conf \
    /etc/amnezia-backup-cloud.conf \
    /etc/amnezia-mail.conf \
    /etc/amnezia-notify.conf \
    /var/lib/amnezia-panel/servers.json \
    /var/lib/amnezia-panel/users.db
do
    [[ -f "$f" ]] && FILES+=("${f#/}")
done
[[ -d /root/clients ]] && FILES+=("root/clients")
[[ -d /etc/amnezia-panel-ssl ]] && FILES+=("etc/amnezia-panel-ssl")
[[ -d /etc/amnezia-protocols ]] && FILES+=("etc/amnezia-protocols")

[[ ${#FILES[@]} -eq 0 ]] && { echo "Ошибка: нечего бэкапить"; exit 1; }

tar -czf "$TMP_ARCHIVE" -C / "${FILES[@]}"
tar -tzf "$TMP_ARCHIVE" >/dev/null
chmod 600 "$TMP_ARCHIVE"
mv "$TMP_ARCHIVE" "$ARCHIVE"
TMP_ARCHIVE=""
echo "Локальный бэкап: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"

# === Ротация локальных копий ===
ls -1t "$BACKUP_DIR"/amnezia-backup-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) | xargs -r rm -f

# === Копия на удалённый сервер (по SSH-ключу, без пароля) ===
COPY_FAILED=0
if [[ -n "$BK_HOST" && -f /root/.ssh/id_ed25519 ]]; then
    SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/root/.ssh/known_hosts -o ConnectTimeout=15)
    if ssh "${SSH_OPTS[@]}" -p "$BK_PORT" "$BK_USER@$BK_HOST" \
        "mkdir -p $BACKUP_DIR && chmod 700 $BACKUP_DIR" 2>/dev/null; then
        if scp "${SSH_OPTS[@]}" -P "$BK_PORT" "$ARCHIVE" \
            "$BK_USER@$BK_HOST:$BACKUP_DIR/" >/dev/null; then
            ssh "${SSH_OPTS[@]}" -p "$BK_PORT" "$BK_USER@$BK_HOST" \
                "ls -1t $BACKUP_DIR/amnezia-backup-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) | xargs -r rm -f" \
                || { echo "[WARN] удалённая ротация не удалась" >&2; COPY_FAILED=1; }
            echo "Копия отправлена на $BK_HOST:$BACKUP_DIR"
        else
            echo "[WARN] не удалось скопировать архив на $BK_HOST" >&2
            COPY_FAILED=1
        fi
    else
        echo "[WARN] $BK_HOST недоступен по SSH-ключу — только локальная копия" >&2
        COPY_FAILED=1
    fi
fi

# === Выгрузка в облако (rclone), если настроено amnezia-backup-cloud.sh ===
CLOUD_CONF="/etc/amnezia-backup-cloud.conf"
if [[ -f "$CLOUD_CONF" ]] && command -v rclone >/dev/null 2>&1; then
    RCLONE_REMOTE=""
    source "$CLOUD_CONF"
    if [[ -n "${RCLONE_REMOTE:-}" ]]; then
        if rclone copy "$ARCHIVE" "$RCLONE_REMOTE:amnezia-backups" --quiet; then
            echo "Копия выгружена в облако: $RCLONE_REMOTE:amnezia-backups"
        else
            echo "[WARN] выгрузка в облако не удалась" >&2
            COPY_FAILED=1
        fi
    fi
fi

exit "$COPY_FAILED"
