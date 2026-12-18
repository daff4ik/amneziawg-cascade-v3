#!/bin/bash
# =====================================================================
#  amnezia-uninstall.sh — удаление только компонентов AmneziaWG Cascade.
#  Общие пакеты и настройки других проектов сохраняются.
# =====================================================================
set -euo pipefail

DRY_RUN=0
ASSUME_YES=0
ALL_SERVERS=0
KEEP_PACKAGES=0
REMOVE_SSH_KEY=0
REMOTE_FAILED=0
CASCADE_ENV="/etc/amnezia-cascade.env"

usage() {
    cat <<'EOF'
Использование: amnezia-uninstall.sh [--dry-run] [--all] [--yes] [опции]

  --dry-run          Показать локальные действия без изменений
  --all              Сначала очистить SERVER-B, затем текущий SERVER-A
  --yes              Не запрашивать подтверждение
  --keep-packages    Оставить пакеты amneziawg/amneziawg-tools
  --remove-ssh-key   Дополнительно удалить /root/.ssh/id_ed25519*
  -h, --help         Показать справку

Python, Nginx, Certbot/acme.sh, Fail2Ban, Unbound, rclone, sshpass и другие
общие пакеты не удаляются. Внешние облачные копии и DNS-записи не изменяются.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --all) ALL_SERVERS=1 ;;
        --yes|-y) ASSUME_YES=1 ;;
        --keep-packages) KEEP_PACKAGES=1 ;;
        --remove-ssh-key) REMOVE_SSH_KEY=1 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "Неизвестный параметр: $1" >&2; usage; exit 1 ;;
    esac
    shift
done

[[ $EUID -ne 0 ]] && { echo "Ошибка: запускать от root (sudo $0)"; exit 1; }

log() { echo "[*] $*"; }
warn() { echo "[WARN] $*" >&2; }
run_cmd() {
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] $*"
    else
        "$@"
    fi
}
remove_path() {
    local path="$1"
    [[ "$path" == /* && "$path" != "/" && "$path" != *".."* ]] || {
        warn "Небезопасный путь пропущен: $path"
        return 1
    }
    if [[ -e "$path" || -L "$path" ]]; then
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[DRY-RUN] удалить $path"
        else
            rm -rf -- "$path"
            log "Удалено: $path"
        fi
    fi
}

read_env_value() {
    local key="$1" file="$2" line
    [[ -f "$file" ]] || return 1
    line=$(grep -E "^${key}=" "$file" | tail -1) || return 1
    line="${line#*=}"
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    printf '%s\n' "$line"
}

cleanup_remote_b() {
    local host port user script_remote
    host=$(read_env_value SERVER_B_IP "$CASCADE_ENV" || true)
    port=$(read_env_value SERVER_B_PORT "$CASCADE_ENV" || true)
    user=$(read_env_value SERVER_B_USER "$CASCADE_ENV" || true)
    port="${port:-22}"; user="${user:-root}"
    if [[ -z "$host" || ! "$port" =~ ^[0-9]+$ || ! -f /root/.ssh/id_ed25519 ]]; then
        warn "SERVER-B не очищен: нужны SERVER_B_IP/PORT/USER и /root/.ssh/id_ed25519"
        return 1
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] подключиться к $user@$host:$port и запустить очистку SERVER-B"
        echo "[DRY-RUN] удалить из SERVER-B:/root/.ssh/authorized_keys только ключ этого SERVER-A"
        return 0
    fi

    local ssh_opts=(-i /root/.ssh/id_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=accept-new
                    -o UserKnownHostsFile=/root/.ssh/known_hosts -o ConnectTimeout=15)
    local package_flag=()
    [[ $KEEP_PACKAGES -eq 1 ]] && package_flag=(--keep-packages)
    script_remote="/tmp/amnezia-uninstall-$$.sh"
    log "Очистка SERVER-B ($host)"
    scp "${ssh_opts[@]}" -P "$port" "$0" "$user@$host:$script_remote" || {
        warn "Не удалось скопировать uninstaller на SERVER-B"
        return 1
    }
    if ! ssh "${ssh_opts[@]}" -p "$port" "$user@$host" \
        "bash $script_remote --yes ${package_flag[*]}; rc=\$?; rm -f $script_remote; exit \$rc"; then
        warn "Удалённая очистка SERVER-B завершилась с ошибкой"
        return 1
    fi

    if [[ -f /root/.ssh/id_ed25519.pub ]]; then
        local key_b64
        key_b64=$(base64 -w0 /root/.ssh/id_ed25519.pub)
        if ! ssh "${ssh_opts[@]}" -p "$port" "$user@$host" \
            "key=\$(printf '%s' '$key_b64' | base64 -d); \
             if [[ -f /root/.ssh/authorized_keys ]] && grep -qxF -- \"\$key\" /root/.ssh/authorized_keys; then \
                 tmp=\$(mktemp); grep -vF -- \"\$key\" /root/.ssh/authorized_keys > \"\$tmp\" || true; \
                 cat \"\$tmp\" > /root/.ssh/authorized_keys; rm -f \"\$tmp\"; \
             fi"; then
            warn "SERVER-B очищен, но ключ из authorized_keys удалить не удалось"
            return 1
        fi
        log "Ключ этого SERVER-A удалён из authorized_keys на SERVER-B"
    fi
}

remove_fail2ban_panel_jail() {
    local jail="/etc/fail2ban/jail.local"
    [[ -f "$jail" ]] || return 0
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "[DRY-RUN] удалить только секцию [amnezia-panel] из $jail"
        return 0
    fi
    python3 - "$jail" <<'PY'
import os
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    lines = f.readlines()
out = []
in_panel = False
for line in lines:
    stripped = line.strip()
    if stripped.startswith("[") and stripped.endswith("]"):
        in_panel = stripped.lower() == "[amnezia-panel]"
    if not in_panel:
        out.append(line)
tmp = path + ".amnezia-uninstall.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.writelines(out)
os.replace(tmp, path)
PY
}

if [[ $ALL_SERVERS -eq 1 ]]; then
    if ! cleanup_remote_b; then
        warn "Продолжаю локальную очистку; SERVER-B потребует ручного повторения"
        REMOTE_FAILED=1
    fi
fi

if [[ $DRY_RUN -eq 0 && $ASSUME_YES -eq 0 ]]; then
    cat <<'EOF'
Будут удалены VPN-туннели, панель, клиенты, пользователи, настройки протоколов,
локальные бэкапы, службы и файлы AmneziaWG Cascade. Общие пакеты сохранятся.
EOF
    read -r -p "Для подтверждения введите УДАЛИТЬ: " confirmation
    [[ "$confirmation" == "УДАЛИТЬ" ]] || { echo "Отменено"; exit 1; }
fi

log "Остановка и отключение служб проекта"
for service in amnezia-panel amnezia-tg-bot mtg telemt; do
    run_cmd systemctl disable --now "$service" 2>/dev/null || true
done
run_cmd systemctl disable --now awg-quick@awg1 2>/dev/null || true
run_cmd systemctl disable --now awg-quick@awg0 2>/dev/null || true
if [[ $DRY_RUN -eq 0 ]]; then
    modprobe -r amneziawg 2>/dev/null || true
fi

log "Удаление служб, cron и конфигурации"
paths=(
    /etc/systemd/system/amnezia-panel.service
    /etc/systemd/system/amnezia-tg-bot.service
    /etc/systemd/system/mtg.service
    /etc/systemd/system/telemt.service
    /etc/init.d/telemt
    /etc/cron.d/amnezia-healthcheck
    /etc/cron.d/amnezia-traffic
    /etc/cron.d/amnezia-limits
    /etc/cron.d/amnezia-backup
    /etc/cron.d/amnezia-dns-adblock
    /etc/logrotate.d/amnezia
    /etc/modules-load.d/amneziawg.conf
    /etc/sysctl.d/99-amneziawg.conf
    /etc/fail2ban/filter.d/amnezia-panel.conf
    /etc/nginx/sites-available/amnezia-stealth
    /etc/nginx/sites-enabled/amnezia-stealth
    /etc/unbound/unbound.conf.d/amnezia.conf
    /etc/unbound/unbound.conf.d/adblock.conf
    /etc/amnezia
    /etc/amnezia-cascade.env
    /etc/amnezia-panel.conf
    /etc/amnezia-stealth.conf
    /etc/amnezia-backup-cloud.conf
    /etc/amnezia-mail.conf
    /etc/amnezia-notify.conf
    /etc/amnezia-panel-ssl
    /etc/amnezia-protocols
    /etc/telemt
)
for path in "${paths[@]}"; do remove_path "$path"; done
remove_fail2ban_panel_jail

log "Удаление данных, клиентов и локальных резервных копий"
paths=(
    /var/lib/amnezia-panel
    /var/lib/amnezia-healthcheck
    /var/www/stealth
    /opt/amnezia-panel.py
    /opt/amnezia-panel-venv
    /opt/telemt
    /root/clients
    /root/amnezia-backups
    /run/amnezia-client.lock
    /run/amnezia-backup.lock
)
for path in "${paths[@]}"; do remove_path "$path"; done

log "Удаление команд и бинарных файлов проекта"
commands=(
    amnezia-add-client.sh amnezia-remove-client.sh amnezia-list-clients.sh
    amnezia-notify.sh amnezia-notify-setup.sh amnezia-healthcheck.sh
    amnezia-traffic-collector.py amnezia-traffic-collector.sh amnezia-vpn-link.py
    amnezia-tg-bot.py amnezia-limits.py amnezia-panel-access.sh
    amnezia-server-install.sh amnezia-backup.sh amnezia-backup-cloud.sh
    amnezia-update-awg.sh amnezia-restore-b.sh amnezia-uninstall.sh
    amnezia-proto-amneziawg.sh amnezia-proto-amnezia-dns.sh
    amnezia-proto-mtproxy.sh amnezia-proto-telemt.sh mtg telemt
)
for command_name in "${commands[@]}"; do
    remove_path "/usr/local/bin/$command_name"
done
remove_path /bin/telemt

shopt -s nullglob
logs=(/var/log/amnezia-*.log*)
temporary=(/tmp/amnezia-* /tmp/proto-amnezia*.sh /tmp/proto-mtproxy.sh
           /tmp/proto-telemt.sh /tmp/awg0-de.conf /tmp/telemt-install.sh
           /tmp/mtg.tar.gz /tmp/deploy.sh /tmp/stealth-setup.sh)
for path in "${logs[@]}" "${temporary[@]}"; do remove_path "$path"; done
shopt -u nullglob

if [[ $KEEP_PACKAGES -eq 0 ]] && command -v dpkg-query >/dev/null && command -v apt-get >/dev/null; then
    mapfile -t packages < <(dpkg-query -W -f='${Package}\n' 2>/dev/null | grep '^amneziawg' || true)
    if [[ ${#packages[@]} -gt 0 ]]; then
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "[DRY-RUN] apt-get purge ${packages[*]} (без autoremove)"
        else
            DEBIAN_FRONTEND=noninteractive apt-get purge -y "${packages[@]}"
        fi
    fi
elif [[ $KEEP_PACKAGES -eq 1 ]]; then
    log "Пакеты AmneziaWG оставлены по --keep-packages"
fi

if [[ $REMOVE_SSH_KEY -eq 1 ]]; then
    remove_path /root/.ssh/id_ed25519
    remove_path /root/.ssh/id_ed25519.pub
else
    log "SSH-ключи и known_hosts сохранены; --remove-ssh-key удалит id_ed25519*"
fi

if [[ $DRY_RUN -eq 0 ]]; then
    systemctl daemon-reload || true
    systemctl reset-failed amnezia-panel amnezia-tg-bot mtg telemt awg-quick@awg0 awg-quick@awg1 2>/dev/null || true
    if command -v nginx >/dev/null && systemctl is-active --quiet nginx; then
        nginx -t && systemctl reload nginx || warn "Nginx: проверьте конфигурацию вручную"
    fi
    if command -v unbound >/dev/null && systemctl is-active --quiet unbound; then
        unbound-checkconf >/dev/null && systemctl reload unbound || warn "Unbound: проверьте конфигурацию вручную"
    fi
    if command -v fail2ban-client >/dev/null && systemctl is-active --quiet fail2ban; then
        systemctl reload fail2ban 2>/dev/null || systemctl restart fail2ban || true
    fi
    if getent passwd telemt >/dev/null 2>&1; then userdel telemt 2>/dev/null || true; fi
    if getent group telemt >/dev/null 2>&1; then groupdel telemt 2>/dev/null || true; fi
fi

if [[ $DRY_RUN -eq 1 ]]; then
    echo "Просмотр завершён. Файлы и настройки не изменены."
else
    echo "AmneziaWG Cascade удалён. Общие приложения и пакеты сохранены."
    exit "$REMOTE_FAILED"
fi
