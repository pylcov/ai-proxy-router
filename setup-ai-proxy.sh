#!/bin/bash
set -euo pipefail

# ==============================================================================
# AI Proxy Router v2 — SNI-маршрутизация AI-трафика + строгий Kill Switch
# ==============================================================================

if [[ $EUID -ne 0 ]]; then
    echo -e "\033[0;31mОШИБКА: Этот скрипт должен быть запущен с правами root (sudo -i)\033[0m"
    exit 1
fi

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

CONFIG_DIR="/etc/ai-proxy-router"
CONFIG_ENV="${CONFIG_DIR}/config.env"
DOMAINS_FILE="${CONFIG_DIR}/domains.conf"
YOUTUBE_FILE="${CONFIG_DIR}/youtube-direct.conf"
SINGBOX_CFG="/etc/sing-box/config.json"
REBUILD_SCRIPT="/usr/local/bin/ai-proxy-rebuild-singbox.sh"
IPTABLES_SCRIPT="/usr/local/bin/amnezia-ai-proxy.sh"
WATCHDOG_SCRIPT="/usr/local/bin/ai-proxy-watchdog.sh"
WATCHDOG_GROUP="ai-watchdog"
WATCHDOG_STATE_DIR="/run/ai-proxy-watchdog"

LAST_TESTED_IP=""

# Минимально необходимые утилиты
REQUIRED_PKGS=()
for cmd in curl jq python3 dig iptables; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        case "$cmd" in
            dig) REQUIRED_PKGS+=("dnsutils") ;;
            *) REQUIRED_PKGS+=("$cmd") ;;
        esac
    fi
done

if [ ${#REQUIRED_PKGS[@]} -gt 0 ]; then
    echo -e "${YELLOW}Доустанавливаем необходимые системные пакеты (${REQUIRED_PKGS[*]})...${NC}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq "${REQUIRED_PKGS[@]}" >/dev/null 2>&1 || true
fi

# ==============================================================================
# УТИЛИТЫ КОНФИГА (config.env с правами 600 и безопасным экранированием)
# ==============================================================================
load_config_env() {
    PROXY_IP="${PROXY_IP:-}"
    PROXY_PORT="${PROXY_PORT:-}"
    PROXY_USER="${PROXY_USER:-}"
    PROXY_PASS="${PROXY_PASS:-}"
    EXPECTED_EXIT_IP="${EXPECTED_EXIT_IP:-}"
    TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
    TG_CHAT_ID="${TG_CHAT_ID:-}"
    ENABLE_GOOGLE="${ENABLE_GOOGLE:-true}"
    ENABLE_OPENAI="${ENABLE_OPENAI:-true}"
    ENABLE_CLAUDE="${ENABLE_CLAUDE:-true}"
    ENABLE_DEV_TOOLS="${ENABLE_DEV_TOOLS:-true}"
    ENABLE_ECH_FAILSAFE="${ENABLE_ECH_FAILSAFE:-true}"

    if [[ -f "$CONFIG_ENV" ]]; then
        # shellcheck disable=SC1090
        source "$CONFIG_ENV"
    fi

    build_curl_proxy_url
}

build_curl_proxy_url() {
    if [[ -z "${PROXY_IP:-}" || -z "${PROXY_PORT:-}" ]]; then
        CURL_PROXY=""
        return
    fi
    if [[ -n "${PROXY_USER:-}" ]]; then
        CURL_PROXY="socks5h://${PROXY_USER}:${PROXY_PASS}@${PROXY_IP}:${PROXY_PORT}"
    else
        CURL_PROXY="socks5h://${PROXY_IP}:${PROXY_PORT}"
    fi
}

save_config_env() {
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
    PROXY_IP="${PROXY_IP:-}" \
    PROXY_PORT="${PROXY_PORT:-}" \
    PROXY_USER="${PROXY_USER:-}" \
    PROXY_PASS="${PROXY_PASS:-}" \
    EXPECTED_EXIT_IP="${EXPECTED_EXIT_IP:-}" \
    TG_BOT_TOKEN="${TG_BOT_TOKEN:-}" \
    TG_CHAT_ID="${TG_CHAT_ID:-}" \
    ENABLE_GOOGLE="${ENABLE_GOOGLE:-true}" \
    ENABLE_OPENAI="${ENABLE_OPENAI:-true}" \
    ENABLE_CLAUDE="${ENABLE_CLAUDE:-true}" \
    ENABLE_DEV_TOOLS="${ENABLE_DEV_TOOLS:-true}" \
    ENABLE_ECH_FAILSAFE="${ENABLE_ECH_FAILSAFE:-true}" \
    CONFIG_ENV="$CONFIG_ENV" \
    python3 - << 'EOF'
import os, shlex

keys = [
    "PROXY_IP", "PROXY_PORT", "PROXY_USER", "PROXY_PASS",
    "EXPECTED_EXIT_IP", "TG_BOT_TOKEN", "TG_CHAT_ID",
    "ENABLE_GOOGLE", "ENABLE_OPENAI", "ENABLE_CLAUDE",
    "ENABLE_DEV_TOOLS", "ENABLE_ECH_FAILSAFE",
]
path = os.environ["CONFIG_ENV"]
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write("# AI Proxy Router v2 configuration (chmod 600 — do not commit to git!)\n")
    for k in keys:
        v = os.environ.get(k, "")
        f.write(f"{k}={shlex.quote(v)}\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
EOF
}

# Заполнить PROXY_* из существующего sing-box/3x-ui при миграции с v1 на v2
bootstrap_config_from_existing() {
    load_config_env
    if [[ -n "$PROXY_IP" && -n "$PROXY_PORT" ]]; then
        return 0
    fi
    if [[ -f "$SINGBOX_CFG" ]]; then
        eval "$(python3 - << 'EOF'
import json, shlex
try:
    with open("/etc/sing-box/config.json", "r", encoding="utf-8") as f:
        cfg = json.load(f)
    for o in cfg.get("outbounds", []):
        if o.get("tag") == "ai-proxy":
            print(f"PROXY_IP={shlex.quote(str(o.get('server', '')))}")
            print(f"PROXY_PORT={shlex.quote(str(o.get('server_port', '')))}")
            print(f"PROXY_USER={shlex.quote(str(o.get('username', '')))}")
            print(f"PROXY_PASS={shlex.quote(str(o.get('password', '')))}")
            break
except Exception:
    pass
EOF
)"
    fi
    build_curl_proxy_url
}

# ==============================================================================
# ФУНКЦИЯ ДИАГНОСТИКИ НЕЙРОСЕТЕЙ (ПРОВЕРКА РЕГИОНА И ВНЕШНЕГО IP)
# ==============================================================================
test_ai_services() {
    local proxy="${1:-}"
    local curl_proxy_args=()
    local test_title="ТЕСТИРОВАНИЕ ТЕКУЩЕГО СОЕДИНЕНИЯ (БЕЗ ПРОКСИ)..."
    if [[ -n "$proxy" ]]; then
        curl_proxy_args=(-x "$proxy")
        test_title="ТЕСТИРОВАНИЕ ПРОКСИ: РЕГИОН И ДОСТУПНОСТЬ НЕЙРОСЕТЕЙ..."
    fi

    LAST_TESTED_IP=""

    echo ""
    echo -e "${CYAN}====================================================================${NC}"
    echo -e "${CYAN}   ${test_title}${NC}"
    echo -e "${CYAN}====================================================================${NC}"

    # 1. IP info (строго IPv4)
    local ip_json ip country city isp
    ip_json=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 8 -s "http://ip-api.com/json/?fields=country,countryCode,city,isp,query" 2>/dev/null || true)
    ip=$(echo "$ip_json" | jq -r '.query // empty' 2>/dev/null || true)
    country=$(echo "$ip_json" | jq -r '.country // empty' 2>/dev/null || true)
    city=$(echo "$ip_json" | jq -r '.city // empty' 2>/dev/null || true)
    isp=$(echo "$ip_json" | jq -r '.isp // empty' 2>/dev/null || true)

    if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ip=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 6 -s https://api.ipify.org 2>/dev/null | tr -d '[:space:]' || true)
    fi
    if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ip=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 6 -s https://ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]' || true)
    fi

    if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        if [[ -n "$proxy" ]]; then
            echo -e "${RED}✗ ОШИБКА: Прокси не отвечает! Проверь IP, порт, логин и пароль.${NC}"
        else
            echo -e "${RED}✗ ОШИБКА: Не удалось определить внешний IP! Проверь подключение к интернету.${NC}"
        fi
        return 1
    fi

    LAST_TESTED_IP="$ip"
    echo -e "Внешний IP:            ${GREEN}${BOLD}${ip}${NC} (${isp:-Unknown}, ${city:-}, ${country:-})"
    echo "--------------------------------------------------------------------"

    local has_blocked=false

    # 2. Google & Gemini
    local gl gemini_api gemini_status
    gl=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 8 -s https://www.youtube.com 2>/dev/null | grep -oE '"(INNERTUBE_CONTEXT_)?GL":"[A-Z]{2}"' | head -n 1 | cut -d'"' -f4 || true)
    gemini_api=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 8 -s "https://generativelanguage.googleapis.com/v1beta/models?key=test" 2>/dev/null || true)
    if echo "$gemini_api" | grep -q "User location is not supported"; then
        gemini_status="${RED}⛔ Заблокирован (${gl:-RU} — регион не поддерживается)${NC}"
        has_blocked=true
    elif [[ "$gl" == "RU" || "$gl" == "BY" ]]; then
        if echo "$gemini_api" | grep -q "API_KEY_INVALID"; then
            gemini_status="${RED}⛔ Заблокирован для Gemini Web / Antigravity (Google GeoIP: ${gl}, хотя API отвечает)${NC}"
        else
            gemini_status="${RED}⛔ Заблокирован (Google GeoIP: ${gl})${NC}"
        fi
        has_blocked=true
    elif echo "$gemini_api" | grep -q "API_KEY_INVALID"; then
        gemini_status="${GREEN}✓ Доступ открыт (Google GeoIP: ${gl:-$country})${NC}"
    elif [[ -n "$gl" ]]; then
        gemini_status="${GREEN}✓ Регион Google: ${gl}${NC}"
    else
        gemini_status="${YELLOW}? Не удалось определить${NC}"
    fi
    printf "%-22s %b\n" "Google & Gemini:" "$gemini_status"

    # 3. OpenAI & ChatGPT
    local oai_trace oai_loc oai_colo oai_ip oai_status
    oai_trace=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 8 -s https://chatgpt.com/cdn-cgi/trace 2>/dev/null || true)
    oai_loc=$(echo "$oai_trace" | grep '^loc=' | cut -d'=' -f2 || true)
    oai_colo=$(echo "$oai_trace" | grep '^colo=' | cut -d'=' -f2 || true)
    oai_ip=$(echo "$oai_trace" | grep '^ip=' | cut -d'=' -f2 || true)
    if [[ "$oai_loc" == "RU" || "$oai_loc" == "BY" ]]; then
        oai_status="${RED}⛔ Заблокирован ($oai_loc)${NC}"
        has_blocked=true
    elif [[ -n "$oai_loc" ]]; then
        oai_status="${GREEN}✓ Доступ открыт ($oai_loc, ЦОД $oai_colo, IP ${oai_ip:-$ip})${NC}"
    else
        oai_status="${YELLOW}? Не удалось определить${NC}"
    fi
    printf "%-22s %b\n" "OpenAI & ChatGPT:" "$oai_status"

    # 4. Anthropic Claude
    local claude_trace claude_loc claude_colo claude_ip claude_status
    claude_trace=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 8 -s https://claude.ai/cdn-cgi/trace 2>/dev/null || true)
    claude_loc=$(echo "$claude_trace" | grep '^loc=' | cut -d'=' -f2 || true)
    claude_colo=$(echo "$claude_trace" | grep '^colo=' | cut -d'=' -f2 || true)
    claude_ip=$(echo "$claude_trace" | grep '^ip=' | cut -d'=' -f2 || true)
    if [[ "$claude_loc" == "RU" || "$claude_loc" == "BY" ]]; then
        claude_status="${RED}⛔ Заблокирован ($claude_loc)${NC}"
        has_blocked=true
    elif [[ -n "$claude_loc" ]]; then
        claude_status="${GREEN}✓ Доступ открыт ($claude_loc, ЦОД $claude_colo, IP ${claude_ip:-$ip})${NC}"
    else
        claude_status="${YELLOW}? Не удалось определить${NC}"
    fi
    printf "%-22s %b\n" "Anthropic Claude:" "$claude_status"

    # 5. Perplexity & Cursor
    local perp_trace perp_loc perp_status
    perp_trace=$(curl ${curl_proxy_args[@]+"${curl_proxy_args[@]}"} -4 -m 8 -s https://www.perplexity.ai/cdn-cgi/trace 2>/dev/null || true)
    perp_loc=$(echo "$perp_trace" | grep '^loc=' | cut -d'=' -f2 || true)
    if [[ "$perp_loc" == "RU" || "$perp_loc" == "BY" ]]; then
        perp_status="${RED}⛔ Заблокирован ($perp_loc)${NC}"
        has_blocked=true
    elif [[ -n "$perp_loc" ]]; then
        perp_status="${GREEN}✓ Доступ открыт ($perp_loc)${NC}"
    else
        perp_status="${YELLOW}? Не удалось определить${NC}"
    fi
    printf "%-22s %b\n" "Perplexity & Cursor:" "$perp_status"
    echo -e "${CYAN}====================================================================${NC}\n"

    if [ "$has_blocked" = true ]; then
        echo -e "${RED}ВНИМАНИЕ: Одна или несколько нейросетей видят заблокированный регион (RU/BY)!${NC}"
        return 2
    fi
    return 0
}

# ==============================================================================
# ВВОД ДАННЫХ ПРОКСИ
# ==============================================================================
prompt_proxy_credentials() {
    echo ""
    echo -e "${CYAN}Введи данные SOCKS5 прокси.${NC}"
    echo "Можно вставить одной строкой в формате IP:PORT:USER:PASS"
    echo "или просто ввести IP, и скрипт спросит остальное по шагам:"
    read -r -p "Ввод (IP или IP:PORT:USER:PASS): " RAW_PROXY
    RAW_PROXY="${RAW_PROXY#"${RAW_PROXY%%[![:space:]]*}"}"
    RAW_PROXY="${RAW_PROXY%"${RAW_PROXY##*[![:space:]]}"}"

    if [[ "$RAW_PROXY" == *:*:*:* ]]; then
        IFS=':' read -r PROXY_IP PROXY_PORT PROXY_USER PROXY_PASS <<< "$RAW_PROXY"
    else
        PROXY_IP="$RAW_PROXY"
        read -r -p "Порт прокси (например 1080): " PROXY_PORT
        read -r -p "Логин прокси (оставь пустым, если без пароля): " PROXY_USER
        if [[ -n "$PROXY_USER" ]]; then
            read -r -p "Пароль прокси: " PROXY_PASS
        else
            PROXY_PASS=""
        fi
    fi

    if [[ ! "$PROXY_PORT" =~ ^[0-9]+$ ]] || (( PROXY_PORT < 1 || PROXY_PORT > 65535 )); then
        echo -e "${RED}ОШИБКА: Некорректный порт прокси '${PROXY_PORT}'.${NC}"
        exit 1
    fi

    build_curl_proxy_url
}

# ==============================================================================
# ОЧИСТКА УСТАРЕВШИХ ПРАВИЛ v1 (БЕЗ СБРОСА DOCKER-ПРАВИЛ!)
# ==============================================================================
cleanup_legacy_v1_rules() {
    local table chain spec
    for pair in "nat:PREROUTING" "mangle:PREROUTING" "filter:INPUT"; do
        table="${pair%%:*}"
        chain="${pair##*:}"
        while read -r spec; do
            [[ -z "$spec" ]] && continue
            # shellcheck disable=SC2086
            iptables -t "$table" -D $spec 2>/dev/null || true
        done < <(iptables -t "$table" -S "$chain" 2>/dev/null | grep -E 'google_ips|12345' | sed 's/^-A //' || true)
    done
    if command -v ipset >/dev/null 2>&1; then
        ipset destroy google_ips_new 2>/dev/null || true
        ipset destroy google_ips 2>/dev/null || true
    fi
}

cleanup_v2_chains() {
    # Удаляем ТОЛЬКО наши пользовательские цепочки — Docker и остальные правила не трогаем
    while iptables -t nat -D PREROUTING -j AI_PROXY_NAT 2>/dev/null; do :; done
    iptables -t nat -F AI_PROXY_NAT 2>/dev/null || true
    iptables -t nat -X AI_PROXY_NAT 2>/dev/null || true

    while iptables -D INPUT -j AI_PROXY_INPUT 2>/dev/null; do :; done
    iptables -F AI_PROXY_INPUT 2>/dev/null || true
    iptables -X AI_PROXY_INPUT 2>/dev/null || true

    while iptables -D FORWARD -j AI_PROXY_FORWARD 2>/dev/null; do :; done
    iptables -F AI_PROXY_FORWARD 2>/dev/null || true
    iptables -X AI_PROXY_FORWARD 2>/dev/null || true

    while iptables -D OUTPUT -j AI_PROXY_KILLSWITCH 2>/dev/null; do :; done
    iptables -F AI_PROXY_KILLSWITCH 2>/dev/null || true
    iptables -X AI_PROXY_KILLSWITCH 2>/dev/null || true
}

# ==============================================================================
# ГЕНЕРАЦИЯ СПИСКОВ ДОМЕНОВ И КОНФИГА SING-BOX (v2: ЧИСТЫЙ SNI БЕЗ IPSET)
# ==============================================================================
write_domain_files() {
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"

    cat << 'EOF' > "$YOUTUBE_FILE"
# Домены YouTube — всегда идут НАПРЯМУЮ через NL (без рекламы и на полной скорости).
# Это правило в sing-box проверяется ДО списка AI-доменов.
youtube.com
googlevideo.com
youtu.be
ytimg.com
yt.be
ggpht.com
youtubei.googleapis.com
youtubekids.com
youtube-nocookie.com
wide-youtube.l.google.com
nhacmp3youtube.com
gvt1.com
gvt2.com
gvt3.com
video.google.com
EOF
    chmod 644 "$YOUTUBE_FILE"

    {
        echo "# Список доменов AI-сервисов, которые идут СТРОГО через SOCKS5-прокси."
        echo "# Поддомены подхватываются автоматически (domain_suffix в sing-box)."
        echo "# После ручного редактирования выполни: /usr/local/bin/ai-proxy-rebuild-singbox.sh"
        echo ""

        if [[ "${ENABLE_GOOGLE:-true}" == "true" ]]; then
            cat << 'EOF'
# --- Google & Gemini (Gemini Web/App, AI Studio, Antigravity) ---
gemini.google
gemini.google.com
gemini.gstatic.com
generativeai.google
bard.google.com
ai.studio
aistudio.google.com
makersuite.google.com
generativelanguage.googleapis.com
proactivebackend-pa.googleapis.com
alkalimakersuite-pa.clients6.google.com
alkalicore-pa.clients6.google.com
aisandbox-pa.googleapis.com
robinfrontend-pa.googleapis.com
geller-pa.googleapis.com
antigravity.google
antigravity-unleash.goog
antigravity-pa.googleapis.com
antigravity.googleapis.com
cloudcode-pa.googleapis.com
daily-cloudcode-pa.googleapis.com
cloudaicompanion.googleapis.com
notebooklm.google
notebooklm.google.com
labs.google
jules.google
jules.google.com
opal.google
ai.google.dev
deepmind.google
deepmind.com
accounts.google.com
myaccount.google.com
apis.google.com
ogs.google.com
oauth2.googleapis.com
clients6.google.com
googleapis.com

EOF
        fi

        if [[ "${ENABLE_OPENAI:-true}" == "true" ]]; then
            cat << 'EOF'
# --- OpenAI & ChatGPT (Web, Mobile, API, Codex, Sora) ---
openai.com
chatgpt.com
chatgpt.livekit.cloud
oaistatic.com
oaiusercontent.com
sora.com
openai.org
chat.com

EOF
        fi

        if [[ "${ENABLE_CLAUDE:-true}" == "true" ]]; then
            cat << 'EOF'
# --- Anthropic Claude (Claude.ai, Claude Code, API) ---
anthropic.com
claude.ai
claude.com
clau.de
claudemcpclient.com
claudeusercontent.com

EOF
        fi

        if [[ "${ENABLE_DEV_TOOLS:-true}" == "true" ]]; then
            cat << 'EOF'
# --- DevTools & Прочие AI (Cursor, Perplexity, Grok, OpenRouter, Copilot) ---
openrouter.ai
groq.com
together.xyz
x.ai
grok.com
cursor.sh
cursor.com
cursorapi.com
cursor-cdn.com
windsurf.com
windsurf.build
codeium.com
codeiumdata.com
kiro.dev
trae.ai
perplexity.ai
perplexity.com
pplx.ai
copilot.microsoft.com
githubcopilot.com
mistral.ai
cohere.com
cohere.ai
poe.com
huggingface.co
hf.co
midjourney.com
suno.com
elevenlabs.io
elevenlabs.com
elevenreader.io
11.ai

EOF
        fi

        if [[ "${ENABLE_ECH_FAILSAFE:-true}" == "true" ]]; then
            cat << 'EOF'
# --- Cloudflare ECH & Captcha (Turnstile) fail-safe ---
# 1) Если браузер шифрует SNI (ECH) при входе в ChatGPT/Claude — внешний SNI cloudflare-ech.com.
# 2) Капча Cloudflare Turnstile при логине в Claude/ChatGPT должна видеть тот же IP, что и сам сайт.
cloudflare-ech.com
challenges.cloudflare.com
arkoselabs.com
EOF
        fi
    } > "$DOMAINS_FILE"
    chmod 644 "$DOMAINS_FILE"
}

install_rebuild_singbox_script() {
    cat << 'EOF' > "$REBUILD_SCRIPT"
#!/bin/bash
set -euo pipefail

CONFIG_ENV="/etc/ai-proxy-router/config.env"
DOMAINS_FILE="/etc/ai-proxy-router/domains.conf"
YOUTUBE_FILE="/etc/ai-proxy-router/youtube-direct.conf"
SINGBOX_CFG="/etc/sing-box/config.json"

if [[ ! -f "$CONFIG_ENV" ]]; then
    echo "ОШИБКА: не найден $CONFIG_ENV" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "$CONFIG_ENV"

if [[ -z "${PROXY_IP:-}" || -z "${PROXY_PORT:-}" ]]; then
    echo "ОШИБКА: PROXY_IP или PROXY_PORT не заданы в $CONFIG_ENV" >&2
    exit 1
fi

mkdir -p /etc/sing-box

PROXY_IP="$PROXY_IP" \
PROXY_PORT="$PROXY_PORT" \
PROXY_USER="${PROXY_USER:-}" \
PROXY_PASS="${PROXY_PASS:-}" \
ENABLE_CLAUDE="${ENABLE_CLAUDE:-true}" \
DOMAINS_FILE="$DOMAINS_FILE" \
YOUTUBE_FILE="$YOUTUBE_FILE" \
SINGBOX_CFG="$SINGBOX_CFG" \
python3 - << 'PYEOF'
import json, os

def load_domains(path):
    res = []
    seen = set()
    if not os.path.exists(path):
        return res
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.split("#", 1)[0].strip().lower().strip(".")
            if not line or line in seen:
                continue
            seen.add(line)
            res.append(line)
    return res

yt_domains = load_domains(os.environ["YOUTUBE_FILE"])
ai_domains = load_domains(os.environ["DOMAINS_FILE"])

proxy_ob = {
    "type": "socks",
    "tag": "ai-proxy",
    "server": os.environ["PROXY_IP"],
    "server_port": int(os.environ["PROXY_PORT"]),
    "version": "5",
}
if os.environ.get("PROXY_USER"):
    proxy_ob["username"] = os.environ["PROXY_USER"]
    proxy_ob["password"] = os.environ.get("PROXY_PASS", "")

rules = [
    {
        "action": "sniff",
        "sniffer": ["http", "tls"],
        "timeout": "300ms",
    },
    {
        "inbound": "mixed-in",
        "outbound": "ai-proxy",
    },
]

if yt_domains:
    rules.append({
        "domain_suffix": yt_domains,
        "outbound": "direct",
    })

if ai_domains:
    rules.append({
        "domain_suffix": ai_domains,
        "outbound": "ai-proxy",
    })

if os.environ.get("ENABLE_CLAUDE", "true") == "true":
    rules.append({
        "ip_cidr": ["160.79.104.0/23"],
        "outbound": "ai-proxy",
    })

cfg = {
    "log": {
        "level": "warn",
        "timestamp": True,
    },
    "inbounds": [
        {
            "type": "redirect",
            "tag": "redirect-in",
            "listen": "0.0.0.0",
            "listen_port": 12345,
        },
        {
            "type": "mixed",
            "tag": "mixed-in",
            "listen": "127.0.0.1",
            "listen_port": 2080,
        },
    ],
    "outbounds": [
        {
            "type": "direct",
            "tag": "direct",
        },
        proxy_ob,
    ],
    "route": {
        "rules": rules,
        "final": "direct",
    },
}

cfg_path = os.environ["SINGBOX_CFG"]
tmp_path = cfg_path + ".tmp"
with open(tmp_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
os.chmod(tmp_path, 0o600)
PYEOF

SB_BIN=$(command -v sing-box || echo "/usr/local/bin/sing-box")
if ! "$SB_BIN" check -c "${SINGBOX_CFG}.tmp"; then
    rm -f "${SINGBOX_CFG}.tmp"
    echo "ОШИБКА валидации конфига sing-box!" >&2
    exit 1
fi

mv -f "${SINGBOX_CFG}.tmp" "$SINGBOX_CFG"
chmod 600 "$SINGBOX_CFG"

if systemctl is-enabled --quiet sing-box.service 2>/dev/null || systemctl is-active --quiet sing-box.service 2>/dev/null; then
    systemctl restart sing-box.service
fi
EOF
    chmod 755 "$REBUILD_SCRIPT"
}

# ==============================================================================
# СКРИПТ IPTABLES ДЛЯ AMNEZIA (СВОИ ЦЕПОЧКИ, БЕЗ IPSET, С QUIC REJECT)
# ==============================================================================
install_iptables_script() {
    cat << 'EOF' > "$IPTABLES_SCRIPT"
#!/bin/bash
set -euo pipefail

CONFIG_ENV="/etc/ai-proxy-router/config.env"
PROXY_IP=""
if [[ -f "$CONFIG_ENV" ]]; then
    # shellcheck disable=SC1090
    source "$CONFIG_ENV"
fi

# Автоопределение внешнего интерфейса (обычно eth0)
DEFAULT_IF=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)

# Разрешаем PROXY_IP в IPv4-список (на случай если введён домен)
PROXY_IPS=()
if [[ -n "${PROXY_IP:-}" ]]; then
    if [[ "$PROXY_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        PROXY_IPS+=("$PROXY_IP")
    else
        while read -r resolved; do
            [[ "$resolved" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && PROXY_IPS+=("$resolved")
        done < <(dig +short +time=2 +tries=1 A "$PROXY_IP" 2>/dev/null || true)
    fi
fi

# Подсети Amnezia Docker (amn0, docker0) и нативного WG
AMNEZIA_SUBNETS=("172.29.172.0/24" "172.17.0.0/16" "10.8.0.0/16")

# --- 1. nat / AI_PROXY_NAT ---
iptables -t nat -N AI_PROXY_NAT 2>/dev/null || true
iptables -t nat -F AI_PROXY_NAT
iptables -t nat -C PREROUTING -j AI_PROXY_NAT 2>/dev/null || iptables -t nat -I PREROUTING 1 -j AI_PROXY_NAT

# Исключаем локальные/приватные адреса и сам прокси
iptables -t nat -A AI_PROXY_NAT -m addrtype --dst-type LOCAL -j RETURN
for CIDR in 127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16 224.0.0.0/4 240.0.0.0/4; do
    iptables -t nat -A AI_PROXY_NAT -d "$CIDR" -j RETURN
done
# Исключаем внутренний контейнер amnezia-dns
iptables -t nat -A AI_PROXY_NAT -s 172.29.172.254/32 -j RETURN
if [ ${#PROXY_IPS[@]} -gt 0 ]; then
    for PIP in "${PROXY_IPS[@]}"; do
        iptables -t nat -A AI_PROXY_NAT -d "${PIP}/32" -j RETURN
    done
fi

# Весь TCP 80,443 от Amnezia отправляем в sing-box (SNI-маршрутизация)
for SUBNET in "${AMNEZIA_SUBNETS[@]}"; do
    iptables -t nat -A AI_PROXY_NAT -s "$SUBNET" -p tcp -m multiport --dports 80,443 -j REDIRECT --to-ports 12345
done

# --- 2. filter / AI_PROXY_INPUT ---
iptables -N AI_PROXY_INPUT 2>/dev/null || true
iptables -F AI_PROXY_INPUT
iptables -C INPUT -j AI_PROXY_INPUT 2>/dev/null || iptables -I INPUT 1 -j AI_PROXY_INPUT

for SUBNET in "${AMNEZIA_SUBNETS[@]}"; do
    iptables -A AI_PROXY_INPUT -s "$SUBNET" -p tcp --dport 12345 -j ACCEPT
done
# Закрываем порт 12345 снаружи (с eth0)
if [[ -n "$DEFAULT_IF" ]]; then
    iptables -A AI_PROXY_INPUT -i "$DEFAULT_IF" -p tcp --dport 12345 -j DROP
fi

# --- 3. filter / AI_PROXY_FORWARD (мгновенный откат QUIC -> TCP) ---
iptables -N AI_PROXY_FORWARD 2>/dev/null || true
iptables -F AI_PROXY_FORWARD
iptables -C FORWARD -j AI_PROXY_FORWARD 2>/dev/null || iptables -I FORWARD 1 -j AI_PROXY_FORWARD

for CIDR in 127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
    iptables -A AI_PROXY_FORWARD -d "$CIDR" -j RETURN
done
for SUBNET in "${AMNEZIA_SUBNETS[@]}"; do
    # REJECT вместо DROP: браузер мгновенно откатывается с QUIC на TCP без задержек
    iptables -A AI_PROXY_FORWARD -s "$SUBNET" -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable
    # Запрещаем прямой UDP на подсеть Anthropic
    iptables -A AI_PROXY_FORWARD -s "$SUBNET" -d 160.79.104.0/23 -p udp -j REJECT --reject-with icmp-port-unreachable
done

# --- 4. filter / AI_PROXY_KILLSWITCH (создаём цепочку, НЕ очищаем если уже сработала!) ---
iptables -N AI_PROXY_KILLSWITCH 2>/dev/null || true
iptables -C OUTPUT -j AI_PROXY_KILLSWITCH 2>/dev/null || iptables -I OUTPUT 1 -j AI_PROXY_KILLSWITCH
EOF
    chmod 755 "$IPTABLES_SCRIPT"
}

# ==============================================================================
# KILL SWITCH WATCHDOG + TELEGRAM-АЛЕРТЫ
# ==============================================================================
install_watchdog() {
    groupadd -f "$WATCHDOG_GROUP"

    cat << 'EOF' > "$WATCHDOG_SCRIPT"
#!/bin/bash
set -euo pipefail

CONFIG_ENV="/etc/ai-proxy-router/config.env"
WATCHDOG_GROUP="ai-watchdog"
STATE_DIR="/run/ai-proxy-watchdog"
STATE_FILE="${STATE_DIR}/state"
LAST_CHECK_FILE="${STATE_DIR}/last_check"

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

if [[ ! -f "$CONFIG_ENV" ]]; then
    exit 0
fi
# shellcheck disable=SC1090
source "$CONFIG_ENV"

if [[ -z "${PROXY_IP:-}" || -z "${PROXY_PORT:-}" ]]; then
    exit 0
fi

if [[ -n "${PROXY_USER:-}" ]]; then
    CURL_PROXY="socks5h://${PROXY_USER}:${PROXY_PASS}@${PROXY_IP}:${PROXY_PORT}"
else
    CURL_PROXY="socks5h://${PROXY_IP}:${PROXY_PORT}"
fi

# Убеждаемся, что цепочка Kill Switch привязана к OUTPUT на позиции 1
iptables -N AI_PROXY_KILLSWITCH 2>/dev/null || true
iptables -C OUTPUT -j AI_PROXY_KILLSWITCH 2>/dev/null || iptables -I OUTPUT 1 -j AI_PROXY_KILLSWITCH

get_proxy_ips() {
    if [[ "$PROXY_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "$PROXY_IP"
    else
        dig +short +time=2 +tries=1 A "$PROXY_IP" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true
    fi
}

engage_killswitch() {
    local gid
    gid=$(getent group "$WATCHDOG_GROUP" | cut -d: -f3)
    iptables -F AI_PROXY_KILLSWITCH
    local pip
    while read -r pip; do
        [[ -z "$pip" ]] && continue
        # Пропускаем ТОЛЬКО тестовые запросы самого watchdog (gid ai-watchdog)
        iptables -A AI_PROXY_KILLSWITCH -d "${pip}/32" -p tcp --dport "$PROXY_PORT" -m owner --gid-owner "$gid" -j ACCEPT
        iptables -A AI_PROXY_KILLSWITCH -d "${pip}/32" -p udp --dport "$PROXY_PORT" -m owner --gid-owner "$gid" -j ACCEPT
        # Всем остальным (sing-box, 3x-ui, proxyrun) — мгновенный TCP RST
        iptables -A AI_PROXY_KILLSWITCH -d "${pip}/32" -p tcp --dport "$PROXY_PORT" -j REJECT --reject-with tcp-reset
        iptables -A AI_PROXY_KILLSWITCH -d "${pip}/32" -p udp --dport "$PROXY_PORT" -j REJECT --reject-with icmp-port-unreachable
    done < <(get_proxy_ips)
}

release_killswitch() {
    iptables -F AI_PROXY_KILLSWITCH
}

send_telegram() {
    local text="$1"
    if [[ -z "${TG_BOT_TOKEN:-}" || -z "${TG_CHAT_ID:-}" ]]; then
        return 0
    fi
    curl -4 -sS --connect-timeout 5 -m 10 \
        -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TG_CHAT_ID}" \
        --data-urlencode "text=${text}" \
        --data-urlencode "disable_web_page_preview=true" >/dev/null 2>&1 || true
}

probe_exit_ip() {
    local gid ip url
    gid=$(getent group "$WATCHDOG_GROUP" | cut -d: -f3)
    for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
        if command -v setpriv >/dev/null 2>&1; then
            ip=$(setpriv --reuid=0 --regid="$gid" --clear-groups \
                curl -4 -sS --connect-timeout 5 -m 8 -x "$CURL_PROXY" "$url" 2>/dev/null | tr -d '[:space:]' || true)
        else
            ip=$(sg "$WATCHDOG_GROUP" -c "curl -4 -sS --connect-timeout 5 -m 8 -x $(printf '%q' "$CURL_PROXY") $(printf '%q' "$url")" 2>/dev/null | tr -d '[:space:]' || true)
        fi
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    echo ""
    return 1
}

# Обработка ручных флагов
case "${1:-}" in
    --test-tg)
        if [[ -z "${TG_BOT_TOKEN:-}" || -z "${TG_CHAT_ID:-}" ]]; then
            echo "Telegram не настроен в $CONFIG_ENV" >&2
            exit 1
        fi
        HOST=$(hostname 2>/dev/null || echo "VPS")
        send_telegram "✅ [AI Proxy Router @ ${HOST}] Тестовое уведомление!
Прокси: ${PROXY_IP}:${PROXY_PORT}
Закреплённый IP: ${EXPECTED_EXIT_IP:-не задан}"
        echo "Тестовое уведомление отправлено."
        exit 0
        ;;
    --force-block)
        engage_killswitch
        echo "manual_block" > "$STATE_FILE"
        echo "$(date '+%Y-%m-%d %H:%M:%S') | MANUAL BLOCK" > "$LAST_CHECK_FILE"
        echo "Kill Switch ВКЛЮЧЁН вручную. Трафик к прокси заблокирован."
        exit 0
        ;;
    --force-unblock)
        release_killswitch
        echo "ok" > "$STATE_FILE"
        echo "Kill Switch снят вручную."
        exit 0
        ;;
    --status)
        KS_RULES=$(iptables -S AI_PROXY_KILLSWITCH 2>/dev/null | grep -c 'REJECT' || true)
        CUR_STATE=$(cat "$STATE_FILE" 2>/dev/null || echo "unknown")
        LAST_INFO=$(cat "$LAST_CHECK_FILE" 2>/dev/null || echo "ещё не проверялся")
        echo "expected_ip=${EXPECTED_EXIT_IP:-}"
        echo "state=${CUR_STATE}"
        echo "killswitch_active=$([[ "$KS_RULES" -gt 0 ]] && echo "yes" || echo "no")"
        echo "last_check=${LAST_INFO}"
        exit 0
        ;;
esac

# Если EXPECTED_EXIT_IP не задан — Kill Switch отключён
if [[ -z "${EXPECTED_EXIT_IP:-}" ]]; then
    release_killswitch
    echo "$(date '+%Y-%m-%d %H:%M:%S') | disabled (EXPECTED_EXIT_IP не задан)" > "$LAST_CHECK_FILE"
    exit 0
fi

PREV_STATE=$(cat "$STATE_FILE" 2>/dev/null || echo "init")
ACTUAL_IP=$(probe_exit_ip || true)

# Если прокси не ответил с первого раза — 1 быстрый повтор через 3 сек против ложных срабатываний
if [[ -z "$ACTUAL_IP" ]]; then
    sleep 3
    ACTUAL_IP=$(probe_exit_ip || true)
fi

HOST=$(hostname 2>/dev/null || echo "VPS")
NOW=$(date '+%Y-%m-%d %H:%M:%S')

if [[ -z "$ACTUAL_IP" ]]; then
    NEW_STATE="down"
    engage_killswitch
    echo "${NOW} | DOWN (нет ответа от прокси)" > "$LAST_CHECK_FILE"
    if [[ "$PREV_STATE" != "$NEW_STATE" ]]; then
        send_telegram "🚨 [AI Kill Switch @ ${HOST}] ПРОКСИ НЕ ОТВЕЧАЕТ!
Доступ к нейросетям ЗАБЛОКИРОВАН (утечка на IP сервера исключена).
Прокси: ${PROXY_IP}:${PROXY_PORT}
Ожидаемый IP: ${EXPECTED_EXIT_IP}
YouTube и остальные сайты продолжают работать."
    fi
elif [[ "$ACTUAL_IP" != "$EXPECTED_EXIT_IP" ]]; then
    NEW_STATE="mismatch:${ACTUAL_IP}"
    engage_killswitch
    echo "${NOW} | MISMATCH (получен ${ACTUAL_IP}, ожидался ${EXPECTED_EXIT_IP})" > "$LAST_CHECK_FILE"
    if [[ "$PREV_STATE" != "$NEW_STATE" ]]; then
        send_telegram "🚨 [AI Kill Switch @ ${HOST}] ПОДМЕНА IP ПРОКСИ!
Ожидаемый IP: ${EXPECTED_EXIT_IP}
Фактический IP: ${ACTUAL_IP}
Доступ к нейросетям ЗАБЛОКИРОВАН до восстановления или замены прокси."
    fi
else
    NEW_STATE="ok"
    release_killswitch
    echo "${NOW} | OK (${ACTUAL_IP})" > "$LAST_CHECK_FILE"
    if [[ "$PREV_STATE" != "ok" && "$PREV_STATE" != "init" ]]; then
        send_telegram "✅ [AI Kill Switch @ ${HOST}] Прокси восстановился!
Подтверждённый внешний IP: ${ACTUAL_IP}
Kill Switch снят, нейросети снова доступны."
    fi
fi

echo "$NEW_STATE" > "$STATE_FILE"
EOF
    chmod 755 "$WATCHDOG_SCRIPT"

    cat << 'EOF' > /etc/systemd/system/ai-proxy-watchdog.service
[Unit]
Description=AI Proxy Kill Switch Watchdog
After=network-online.target amnezia-ai-proxy.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/ai-proxy-watchdog.sh
EOF

    cat << 'EOF' > /etc/systemd/system/ai-proxy-watchdog.timer
[Unit]
Description=Run AI Proxy Kill Switch Watchdog every 30s

[Timer]
OnBootSec=20s
OnUnitActiveSec=30s
AccuracySec=5s
Persistent=false

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable --now ai-proxy-watchdog.timer
}

# ==============================================================================
# ИНТЕРАКТИВНАЯ НАСТРОЙКА KILL SWITCH И TELEGRAM (С АВТОПОИСКОМ CHAT_ID)
# ==============================================================================
detect_telegram_chat_id() {
    local token="$1"
    local resp
    resp=$(curl -4 -sS --connect-timeout 5 -m 10 "https://api.telegram.org/bot${token}/getUpdates" 2>/dev/null || true)
    if [[ -z "$resp" ]]; then
        return 1
    fi
    echo "$resp" | python3 - << 'PYEOF'
import sys, json
try:
    data = json.load(sys.stdin)
    if not data.get("ok"):
        sys.exit(1)
    chats = {}
    for upd in data.get("result", []):
        msg = upd.get("message") or upd.get("edited_message") or upd.get("channel_post") or {}
        chat = msg.get("chat")
        if chat and "id" in chat:
            cid = str(chat["id"])
            name = " ".join(filter(None, [chat.get("first_name"), chat.get("last_name")])) or chat.get("title") or ""
            user = f"@{chat['username']}" if chat.get("username") else ""
            chats[cid] = f"{cid} ({' '.join(filter(None, [name, user]))})"
    for cid, label in chats.items():
        print(f"{cid}|{label}")
except Exception:
    sys.exit(1)
PYEOF
}

configure_killswitch_and_telegram() {
    load_config_env

    echo ""
    echo -e "${CYAN}====================================================================${NC}"
    echo -e "${CYAN}   НАСТРОЙКА KILL SWITCH (СТРОГИЙ СТАТИЧНЫЙ IP) И TELEGRAM${NC}"
    echo -e "${CYAN}====================================================================${NC}"

    local default_ip="${LAST_TESTED_IP:-${EXPECTED_EXIT_IP:-}}"
    if [[ -n "$default_ip" ]]; then
        echo -e "Текущий / обнаруженный внешний IP прокси: ${GREEN}${BOLD}${default_ip}${NC}"
        read -r -p "Закрепить этот IP для Kill Switch? [Enter = ${default_ip}, или введи другой, '-' = выкл]: " INPUT_IP
        if [[ "$INPUT_IP" == "-" ]]; then
            EXPECTED_EXIT_IP=""
        elif [[ -n "$INPUT_IP" ]]; then
            EXPECTED_EXIT_IP="$INPUT_IP"
        else
            EXPECTED_EXIT_IP="$default_ip"
        fi
    else
        read -r -p "Введи ожидаемый внешний IP прокси (пусто = без Kill Switch): " EXPECTED_EXIT_IP
    fi

    if [[ -n "$EXPECTED_EXIT_IP" && ! "$EXPECTED_EXIT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo -e "${RED}Некорректный IPv4: '${EXPECTED_EXIT_IP}'. Kill Switch не изменён.${NC}"
        return 1
    fi

    echo ""
    [[ -n "${TG_BOT_TOKEN:-}" ]] && echo -e "Текущий Telegram chat_id: ${GREEN}${TG_CHAT_ID:-не задан}${NC}"
    read -r -p "Настроить / обновить уведомления в Telegram? [Y/n]: " WANT_TG
    if [[ ! "$WANT_TG" =~ ^[Nn]$ ]]; then
        read -r -p "Токен бота от @BotFather (Enter = оставить текущий): " INPUT_TOKEN
        if [[ -n "$INPUT_TOKEN" ]]; then
            TG_BOT_TOKEN="$INPUT_TOKEN"
        fi
        if [[ -n "${TG_BOT_TOKEN:-}" ]]; then
            echo -e "${YELLOW}Ищем твой chat_id через Telegram API (getUpdates)...${NC}"
            local found_chats first_cid
            found_chats=$(detect_telegram_chat_id "$TG_BOT_TOKEN" || true)
            if [[ -z "$found_chats" ]]; then
                echo -e "${YELLOW}Пока не найдено сообщений боту.${NC}"
                echo -e "Открой своего бота в Telegram, отправь ему ${BOLD}/start${NC} (или любое слово) и нажми Enter..."
                read -r -p "[Нажми Enter для повторной проверки или введи chat_id вручную]: " MANUAL_CID
                if [[ -n "$MANUAL_CID" ]]; then
                    TG_CHAT_ID="$MANUAL_CID"
                else
                    found_chats=$(detect_telegram_chat_id "$TG_BOT_TOKEN" || true)
                fi
            fi

            if [[ -n "$found_chats" ]]; then
                echo -e "${GREEN}Найденные чаты:${NC}"
                while IFS='|' read -r cid label; do
                    echo "  - ${label}"
                    first_cid="$cid"
                done <<< "$found_chats"
                read -r -p "Использовать chat_id [${first_cid}] (Enter = да, или введи свой): " INPUT_CID
                TG_CHAT_ID="${INPUT_CID:-$first_cid}"
            elif [[ -z "${TG_CHAT_ID:-}" ]]; then
                read -r -p "Не удалось найти автоматически. Введи chat_id вручную (узнать можно у @userinfobot): " TG_CHAT_ID
            fi
        fi
    fi

    save_config_env
    install_watchdog

    if [[ -n "${TG_BOT_TOKEN:-}" && -n "${TG_CHAT_ID:-}" ]]; then
        "$WATCHDOG_SCRIPT" --test-tg || true
    fi

    echo -e "${CYAN}Запускаем первичную проверку Kill Switch...${NC}"
    "$WATCHDOG_SCRIPT" || true
    "$WATCHDOG_SCRIPT" --status || true
}

# ==============================================================================
# ФУНКЦИЯ 3: Настройка консольных CLI на сервере (без пароля в ~/.bashrc!)
# ==============================================================================
setup_cli_tools() {
    echo -e "\n${CYAN}---> Настраиваем консольные CLI и утилиту proxyrun (без хранения пароля в ~/.bashrc)...${NC}"

    cat << 'EOF' > /usr/local/bin/proxyrun
#!/bin/bash
set -euo pipefail

# Если активен локальный sing-box mixed proxy (127.0.0.1:2080) — идём через него,
# иначе читаем данные напрямую из /etc/ai-proxy-router/config.env (chmod 600).
PROXY_URL=""
if systemctl is-active --quiet sing-box.service 2>/dev/null; then
    PROXY_URL="socks5h://127.0.0.1:2080"
elif [[ -f /etc/ai-proxy-router/config.env ]]; then
    # shellcheck disable=SC1091
    source /etc/ai-proxy-router/config.env
    if [[ -n "${PROXY_IP:-}" && -n "${PROXY_PORT:-}" ]]; then
        if [[ -n "${PROXY_USER:-}" ]]; then
            PROXY_URL="socks5h://${PROXY_USER}:${PROXY_PASS}@${PROXY_IP}:${PROXY_PORT}"
        else
            PROXY_URL="socks5h://${PROXY_IP}:${PROXY_PORT}"
        fi
    fi
fi

if [[ -z "$PROXY_URL" ]]; then
    echo "ОШИБКА: AI-прокси не настроен (/etc/ai-proxy-router/config.env)." >&2
    exit 1
fi

export HTTPS_PROXY="$PROXY_URL" HTTP_PROXY="$PROXY_URL" ALL_PROXY="$PROXY_URL"
exec "$@"
EOF
    chmod 755 /usr/local/bin/proxyrun

    sed -i '/# AI-PROXY-ALIASES-START/,/# AI-PROXY-ALIASES-END/d' ~/.bashrc 2>/dev/null || true
    sed -i '/alias agy=/d' ~/.bashrc 2>/dev/null || true

    cat << 'EOF' >> ~/.bashrc
# AI-PROXY-ALIASES-START
alias agy="proxyrun agy"
alias claude="proxyrun claude"
alias codex="proxyrun codex"
alias gemini="proxyrun gemini"
alias opencode="proxyrun opencode"
alias aider="proxyrun aider"
alias cursor="proxyrun cursor"
# AI-PROXY-ALIASES-END
EOF
    echo -e "${GREEN}✓ Установлен /usr/local/bin/proxyrun и алиасы: agy, claude, codex, gemini, opencode, aider, cursor!${NC}"
    echo -e "  Пароль прокси НЕ хранится в ~/.bashrc (лежит только в ${CONFIG_ENV} с правами 600)."
    echo -e "  (Выполни ${YELLOW}source ~/.bashrc${NC}, чтобы обновить текущее окно терминала)."
}

# ==============================================================================
# ФУНКЦИЯ ЗАМЕНЫ ПРОКСИ-СЕРВЕРА (БЕЗ ПЕРЕУСТАНОВКИ, С ОБНОВЛЕНИЕМ KILL SWITCH)
# ==============================================================================
replace_proxy_server() {
    echo -e "\n${CYAN}---> Поиск установленных компонентов AI-прокси...${NC}"
    bootstrap_config_from_existing

    local has_3xui=false has_singbox=false has_cli=false has_watchdog=false

    if [[ -f /etc/x-ui/x-ui.db ]]; then
        local xui_current
        xui_current=$(python3 - << 'EOF'
import sqlite3, json
try:
    conn = sqlite3.connect('/etc/x-ui/x-ui.db')
    cur = conn.cursor()
    cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'")
    row = cur.fetchone()
    conn.close()
    if row:
        cfg = json.loads(row[0])
        for o in cfg.get("outbounds", []):
            if o.get("tag") == "ai-proxy":
                srv = (o.get("settings", {}).get("servers") or [{}])[0]
                print(f"{srv.get('address', '?')}:{srv.get('port', '?')}")
                break
except Exception:
    pass
EOF
)
        if [[ -n "$xui_current" ]]; then
            has_3xui=true
            echo -e "  ${GREEN}✓${NC} 3x-ui (текущий прокси: ${YELLOW}${xui_current}${NC})"
        fi
    fi

    if [[ -f "$SINGBOX_CFG" ]]; then
        local sb_current
        sb_current=$(python3 - << 'EOF'
import json
try:
    with open('/etc/sing-box/config.json', 'r', encoding='utf-8') as f:
        cfg = json.load(f)
    for o in cfg.get("outbounds", []):
        if o.get("tag") == "ai-proxy":
            print(f"{o.get('server', '?')}:{o.get('server_port', '?')}")
            break
except Exception:
    pass
EOF
)
        if [[ -n "$sb_current" ]]; then
            has_singbox=true
            echo -e "  ${GREEN}✓${NC} Amnezia / sing-box (текущий прокси: ${YELLOW}${sb_current}${NC})"
        fi
    fi

    if [[ -f /usr/local/bin/proxyrun ]] || grep -q "# AI-PROXY-ALIASES-START" ~/.bashrc 2>/dev/null; then
        has_cli=true
        echo -e "  ${GREEN}✓${NC} Консольные CLI (proxyrun / ~/.bashrc)"
    fi

    if [[ -f "$WATCHDOG_SCRIPT" ]]; then
        has_watchdog=true
        echo -e "  ${GREEN}✓${NC} Kill Switch Watchdog (закреплённый IP: ${YELLOW}${EXPECTED_EXIT_IP:-не задан}${NC})"
    fi

    if [[ "$has_3xui" == false && "$has_singbox" == false && "$has_cli" == false ]]; then
        echo -e "${RED}На сервере не найдено настроенных компонентов AI-прокси.${NC}"
        echo -e "Сначала выполни установку через пункты ${GREEN}1–4${NC}."
        exit 1
    fi

    # Сохраняем старый Telegram и флаги сервисов
    local saved_tg_token="${TG_BOT_TOKEN:-}"
    local saved_tg_chat="${TG_CHAT_ID:-}"

    prompt_proxy_credentials

    local test_status=0
    test_ai_services "$CURL_PROXY" || test_status=$?
    if [ $test_status -eq 1 ]; then
        echo -e "${RED}Прерываем замену, так как новый прокси недоступен. Старые настройки сохранены.${NC}"
        exit 1
    elif [ $test_status -eq 2 ]; then
        read -r -p "Всё равно заменить прокси на этот сервер? [y/N]: " CONT
        [[ "$CONT" =~ ^[Yy]$ ]] || exit 1
    fi

    # Обновляем закреплённый внешний IP для Kill Switch
    if [[ -n "$LAST_TESTED_IP" ]]; then
        echo -e "Внешний IP нового прокси: ${GREEN}${BOLD}${LAST_TESTED_IP}${NC}"
        read -r -p "Закрепить ${LAST_TESTED_IP} в Kill Switch? [Enter = да, или введи свой IP, '-' = выкл]: " NEW_EXPECTED
        if [[ "$NEW_EXPECTED" == "-" ]]; then
            EXPECTED_EXIT_IP=""
        elif [[ -n "$NEW_EXPECTED" ]]; then
            EXPECTED_EXIT_IP="$NEW_EXPECTED"
        else
            EXPECTED_EXIT_IP="$LAST_TESTED_IP"
        fi
    fi

    TG_BOT_TOKEN="$saved_tg_token"
    TG_CHAT_ID="$saved_tg_chat"
    save_config_env

    if [[ "$has_3xui" == true ]]; then
        echo -e "\n${CYAN}---> Обновляем прокси в 3x-ui...${NC}"
        cp /etc/x-ui/x-ui.db /etc/x-ui/x-ui.db.bak
        PROXY_IP="$PROXY_IP" PROXY_PORT="$PROXY_PORT" PROXY_USER="$PROXY_USER" PROXY_PASS="$PROXY_PASS" python3 - << 'EOF'
import os, sqlite3, json

db_path = "/etc/x-ui/x-ui.db"
proxy_ip = os.environ["PROXY_IP"]
proxy_port = int(os.environ["PROXY_PORT"])
proxy_user = os.environ.get("PROXY_USER", "")
proxy_pass = os.environ.get("PROXY_PASS", "")

conn = sqlite3.connect(db_path)
cur = conn.cursor()
cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'")
row = cur.fetchone()
if not row:
    raise SystemExit("Не найден xrayTemplateConfig в базе 3x-ui!")

cfg = json.loads(row[0])
server_obj = {"address": proxy_ip, "port": proxy_port}
if proxy_user:
    server_obj["users"] = [{"user": proxy_user, "pass": proxy_pass}]

updated = False
for o in cfg.get("outbounds", []):
    if o.get("tag") == "ai-proxy":
        o.setdefault("settings", {})["servers"] = [server_obj]
        updated = True
        break

if not updated:
    raise SystemExit("Outbound 'ai-proxy' не найден в конфигурации 3x-ui!")

cur.execute("UPDATE settings SET value=? WHERE key='xrayTemplateConfig'", (json.dumps(cfg, indent=2),))
conn.commit()
conn.close()
EOF
        systemctl restart x-ui
        echo -e "${GREEN}✓ Прокси в 3x-ui обновлён (${PROXY_IP}:${PROXY_PORT}), x-ui перезапущен.${NC}"
    fi

    if [[ "$has_singbox" == true ]]; then
        echo -e "\n${CYAN}---> Обновляем прокси в sing-box (Amnezia VPN)...${NC}"
        if [[ -x "$REBUILD_SCRIPT" && -f "$DOMAINS_FILE" ]]; then
            "$REBUILD_SCRIPT"
        else
            # Fallback для v1-установки без пересборки
            cp "$SINGBOX_CFG" "${SINGBOX_CFG}.bak"
            PROXY_IP="$PROXY_IP" PROXY_PORT="$PROXY_PORT" PROXY_USER="$PROXY_USER" PROXY_PASS="$PROXY_PASS" python3 - << 'EOF'
import os, json
cfg_path = "/etc/sing-box/config.json"
with open(cfg_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)
for o in cfg.get("outbounds", []):
    if o.get("tag") == "ai-proxy":
        o["server"] = os.environ["PROXY_IP"]
        o["server_port"] = int(os.environ["PROXY_PORT"])
        if os.environ.get("PROXY_USER"):
            o["username"] = os.environ["PROXY_USER"]
            o["password"] = os.environ.get("PROXY_PASS", "")
        else:
            o.pop("username", None)
            o.pop("password", None)
        break
with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
os.chmod(cfg_path, 0o600)
EOF
            local sb_bin
            sb_bin=$(command -v sing-box || echo "/usr/local/bin/sing-box")
            if ! "$sb_bin" check -c "$SINGBOX_CFG"; then
                echo -e "${RED}Ошибка валидации sing-box! Восстанавливаем старый конфиг...${NC}"
                mv "${SINGBOX_CFG}.bak" "$SINGBOX_CFG"
                exit 1
            fi
            systemctl restart sing-box.service
        fi
        # Переприменяем правила iptables (обновляем исключение для нового PROXY_IP)
        if [[ -x "$IPTABLES_SCRIPT" ]]; then
            "$IPTABLES_SCRIPT"
        fi
        echo -e "${GREEN}✓ Прокси в sing-box обновлён (${PROXY_IP}:${PROXY_PORT}), служба перезапущена.${NC}"
    fi

    if [[ "$has_cli" == true ]]; then
        setup_cli_tools
    fi

    if [[ "$has_watchdog" == true ]]; then
        echo -e "\n${CYAN}---> Обновляем Kill Switch Watchdog под новый прокси...${NC}"
        "$WATCHDOG_SCRIPT" --force-unblock >/dev/null 2>&1 || true
        "$WATCHDOG_SCRIPT" || true
        "$WATCHDOG_SCRIPT" --status || true
        if [[ -n "${TG_BOT_TOKEN:-}" && -n "${TG_CHAT_ID:-}" ]]; then
            local host
            host=$(hostname 2>/dev/null || echo "VPS")
            curl -4 -sS --connect-timeout 5 -m 10 \
                -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
                --data-urlencode "chat_id=${TG_CHAT_ID}" \
                --data-urlencode "text=🔄 [AI Proxy Router @ ${host}] Прокси заменён!
Новый прокси: ${PROXY_IP}:${PROXY_PORT}
Закреплённый внешний IP: ${EXPECTED_EXIT_IP:-не задан}" >/dev/null 2>&1 || true
        fi
    fi

    echo ""
    echo -e "${GREEN}====================================================================${NC}"
    echo -e "${GREEN}   ГОТОВО! Прокси заменён на ${PROXY_IP}:${PROXY_PORT} (IP: ${EXPECTED_EXIT_IP:-не закреплён})${NC}"
    echo -e "${GREEN}====================================================================${NC}"
}

# ==============================================================================
# ФУНКЦИЯ ПРОСМОТРА ТЕКУЩЕГО СТАТУСА И KILL SWITCH
# ==============================================================================
show_status() {
    load_config_env
    echo ""
    echo -e "${CYAN}====================================================================${NC}"
    echo -e "${CYAN}   СТАТУС AI PROXY ROUTER v2 (SNI + KILL SWITCH)${NC}"
    echo -e "${CYAN}====================================================================${NC}"

    # 1. Kill Switch и Watchdog
    echo -e "\n${BOLD}1. Kill Switch (защита статичного IP) и Telegram:${NC}"
    if [[ -f "$WATCHDOG_SCRIPT" ]]; then
        local wd_timer="${RED}выключен${NC}"
        systemctl is-active --quiet ai-proxy-watchdog.timer 2>/dev/null && wd_timer="${GREEN}активен (каждые 30с)${NC}"
        local ks_rules
        ks_rules=$(iptables -S AI_PROXY_KILLSWITCH 2>/dev/null | grep -c 'REJECT' || true)
        local ks_state
        if [[ "$ks_rules" -gt 0 ]]; then
            ks_state="${RED}🚨 АКТИВЕН (трафик нейросетей ЗАБЛОКИРОВАН)${NC}"
        else
            ks_state="${GREEN}✓ не сработал (трафик идёт штатно)${NC}"
        fi
        local last_check
        last_check=$(cat "${WATCHDOG_STATE_DIR}/last_check" 2>/dev/null || echo "ещё не запускался")
        echo -e "   Таймер watchdog:    ${wd_timer}"
        echo -e "   Закреплённый IP:    ${GREEN}${EXPECTED_EXIT_IP:-не задан (отключён)}${NC}"
        echo -e "   Состояние блока:    ${ks_state}"
        echo -e "   Последняя проверка: ${CYAN}${last_check}${NC}"
        if [[ -n "${TG_BOT_TOKEN:-}" && -n "${TG_CHAT_ID:-}" ]]; then
            echo -e "   Telegram-алерты:    ${GREEN}включены (chat_id: ${TG_CHAT_ID})${NC}"
        else
            echo -e "   Telegram-алерты:    ${YELLOW}не настроены${NC}"
        fi
    else
        echo -e "   ${YELLOW}Kill Switch Watchdog не установлен.${NC}"
    fi

    # 2. Amnezia VPN (sing-box SNI + iptables)
    echo -e "\n${BOLD}2. Amnezia VPN (sing-box SNI-роутинг):${NC}"
    if [[ -f "$SINGBOX_CFG" ]] || [[ -f "$IPTABLES_SCRIPT" ]]; then
        local sb_svc="${RED}остановлен${NC}"
        systemctl is-active --quiet sing-box 2>/dev/null && sb_svc="${GREEN}активен${NC}"
        local amn_svc="${RED}неактивен${NC}"
        systemctl is-active --quiet amnezia-ai-proxy 2>/dev/null && amn_svc="${GREEN}активен${NC}"
        echo -e "   Служба sing-box: ${sb_svc} | amnezia-ai-proxy: ${amn_svc}"

        if [[ -f "$SINGBOX_CFG" ]]; then
            python3 - << 'EOF'
import json
GREEN = "\033[0;32m"
YELLOW = "\033[1;33m"
CYAN = "\033[0;36m"
NC = "\033[0m"
try:
    with open('/etc/sing-box/config.json', 'r', encoding='utf-8') as f:
        cfg = json.load(f)
    ai_ob = next((o for o in cfg.get("outbounds", []) if o.get("tag") == "ai-proxy"), None)
    if ai_ob:
        addr = ai_ob.get("server", "?")
        port = ai_ob.get("server_port", "?")
        user = ai_ob.get("username", "")
        auth_info = f" (логин: {user})" if user else " (без авторизации)"
        print(f"   Прокси (sing-box): {GREEN}{addr}:{port}{NC}{auth_info}")
    rules = cfg.get("route", {}).get("rules", [])
    yt_cnt = sum(len(r.get("domain_suffix") or []) for r in rules if r.get("outbound") == "direct")
    ai_cnt = sum(len(r.get("domain_suffix") or []) for r in rules if r.get("outbound") == "ai-proxy")
    final_ob = cfg.get("route", {}).get("final", "?")
    print(f"   Режим маршрутизации: {CYAN}SNI (final={final_ob}){NC} | YouTube direct: {GREEN}{yt_cnt}{NC} | AI proxy: {GREEN}{ai_cnt} доменов{NC}")
    print(f"   Уровень логов: {CYAN}{cfg.get('log', {}).get('level', '?')}{NC}")
except Exception as e:
    print(f"   {YELLOW}Ошибка чтения /etc/sing-box/config.json: {e}{NC}")
EOF
        fi

        local nat_cnt fwd_cnt
        nat_cnt=$(iptables -t nat -S AI_PROXY_NAT 2>/dev/null | grep -c 'REDIRECT.*12345' || true)
        fwd_cnt=$(iptables -S AI_PROXY_FORWARD 2>/dev/null | grep -c 'dport 443.*REJECT' || true)
        echo -e "   iptables (v2 цепочки): NAT redirect (${nat_cnt} подсетей), QUIC UDP 443 REJECT (${fwd_cnt} подсетей)"
        [[ -f "$DOMAINS_FILE" ]] && echo -e "   Файл AI-доменов: ${CYAN}${DOMAINS_FILE}${NC}"
    else
        echo -e "   ${YELLOW}Не установлен.${NC}"
    fi

    # 3. Проверка 3x-ui
    echo -e "\n${BOLD}3. 3x-ui (VLESS / Xray):${NC}"
    if [[ -f /etc/x-ui/x-ui.db ]]; then
        local xui_svc="${RED}остановлен${NC}"
        systemctl is-active --quiet x-ui 2>/dev/null && xui_svc="${GREEN}активен${NC}"
        echo -e "   Служба x-ui: ${xui_svc}"
        python3 - << 'EOF'
import sqlite3, json
GREEN, YELLOW, NC = "\033[0;32m", "\033[1;33m", "\033[0m"
try:
    conn = sqlite3.connect('/etc/x-ui/x-ui.db')
    cur = conn.cursor()
    cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'")
    row = cur.fetchone()
    conn.close()
    if row and row[0]:
        cfg = json.loads(row[0])
        ai_ob = next((o for o in cfg.get("outbounds", []) if o.get("tag") == "ai-proxy"), None)
        if ai_ob:
            srv = (ai_ob.get("settings", {}).get("servers") or [{}])[0]
            print(f"   Прокси (ai-proxy): {GREEN}{srv.get('address','?')}:{srv.get('port','?')}{NC}")
        else:
            print(f"   {YELLOW}Outbound 'ai-proxy' не настроен.{NC}")
except Exception as e:
    print(f"   {YELLOW}Ошибка чтения x-ui.db: {e}{NC}")
EOF
    else
        echo -e "   ${YELLOW}Не установлен.${NC}"
    fi

    # 4. Проверка CLI
    echo -e "\n${BOLD}4. Консольные CLI на сервере:${NC}"
    if [[ -x /usr/local/bin/proxyrun ]]; then
        echo -e "   Статус: ${GREEN}настроены (/usr/local/bin/proxyrun)${NC}"
    elif grep -q "# AI-PROXY-ALIASES-START" ~/.bashrc 2>/dev/null; then
        echo -e "   Статус: ${YELLOW}старые алиасы v1 в ~/.bashrc (рекомендуется обновить пунктом 3)${NC}"
    else
        echo -e "   ${YELLOW}Не настроены.${NC}"
    fi

    # 5. IPv6
    echo -e "\n${BOLD}5. Сеть (IPv6):${NC}"
    local global_v6 v6_disabled
    global_v6=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6 / {print $2}' | head -n 3 | tr '\n' ' ' || true)
    v6_disabled=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo "0")
    if [[ "$v6_disabled" == "1" ]] || [[ -z "$global_v6" ]]; then
        echo -e "   Статус: ${GREEN}отключён / отсутствует (утечек по IPv6 нет)${NC}"
    else
        echo -e "   Статус: ${YELLOW}⚠ активен глобальный IPv6 (${global_v6})${NC}"
    fi
    echo ""
}

# ==============================================================================
# УПРАВЛЕНИЕ IPv6
# ==============================================================================
disable_ipv6_with_prompt() {
    local force_prompt="${1:-false}"
    local v6_disabled global_v6
    v6_disabled=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo "0")
    global_v6=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6 / {print $2}' | head -n 3 | tr '\n' ' ' || true)

    if [[ "$v6_disabled" == "1" ]]; then
        [[ "$force_prompt" == "true" ]] && echo -e "${GREEN}IPv6 уже отключён на сервере.${NC}"
        return 0
    fi
    if [[ -z "$global_v6" ]] && [[ "$force_prompt" != "true" ]]; then
        return 0
    fi

    echo ""
    echo -e "${YELLOW}====================================================================${NC}"
    echo -e "${YELLOW}   ⚠ ОБНАРУЖЕН АКТИВНЫЙ IPv6: ${global_v6:-включён в ядре}${NC}"
    echo -e "${YELLOW}====================================================================${NC}"
    echo "Рекомендуется отключить IPv6, чтобы исключить утечки трафика нейросетей мимо прокси."

    if [[ "${SSH_CONNECTION:-}" == *:* ]] || [[ "${SSH_CLIENT:-}" == *:* ]]; then
        echo -e "${RED}ВНИМАНИЕ: Текущая SSH-сессия идёт по IPv6 и будет разорвана!${NC}"
        read -r -p "Всё равно отключить IPv6? [y/N]: " DISABLE_V6_ANS
        [[ "$DISABLE_V6_ANS" =~ ^[Yy]$ ]] || return 0
    else
        read -r -p "Отключить IPv6 на сервере (рекомендуется)? [Y/n]: " DISABLE_V6_ANS
        [[ "$DISABLE_V6_ANS" =~ ^[Nn]$ ]] && return 0
    fi

    cat << 'EOF' > /etc/sysctl.d/99-ai-proxy-disable-ipv6.conf
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
    sysctl --system >/dev/null 2>&1 || true
    echo -e "${GREEN}✓ IPv6 отключён (/etc/sysctl.d/99-ai-proxy-disable-ipv6.conf).${NC}"
}

enable_ipv6_sysctl() {
    rm -f /etc/sysctl.d/99-ai-proxy-disable-ipv6.conf
    sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1 || true
    sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null 2>&1 || true
    sysctl --system >/dev/null 2>&1 || true
    echo -e "${GREEN}✓ IPv6 включён обратно на уровне системы.${NC}"
}

manage_ipv6_menu() {
    local v6_disabled global_v6
    v6_disabled=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo "0")
    global_v6=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6 / {print $2}' | head -n 3 | tr '\n' ' ' || true)
    echo ""
    echo -e "${CYAN}=== УПРАВЛЕНИЕ IPv6 ===${NC}"
    if [[ "$v6_disabled" == "1" ]]; then
        echo -e "Текущий статус: ${GREEN}ОТКЛЮЧЁН${NC}"
    elif [[ -n "$global_v6" ]]; then
        echo -e "Текущий статус: ${YELLOW}ВКЛЮЧЁН (${global_v6})${NC}"
    else
        echo -e "Текущий статус: ${CYAN}включён в ядре, глобального адреса нет${NC}"
    fi
    echo "  1) Выключить IPv6"
    echo "  2) Включить IPv6 обратно"
    echo "  0) Выход"
    read -r -p "Выбери действие [0-2]: " V6_CHOICE
    case "$V6_CHOICE" in
        1) disable_ipv6_with_prompt "true" ;;
        2) enable_ipv6_sysctl ;;
        0) exit 0 ;;
        *) echo -e "${RED}Неверный выбор!${NC}"; exit 1 ;;
    esac
}

# ==============================================================================
# ФУНКЦИЯ 1: Настройка 3x-ui (VLESS / Xray)
# ==============================================================================
setup_3x_ui() {
    echo -e "\n${CYAN}---> Настраиваем 3x-ui (VLESS / Xray)...${NC}"
    local DB_PATH="/etc/x-ui/x-ui.db"
    if [[ ! -f "$DB_PATH" ]]; then
        echo -e "${RED}База $DB_PATH не найдена! Пропускаем настройку 3x-ui.${NC}"
        return
    fi

    cp "$DB_PATH" "${DB_PATH}.bak"
    echo "Бэкап базы сохранён в ${DB_PATH}.bak"

    ENABLE_GOOGLE="$ENABLE_GOOGLE" ENABLE_OPENAI="$ENABLE_OPENAI" ENABLE_CLAUDE="$ENABLE_CLAUDE" ENABLE_DEV_TOOLS="$ENABLE_DEV_TOOLS" \
    PROXY_IP="$PROXY_IP" PROXY_PORT="$PROXY_PORT" PROXY_USER="$PROXY_USER" PROXY_PASS="$PROXY_PASS" python3 - << 'EOF'
import os, sqlite3, json

db_path = "/etc/x-ui/x-ui.db"
proxy_ip = os.environ["PROXY_IP"]
proxy_port = int(os.environ["PROXY_PORT"])
proxy_user = os.environ.get("PROXY_USER", "")
proxy_pass = os.environ.get("PROXY_PASS", "")

enable_google = os.environ.get("ENABLE_GOOGLE") == "true"
enable_openai = os.environ.get("ENABLE_OPENAI") == "true"
enable_claude = os.environ.get("ENABLE_CLAUDE") == "true"
enable_dev = os.environ.get("ENABLE_DEV_TOOLS") == "true"

conn = sqlite3.connect(db_path)
cur = conn.cursor()
cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'")
row = cur.fetchone()
has_row = row is not None
if row and row[0] and row[0].strip():
    cfg = json.loads(row[0])
else:
    cfg = {
        "log": {"loglevel": "warning"},
        "api": {"tag": "api", "services": ["HandlerService", "LoggerService", "StatsService"]},
        "stats": {},
        "policy": {
            "levels": {"0": {"statsUserDownlink": True, "statsUserUplink": True}},
            "system": {
                "statsInboundDownlink": True, "statsInboundUplink": True,
                "statsOutboundDownlink": True, "statsOutboundUplink": True
            }
        },
        "inbounds": [],
        "outbounds": [
            {"protocol": "freedom", "tag": "direct"},
            {"protocol": "blackhole", "tag": "blocked"}
        ],
        "routing": {
            "domainStrategy": "AsIs",
            "rules": [
                {"type": "field", "inboundTag": ["api"], "outboundTag": "api"},
                {"type": "field", "outboundTag": "blocked", "ip": ["geoip:private"]}
            ]
        }
    }

outbounds = cfg.setdefault("outbounds", [])
outbounds = [o for o in outbounds if o.get("tag") not in ("ai-proxy", "gemini-proxy", "warp-proxy")]
direct_idx = next((i for i, o in enumerate(outbounds) if o.get("protocol") == "freedom"), None)
if direct_idx is not None and direct_idx > 0:
    outbounds.insert(0, outbounds.pop(direct_idx))

direct_tag = next((o.get("tag") for o in outbounds if o.get("protocol") == "freedom"), "direct")
block_tag = next((o.get("tag") for o in outbounds if o.get("protocol") == "blackhole"), "blocked")

server_obj = {"address": proxy_ip, "port": proxy_port}
if proxy_user:
    server_obj["users"] = [{"user": proxy_user, "pass": proxy_pass}]

outbounds.append({
    "tag": "ai-proxy",
    "protocol": "socks",
    "settings": {"servers": [server_obj]},
    "streamSettings": {"sockopt": {"domainStrategy": "UseIPv4"}}
})
cfg["outbounds"] = outbounds

routing = cfg.setdefault("routing", {})
rules = routing.setdefault("rules", [])
rules = [
    r for r in rules
    if r.get("outboundTag") not in ("ai-proxy", "gemini-proxy", "warp-proxy")
    and not (r.get("network") == "udp" and r.get("port") == "443" and ("geoip:google" in r.get("ip", []) or "geosite:openai" in r.get("domain", []) or "geosite:google-gemini" in r.get("domain", [])))
    and not (r.get("outboundTag") in ("direct", direct_tag) and "geosite:youtube" in r.get("domain", []))
]

ai_domains, ai_ips, new_rules = [], [], []
if enable_google:
    new_rules.append({
        "type": "field",
        "outboundTag": direct_tag,
        "domain": [
            "geosite:youtube", "domain:youtube.com", "domain:googlevideo.com", "domain:youtu.be",
            "domain:ytimg.com", "domain:youtubei.googleapis.com", "domain:youtubekids.com",
            "domain:youtube-nocookie.com", "domain:wide-youtube.l.google.com", "domain:yt.be",
            "domain:gvt1.com", "domain:gvt2.com", "domain:gvt3.com"
        ]
    })
    ai_domains.extend([
        "geosite:google-gemini", "domain:gemini.google", "domain:gemini.google.com",
        "domain:gemini.gstatic.com", "domain:generativeai.google", "domain:bard.google.com",
        "domain:ai.studio", "domain:aistudio.google.com", "domain:makersuite.google.com",
        "domain:generativelanguage.googleapis.com", "domain:proactivebackend-pa.googleapis.com",
        "domain:alkalimakersuite-pa.clients6.google.com", "domain:alkalicore-pa.clients6.google.com",
        "domain:antigravity.google", "domain:antigravity-unleash.goog",
        "domain:cloudcode-pa.googleapis.com", "domain:daily-cloudcode-pa.googleapis.com",
        "domain:cloudaicompanion.googleapis.com", "domain:notebooklm.google",
        "domain:notebooklm.google.com", "domain:labs.google", "domain:jules.google",
        "domain:opal.google", "domain:ai.google.dev", "domain:deepmind.google",
        "domain:accounts.google.com", "domain:myaccount.google.com", "domain:apis.google.com",
        "domain:ogs.google.com", "domain:oauth2.googleapis.com",
        "domain:clients6.google.com", "domain:googleapis.com"
    ])

if enable_openai:
    ai_domains.extend([
        "geosite:openai", "domain:openai.com", "domain:chatgpt.com", "domain:chat.com",
        "domain:oaistatic.com", "domain:oaiusercontent.com", "domain:sora.com", "domain:openai.org"
    ])

if enable_claude:
    ai_domains.extend([
        "geosite:anthropic", "domain:anthropic.com", "domain:claude.ai", "domain:clau.de",
        "domain:claude.com", "domain:claudemcpclient.com", "domain:claudeusercontent.com"
    ])
    ai_ips.append("160.79.104.0/23")

if enable_dev:
    ai_domains.extend([
        "domain:openrouter.ai", "domain:groq.com", "domain:together.xyz", "domain:x.ai",
        "domain:grok.com", "domain:cursor.sh", "domain:cursor.com", "domain:cursorapi.com",
        "domain:windsurf.com", "domain:codeium.com", "domain:perplexity.ai", "domain:perplexity.com",
        "domain:pplx.ai", "domain:copilot.microsoft.com", "domain:githubcopilot.com",
        "domain:midjourney.com", "domain:suno.com", "domain:elevenlabs.io", "domain:elevenlabs.com",
        "domain:elevenreader.io", "domain:11.ai"
    ])

if ai_domains:
    ai_domains.extend([
        "domain:challenges.cloudflare.com", "domain:arkoselabs.com", "domain:cloudflare-ech.com"
    ])

if ai_domains:
    new_rules.append({"type": "field", "outboundTag": block_tag, "network": "udp", "port": "443", "domain": ai_domains})
    new_rules.append({"type": "field", "outboundTag": "ai-proxy", "domain": ai_domains})
if ai_ips:
    new_rules.append({"type": "field", "outboundTag": block_tag, "network": "udp", "port": "443", "ip": ai_ips})
    new_rules.append({"type": "field", "outboundTag": "ai-proxy", "ip": ai_ips})

insert_pos = 0
for i, r in enumerate(rules):
    if r.get("outboundTag") == "api" or "geoip:private" in r.get("ip", []):
        insert_pos = i + 1
for idx, rule in enumerate(new_rules):
    rules.insert(insert_pos + idx, rule)

cfg["routing"]["rules"] = rules
cfg_json = json.dumps(cfg, indent=2)
if has_row:
    cur.execute("UPDATE settings SET value=? WHERE key='xrayTemplateConfig'", (cfg_json,))
else:
    cur.execute("INSERT INTO settings (key, value) VALUES ('xrayTemplateConfig', ?)", (cfg_json,))
conn.commit()
conn.close()
EOF

    systemctl restart x-ui
    echo -e "${GREEN}✓ 3x-ui перезапущен! YouTube напрямую, AI-сервисы через прокси.${NC}"
}

# ==============================================================================
# ФУНКЦИЯ 2: Настройка Amnezia VPN v2 (чистый SNI через sing-box, без ipset)
# ==============================================================================
setup_amnezia() {
    echo -e "\n${CYAN}---> Настраиваем Amnezia VPN v2 (чистая SNI-маршрутизация + защита от утечек)...${NC}"

    # Убираем устаревшие сервисы/правила v1 (без сброса Docker!)
    systemctl disable --now redsocks 2>/dev/null || true
    systemctl disable --now amnezia-google-proxy.service 2>/dev/null || true
    rm -f /etc/systemd/system/amnezia-google-proxy.service /usr/local/bin/amnezia-google-proxy.sh
    cleanup_legacy_v1_rules

    # Установка sing-box при отсутствии
    if ! command -v sing-box >/dev/null 2>&1 || [[ ! -f /usr/local/bin/sing-box ]]; then
        echo -e "${YELLOW}Устанавливаем sing-box...${NC}"
        local ARCH SB_ARCH SB_VER
        ARCH=$(uname -m)
        case "$ARCH" in
            x86_64|amd64) SB_ARCH="amd64" ;;
            aarch64|arm64) SB_ARCH="arm64" ;;
            *) SB_ARCH="amd64" ;;
        esac
        SB_VER="1.14.4"
        curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/sing-box-${SB_VER}-linux-${SB_ARCH}.tar.gz" | tar -xz -C /tmp/
        mv "/tmp/sing-box-${SB_VER}-linux-${SB_ARCH}/sing-box" /usr/local/bin/sing-box
        chmod +x /usr/local/bin/sing-box
        rm -rf "/tmp/sing-box-${SB_VER}-linux-${SB_ARCH}"
    fi
    ln -sf /usr/local/bin/sing-box /usr/bin/sing-box

    write_domain_files
    install_rebuild_singbox_script
    "$REBUILD_SCRIPT"

    cat << 'EOF' > /etc/systemd/system/sing-box.service
[Unit]
Description=sing-box service for AI Proxy Router v2 (SNI Routing)
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=always
RestartSec=2s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable sing-box.service
    systemctl restart sing-box.service

    install_iptables_script

    cat << 'EOF' > /etc/systemd/system/amnezia-ai-proxy.service
[Unit]
Description=AI Proxy Router v2 iptables rules for Amnezia
After=network-online.target docker.service sing-box.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 1
ExecStart=/usr/local/bin/amnezia-ai-proxy.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable amnezia-ai-proxy.service
    systemctl restart amnezia-ai-proxy.service
    echo -e "${GREEN}✓ Amnezia VPN v2 настроена! YouTube и обычные сайты идут напрямую, AI — строго через прокси.${NC}"
}

# ==============================================================================
# РЕДАКТИРОВАНИЕ СПИСКА AI-ДОМЕНОВ (ПУНКТ 12)
# ==============================================================================
edit_ai_domains() {
    if [[ ! -f "$DOMAINS_FILE" ]]; then
        echo -e "${RED}Файл ${DOMAINS_FILE} не найден. Сначала установи Amnezia VPN v2 (пункт 2 или 4).${NC}"
        exit 1
    fi
    local editor="${EDITOR:-nano}"
    command -v "$editor" >/dev/null 2>&1 || editor="vi"
    "$editor" "$DOMAINS_FILE"
    echo -e "${CYAN}Пересобираем конфиг sing-box и проверяем синтаксис...${NC}"
    "$REBUILD_SCRIPT"
    echo -e "${GREEN}✓ Новый список доменов применён и sing-box перезапущен!${NC}"
}

# ==============================================================================
# ГЛАВНОЕ МЕНЮ
# ==============================================================================
echo -e "${CYAN}====================================================================${NC}"
echo -e "${CYAN}   AI Proxy Router v2 — SNI-маршрутизация + строгий Kill Switch${NC}"
echo -e "${CYAN}====================================================================${NC}"
echo ""
echo "Выбери действие:"
echo -e "  ${GREEN}1)${NC}  Только для ${YELLOW}3x-ui (VLESS / Xray)${NC}"
echo -e "  ${GREEN}2)${NC}  Только для ${YELLOW}Amnezia VPN v2${NC} (чистый SNI без ipset + Kill Switch)"
echo -e "  ${GREEN}3)${NC}  Только для ${YELLOW}консольных CLI${NC} на сервере (proxyrun, agy, claude, codex...)"
echo -e "  ${GREEN}4)${NC}  Установить ${YELLOW}ВСЁ СРАЗУ${NC} (3x-ui + Amnezia v2 + CLI + Kill Switch)"
echo -e "  ${CYAN}5)${NC}  ${YELLOW}Заменить сервер прокси${NC} — обновить IP/порт/пароль + эталонный IP Kill Switch"
echo -e "  ${CYAN}6)${NC}  ${YELLOW}Тест прокси${NC} — проверить внешний IP, регион и доступность нейросетей"
echo -e "  ${CYAN}7)${NC}  ${YELLOW}Тест текущего соединения${NC} — проверить напрямую с сервера"
echo -e "  ${RED}8)${NC}  Удалить прокси и аккуратно откатить настройки (Docker не пострадает)"
echo ""
echo -e "  ${CYAN}9)${NC}  ${YELLOW}Статус, Kill Switch и сервисы${NC}"
echo -e "  ${CYAN}10)${NC} ${YELLOW}Управление IPv6${NC}"
echo -e "  ${CYAN}11)${NC} ${YELLOW}Настроить / протестировать Kill Switch и Telegram-алерты${NC}"
echo -e "  ${CYAN}12)${NC} ${YELLOW}Редактировать список AI-доменов${NC} (${DOMAINS_FILE})"
echo ""
read -r -p "Выбери вариант [1-12]: " MODE_CHOICE

case "$MODE_CHOICE" in
    5)
        replace_proxy_server
        exit 0
        ;;
    6)
        prompt_proxy_credentials
        test_ai_services "$CURL_PROXY" || true
        exit 0
        ;;
    7)
        test_ai_services "" || true
        exit 0
        ;;
    8)
        echo -e "\n${YELLOW}Аккуратно откатываем AI Proxy Router (Docker-правила не трогаем)...${NC}"
        systemctl disable --now ai-proxy-watchdog.timer 2>/dev/null || true
        systemctl disable --now ai-proxy-watchdog.service 2>/dev/null || true
        systemctl disable --now amnezia-ai-proxy.service 2>/dev/null || true
        systemctl disable --now amnezia-google-proxy.service 2>/dev/null || true
        systemctl disable --now amnezia-google-warp.service 2>/dev/null || true
        systemctl disable --now sing-box.service 2>/dev/null || true
        systemctl disable --now redsocks 2>/dev/null || true

        cleanup_v2_chains
        cleanup_legacy_v1_rules

        rm -f /etc/systemd/system/ai-proxy-watchdog.timer /etc/systemd/system/ai-proxy-watchdog.service
        rm -f /etc/systemd/system/amnezia-ai-proxy.service /usr/local/bin/amnezia-ai-proxy.sh
        rm -f /etc/systemd/system/amnezia-google-proxy.service /usr/local/bin/amnezia-google-proxy.sh
        rm -f /etc/systemd/system/amnezia-google-warp.service /usr/local/bin/amnezia-google-warp.sh
        rm -f /etc/systemd/system/sing-box.service /usr/local/bin/sing-box /usr/bin/sing-box
        rm -f "$REBUILD_SCRIPT" "$WATCHDOG_SCRIPT" /usr/local/bin/proxyrun
        rm -rf /etc/sing-box "$CONFIG_DIR" "$WATCHDOG_STATE_DIR" /etc/redsocks.conf
        systemctl daemon-reload

        if [[ -f /etc/x-ui/x-ui.db ]]; then
            python3 - << 'EOF'
import sqlite3, json
conn = sqlite3.connect('/etc/x-ui/x-ui.db')
cur = conn.cursor()
cur.execute("SELECT value FROM settings WHERE key='xrayTemplateConfig'")
row = cur.fetchone()
if row and row[0] and row[0].strip():
    cfg = json.loads(row[0])
    cfg["outbounds"] = [o for o in cfg.get("outbounds", []) if o.get("tag") not in ("ai-proxy", "gemini-proxy", "warp-proxy")]
    if "routing" in cfg and "rules" in cfg["routing"]:
        cfg["routing"]["rules"] = [
            r for r in cfg["routing"]["rules"]
            if r.get("outboundTag") not in ("ai-proxy", "gemini-proxy", "warp-proxy")
            and not (r.get("network") == "udp" and r.get("port") == "443" and ("geoip:google" in r.get("ip", []) or "geosite:openai" in r.get("domain", []) or "geosite:google-gemini" in r.get("domain", [])))
            and not (r.get("outboundTag") in ("direct", "freedom") and "geosite:youtube" in r.get("domain", []))
        ]
    cur.execute("UPDATE settings SET value=? WHERE key='xrayTemplateConfig'", (json.dumps(cfg, indent=2),))
    conn.commit()
conn.close()
EOF
            systemctl restart x-ui 2>/dev/null || true
        fi

        sed -i '/# AI-PROXY-ALIASES-START/,/# AI-PROXY-ALIASES-END/d' ~/.bashrc 2>/dev/null || true
        sed -i '/alias agy=/d' ~/.bashrc 2>/dev/null || true

        if [[ -f /etc/sysctl.d/99-ai-proxy-disable-ipv6.conf ]]; then
            enable_ipv6_sysctl
        fi
        echo -e "${GREEN}Готово! Все настройки AI Proxy Router удалены без сброса правил Docker.${NC}"
        exit 0
        ;;
    9)
        show_status
        exit 0
        ;;
    10)
        manage_ipv6_menu
        exit 0
        ;;
    11)
        bootstrap_config_from_existing
        echo ""
        echo "Управление Kill Switch и Telegram:"
        echo "  1) Настроить ожидаемый IP и Telegram-алерты (с автопоиском chat_id)"
        echo "  2) Отправить тестовое уведомление в Telegram"
        echo "  3) Запустить проверку прокси прямо сейчас"
        echo "  4) Тест: принудительно ВКЛЮЧИТЬ Kill Switch (заблокировать AI)"
        echo "  5) Снять ручную блокировку Kill Switch"
        read -r -p "Выбери действие [1-5]: " KS_CHOICE
        case "$KS_CHOICE" in
            1) configure_killswitch_and_telegram ;;
            2) "$WATCHDOG_SCRIPT" --test-tg ;;
            3) "$WATCHDOG_SCRIPT"; "$WATCHDOG_SCRIPT" --status ;;
            4) "$WATCHDOG_SCRIPT" --force-block ;;
            5) "$WATCHDOG_SCRIPT" --force-unblock; "$WATCHDOG_SCRIPT"; "$WATCHDOG_SCRIPT" --status ;;
            *) echo -e "${RED}Неверный выбор!${NC}"; exit 1 ;;
        esac
        exit 0
        ;;
    12)
        edit_ai_domains
        exit 0
        ;;
    1|2|3|4)
        ;;
    *)
        echo -e "${RED}Неверный выбор!${NC}"
        exit 1
        ;;
esac

# ==============================================================================
# ВЫБОР AI-СЕРВИСОВ И ВВОД ПРОКСИ (ДЛЯ РЕЖИМОВ 1-4)
# ==============================================================================
load_config_env

echo ""
echo -e "${CYAN}Какие сервисы направлять через прокси?${NC}"
echo -e "  ${GREEN}1)${NC} ${YELLOW}ВСЕ сервисы сразу${NC} (Google/Gemini + OpenAI/ChatGPT + Claude + Cursor/Perplexity/Grok)"
echo -e "  ${GREEN}2)${NC} Только ${YELLOW}Google & Gemini${NC}"
echo -e "  ${GREEN}3)${NC} Только ${YELLOW}OpenAI & ChatGPT${NC}"
echo -e "  ${GREEN}4)${NC} Только ${YELLOW}Anthropic Claude${NC}"
echo -e "  ${GREEN}5)${NC} ${YELLOW}Выбрать вручную через запятую${NC} (например: 2,3)"
echo ""
read -r -p "Выбери сервисы [1-5]: " SERVICE_CHOICE

ENABLE_GOOGLE=false
ENABLE_OPENAI=false
ENABLE_CLAUDE=false
ENABLE_DEV_TOOLS=false
ENABLE_ECH_FAILSAFE=true

case "$SERVICE_CHOICE" in
    1) ENABLE_GOOGLE=true; ENABLE_OPENAI=true; ENABLE_CLAUDE=true; ENABLE_DEV_TOOLS=true ;;
    2) ENABLE_GOOGLE=true ;;
    3) ENABLE_OPENAI=true ;;
    4) ENABLE_CLAUDE=true ;;
    5)
        read -r -p "Введи номера через запятую (2=Google, 3=OpenAI, 4=Claude, 5=DevTools): " CUSTOM_CHOICES
        [[ "$CUSTOM_CHOICES" =~ 2 ]] && ENABLE_GOOGLE=true
        [[ "$CUSTOM_CHOICES" =~ 3 ]] && ENABLE_OPENAI=true
        [[ "$CUSTOM_CHOICES" =~ 4 ]] && ENABLE_CLAUDE=true
        [[ "$CUSTOM_CHOICES" =~ 5 ]] && ENABLE_DEV_TOOLS=true
        ;;
    *)
        echo -e "${YELLOW}Выбран вариант по умолчанию: ВСЕ сервисы.${NC}"
        ENABLE_GOOGLE=true; ENABLE_OPENAI=true; ENABLE_CLAUDE=true; ENABLE_DEV_TOOLS=true
        ;;
esac

prompt_proxy_credentials

test_status=0
test_ai_services "$CURL_PROXY" || test_status=$?
if [ $test_status -eq 1 ]; then
    echo -e "${RED}Прерываем установку, так как прокси недоступен.${NC}"
    exit 1
elif [ $test_status -eq 2 ]; then
    read -r -p "Всё равно продолжить установку с этим прокси? [y/N]: " CONT
    [[ "$CONT" =~ ^[Yy]$ ]] || exit 1
fi

# Предварительно сохраняем конфиг (Telegram/Kill Switch донастроим сразу ниже)
EXPECTED_EXIT_IP="${LAST_TESTED_IP:-${EXPECTED_EXIT_IP:-}}"
save_config_env

case "$MODE_CHOICE" in
    1)
        disable_ipv6_with_prompt "false"
        setup_3x_ui
        configure_killswitch_and_telegram
        ;;
    2)
        disable_ipv6_with_prompt "false"
        setup_amnezia
        configure_killswitch_and_telegram
        ;;
    3)
        setup_cli_tools
        ;;
    4)
        disable_ipv6_with_prompt "false"
        [[ -f /etc/x-ui/x-ui.db ]] && setup_3x_ui || echo -e "${YELLOW}3x-ui не найден на сервере, пропускаем.${NC}"
        setup_amnezia
        setup_cli_tools
        configure_killswitch_and_telegram
        ;;
esac

echo ""
echo -e "${GREEN}====================================================================${NC}"
echo -e "${GREEN}   ВСЁ ГОТОВО! AI Proxy Router v2 успешно установлен и защищён!${NC}"
echo -e "${GREEN}====================================================================${NC}"
