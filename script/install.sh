#!/usr/bin/env bash
# Idempotent installer for PeiQi Nezha Panel (fresh install / reconcile / upgrade).
set -Eeuo pipefail
umask 022

SCRIPT_VERSION="1.1.0"
DEFAULT_IMAGE="ghcr.io/activity163/peiqi-nezha-panel:v2.12.1-lean.2"
CADDY_IMAGE="caddy:2.11.4"
DEFAULT_INSTALL_DIR="/etc/Nezha-Dashboard"
PROJECT_NAME="nezha-panel"
LOG_FILE="${NEZHA_LOG_FILE:-/var/log/nezha-install.log}"
EXTERNAL_VERIFY_TIMEOUT="${NEZHA_VERIFY_TIMEOUT:-90}"

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_RED=$'\033[31m'
    C_CYAN=$'\033[36m'
else
    C_RESET=""
    C_BOLD=""
    C_GREEN=""
    C_YELLOW=""
    C_RED=""
    C_CYAN=""
fi

DOMAIN_ARG=""
DOMAIN_SPECIFIED=0
ORIGIN_ARG=""
ORIGIN_SPECIFIED=0
DIR_ARG=""
IMAGE_ARG=""
ASSUME_YES=0
DRY_RUN=0
STATUS_ONLY=0

STAGE_DIR=""
BACKUP_DIR=""
BACKUP_CREATED=0
SERVICE_STOPPED=0
CONFIG_WRITTEN=0
LOGGING_ENABLED=0
CURRENT_STAGE="初始化"
TTY_AVAILABLE=0
TTY_MODE="stdin"

usage() {
    cat <<'EOF'
哪吒监控精简版 · 一键安装 / 升级脚本

用法：
  sudo bash install.sh [选项]

交互运行（推荐）：
  curl -fsSL -o /tmp/nezha-install.sh \
    https://raw.githubusercontent.com/Activity163/PeiQi-NeZha-Panel/panel-v2.12.1-lean.1/script/install.sh
  sudo bash /tmp/nezha-install.sh

选项：
  --domain DOMAIN         主面板域名（必填；交互模式会提示）
  --origin-domain DOMAIN  可选的第二个域名（源站/直连域名），传空字符串可清除
  --dir PATH              安装目录，默认 /etc/Nezha-Dashboard
  --image IMAGE           覆盖要部署的面板镜像 tag / digest
  --yes, -y               无人值守确认；此时必须通过参数或 NEZHA_DOMAIN 提供域名
  --dry-run               只检测、生成计划并展示，不写入文件、不启动服务
  --status                只读查看由本脚本管理的安装状态
  --version               显示脚本版本
  --help, -h              显示本帮助

环境变量：
  NEZHA_DOMAIN, NEZHA_ORIGIN_DOMAIN, NEZHA_INSTALL_DIR, NEZHA_IMAGE
  NEZHA_VERIFY_TIMEOUT    公网 HTTPS 验证超时秒数，默认 90
  NEZHA_LOG_FILE          安装日志路径，默认 /var/log/nezha-install.log

行为：
  1. 全新机器：安装缺失的 Docker Engine + Compose 插件，生成 Compose 与 Caddyfile，
     拉取镜像并启动，最后验证本机 API 与公网 HTTPS。
  2. 重复执行：若所有配置、镜像、容器均已收敛，只做验证并汇报；有变化时先拉取新镜像，
     停止 dashboard、备份 data，再更新配置与服务。
  3. 只接管 /etc/Nezha-Dashboard 下由本脚本创建的安装；发现手工部署会停下并说明，
     不会覆盖现有 Compose、Caddyfile 或数据。

支持范围：Debian / Ubuntu，x86_64，systemd，内置 Caddy 反向代理。
退出码：0 成功；1 执行或本机验证失败；2 已部署但公网 HTTPS 验证未通过。
EOF
}

log()  { printf '%s[信息]%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
ok()   { printf '%s[完成]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[注意]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[错误]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

stage() {
    CURRENT_STAGE="$1"
    printf '\n%s── %s ──%s\n' "$C_BOLD" "$1" "$C_RESET"
}

enable_logging() {
    local log_dir
    log_dir="$(dirname "$LOG_FILE")"
    mkdir -p "$log_dir"
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    exec > >(tee -a "$LOG_FILE") 2>&1
    LOGGING_ENABLED=1
}

cleanup() {
    if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
        case "$STAGE_DIR" in
            "$INSTALL_DIR"/.install-stage.*) rm -rf -- "$STAGE_DIR" ;;
        esac
    fi
    return 0
}

on_err() {
    local rc=$?
    local line=$1
    trap - ERR
    printf '\n%s[错误]%s 阶段「%s」失败（退出码 %s，行 %s）\n' "$C_RED" "$C_RESET" "$CURRENT_STAGE" "$rc" "$line" >&2
    if [[ "$SERVICE_STOPPED" -eq 1 ]]; then
        printf '%s[恢复]%s dashboard 在变更过程中已停止，尝试重新启动现有服务...\n' "$C_YELLOW" "$C_RESET" >&2
        compose up -d >/dev/null 2>&1 || true
    fi
    if [[ "$LOGGING_ENABLED" -eq 1 ]]; then
        printf '完整日志：%s\n' "$LOG_FILE" >&2
        docker logs --tail 30 nezha-dashboard 2>&1 | sed 's/^/  [dashboard] /' >&2 || true
        docker logs --tail 20 nezha-caddy 2>&1 | sed 's/^/  [caddy] /' >&2 || true
    fi
    exit "$rc"
}

trap 'on_err $LINENO' ERR
trap cleanup EXIT

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

normalize_domain() {
    local d
    d="$(trim "$1")"
    d="${d,,}"
    printf '%s' "$d"
}

is_valid_domain() {
    local d="$1"
    local last
    [[ ${#d} -le 253 ]] || return 1
    [[ "$d" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
    last="${d##*.}"
    [[ "$last" =~ [a-z] ]] || return 1
    return 0
}

is_valid_dir() {
    local d="$1"
    [[ "$d" == /* && "$d" != "/" ]] || return 1
    [[ "$d" =~ ^/[A-Za-z0-9._/-]+$ ]] || return 1
    case "$d/" in
        *"/../"*|*"/./"*|*"//"*) return 1 ;;
    esac
    return 0
}

is_valid_image() {
    local i="$1"
    [[ "$i" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]{64})?$ ]]
}

parse_args() {
    while (($# > 0)); do
        case "$1" in
            --domain)
                (($# >= 2)) || die "--domain 需要一个参数"
                DOMAIN_ARG="$2"; DOMAIN_SPECIFIED=1; shift 2 ;;
            --domain=*)
                DOMAIN_ARG="${1#*=}"; DOMAIN_SPECIFIED=1; shift ;;
            --origin-domain)
                (($# >= 2)) || die "--origin-domain 需要一个参数"
                ORIGIN_ARG="$2"; ORIGIN_SPECIFIED=1; shift 2 ;;
            --origin-domain=*)
                ORIGIN_ARG="${1#*=}"; ORIGIN_SPECIFIED=1; shift ;;
            --dir)
                (($# >= 2)) || die "--dir 需要一个参数"
                DIR_ARG="$2"; shift 2 ;;
            --dir=*)
                DIR_ARG="${1#*=}"; shift ;;
            --image)
                (($# >= 2)) || die "--image 需要一个参数"
                IMAGE_ARG="$2"; shift 2 ;;
            --image=*)
                IMAGE_ARG="${1#*=}"; shift ;;
            --yes|-y)
                ASSUME_YES=1; shift ;;
            --dry-run)
                DRY_RUN=1; shift ;;
            --status)
                STATUS_ONLY=1; shift ;;
            --version|-V)
                printf 'nezha-install %s (default image %s)\n' "$SCRIPT_VERSION" "$DEFAULT_IMAGE"
                exit 0 ;;
            --help|-h)
                usage; exit 0 ;;
            *)
                die "未知参数：$1（用 --help 查看用法）" ;;
        esac
    done
}

prompt_read() {
    local __var="$1"
    local __prompt="$2"
    if [[ "$TTY_MODE" == "fd3" ]]; then
        read -r -p "$__prompt" "$__var" <&3
    else
        read -r -p "$__prompt" "$__var"
    fi
}

refresh_docker_state() {
    DOCKER_PRESENT=0
    DOCKER_RUNNING=0
    COMPOSE_PRESENT=0
    DOCKER_VERSION="未安装"
    COMPOSE_VERSION="未安装"
    CURL_PRESENT=0
    if command -v curl >/dev/null 2>&1; then CURL_PRESENT=1; fi
    if command -v docker >/dev/null 2>&1; then
        DOCKER_PRESENT=1
        DOCKER_VERSION="$(docker --version 2>/dev/null | sed 's/^Docker version //; s/, build.*//')"
        if docker info >/dev/null 2>&1; then DOCKER_RUNNING=1; fi
        if docker compose version >/dev/null 2>&1; then
            COMPOSE_PRESENT=1
            COMPOSE_VERSION="$(docker compose version --short 2>/dev/null || true)"
        fi
    fi
}

detect_environment() {
    stage "1/8 检测环境"
    OS_ID=""
    OS_CODENAME=""
    OS_PRETTY="Linux"
    if [[ -r /etc/os-release ]]; then
        OS_ID="$(. /etc/os-release; printf '%s' "${ID:-}")"
        OS_CODENAME="$(. /etc/os-release; printf '%s' "${VERSION_CODENAME:-}")"
        OS_PRETTY="$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-${ID:-Linux}}")"
    fi
    ARCH="$(uname -m)"
    if [[ "$ARCH" != "x86_64" ]]; then
        die "当前架构为 $ARCH；镜像目前只提供 linux/amd64，请换用 x86_64 机器。"
    fi
    SYSTEMD_OK=0
    if [[ -d /run/systemd/system ]]; then SYSTEMD_OK=1; fi
    APT_AVAILABLE=0
    if command -v apt-get >/dev/null 2>&1; then APT_AVAILABLE=1; fi
    MEM_TOTAL_MB="$(awk '/^MemTotal:/ {printf "%d", $2 / 1024}' /proc/meminfo 2>/dev/null || true)"
    local disk_probe="$INSTALL_DIR"
    while [[ ! -e "$disk_probe" && "$disk_probe" != "/" ]]; do
        disk_probe="$(dirname "$disk_probe")"
    done
    DISK_FREE_MB="$(df -Pm "$disk_probe" 2>/dev/null | awk 'NR==2 {print $4}' || true)"
    [[ -n "$MEM_TOTAL_MB" ]] || MEM_TOTAL_MB="?"
    [[ -n "$DISK_FREE_MB" ]] || DISK_FREE_MB="?"

    log "系统：$OS_PRETTY / $ARCH"
    log "内存：${MEM_TOTAL_MB} MiB；安装所在分区可用：${DISK_FREE_MB} MiB"

    EXISTING=0
    HAS_STATE=0
    LEGACY_INSTALL=0
    SAVED_PRIMARY_DOMAIN=""
    SAVED_ORIGIN_DOMAIN=""
    DEPLOYED_IMAGE=""
    MANAGED_SINCE=""
    INSTALLER_VERSION=""
    if [[ -f "$STATE_FILE" ]]; then
        HAS_STATE=1
        EXISTING=1
        if ! source "$STATE_FILE" >/dev/null 2>&1; then
            die "状态文件损坏：$STATE_FILE"
        fi
        SAVED_PRIMARY_DOMAIN="${PRIMARY_DOMAIN:-}"
        SAVED_ORIGIN_DOMAIN="${ORIGIN_DOMAIN:-}"
        DEPLOYED_IMAGE="${DEPLOYED_IMAGE:-}"
        MANAGED_SINCE="${MANAGED_SINCE:-}"
        INSTALLER_VERSION="${INSTALLER_VERSION:-}"
        log "发现脚本管理的安装：$INSTALL_DIR（当前镜像 ${DEPLOYED_IMAGE:-未知}）"
    elif [[ -f "$COMPOSE_FILE" ]] && grep -q '^# Managed by PeiQi Nezha Panel installer' "$COMPOSE_FILE"; then
        EXISTING=1
        log "发现由本脚本创建但尚未完成状态登记的服务：$INSTALL_DIR（将按修复流程继续）"
    elif [[ -e "$INSTALL_DIR" && ! -d "$INSTALL_DIR" ]]; then
        die "安装路径存在但不是目录：$INSTALL_DIR"
    elif [[ -d "$INSTALL_DIR" ]]; then
        if [[ -f "$COMPOSE_FILE" || -f "$INSTALL_DIR/docker-compose.yml" || -f "$CADDYFILE" || ( -d "$INSTALL_DIR/data" && -n "$(ls -A "$INSTALL_DIR/data" 2>/dev/null || true)" ) ]]; then
            LEGACY_INSTALL=1
        fi
    fi
    if [[ "$LEGACY_INSTALL" -eq 1 ]]; then
        printf '\n%s[注意]%s 检测到 %s 下的现有部署不是由本脚本创建的。\n' "$C_YELLOW" "$C_RESET" "$INSTALL_DIR" >&2
        printf '       为避免覆盖你的 Compose、Caddyfile 或 data，本脚本不会改动它。\n' >&2
        printf '       可以先把现有 data 备份，再安装到新目录并迁移；或继续手工切换镜像。\n' >&2
        exit 1
    fi

    refresh_docker_state
    if [[ "$CURL_PRESENT" -eq 1 ]]; then
        log "Docker：$DOCKER_VERSION；daemon：$([[ "$DOCKER_RUNNING" -eq 1 ]] && echo 运行中 || echo 未运行)；Compose：$COMPOSE_VERSION"
    else
        log "Docker：$DOCKER_VERSION；daemon：$([[ "$DOCKER_RUNNING" -eq 1 ]] && echo 运行中 || echo 未运行)；curl：未安装"
    fi

    PORT_CONFLICTS=()
    if [[ "$EXISTING" -eq 0 && "$STATUS_ONLY" -eq 0 ]]; then
        if command -v ss >/dev/null 2>&1; then
            local p listeners
            for p in 80 443 8008; do
                listeners="$(ss -H -ltnp "sport = :$p" 2>/dev/null || true)"
                if [[ -n "$listeners" ]]; then
                    PORT_CONFLICTS+=("$p")
                    printf '端口 %s 被占用：%s\n' "$p" "$(printf '%s' "$listeners" | tr '\n' ' ')" >&2
                fi
            done
        else
            warn "未找到 ss，跳过端口占用探测"
        fi
    fi
    if [[ "$EXISTING" -eq 0 && "${#PORT_CONFLICTS[@]}" -gt 0 ]]; then
        die "内置 Caddy 需要空闲的 80/443/8008 端口（冲突：${PORT_CONFLICTS[*]}）。请先释放端口或调整现有反代。"
    fi

    if [[ "$EXISTING" -eq 0 && "$DOCKER_RUNNING" -eq 1 ]]; then
        local c name
        for c in nezha-dashboard nezha-caddy; do
            if docker ps -a --format '{{.Names}}' | grep -qx "$c"; then
                die "发现同名容器 $c（可能属于另一套部署）。请先处理该容器，或使用不同的机器/环境。"
            fi
        done
        unset name
    fi
    ok "环境检测完成"
}

resolve_inputs() {
    stage "2/8 确认部署参数"
    if [[ "$TTY_AVAILABLE" -eq 0 ]]; then
        if [[ -t 0 ]]; then
            TTY_AVAILABLE=1
            TTY_MODE="stdin"
        elif { exec 3</dev/tty; } 2>/dev/null; then
            TTY_AVAILABLE=1
            TTY_MODE="fd3"
        fi
    fi

    if [[ "$DOMAIN_SPECIFIED" -eq 0 && -n "${NEZHA_DOMAIN:-}" ]]; then
        DOMAIN_ARG="$NEZHA_DOMAIN"
        DOMAIN_SPECIFIED=1
    fi
    if [[ "$ORIGIN_SPECIFIED" -eq 0 && -n "${NEZHA_ORIGIN_DOMAIN+x}" ]]; then
        ORIGIN_ARG="${NEZHA_ORIGIN_DOMAIN:-}"
        ORIGIN_SPECIFIED=1
    fi
    if [[ -z "$IMAGE_ARG" && -n "${NEZHA_IMAGE:-}" ]]; then
        IMAGE_ARG="$NEZHA_IMAGE"
    fi
    TARGET_IMAGE="${IMAGE_ARG:-$DEFAULT_IMAGE}"
    if ! is_valid_image "$TARGET_IMAGE"; then
        die "镜像引用不合法：$TARGET_IMAGE"
    fi

    DOMAIN=""
    if [[ "$DOMAIN_SPECIFIED" -eq 1 ]]; then
        DOMAIN="$(normalize_domain "$DOMAIN_ARG")"
    elif [[ "$EXISTING" -eq 1 && -n "$SAVED_PRIMARY_DOMAIN" ]]; then
        DOMAIN="$SAVED_PRIMARY_DOMAIN"
    fi
    if [[ -z "$DOMAIN" ]]; then
        if [[ "$ASSUME_YES" -eq 1 || "$TTY_AVAILABLE" -eq 0 ]]; then
            die "缺少主面板域名。请使用 --domain 或设置 NEZHA_DOMAIN。"
        fi
        local input
        while true; do
            if ! prompt_read input "请输入主面板域名（例如 stats.example.com）："; then
                die "读取输入失败"
            fi
            DOMAIN="$(normalize_domain "$input")"
            if is_valid_domain "$DOMAIN"; then break; fi
            warn "域名格式不正确：请输入不带 https:// 与路径的完整域名"
        done
    fi
    is_valid_domain "$DOMAIN" || die "主面板域名不合法：$DOMAIN"

    if [[ "$ORIGIN_SPECIFIED" -eq 1 ]]; then
        ORIGIN_DOMAIN="$(normalize_domain "$ORIGIN_ARG")"
    elif [[ "$EXISTING" -eq 1 ]]; then
        ORIGIN_DOMAIN="$SAVED_ORIGIN_DOMAIN"
    else
        ORIGIN_DOMAIN=""
        if [[ "$ASSUME_YES" -eq 0 && "$TTY_AVAILABLE" -eq 1 ]]; then
            local origin_input
            if ! prompt_read origin_input "可选：源站/直连域名（可留空）："; then
                die "读取输入失败"
            fi
            ORIGIN_DOMAIN="$(normalize_domain "$origin_input")"
        fi
    fi
    if [[ -n "$ORIGIN_DOMAIN" ]]; then
        is_valid_domain "$ORIGIN_DOMAIN" || die "附加域名不合法：$ORIGIN_DOMAIN"
        [[ "$ORIGIN_DOMAIN" != "$DOMAIN" ]] || die "附加域名不能与主域名相同：$ORIGIN_DOMAIN"
    fi

    log "主域名：$DOMAIN；附加域名：${ORIGIN_DOMAIN:-（无）}；目标镜像：$TARGET_IMAGE"
    ok "参数已校验"
}

describe_dns() {
    local d="$1"
    local ips local_ips
    ips="$(getent ahosts "$d" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, - || true)"
    if [[ -z "$ips" ]]; then
        printf '尚未解析到地址'
        return 0
    fi
    local_ips="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^$' | sort -u | paste -sd, - || true)"
    case ",$local_ips," in
        *",$ips,"*) printf '解析到 %s（包含本机地址）' "$ips" ;;
        *) printf '解析到 %s（未直接指向本机，请确认 CDN 或 DNS 配置）' "$ips" ;;
    esac
}

render_compose() {
    cat <<EOF
# Managed by PeiQi Nezha Panel installer (script/install.sh).
# Re-running the installer reconciles this file with the managed state.
services:
  nezha-dashboard:
    image: "$TARGET_IMAGE"
    container_name: nezha-dashboard
    restart: always
    ports:
      - "127.0.0.1:8008:8008"
    volumes:
      - "$INSTALL_DIR/data:/dashboard/data"
    environment:
      NZ_INITIAL_ADMIN_PASSWORD: "\${NZ_INITIAL_ADMIN_PASSWORD:-}"
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"

  caddy:
    image: "$CADDY_IMAGE"
    container_name: nezha-caddy
    restart: always
    depends_on:
      - nezha-dashboard
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - "$INSTALL_DIR/Caddyfile:/etc/caddy/Caddyfile:ro"
      - "$INSTALL_DIR/caddy_data:/data"
      - "$INSTALL_DIR/caddy_config:/config"
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
EOF
}

render_caddyfile() {
    cat <<'EOF'
{
    # Cloudflare 与上游代理的真实客户端地址
    servers {
        trusted_proxies static 173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22 2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32 2a06:98c0::/29 2c0f:f248::/32
        client_ip_headers CF-Connecting-IP X-Real-IP X-Forwarded-For
    }
    log {
        format filter {
            wrap json
            fields {
                request>headers>Client-Secret delete
                request>headers>Authorization delete
                request>headers>Cookie delete
            }
        }
    }
}
EOF
    local d
    for d in "$DOMAIN" "$ORIGIN_DOMAIN"; do
        [[ -n "$d" ]] || continue
        cat <<EOF

$d {
    @grpc path /proto.NezhaService/*
    handle @grpc {
        reverse_proxy h2c://nezha-dashboard:8008 {
            header_up Host {host}
            header_up nz-realip {client_ip}
        }
    }

    @ws path_regexp ws ^/api/v1/ws/(server|terminal|file).*
    handle @ws {
        reverse_proxy nezha-dashboard:8008 {
            header_up Host {host}
            header_up Origin https://{host}
            header_up nz-realip {client_ip}
        }
    }

    handle {
        reverse_proxy nezha-dashboard:8008 {
            header_up Host {host}
            header_up Origin https://{host}
            header_up nz-realip {client_ip}
        }
    }
}
EOF
    done
}

compose() {
    docker compose -p "$PROJECT_NAME" --project-directory "$INSTALL_DIR" -f "$COMPOSE_FILE" "$@"
}

container_running() {
    local name="$1"
    [[ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || true)" == "true" ]]
}

compute_converged() {
    CONVERGED=0
    [[ "$EXISTING" -eq 1 && "$DOCKER_RUNNING" -eq 1 ]] || return 0
    [[ "$DEPLOYED_IMAGE" == "$TARGET_IMAGE" ]] || return 0
    [[ -f "$COMPOSE_FILE" && "$(<"$COMPOSE_FILE")" == "$EXPECTED_COMPOSE" ]] || return 0
    [[ -f "$CADDYFILE" && "$(<"$CADDYFILE")" == "$EXPECTED_CADDY" ]] || return 0
    container_running nezha-dashboard || return 0
    container_running nezha-caddy || return 0
    local target_id container_id
    target_id="$(docker image inspect -f '{{.Id}}' "$TARGET_IMAGE" 2>/dev/null || true)"
    container_id="$(docker inspect -f '{{.Image}}' nezha-dashboard 2>/dev/null || true)"
    [[ -n "$target_id" && "$target_id" == "$container_id" ]] || return 0
    curl -fsS --max-time 3 "http://127.0.0.1:8008/api/v1/setting" >/dev/null 2>&1 || return 0
    CONVERGED=1
}

print_plan() {
    stage "3/8 执行计划"
    local missing_env=""
    if [[ "$DOCKER_RUNNING" -eq 1 && "$COMPOSE_PRESENT" -eq 1 && "$CURL_PRESENT" -eq 1 ]]; then
        missing_env="复用已运行的 Docker 与 Compose，无需安装系统包"
    else
        if [[ "$DOCKER_PRESENT" -eq 0 ]]; then
            missing_env+="Docker Engine + Compose 插件"
        else
            if [[ "$DOCKER_RUNNING" -eq 0 ]]; then missing_env+="启动 Docker 服务"; fi
            if [[ "$COMPOSE_PRESENT" -eq 0 ]]; then
                if [[ -n "$missing_env" ]]; then missing_env+="、"; fi
                missing_env+="安装 Compose 插件"
            fi
        fi
        if [[ "$CURL_PRESENT" -eq 0 ]]; then
            if [[ -n "$missing_env" ]]; then missing_env+="、"; fi
            missing_env+="安装 curl / ca-certificates"
        fi
    fi

    if [[ "$EXISTING" -eq 0 ]]; then
        MODE_LABEL="全新安装"
    elif [[ "$CONVERGED" -eq 1 ]]; then
        MODE_LABEL="已收敛（幂等复查）"
    else
        MODE_LABEL="更新 / 修复现有脚本托管安装"
    fi

    printf '  运行模式   : %s\n' "$MODE_LABEL"
    printf '  系统环境   : %s / %s / systemd=%s\n' "$OS_PRETTY" "$ARCH" "$([[ "$SYSTEMD_OK" -eq 1 ]] && echo yes || echo no)"
    printf '  依赖计划   : %s\n' "$missing_env"
    printf '  安装目录   : %s\n' "$INSTALL_DIR"
    printf '  主面板域名 : %s（DNS：%s）\n' "$DOMAIN" "$(describe_dns "$DOMAIN")"
    if [[ -n "$ORIGIN_DOMAIN" ]]; then
        printf '  附加域名   : %s（DNS：%s）\n' "$ORIGIN_DOMAIN" "$(describe_dns "$ORIGIN_DOMAIN")"
    else
        printf '  附加域名   : （无）\n'
    fi
    printf '  目标镜像   : %s\n' "$TARGET_IMAGE"
    if [[ "$EXISTING" -eq 1 ]]; then
        printf '  当前镜像   : %s\n' "${DEPLOYED_IMAGE:-未知}"
    fi

    printf '\n  将执行：\n'
    if [[ "$EXISTING" -eq 1 && "$CONVERGED" -eq 1 ]]; then
        printf '   1. 不修改任何文件或容器\n'
        printf '   2. 验证本机 API 与公网 HTTPS，随后汇报当前状态\n'
    elif [[ "$EXISTING" -eq 0 ]]; then
        printf '   1. 准备运行环境：%s\n' "$missing_env"
        printf '   2. 创建 %s 及 data / caddy_data / caddy_config 目录\n' "$INSTALL_DIR"
        printf '   3. 拉取缺失的镜像：%s、%s\n' "$TARGET_IMAGE" "$CADDY_IMAGE"
        printf '   4. 渲染并校验 compose.yaml、Caddyfile（保留 gRPC / WebSocket 分流）\n'
        printf '   5. 启动 dashboard 与 Caddy，登记托管状态\n'
        printf '   6. 验证本机 API、Lotus 前端与公网 HTTPS\n'
    else
        printf '   1. 准备运行环境：%s\n' "$missing_env"
        printf '   2. 拉取是否需要更新的镜像（本机已有同 tag 镜像则复用）\n'
        printf '   3. 停止 dashboard，备份 data 与现有配置到 %s\n' "$BACKUP_DIR"
        printf '   4. 仅在内容不同时更新 compose.yaml / Caddyfile；Caddyfile 变化后重启 Caddy\n'
        printf '   5. 启动或重建变化的服务并更新托管状态\n'
        printf '   6. 验证本机 API、Lotus 前端与公网 HTTPS\n'
    fi
    printf '  备份策略   : 发生变更前一致性备份，默认保留最近 5 份；无变更不产生备份\n'
    printf '\n'
}

confirm_execution() {
    if [[ "$ASSUME_YES" -eq 1 ]]; then
        log "已指定 --yes，按以上计划执行"
        return 0
    fi
    if [[ "$TTY_AVAILABLE" -eq 0 ]]; then
        die "当前没有可交互终端；无人值守运行请同时传入 --yes 与 --domain。"
    fi
    local answer
    while true; do
        if ! prompt_read answer "确认按以上计划执行？[y/N]: "; then
            die "读取确认失败"
        fi
        case "${answer,,}" in
            y|yes|是) return 0 ;;
            ""|n|no|否)
                printf '已取消，未做任何更改。\n'
                exit 0 ;;
            *) printf '请输入 y 或 n。\n' ;;
        esac
    done
}

ensure_docker_environment() {
    CURRENT_STAGE="安装或修复运行环境"
    refresh_docker_state
    if [[ "$DOCKER_RUNNING" -eq 1 && "$COMPOSE_PRESENT" -eq 1 && "$CURL_PRESENT" -eq 1 ]]; then
        ok "运行环境已具备，复用现有 Docker $DOCKER_VERSION"
        return 0
    fi
    if [[ "$APT_AVAILABLE" -eq 0 ]]; then
        die "缺少运行环境，但当前系统没有 apt-get；自动安装仅支持 Debian / Ubuntu。"
    fi
    if [[ "$SYSTEMD_OK" -eq 0 ]]; then
        die "缺少运行环境，且 systemd 未运行；请使用带 systemd 的 Debian / Ubuntu 主机。"
    fi

    log "更新 apt 索引并补齐基础下载工具"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl gnupg tar gzip

    if [[ "$DOCKER_PRESENT" -eq 0 || "$COMPOSE_PRESENT" -eq 0 ]]; then
        [[ "$OS_ID" == "ubuntu" || "$OS_ID" == "debian" ]] || die "当前发行版 $OS_ID 不在自动安装支持范围内。"
        [[ -n "$OS_CODENAME" ]] || die "无法从 /etc/os-release 读取 VERSION_CODENAME"
        log "配置 Docker 官方 apt 仓库"
        install -m 0755 -d /etc/apt/keyrings
        if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
            curl -fsSL "https://download.docker.com/linux/$OS_ID/gpg" -o /etc/apt/keyrings/docker.asc
        fi
        chmod a+r /etc/apt/keyrings/docker.asc
        local dpkg_arch
        dpkg_arch="$(dpkg --print-architecture)"
        printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
            "$dpkg_arch" "$OS_ID" "$OS_CODENAME" > /etc/apt/sources.list.d/docker.list
        apt-get update
        log "安装 Docker Engine 与 Compose 插件"
        DEBIAN_FRONTEND=noninteractive apt-get install -y \
            docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    fi

    if [[ "$DOCKER_RUNNING" -eq 0 ]]; then
        log "启动并设置 Docker 开机自启"
        systemctl enable --now docker
    fi
    refresh_docker_state
    if [[ "$DOCKER_RUNNING" -ne 1 || "$COMPOSE_PRESENT" -ne 1 || "$CURL_PRESENT" -ne 1 ]]; then
        die "运行环境准备后仍不完整（docker=$DOCKER_RUNNING compose=$COMPOSE_PRESENT curl=$CURL_PRESENT），请检查上方日志。"
    fi
    ok "运行环境已就绪：Docker $DOCKER_VERSION，Compose $COMPOSE_VERSION"
}

prepare_staging() {
    CURRENT_STAGE="拉取镜像并校验配置"
    mkdir -p "$INSTALL_DIR"
    chmod 0755 "$INSTALL_DIR"
    STAGE_DIR="$(mktemp -d "$INSTALL_DIR/.install-stage.XXXXXX")"
    render_compose > "$STAGE_DIR/compose.yaml"
    render_caddyfile > "$STAGE_DIR/Caddyfile"
    chmod 0644 "$STAGE_DIR/compose.yaml" "$STAGE_DIR/Caddyfile"

    if docker image inspect "$TARGET_IMAGE" >/dev/null 2>&1; then
        log "本机已有目标镜像：$TARGET_IMAGE"
    else
        log "拉取面板镜像：$TARGET_IMAGE"
        if ! docker pull "$TARGET_IMAGE"; then
            die "镜像拉取失败。请确认 GHCR 包为 Public，或当前机器可以访问 ghcr.io。"
        fi
    fi
    if ! docker image inspect "$CADDY_IMAGE" >/dev/null 2>&1; then
        log "拉取 Caddy 镜像：$CADDY_IMAGE"
        if ! docker pull "$CADDY_IMAGE"; then
            die "Caddy 镜像拉取失败，请检查到 Docker Hub 的网络。"
        fi
    fi

    if ! docker compose -p "$PROJECT_NAME" --project-directory "$STAGE_DIR" -f "$STAGE_DIR/compose.yaml" config -q; then
        die "生成的 compose.yaml 未通过校验。"
    fi
    local caddy_out
    if ! caddy_out="$(docker run --rm --network none --entrypoint caddy \
        -v "$STAGE_DIR/Caddyfile:/etc/caddy/Caddyfile:ro" \
        "$CADDY_IMAGE" validate --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1)"; then
        printf '%s\n' "$caddy_out" >&2
        die "生成的 Caddyfile 未通过校验。"
    fi
    ok "Compose 与 Caddyfile 校验通过"
}

apply_rendered() {
    local src="$1"
    local dest="$2"
    local mode="$3"
    if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then
        return 0
    fi
    local tmp="${dest}.new.$$"
    cp "$src" "$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$dest"
    log "已更新：$dest"
}

write_state() {
    local now managed
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    managed="${MANAGED_SINCE:-$now}"
    local tmp="${STATE_FILE}.new.$$"
    cat > "$tmp" <<EOF
# Managed by PeiQi Nezha Panel installer. Do not edit while services are running.
STATE_VERSION='1'
PRIMARY_DOMAIN='$DOMAIN'
ORIGIN_DOMAIN='$ORIGIN_DOMAIN'
DEPLOYED_IMAGE='$TARGET_IMAGE'
MANAGED_SINCE='$managed'
LAST_APPLIED_AT='$now'
INSTALLER_VERSION='$SCRIPT_VERSION'
EOF
    chmod 0600 "$tmp"
    mv -f "$tmp" "$STATE_FILE"
    MANAGED_SINCE="$managed"
    DEPLOYED_IMAGE="$TARGET_IMAGE"
    INSTALLER_VERSION="$SCRIPT_VERSION"
}

create_backup() {
    if [[ -e "$BACKUP_DIR" ]]; then
        BACKUP_DIR="${BACKUP_DIR}-$$"
    fi
    mkdir -p "$BACKUP_DIR"
    chmod 0700 "$INSTALL_DIR/backups" "$BACKUP_DIR"
    local f
    for f in compose.yaml Caddyfile .install-state; do
        if [[ -f "$INSTALL_DIR/$f" ]]; then
            cp -a "$INSTALL_DIR/$f" "$BACKUP_DIR/$f"
        fi
    done
    log "备份数据目录到 $BACKUP_DIR/data.tar.gz（dashboard 已停止，保证 SQLite 一致性）"
    tar -czf "$BACKUP_DIR/data.tar.gz" -C "$INSTALL_DIR" data
    ( cd "$BACKUP_DIR" && sha256sum data.tar.gz > data.tar.gz.sha256 )
    BACKUP_CREATED=1

    local backups=() old i
    mapfile -t backups < <(find "$INSTALL_DIR/backups" -mindepth 1 -maxdepth 1 -type d -name '20*' -printf '%f\n' 2>/dev/null | sort -r)
    if [[ "${#backups[@]}" -gt 5 ]]; then
        for ((i = 5; i < ${#backups[@]}; i++)); do
            old="${INSTALL_DIR}/backups/${backups[$i]}"
            if [[ "$old" != "$BACKUP_DIR" && -d "$old" ]]; then
                rm -rf -- "$old"
                log "清理旧备份：$old"
            fi
        done
    fi
    ok "备份完成：$BACKUP_DIR"
}

deploy_fresh() {
    CURRENT_STAGE="生成配置并启动全新安装"
    mkdir -p "$INSTALL_DIR/data" "$INSTALL_DIR/caddy_data" "$INSTALL_DIR/caddy_config"
    chmod 0755 "$INSTALL_DIR" "$INSTALL_DIR/data" "$INSTALL_DIR/caddy_data" "$INSTALL_DIR/caddy_config"
    local init_pass
    init_pass="$(openssl rand -hex 12 2>/dev/null || true)"
    if [[ ${#init_pass} -ne 24 ]]; then
        init_pass="$(head -c 36 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-24)"
    fi
    if [[ ${#init_pass} -ne 24 ]]; then
        die "无法生成符合要求的初始管理员随机密码。"
    fi
    local pw_tmp="${INITIAL_PASSWORD_FILE}.new.$$"
    printf '%s\n' "$init_pass" > "$pw_tmp"
    chmod 0600 "$pw_tmp"
    mv -f "$pw_tmp" "$INITIAL_PASSWORD_FILE"
    apply_rendered "$STAGE_DIR/compose.yaml" "$COMPOSE_FILE" 0644
    apply_rendered "$STAGE_DIR/Caddyfile" "$CADDYFILE" 0644
    CONFIG_WRITTEN=1

    log "启动 dashboard 与 Caddy"
    # 仅在本次全新安装启动时注入初始密码环境变量；后端只在空 users 表时读取它。
    ( export NZ_INITIAL_ADMIN_PASSWORD="$init_pass"; compose up -d )
    write_state
    ok "服务已启动"
}

deploy_existing() {
    CURRENT_STAGE="备份并更新现有托管安装"
    local caddy_changed=0
    if [[ -f "$CADDYFILE" ]] && ! cmp -s "$STAGE_DIR/Caddyfile" "$CADDYFILE"; then
        caddy_changed=1
    elif [[ ! -f "$CADDYFILE" ]]; then
        caddy_changed=1
    fi

    if docker inspect nezha-dashboard >/dev/null 2>&1; then
        log "停止 dashboard 以获取一致性备份"
        compose stop nezha-dashboard
        SERVICE_STOPPED=1
    fi

    create_backup
    apply_rendered "$STAGE_DIR/compose.yaml" "$COMPOSE_FILE" 0644
    apply_rendered "$STAGE_DIR/Caddyfile" "$CADDYFILE" 0644
    CONFIG_WRITTEN=1

    log "应用配置并启动服务"
    ( export NZ_INITIAL_ADMIN_PASSWORD=""; compose up -d )
    rm -f -- "$INITIAL_PASSWORD_FILE"
    if [[ "$caddy_changed" -eq 1 ]]; then
        log "Caddyfile 内容有变化：单文件挂载是旧 inode，重启 Caddy 使配置生效"
        compose restart caddy
    fi
    write_state
    SERVICE_STOPPED=0
    ok "现有托管安装已更新"
}

wait_local_api() {
    local timeout="${NEZHA_LOCAL_VERIFY_TIMEOUT:-60}"
    local deadline=$((SECONDS + timeout))
    while ((SECONDS < deadline)); do
        if curl -fsS --max-time 3 "http://127.0.0.1:8008/api/v1/setting" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

verify_stack() {
    CURRENT_STAGE="验证服务"
    LOCAL_API_OK=0
    FRONTEND_OK=0
    EXTERNAL_OK=0
    FAILED_DOMAINS=()
    log "等待本机 dashboard API 就绪"
    if wait_local_api; then
        LOCAL_API_OK=1
        ok "本机 API 验证通过：http://127.0.0.1:8008/api/v1/setting"
    else
        warn "本机 API 超时未响应"
    fi
    if [[ "$LOCAL_API_OK" -eq 1 ]]; then
        if curl -fsS --max-time 5 "http://127.0.0.1:8008/" 2>/dev/null | grep -q 'Lotus'; then
            FRONTEND_OK=1
            ok "内嵌 Lotus 用户前端已加载"
        else
            warn "未能确认内嵌 Lotus 前端内容（API 本身正常，可登录后检查页面）"
        fi
    fi

    if [[ "$LOCAL_API_OK" -ne 1 ]]; then
        warn "当前容器状态："
        compose ps 2>&1 || true
    else
        local domains=("$DOMAIN")
        if [[ -n "$ORIGIN_DOMAIN" ]]; then domains+=("$ORIGIN_DOMAIN"); fi
        declare -A reached=()
        local d remaining=${#domains[@]} deadline=$((SECONDS + EXTERNAL_VERIFY_TIMEOUT))
        for d in "${domains[@]}"; do reached["$d"]=0; done
        log "验证公网 HTTPS（最多等待 ${EXTERNAL_VERIFY_TIMEOUT}s，Caddy 首次签发证书可能需要数十秒）"
        while ((remaining > 0 && SECONDS < deadline)); do
            for d in "${domains[@]}"; do
                if [[ "${reached[$d]}" -eq 0 ]]; then
                    if curl -fsS --max-time 6 "https://$d/api/v1/setting" >/dev/null 2>&1; then
                        reached["$d"]=1
                        remaining=$((remaining - 1))
                        ok "公网验证通过：https://$d/api/v1/setting"
                    fi
                fi
            done
            if ((remaining > 0)); then sleep 3; fi
        done
        EXTERNAL_OK=1
        for d in "${domains[@]}"; do
            if [[ "${reached[$d]}" -eq 0 ]]; then
                EXTERNAL_OK=0
                FAILED_DOMAINS+=("$d")
            fi
        done
        if [[ "$EXTERNAL_OK" -eq 0 ]]; then
            warn "以下域名的公网 HTTPS 尚未通过：${FAILED_DOMAINS[*]}"
            warn "常见原因：DNS 未指向本机或 CDN、80/443 被云安全组阻挡、证书仍在签发。"
            docker logs --tail 30 nezha-caddy 2>&1 || true
        fi
    fi
}

print_report() {
    local result_label="$1"
    printf '\n%s════════════════════════════════════════════════════════════%s\n' "$C_BOLD" "$C_RESET"
    printf '%s  哪吒监控精简版 · %s%s\n' "$C_BOLD" "$result_label" "$C_RESET"
    printf '%s════════════════════════════════════════════════════════════%s\n' "$C_BOLD" "$C_RESET"
    printf '  执行模式     : %s\n' "$MODE_LABEL"
    printf '  面板地址     : https://%s\n' "$DOMAIN"
    if [[ -n "$ORIGIN_DOMAIN" ]]; then
        printf '  附加域名     : https://%s\n' "$ORIGIN_DOMAIN"
    fi
    printf '  部署镜像     : %s\n' "$TARGET_IMAGE"
    printf '  安装目录     : %s\n' "$INSTALL_DIR"
    printf '  持久化数据   : %s/data\n' "$INSTALL_DIR"
    printf '  安装日志     : %s\n' "$LOG_FILE"
    if [[ "$BACKUP_CREATED" -eq 1 ]]; then
        printf '  改动前备份   : %s\n' "$BACKUP_DIR"
    fi
    printf '  本机 API     : %s\n' "$([[ "$LOCAL_API_OK" -eq 1 ]] && echo 通过 || echo 未通过)"
    printf '  Lotus 前端   : %s\n' "$([[ "$FRONTEND_OK" -eq 1 ]] && echo 通过 || echo 未确认)"
    if [[ "$LOCAL_API_OK" -eq 1 ]]; then
        if [[ "$EXTERNAL_OK" -eq 1 ]]; then
            printf '  公网 HTTPS   : 通过\n'
        else
            printf '  公网 HTTPS   : 未通过（%s）\n' "${FAILED_DOMAINS[*]:-待确认}"
        fi
    else
        printf '  公网 HTTPS   : 未执行\n'
    fi
    printf '\n  常用命令：\n'
    printf '    cd %s && docker compose ps\n' "$INSTALL_DIR"
    printf '    cd %s && docker compose logs -f --tail=100\n' "$INSTALL_DIR"
    printf '    重新运行同一安装命令即可检测并升级/修复（幂等）。\n'
    if [[ "$EXISTING" -eq 0 ]]; then
        if [[ -f "$INITIAL_PASSWORD_FILE" ]]; then
            printf '\n  %s首次登录：用户名 admin；初始随机密码已写入 %s（0600，仅 root 可读）。%s\n' "$C_YELLOW" "$INITIAL_PASSWORD_FILE" "$C_RESET"
            printf '  查看密码：sudo cat %s 。登录后请立即修改密码，并删除该文件。\n' "$INITIAL_PASSWORD_FILE"
        else
            printf '\n  %s首次登录：默认管理员 admin / admin，登录后请立即修改密码。%s\n' "$C_YELLOW" "$C_RESET"
        fi
        printf '  之后在后台确认 Agent 接入地址为 %s:443，再为被监控机生成安装命令。\n' "$DOMAIN"
    fi
    printf '\n'
}

show_status() {
    if [[ "$EXISTING" -ne 1 ]]; then
        printf '未发现由本脚本管理的安装：%s\n' "$INSTALL_DIR"
        return 0
    fi
    printf '托管目录   : %s\n' "$INSTALL_DIR"
    printf '主域名     : %s\n' "${SAVED_PRIMARY_DOMAIN:-从 Caddyfile 读取}"
    printf '附加域名   : %s\n' "${SAVED_ORIGIN_DOMAIN:-（无）}"
    printf '已部署镜像 : %s\n' "${DEPLOYED_IMAGE:-未知}"
    printf '托管起始   : %s\n' "${MANAGED_SINCE:-未知}"
    printf '最后应用   : %s\n' "${LAST_APPLIED_AT:-未知}"
    printf '安装脚本   : %s\n' "${INSTALLER_VERSION:-未知}"
    if [[ "$DOCKER_RUNNING" -eq 1 && -f "$COMPOSE_FILE" ]]; then
        printf '\n容器状态：\n'
        compose ps 2>&1 || true
    else
        printf 'Docker 未运行或缺少 Compose 文件，无法列出容器。\n'
    fi
    local code
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:8008/api/v1/setting" 2>/dev/null || true)"
    printf '本机 API HTTP 状态：%s\n' "${code:-未响应}"
}

main() {
    parse_args "$@"
    if [[ "$EUID" -ne 0 ]]; then
        die "请以 root 身份运行（例如：sudo bash $0）。"
    fi

    INSTALL_DIR="${DIR_ARG:-${NEZHA_INSTALL_DIR:-$DEFAULT_INSTALL_DIR}}"
    while [[ "$INSTALL_DIR" != "/" && "$INSTALL_DIR" == */ ]]; do
        INSTALL_DIR="${INSTALL_DIR%/}"
    done
    is_valid_dir "$INSTALL_DIR" || die "安装目录不合法（需为绝对路径，仅含字母数字 . _ - /，且不含空格或 ..）：$INSTALL_DIR"

    STATE_FILE="$INSTALL_DIR/.install-state"
    COMPOSE_FILE="$INSTALL_DIR/compose.yaml"
    CADDYFILE="$INSTALL_DIR/Caddyfile"
    INITIAL_PASSWORD_FILE="$INSTALL_DIR/.initial-admin-password"
    BACKUP_DIR="$INSTALL_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ)"

    detect_environment
    if [[ "$STATUS_ONLY" -eq 1 ]]; then
        show_status
        exit 0
    fi

    resolve_inputs
    EXPECTED_COMPOSE="$(render_compose)"
    EXPECTED_CADDY="$(render_caddyfile)"
    compute_converged
    print_plan

    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '%s[预演]%s --dry-run：以上仅为计划和系统只读探测，未写入文件、未安装软件、未改动容器。\n' "$C_CYAN" "$C_RESET"
        exit 0
    fi

    confirm_execution
    enable_logging
    log "安装日志：$LOG_FILE"

    ensure_docker_environment
    refresh_docker_state

    if [[ "$EXISTING" -eq 1 ]]; then
        compute_converged
        if [[ "$CONVERGED" -eq 1 ]]; then
            MODE_LABEL="已收敛（幂等复查）"
            stage "4/8 无需变更"
            ok "配置、镜像 tag、运行容器与本机 API 均已收敛，跳过写入与备份"
            verify_stack
            if [[ "$LOCAL_API_OK" -ne 1 ]]; then
                print_report "验证失败"
                exit 1
            fi
            if [[ "$EXTERNAL_OK" -eq 1 ]]; then
                print_report "部署完成"
                exit 0
            fi
            print_report "已部署，公网验证待确认"
            exit 2
        fi
    fi

    prepare_staging
    if [[ "$EXISTING" -eq 0 ]]; then
        deploy_fresh
    else
        deploy_existing
    fi
    verify_stack
    if [[ "$LOCAL_API_OK" -ne 1 ]]; then
        warn "本机验证失败；容器保持运行，日志：$LOG_FILE"
        print_report "验证失败"
        exit 1
    fi
    if [[ "$EXTERNAL_OK" -eq 1 ]]; then
        print_report "部署完成"
        exit 0
    fi
    print_report "已部署，公网验证待确认"
    exit 2
}

main "$@"
