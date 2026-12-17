#!/bin/bash
set -euo pipefail

# ==============================================================================
# VPN Backup & 1-Command Migration Tool (AmneziaWG Docker + AI Proxy Router v2)
# - Шифрованные бэкапы (AES-256-CBC + PBKDF2) в Telegram раз в неделю
# - Снапшот Docker-образов Amnezia (с авторазбивкой по 45 МБ для Telegram)
# - Развёртывание точного клона сервера на чистой Ubuntu 22/24 одной командой
# ==============================================================================

if [[ $EUID -ne 0 ]]; then
    echo -e "\033[0;31mОШИБКА: Запусти скрипт от root (sudo -i)\033[0m"
    exit 1
fi

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

CONFIG_DIR="/etc/ai-proxy-router"
AI_CONFIG_ENV="${CONFIG_DIR}/config.env"
BACKUP_ENV="${CONFIG_DIR}/backup.env"
BACKUP_DIR="/var/backups/vpn-migrate"
INSTALLED_BIN="/usr/local/bin/vpn-backup-migrate.sh"
KEEP_LOCAL_BACKUPS=3
TG_MAX_BYTES=$((45 * 1024 * 1024))

# Проверка/установка базовых утилит
NEED_PKGS=()
for cmd in curl jq python3 openssl tar gzip; do
    command -v "$cmd" >/dev/null 2>&1 || NEED_PKGS+=("$cmd")
done
if [ ${#NEED_PKGS[@]} -gt 0 ]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq "${NEED_PKGS[@]}" >/dev/null 2>&1 || true
fi

# ==============================================================================
# КОНФИГУРАЦИЯ (backup.env + подхват Telegram из config.env)
# ==============================================================================
load_backup_env() {
    BACKUP_PASSPHRASE=""
    TG_BOT_TOKEN=""
    TG_CHAT_ID=""

    if [[ -f "$AI_CONFIG_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$AI_CONFIG_ENV"
    fi
    if [[ -f "$BACKUP_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$BACKUP_ENV"
    fi
}

save_backup_env() {
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
    BACKUP_PASSPHRASE="${BACKUP_PASSPHRASE:-}" \
    TG_BOT_TOKEN="${TG_BOT_TOKEN:-}" \
    TG_CHAT_ID="${TG_CHAT_ID:-}" \
    BACKUP_ENV="$BACKUP_ENV" \
    python3 - << 'PYEOF'
import os, shlex

path = os.environ["BACKUP_ENV"]
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write("# VPN Backup & Migration settings (chmod 600 — keep secret!)\n")
    for k in ("BACKUP_PASSPHRASE", "TG_BOT_TOKEN", "TG_CHAT_ID"):
        f.write(f"{k}={shlex.quote(os.environ.get(k, ''))}\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PYEOF
}

SCRIPT_RAW_URL="https://raw.githubusercontent.com/pylcov/ai-proxy-router/v2/vpn-backup-migrate.sh"

install_self() {
    local self_path
    self_path=$(readlink -f "$0" 2>/dev/null || echo "")
    if [[ -n "$self_path" && -f "$self_path" && "$self_path" != "$INSTALLED_BIN" ]]; then
        cp -f "$self_path" "$INSTALLED_BIN"
        chmod 755 "$INSTALLED_BIN"
    elif [[ "$self_path" != "$INSTALLED_BIN" ]]; then
        echo -e "${CYAN}Обновляем скрипт в ${INSTALLED_BIN}...${NC}"
        curl -fsSL "$SCRIPT_RAW_URL" -o "$INSTALLED_BIN"
        chmod 755 "$INSTALLED_BIN"
    fi
}

send_tg_message() {
    local text="$1"
    if [[ -z "${TG_BOT_TOKEN:-}" || -z "${TG_CHAT_ID:-}" ]]; then
        return 0
    fi
    curl -4 -sS --connect-timeout 5 -m 15 \
        -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TG_CHAT_ID}" \
        --data-urlencode "text=${text}" \
        --data-urlencode "disable_web_page_preview=true" >/dev/null 2>&1 || true
}

send_tg_document() {
    local file_path="$1"
    local caption="$2"
    if [[ -z "${TG_BOT_TOKEN:-}" || -z "${TG_CHAT_ID:-}" ]]; then
        echo -e "${YELLOW}Telegram не настроен — файл сохранён только локально: ${file_path}${NC}"
        return 0
    fi
    local resp ok
    resp=$(curl -4 -sS --connect-timeout 10 -m 180 \
        -F "chat_id=${TG_CHAT_ID}" \
        -F "document=@${file_path}" \
        -F "caption=${caption}" \
        "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendDocument" 2>/dev/null || true)
    ok=$(echo "$resp" | jq -r '.ok // false' 2>/dev/null || echo "false")
    if [[ "$ok" == "true" ]]; then
        echo -e "${GREEN}✓ Отправлено в Telegram: $(basename "$file_path")${NC}"
        return 0
    else
        echo -e "${RED}✗ Ошибка отправки в Telegram ($(basename "$file_path")): ${resp}${NC}" >&2
        return 1
    fi
}

encrypt_file() {
    local src="$1"
    local dst="$2"
    local pass="$3"
    local pfile
    pfile=$(mktemp)
    chmod 600 "$pfile"
    printf '%s' "$pass" > "$pfile"
    openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt -in "$src" -out "$dst" -pass "file:${pfile}"
    rm -f "$pfile"
    chmod 600 "$dst"
}

decrypt_file() {
    local src="$1"
    local dst="$2"
    local pass="$3"
    local pfile
    pfile=$(mktemp)
    chmod 600 "$pfile"
    printf '%s' "$pass" > "$pfile"
    if ! openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -in "$src" -out "$dst" -pass "file:${pfile}" 2>/dev/null; then
        rm -f "$pfile" "$dst"
        return 1
    fi
    rm -f "$pfile"
    return 0
}

rotate_local_backups() {
    local pattern="$1"
    mkdir -p "$BACKUP_DIR"
    local files
    mapfile -t files < <(ls -1t "${BACKUP_DIR}"/${pattern} 2>/dev/null || true)
    if (( ${#files[@]} > KEEP_LOCAL_BACKUPS )); then
        for (( i=KEEP_LOCAL_BACKUPS; i<${#files[@]}; i++ )); do
            rm -f "${files[$i]}"
        done
    fi
}

# ==============================================================================
# 1. ЕЖЕНЕДЕЛЬНЫЙ БЭКАП КОНФИГОВ И КЛЮЧЕЙ (маленький, ~50 КБ, AES-256)
# ==============================================================================
run_config_backup() {
    load_backup_env
    if [[ -z "${BACKUP_PASSPHRASE:-}" ]]; then
        echo -e "${RED}ОШИБКА: не задан пароль шифрования в ${BACKUP_ENV}. Сначала выполни настройку (пункт 1).${NC}" >&2
        exit 1
    fi

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    local workdir payload host ts server_ip out_tar out_enc
    workdir=$(mktemp -d)
    chmod 700 "$workdir"
    payload="${workdir}/payload"
    trap 'rm -rf "$workdir"' RETURN

    host=$(hostname -s 2>/dev/null || echo "vps")
    ts=$(date '+%Y%m%d-%H%M%S')
    server_ip=$(curl -4 -s -m 5 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || echo "unknown")

    mkdir -p "$payload/docker/inspect" "$payload/docker/networks" "$payload/docker/containers" \
             "$payload/etc" "$payload/bin" "$payload/systemd" "$payload/sysctl" "$payload/x-ui"

    # 1. Контейнеры Amnezia и их сети
    local containers=()
    local networks_seen=()
    if command -v docker >/dev/null 2>&1; then
        mapfile -t containers < <(docker ps -a --format '{{.Names}}' 2>/dev/null | grep -E '^amnezia-' || true)
        if [ ${#containers[@]} -gt 0 ]; then
            for cname in "${containers[@]}"; do
                echo -e "${CYAN}  • Бэкап контейнера ${cname}...${NC}"
                docker inspect "$cname" > "$payload/docker/inspect/${cname}.json"
                mkdir -p "$payload/docker/containers/${cname}"
                # Копируем /opt/amnezia (ключи, awg0.conf, clientsTable, start.sh)
                docker cp "${cname}:/opt/amnezia" "$payload/docker/containers/${cname}/" 2>/dev/null || true
                # Для amnezia-dns также забираем конфиг unbound при наличии
                if [[ "$cname" == *"dns"* ]]; then
                    docker cp "${cname}:/etc/unbound" "$payload/docker/containers/${cname}/" 2>/dev/null || true
                fi

                # Собираем пользовательские сети контейнера (amn0 / amnezia-dns-net)
                local net
                while read -r net; do
                    [[ -z "$net" || "$net" == "bridge" || "$net" == "host" || "$net" == "none" ]] && continue
                    if [[ ! " ${networks_seen[*]-} " =~ " ${net} " ]]; then
                        networks_seen+=("$net")
                        docker network inspect "$net" > "$payload/docker/networks/${net}.json" 2>/dev/null || true
                    fi
                done < <(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "$cname" 2>/dev/null || true)
            done
        fi
    fi

    # 2. AI Proxy Router v2 и sing-box
    [[ -d "$CONFIG_DIR" ]] && cp -a "$CONFIG_DIR" "$payload/etc/"
    [[ -d /etc/sing-box ]] && cp -a /etc/sing-box "$payload/etc/"

    for f in /usr/local/bin/ai-proxy-rebuild-singbox.sh \
             /usr/local/bin/amnezia-ai-proxy.sh \
             /usr/local/bin/ai-proxy-watchdog.sh \
             /usr/local/bin/proxyrun \
             "$INSTALLED_BIN"; do
        [[ -f "$f" ]] && cp -a "$f" "$payload/bin/"
    done

    for u in sing-box.service amnezia-ai-proxy.service ai-proxy-watchdog.service ai-proxy-watchdog.timer \
             vpn-backup.service vpn-backup.timer; do
        [[ -f "/etc/systemd/system/${u}" ]] && cp -a "/etc/systemd/system/${u}" "$payload/systemd/"
    done

    # 3. Sysctl (BBR + IPv6) и 3x-ui
    for s in /etc/sysctl.d/99-ai-proxy-disable-ipv6.conf /etc/sysctl.d/99-vpn-bbr.conf; do
        [[ -f "$s" ]] && cp -a "$s" "$payload/sysctl/"
    done
    [[ -f /etc/x-ui/x-ui.db ]] && cp -a /etc/x-ui/x-ui.db "$payload/x-ui/"

    # 4. Метаданные
    HOST="$host" TS="$ts" SERVER_IP="$server_ip" CONTAINERS="${containers[*]-}" \
    python3 - << 'PYEOF' > "$payload/meta.json"
import json, os
print(json.dumps({
    "format_version": 2,
    "type": "config_backup",
    "hostname": os.environ["HOST"],
    "timestamp": os.environ["TS"],
    "source_ip": os.environ["SERVER_IP"],
    "containers": [c for c in os.environ.get("CONTAINERS", "").split() if c],
}, indent=2, ensure_ascii=False))
PYEOF

    out_tar="${workdir}/vpn-backup.tar.gz"
    out_enc="${BACKUP_DIR}/vpn-config-${host}-${ts}.tar.gz.enc"
    tar -czf "$out_tar" -C "$payload" .
    encrypt_file "$out_tar" "$out_enc" "$BACKUP_PASSPHRASE"

    local size_h sha_short
    size_h=$(du -h "$out_enc" | awk '{print $1}')
    sha_short=$(sha256sum "$out_enc" | awk '{print substr($1,1,12)}')

    rotate_local_backups "vpn-config-*.tar.gz.enc"

    echo -e "${GREEN}✓ Шифрованный бэкап создан: ${out_enc} (${size_h}, sha256:${sha_short})${NC}"

    local caption="🔐 VPN Backup (конфиги + ключи)
Сервер: ${host} (${server_ip})
Дата: $(date '+%Y-%m-%d %H:%M')
Контейнеры: ${containers[*]:-нет}
Размер: ${size_h} | AES-256
SHA256: ${sha_short}..."
    send_tg_document "$out_enc" "$caption"
}

# ==============================================================================
# 2. СНАПШОТ DOCKER-ОБРАЗОВ AMNEZIA (делается 1 раз и при обновлении Amnezia)
# ==============================================================================
run_images_backup() {
    load_backup_env
    if [[ -z "${BACKUP_PASSPHRASE:-}" ]]; then
        echo -e "${RED}ОШИБКА: не задан пароль шифрования в ${BACKUP_ENV}. Сначала выполни настройку (пункт 1).${NC}" >&2
        exit 1
    fi
    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${RED}Docker не установлен.${NC}" >&2
        exit 1
    fi

    local images=()
    mapfile -t images < <(docker ps -a --format '{{.Names}} {{.Image}}' | awk '$1 ~ /^amnezia-/ {print $2}' | sort -u || true)
    if [ ${#images[@]} -eq 0 ]; then
        echo -e "${RED}Контейнеры amnezia-* не найдены.${NC}" >&2
        exit 1
    fi

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"

    local workdir host ts out_tar out_enc
    workdir=$(mktemp -d)
    chmod 700 "$workdir"
    trap 'rm -rf "$workdir"' RETURN

    host=$(hostname -s 2>/dev/null || echo "vps")
    ts=$(date '+%Y%m%d-%H%M%S')
    out_tar="${workdir}/amnezia-images.tar.gz"
    out_enc="${BACKUP_DIR}/vpn-images-${host}-${ts}.tar.gz.enc"

    echo -e "${CYAN}Сохраняем Docker-образы (${images[*]}) — это займёт 10–30 секунд...${NC}"
    docker save "${images[@]}" | gzip -6 > "$out_tar"
    encrypt_file "$out_tar" "$out_enc" "$BACKUP_PASSPHRASE"

    local size_bytes size_h
    size_bytes=$(stat -c%s "$out_enc")
    size_h=$(du -h "$out_enc" | awk '{print $1}')
    rotate_local_backups "vpn-images-*.tar.gz.enc"

    echo -e "${GREEN}✓ Снапшот образов создан: ${out_enc} (${size_h})${NC}"

    if (( size_bytes <= TG_MAX_BYTES )); then
        send_tg_document "$out_enc" "📦 Amnezia Docker-образы (${images[*]})
Сервер: ${host} | Размер: ${size_h} | AES-256
Нужен 1 раз для развёртывания клона на новом сервере."
    else
        echo -e "${YELLOW}Файл (${size_h}) больше лимита Telegram (45 МБ) — делим на части и отправляем по очереди...${NC}"
        local split_dir="${workdir}/parts"
        mkdir -p "$split_dir"
        split -b "$TG_MAX_BYTES" -d -a 2 "$out_enc" "${split_dir}/$(basename "$out_enc").part"
        local parts=()
        mapfile -t parts < <(ls -1 "${split_dir}"/*.part* | sort)
        local total=${#parts[@]} idx=0
        for p in "${parts[@]}"; do
            idx=$((idx + 1))
            send_tg_document "$p" "📦 Amnezia Docker-образы — часть ${idx}/${total}
Образы: ${images[*]} | AES-256
Для восстановления положи все части в одну папку и передай эту папку в restore."
        done
    fi
}

# ==============================================================================
# 3. ВОССТАНОВЛЕНИЕ НА НОВОМ СЕРВЕРЕ (1 КОМАНДА -> ПОЛНЫЙ КЛОН)
# ==============================================================================
run_restore() {
    local arg1="${1:-/opt}"
    local arg2="${2:-}"
    local config_archive=""
    local images_source=""

    # Умный режим: если передана папка (например /opt) — сам ищем свежий vpn-config и образы
    if [[ -d "$arg1" ]]; then
        local scan_dir="$arg1"
        config_archive=$(ls -1t "${scan_dir}"/vpn-config-*.tar.gz.enc 2>/dev/null | head -n 1 || true)
        if [[ -z "$config_archive" ]]; then
            echo -e "${RED}ОШИБКА: в папке '${scan_dir}' не найден файл vpn-config-*.tar.gz.enc!${NC}" >&2
            exit 1
        fi
        images_source="${arg2:-$scan_dir}"
        echo -e "${CYAN}Автопоиск в ${scan_dir}:${NC}"
        echo -e "  • Конфиги: ${GREEN}$(basename "$config_archive")${NC}"
    else
        config_archive="$arg1"
        images_source="$arg2"
    fi

    if [[ -z "$config_archive" || ! -f "$config_archive" ]]; then
        echo -e "${RED}ОШИБКА: укажи папку с бэкапами (например /opt) или путь к vpn-config-*.tar.gz.enc.${NC}" >&2
        echo "Пример: $0 restore /opt" >&2
        exit 1
    fi

    local pass=""
    read -r -s -p "Введи пароль шифрования бэкапа: " pass
    echo ""
    if [[ -z "$pass" ]]; then
        echo -e "${RED}Пароль не может быть пустым.${NC}" >&2
        exit 1
    fi

    local workdir
    workdir=$(mktemp -d)
    chmod 700 "$workdir"
    trap 'rm -rf "$workdir"' RETURN

    echo -e "${CYAN}[1/6] Расшифровываем бэкап конфигов...${NC}"
    if ! decrypt_file "$config_archive" "${workdir}/config.tar.gz" "$pass"; then
        echo -e "${RED}✗ Неверный пароль или повреждённый архив!${NC}" >&2
        exit 1
    fi
    mkdir -p "${workdir}/extracted"
    tar -xzf "${workdir}/config.tar.gz" -C "${workdir}/extracted"
    echo -e "${GREEN}✓ Архив расшифрован.${NC}"
    [[ -f "${workdir}/extracted/meta.json" ]] && cat "${workdir}/extracted/meta.json"

    echo -e "\n${CYAN}[2/6] Устанавливаем Docker, iptables и sing-box при необходимости...${NC}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq curl jq python3 dnsutils iptables openssl ca-certificates >/dev/null 2>&1 || true

    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${YELLOW}Устанавливаем Docker...${NC}"
        apt-get install -y -qq docker.io >/dev/null 2>&1 || curl -fsSL https://get.docker.com | sh
    fi
    systemctl enable --now docker

    if ! command -v sing-box >/dev/null 2>&1 || [[ ! -f /usr/local/bin/sing-box ]]; then
        echo -e "${YELLOW}Устанавливаем sing-box v1.14.4...${NC}"
        local arch sb_arch
        arch=$(uname -m)
        case "$arch" in
            x86_64|amd64) sb_arch="amd64" ;;
            aarch64|arm64) sb_arch="arm64" ;;
            *) sb_arch="amd64" ;;
        esac
        curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/v1.14.4/sing-box-1.14.4-linux-${sb_arch}.tar.gz" | tar -xz -C /tmp/
        mv "/tmp/sing-box-1.14.4-linux-${sb_arch}/sing-box" /usr/local/bin/sing-box
        chmod +x /usr/local/bin/sing-box
        rm -rf "/tmp/sing-box-1.14.4-linux-${sb_arch}"
    fi
    ln -sf /usr/local/bin/sing-box /usr/bin/sing-box

    # 3. Загрузка Docker-образов Amnezia (если передан файл или папка с частями)
    if [[ -n "$images_source" ]]; then
        echo -e "\n${CYAN}[3/6] Ищем и загружаем Docker-образы Amnezia...${NC}"
        local joined_enc="${workdir}/images.tar.gz.enc"
        if [[ -d "$images_source" ]]; then
            local latest_part00
            latest_part00=$(ls -1t "${images_source}"/vpn-images-*.tar.gz.enc.part00 2>/dev/null | head -n 1 || true)
            if [[ -n "$latest_part00" ]]; then
                local base_prefix="${latest_part00%.part00}"
                local found_parts=()
                mapfile -t found_parts < <(ls -1 "${base_prefix}".part* 2>/dev/null | sort)
                echo -e "  • Найдено частей образов: ${GREEN}${#found_parts[@]}${NC} ($(basename "$base_prefix").part*)"
                cat "${found_parts[@]}" > "$joined_enc"
            else
                local single_img
                single_img=$(ls -1t "${images_source}"/vpn-images-*.tar.gz.enc 2>/dev/null | head -n 1 || true)
                if [[ -n "$single_img" ]]; then
                    echo -e "  • Найден архив образов: ${GREEN}$(basename "$single_img")${NC}"
                    cp "$single_img" "$joined_enc"
                fi
            fi
        elif [[ -f "$images_source" ]]; then
            cp "$images_source" "$joined_enc"
        fi

        if [[ -f "$joined_enc" ]]; then
            if ! decrypt_file "$joined_enc" "${workdir}/images.tar.gz" "$pass"; then
                echo -e "${RED}✗ Не удалось расшифровать архив образов! Проверь, что все части (.part00, .part01, ...) лежат в папке.${NC}" >&2
                exit 1
            fi
            gzip -dc "${workdir}/images.tar.gz" | docker load
            echo -e "${GREEN}✓ Docker-образы Amnezia загружены.${NC}"
        else
            echo -e "${YELLOW}  Архив образов vpn-images-* не найден — используем уже имеющиеся на сервере.${NC}"
        fi
    else
        echo -e "\n${YELLOW}[3/6] Архив Docker-образов не передан — используем уже имеющиеся на сервере.${NC}"
    fi

    # 4. Восстановление Docker-сетей и контейнеров Amnezia
    echo -e "\n${CYAN}[4/6] Восстанавливаем сети и контейнеры Amnezia (с теми же ключами и портами)...${NC}"
    EXTRACTED_DIR="${workdir}/extracted" python3 - << 'PYEOF'
import glob, json, os, subprocess, sys

root = os.environ["EXTRACTED_DIR"]

def run(cmd, check=True):
    print("  $", " ".join(cmd))
    return subprocess.run(cmd, check=check)

# 1. Сети (amn0 / amnezia-dns-net)
for net_file in sorted(glob.glob(os.path.join(root, "docker", "networks", "*.json"))):
    raw = json.load(open(net_file, encoding="utf-8"))
    info = raw[0] if isinstance(raw, list) else raw
    name = info["Name"]
    exists = subprocess.run(["docker", "network", "inspect", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
    if exists:
        print(f"  Сеть {name} уже существует.")
        continue
    cmd = ["docker", "network", "create", "--driver", info.get("Driver", "bridge")]
    for cfg in (info.get("IPAM") or {}).get("Config") or []:
        if cfg.get("Subnet"):
            cmd += ["--subnet", cfg["Subnet"]]
        if cfg.get("Gateway"):
            cmd += ["--gateway", cfg["Gateway"]]
    for k, v in (info.get("Options") or {}).items():
        cmd += ["-o", f"{k}={v}"]
    cmd.append(name)
    run(cmd)

# 2. Контейнеры: сначала amnezia-dns, затем amnezia-awg*
inspect_files = sorted(glob.glob(os.path.join(root, "docker", "inspect", "*.json")))
inspect_files.sort(key=lambda p: (0 if "dns" in os.path.basename(p) else 1, os.path.basename(p)))

missing_images = []
for ifile in inspect_files:
    raw = json.load(open(ifile, encoding="utf-8"))
    info = raw[0] if isinstance(raw, list) else raw
    name = info["Name"].lstrip("/")
    image = info["Config"]["Image"]

    has_img = subprocess.run(["docker", "image", "inspect", image], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
    if not has_img:
        missing_images.append((name, image))
        print(f"  ⚠ Образ '{image}' для {name} отсутствует локально — пропускаем создание контейнера.")
        continue

    # Удаляем старый контейнер с таким именем если есть
    subprocess.run(["docker", "rm", "-f", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    hc = info.get("HostConfig") or {}
    ns = info.get("NetworkSettings") or {}
    nets = ns.get("Networks") or {}

    # Выбираем основную кастомную сеть (не bridge), если есть
    primary_net = next((n for n in nets if n not in ("bridge", "host", "none")), None)
    if not primary_net and nets:
        primary_net = next(iter(nets))

    cmd = ["docker", "create", "--name", name]

    rp = (hc.get("RestartPolicy") or {}).get("Name")
    if rp and rp != "no":
        cmd += ["--restart", rp]

    if hc.get("Privileged"):
        cmd.append("--privileged")

    for cap in hc.get("CapAdd") or []:
        cmd += ["--cap-add", cap]

    for dev in hc.get("Devices") or []:
        hp = dev.get("PathOnHost")
        cp = dev.get("PathInContainer") or hp
        if hp and os.path.exists(hp):
            cmd += ["--device", f"{hp}:{cp}"]

    for sk, sv in (hc.get("Sysctls") or {}).items():
        cmd += ["--sysctl", f"{sk}={sv}"]

    for cport, bindings in (hc.get("PortBindings") or {}).items():
        if not bindings:
            continue
        for b in bindings:
            hip = b.get("HostIp") or ""
            hport = b.get("HostPort") or ""
            if not hport:
                continue
            # Избегаем дублей 0.0.0.0 и :: если порт тот же
            if hip == "::":
                continue
            prefix = f"{hip}:" if hip and hip != "0.0.0.0" else ""
            cmd += ["-p", f"{prefix}{hport}:{cport}"]

    if primary_net:
        cmd += ["--network", primary_net]
        ip_addr = (nets[primary_net].get("IPAMConfig") or {}).get("IPv4Address") or nets[primary_net].get("IPAddress")
        if ip_addr and primary_net != "bridge":
            cmd += ["--ip", ip_addr]

    cmd.append(image)
    run(cmd)

    # Подключаем дополнительные сети (например, bridge)
    for net_name in nets:
        if net_name != primary_net:
            subprocess.run(["docker", "network", "connect", net_name, name], check=False)

    # Копируем сохранённые ключи и конфиги внутрь контейнера
    cdir = os.path.join(root, "docker", "containers", name)
    opt_amn = os.path.join(cdir, "opt", "amnezia")
    # docker cp создаёт папку amnezia внутри cdir
    if os.path.isdir(os.path.join(cdir, "amnezia")):
        run(["docker", "cp", os.path.join(cdir, "amnezia"), f"{name}:/opt/"])
    elif os.path.isdir(opt_amn):
        run(["docker", "cp", opt_amn, f"{name}:/opt/"])
    if os.path.isdir(os.path.join(cdir, "unbound")):
        run(["docker", "cp", os.path.join(cdir, "unbound"), f"{name}:/etc/"])

    run(["docker", "start", name])
    print(f"  ✓ Контейнер {name} запущен!")

if missing_images:
    print("\nВНИМАНИЕ: для этих контейнеров не хватило Docker-образов:")
    for n, im in missing_images:
        print(f"  - {n} (образ: {im})")
    print("Передай вторым аргументом архив vpn-images-*.tar.gz.enc (или папку с его частями) и повтори restore.")
PYEOF

    # 5. Восстановление AI Proxy Router v2, sing-box, systemd и sysctl
    echo -e "\n${CYAN}[5/6] Восстанавливаем AI Proxy Router v2, Kill Switch, sysctl и таймеры...${NC}"
    groupadd -f ai-watchdog

    if [[ -d "${workdir}/extracted/etc/ai-proxy-router" ]]; then
        mkdir -p "$CONFIG_DIR"
        cp -a "${workdir}/extracted/etc/ai-proxy-router/." "$CONFIG_DIR/"
        chmod 700 "$CONFIG_DIR"
        chmod 600 "$CONFIG_DIR"/*.env 2>/dev/null || true
    fi
    if [[ -d "${workdir}/extracted/etc/sing-box" ]]; then
        mkdir -p /etc/sing-box
        cp -a "${workdir}/extracted/etc/sing-box/." /etc/sing-box/
        chmod 600 /etc/sing-box/config.json 2>/dev/null || true
    fi
    if [[ -d "${workdir}/extracted/bin" ]]; then
        cp -a "${workdir}/extracted/bin/." /usr/local/bin/
        chmod 755 /usr/local/bin/ai-proxy-*.sh /usr/local/bin/amnezia-ai-proxy.sh /usr/local/bin/proxyrun "$INSTALLED_BIN" 2>/dev/null || true
    fi
    if [[ -d "${workdir}/extracted/systemd" ]]; then
        cp -a "${workdir}/extracted/systemd/." /etc/systemd/system/
    fi
    if [[ -d "${workdir}/extracted/sysctl" ]]; then
        cp -a "${workdir}/extracted/sysctl/." /etc/sysctl.d/
        sysctl --system >/dev/null 2>&1 || true
    fi
    if [[ -f "${workdir}/extracted/x-ui/x-ui.db" && -d /etc/x-ui ]]; then
        cp -a "${workdir}/extracted/x-ui/x-ui.db" /etc/x-ui/x-ui.db
        systemctl restart x-ui 2>/dev/null || true
    fi

    systemctl daemon-reload
    [[ -f /etc/systemd/system/sing-box.service ]] && systemctl enable sing-box.service && systemctl restart sing-box.service
    [[ -f /etc/systemd/system/amnezia-ai-proxy.service ]] && systemctl enable amnezia-ai-proxy.service && systemctl restart amnezia-ai-proxy.service
    [[ -f /etc/systemd/system/ai-proxy-watchdog.timer ]] && systemctl enable --now ai-proxy-watchdog.timer
    [[ -f /etc/systemd/system/vpn-backup.timer ]] && systemctl enable --now vpn-backup.timer

    # 6. Финальная проверка
    echo -e "\n${CYAN}[6/6] Проверяем работу нового сервера...${NC}"
    docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
    if [[ -x /usr/local/bin/ai-proxy-watchdog.sh ]]; then
        /usr/local/bin/ai-proxy-watchdog.sh || true
        /usr/local/bin/ai-proxy-watchdog.sh --status || true
    fi

    local new_ip
    new_ip=$(curl -4 -s -m 5 https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || echo "<IP нового сервера>")

    load_backup_env
    send_tg_message "✅ [VPN Migration] Новый сервер успешно развёрнут из бэкапа!
Новый IP: ${new_ip}
Поменяй A-запись своего домена на ${new_ip} — Кинетик и телефоны подключатся автоматически."

    echo ""
    echo -e "${GREEN}====================================================================${NC}"
    echo -e "${GREEN}   ГОТОВО! Новый сервер развёрнут как точный клон!${NC}"
    echo -e "${GREEN}   Новый IP сервера: ${BOLD}${new_ip}${NC}"
    echo -e "${GREEN}   Теперь поменяй A-запись домена на ${new_ip} — и всё заработает!${NC}"
    echo -e "${GREEN}====================================================================${NC}"
}

# ==============================================================================
# 4. НАСТРОЙКА ЕЖЕНЕДЕЛЬНОГО АВТОБЭКАПА В TELEGRAM
# ==============================================================================
setup_weekly_schedule() {
    load_backup_env
    install_self

    echo ""
    echo -e "${CYAN}====================================================================${NC}"
    echo -e "${CYAN}   НАСТРОЙКА ШИФРОВАННЫХ ЕЖЕНЕДЕЛЬНЫХ БЭКАПОВ В TELEGRAM${NC}"
    echo -e "${CYAN}====================================================================${NC}"

    if [[ -n "${TG_BOT_TOKEN:-}" && -n "${TG_CHAT_ID:-}" ]]; then
        echo -e "Telegram подхвачен из AI Proxy Router: ${GREEN}chat_id=${TG_CHAT_ID}${NC}"
        read -r -p "Использовать этого же бота и чат? [Y/n]: " USE_EXISTING_TG
        if [[ "$USE_EXISTING_TG" =~ ^[Nn]$ ]]; then
            read -r -p "Токен бота от @BotFather: " TG_BOT_TOKEN
            read -r -p "Telegram chat_id: " TG_CHAT_ID
        fi
    else
        read -r -p "Токен бота от @BotFather: " TG_BOT_TOKEN
        read -r -p "Telegram chat_id: " TG_CHAT_ID
    fi

    echo ""
    echo -e "${YELLOW}Бэкап содержит приватные ключи WireGuard и пароль прокси — он шифруется AES-256.${NC}"
    echo -e "${YELLOW}ОБЯЗАТЕЛЬНО сохрани пароль шифрования в менеджере паролей — без него бэкап не расшифровать!${NC}"
    if [[ -n "${BACKUP_PASSPHRASE:-}" ]]; then
        read -r -p "Оставить текущий пароль шифрования? [Y/n]: " KEEP_PASS
        if [[ "$KEEP_PASS" =~ ^[Nn]$ ]]; then
            BACKUP_PASSPHRASE=""
        fi
    fi

    if [[ -z "${BACKUP_PASSPHRASE:-}" ]]; then
        read -r -p "Введи свой пароль шифрования (или нажми Enter для автогенерации): " INPUT_PASS
        if [[ -z "$INPUT_PASS" ]]; then
            BACKUP_PASSPHRASE=$(openssl rand -base64 24 | tr -d '/+=' | head -c 24)
            echo -e "Сгенерирован пароль шифрования: ${GREEN}${BOLD}${BACKUP_PASSPHRASE}${NC}"
            echo -e "${RED}>>> ЗАПИШИ ЕГО ПРЯМО СЕЙЧАС! <<<${NC}"
        else
            BACKUP_PASSPHRASE="$INPUT_PASS"
        fi
    fi

    save_backup_env

    cat << 'EOF' > /etc/systemd/system/vpn-backup.service
[Unit]
Description=Encrypted Weekly VPN Backup to Telegram
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/vpn-backup-migrate.sh backup
EOF

    cat << 'EOF' > /etc/systemd/system/vpn-backup.timer
[Unit]
Description=Run Encrypted VPN Backup every Sunday at 04:00

[Timer]
OnCalendar=Sun *-*-* 04:00:00
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now vpn-backup.timer
    echo -e "${GREEN}✓ Таймер настроен: каждое воскресенье в 04:00 бэкап уходит в Telegram.${NC}"

    echo ""
    read -r -p "Сделать первый бэкап конфигов и отправить в Telegram прямо сейчас? [Y/n]: " DO_NOW
    if [[ ! "$DO_NOW" =~ ^[Nn]$ ]]; then
        run_config_backup
    fi

    echo ""
    read -r -p "Сделать также 1-разовый снапшот Docker-образов Amnezia (для переезда на голый сервер)? [Y/n]: " DO_IMG
    if [[ ! "$DO_IMG" =~ ^[Nn]$ ]]; then
        run_images_backup
    fi
}

# ==============================================================================
# ТОЧКА ВХОДА (CLI-АРГУМЕНТЫ ИЛИ ИНТЕРАКТИВНОЕ МЕНЮ)
# ==============================================================================
case "${1:-}" in
    backup)
        run_config_backup
        exit 0
        ;;
    backup-images)
        run_images_backup
        exit 0
        ;;
    restore)
        run_restore "${2:-/opt}" "${3:-}"
        exit 0
        ;;
    setup)
        setup_weekly_schedule
        exit 0
        ;;
esac

echo -e "${CYAN}====================================================================${NC}"
echo -e "${CYAN}   VPN Backup & 1-Command Migration (AmneziaWG + AI Proxy Router v2)${NC}"
echo -e "${CYAN}====================================================================${NC}"
echo ""
echo -e "  ${GREEN}1)${NC} Настроить ${YELLOW}еженедельные шифрованные бэкапы в Telegram${NC} + сделать первый бэкап"
echo -e "  ${GREEN}2)${NC} Сделать ${YELLOW}бэкап конфигов и ключей${NC} прямо сейчас и отправить в Telegram"
echo -e "  ${GREEN}3)${NC} Сделать ${YELLOW}снапшот Docker-образов Amnezia${NC} (1 раз, для переезда на чистый VPS)"
echo -e "  ${CYAN}4)${NC} ${YELLOW}Восстановить сервер из бэкапа${NC} (развернуть точный клон на новом VPS)"
echo -e "  ${CYAN}5)${NC} Статус таймера бэкапов и список локальных архивов"
echo ""
read -r -p "Выбери вариант [1-5]: " CHOICE

case "$CHOICE" in
    1) setup_weekly_schedule ;;
    2) run_config_backup ;;
    3) run_images_backup ;;
    4)
        read -r -p "Папка со всеми файлами бэкапа из Telegram [Enter = /opt]: " RESTORE_SRC
        RESTORE_SRC="${RESTORE_SRC:-/opt}"
        if [[ -d "$RESTORE_SRC" ]]; then
            run_restore "$RESTORE_SRC"
        else
            read -r -p "Путь к архиву образов или папке с частями (Enter = пропустить): " IMG_ARC
            run_restore "$RESTORE_SRC" "$IMG_ARC"
        fi
        ;;
    5)
        systemctl status vpn-backup.timer --no-pager 2>/dev/null || echo "Таймер не настроен."
        echo ""
        ls -lh "$BACKUP_DIR" 2>/dev/null || echo "Локальных бэкапов пока нет."
        ;;
    *) echo -e "${RED}Неверный выбор!${NC}"; exit 1 ;;
esac
