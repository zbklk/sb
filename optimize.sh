#!/bin/sh
# VPS Network Optimizer
# Conservative, adaptive Linux network tuning for common VPS workloads.
# Supports Debian/Ubuntu, RHEL-compatible, Fedora, Alpine and Arch Linux.
# POSIX sh compatible: dash / ash / bash.

set -u
umask 022

SCRIPT_VERSION="2.1.1"
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

CONFIG_FILE="/etc/sysctl.d/99-zz-vps-optimize.conf"
LEGACY_CONFIG="/etc/sysctl.d/99-bbr-optimize.conf"
LIMITS_FILE="/etc/security/limits.d/99-vps-optimize.conf"
SYSTEMD_SYSTEM_LIMITS="/etc/systemd/system.conf.d/99-vps-optimize.conf"
SYSTEMD_USER_LIMITS="/etc/systemd/user.conf.d/99-vps-optimize.conf"
PROFILE_FILE="/etc/profile.d/99-vps-optimize.sh"
STATE_DIR="/var/lib/vps-optimize"
BACKUP_DIR="$STATE_DIR/backups"
LOCK_DIR="$STATE_DIR/lock"

ACTION="apply"
PROFILE="auto"
BANDWIDTH_MBPS=""
RTT_MS=""
BUFFER_OVERRIDE_MIB=""
DRY_RUN="0"
NO_LIMITS="0"
FQ_IFACE=""
KERNEL_MISMATCH="0"
LOCK_HELD="0"

GREEN="$(printf '\033[32m')"
YELLOW="$(printf '\033[33m')"
RED="$(printf '\033[31m')"
RESET="$(printf '\033[0m')"

info() { printf "%s[INFO]%s %s\n" "$GREEN" "$RESET" "$*"; }
warn() { printf "%s[WARN]%s %s\n" "$YELLOW" "$RESET" "$*"; }
error() { printf "%s[ERROR]%s %s\n" "$RED" "$RESET" "$*" >&2; }

usage() {
    cat <<'USAGE'
VPS Network Optimizer 2.1.1

用法：
  sh optimize.sh [选项]

常用方式：
  sh optimize.sh
      自动识别内存和 CPU，使用适合大多数 VPS 的平衡配置。

  sh optimize.sh --bandwidth 1000 --rtt 180
      根据 iperf3 单流带宽（Mbps）和实际 RTT（ms）计算 TCP 缓冲区。

  sh optimize.sh --profile small
      强制使用小内存配置。

选项：
  --profile auto|small|balanced|performance
  --bandwidth N       iperf3 单流有效带宽，单位 Mbps
  --rtt N             实际使用路径的往返延迟，单位 ms
  --buffer-mib N      手动指定最大 socket/TCP 缓冲区，4-256 MiB（仍受安全上限约束）
  --no-limits         不修改文件句柄限制
  --fq-interface IFACE  显式切换指定网卡的默认 pfifo_fast 为 FQ（仅运行时）
  --version           显示版本
  --dry-run           仅显示将采用的配置，不写入系统
  --status            显示当前状态
  --verify            核对持久化配置、运行时 sysctl 与 qdisc 状态
  --restore           恢复最近一次运行前的配置
  -h, --help          显示帮助

说明：
  --bandwidth 和 --rtt 必须同时使用。
  不提供 RTT 时使用 profile 基线，不会假设固定 RTT。
  默认路径不会设置 HTB 整形、initcwnd/initrwnd 或 netdev budget。
  本脚本不会更换内核或自动重启，也不会强制修改容器宿主机参数。
  --fq-interface 默认关闭，只接受未自定义的单一 pfifo_fast 根队列；
  不覆盖 MQ/CAKE/HTB 等队列。切换仅运行时有效，可能短暂丢包，建议保留 VNC。
  --restore 尝试恢复本次显式切换前的队列类型，不覆盖后续其他自定义队列。
USAGE
}

is_uint() {
    case "${1:-}" in
        ""|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --profile)
                [ "$#" -ge 2 ] || { error "--profile 缺少参数"; exit 2; }
                PROFILE="$2"
                shift 2
                ;;
            --bandwidth)
                [ "$#" -ge 2 ] || { error "--bandwidth 缺少参数"; exit 2; }
                BANDWIDTH_MBPS="$2"
                shift 2
                ;;
            --rtt)
                [ "$#" -ge 2 ] || { error "--rtt 缺少参数"; exit 2; }
                RTT_MS="$2"
                shift 2
                ;;
            --buffer-mib)
                [ "$#" -ge 2 ] || { error "--buffer-mib 缺少参数"; exit 2; }
                BUFFER_OVERRIDE_MIB="$2"
                shift 2
                ;;
            --fq-interface)
                [ "$#" -ge 2 ] || { error "--fq-interface 缺少网卡名"; exit 2; }
                FQ_IFACE="$2"
                case "$FQ_IFACE" in ""|lo|-*|*[!a-zA-Z0-9_.-]*) error "无效网卡名"; exit 2 ;; esac
                shift 2
                ;;
            --version)
                printf "%s\n" "$SCRIPT_VERSION"
                exit 0
                ;;
            --no-limits)
                NO_LIMITS="1"
                shift
                ;;
            --dry-run)
                DRY_RUN="1"
                shift
                ;;
            --status)
                ACTION="status"
                shift
                ;;
            --verify)
                ACTION="verify"
                shift
                ;;
            --restore)
                ACTION="restore"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                error "未知参数：$1"
                usage
                exit 2
                ;;
        esac
    done

    if [ -n "$FQ_IFACE" ] && [ "$ACTION" != "apply" ]; then
        error "--fq-interface 仅用于 apply 或 dry-run。"
        exit 2
    fi

    case "$PROFILE" in
        auto|small|balanced|performance) : ;;
        *) error "无效 profile：$PROFILE"; exit 2 ;;
    esac

    if [ -n "$BANDWIDTH_MBPS" ] || [ -n "$RTT_MS" ]; then
        if [ -z "$BANDWIDTH_MBPS" ] || [ -z "$RTT_MS" ]; then
            error "--bandwidth 和 --rtt 必须同时使用。"
            exit 2
        fi
        is_uint "$BANDWIDTH_MBPS" || { error "带宽必须是正整数 Mbps。"; exit 2; }
        is_uint "$RTT_MS" || { error "RTT 必须是正整数 ms。"; exit 2; }
        [ "$BANDWIDTH_MBPS" -gt 0 ] || { error "带宽必须大于 0。"; exit 2; }
        [ "$RTT_MS" -gt 0 ] || { error "RTT 必须大于 0。"; exit 2; }
    fi

    if [ -n "$BUFFER_OVERRIDE_MIB" ]; then
        is_uint "$BUFFER_OVERRIDE_MIB" || { error "--buffer-mib 必须是整数。"; exit 2; }
        if [ "$BUFFER_OVERRIDE_MIB" -lt 4 ] || [ "$BUFFER_OVERRIDE_MIB" -gt 256 ]; then
            error "--buffer-mib 范围为 4-256 MiB。"
            exit 2
        fi
    fi
}

release_lock() {
    [ "$LOCK_HELD" = "1" ] || return 0
    rm -f "$LOCK_DIR/pid"
    rmdir "$LOCK_DIR" 2>/dev/null || true
    LOCK_HELD="0"
}

handle_signal() {
    release_lock
    trap - EXIT HUP INT TERM
    exit 130
}

acquire_lock() {
    mkdir -p "$STATE_DIR"
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf "%s\n" "$$" > "$LOCK_DIR/pid"
        LOCK_HELD="1"
        trap 'release_lock' EXIT
        trap 'handle_signal' HUP INT TERM
        return 0
    fi

    holder="$(sed -n '1p' "$LOCK_DIR/pid" 2>/dev/null || true)"
    if is_uint "$holder" && kill -0 "$holder" 2>/dev/null; then
        error "另一个优化任务正在运行（PID $holder）。"
        exit 1
    fi

    # Only remove the two exact lock artifacts after proving that no live holder exists.
    rm -f "$LOCK_DIR/pid"
    if ! rmdir "$LOCK_DIR" 2>/dev/null || ! mkdir "$LOCK_DIR" 2>/dev/null; then
        error "无法获取任务锁：$LOCK_DIR"
        exit 1
    fi
    printf "%s\n" "$$" > "$LOCK_DIR/pid"
    LOCK_HELD="1"
    trap 'release_lock' EXIT
    trap 'handle_signal' HUP INT TERM
}

trim() {
    printf "%s" "$1" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# Compare numeric vectors independent of spaces/tabs emitted by sysctl.
normalize_sysctl_value() {
    printf '%s\n' "$1" | awk '{$1=$1; print}'
}

check_kernel_modules() {
    KERNEL_MISMATCH="0"
    running_release="$(uname -r)"
    [ -d "/lib/modules/$running_release" ] && return 0
    [ "$IS_CONTAINER" = "0" ] || return 0

    other_releases=""
    same_flavor="0"
    for module_dir in /lib/modules/*; do
        [ -d "$module_dir" ] || continue
        module_release="${module_dir##*/}"
        other_releases="${other_releases:+$other_releases }$module_release"
        if [ "${module_release##*-}" = "${running_release##*-}" ]; then
            same_flavor="1"
        fi
    done
    if [ -n "$other_releases" ]; then
        warn "运行内核：$running_release；磁盘模块目录：$other_releases"
        warn "未找到当前内核的模块目录，可能是内核更新后未重启。"
        warn "请确认 /boot 内核、initramfs 和引导配置，再安排系统重启；本脚本不会自动重启。"
        if [ "$OS_FAMILY" = "alpine" ] && [ "$same_flavor" = "1" ]; then
            KERNEL_MISMATCH="1"
        fi
    else
        warn "未找到当前内核的模块目录；可能为内置模块、精简系统或缺少模块。"
    fi
    return 0
}

alpine_module_configured() {
    wanted_module="$1"
    for module_conf in /etc/modules /etc/modules-load.d/*.conf; do
        [ -f "$module_conf" ] || continue
        if awk -v mod="$wanted_module" '
            { sub(/#.*/, ""); if ($1 == mod) found=1 }
            END { exit !found }
        ' "$module_conf"; then
            return 0
        fi
    done
    return 1
}

check_alpine_module_persistence() {
    [ "$OS_FAMILY" = "alpine" ] && [ "$INIT_SYSTEM" = "openrc" ] || return 0
    [ "$IS_CONTAINER" = "0" ] || return 0
    module_boot="0"
    if command -v rc-update >/dev/null 2>&1; then
        for module_runlevel in sysinit boot; do
            if rc-update show "$module_runlevel" 2>/dev/null | awk '{print $1}' | grep -qx modules; then
                module_boot="1"
            fi
        done
    fi
    for check_module in tcp_bbr sch_fq sch_fq_codel; do
        case "$check_module" in
            tcp_bbr) [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)" = bbr ] || continue ;;
            sch_fq) [ "$(sysctl -n net.core.default_qdisc 2>/dev/null || true)" = fq ] || continue ;;
            sch_fq_codel) [ "$(sysctl -n net.core.default_qdisc 2>/dev/null || true)" = fq_codel ] || continue ;;
        esac
        if [ -d "/sys/module/$check_module" ] && ! grep -q "^$check_module " /proc/modules 2>/dev/null; then
            info "模块 $check_module 可能已内置于内核，无需显式开机加载。"
        elif alpine_module_configured "$check_module" && [ "$module_boot" = "1" ]; then
            info "Alpine 开机模块配置：$check_module 已登记，modules 服务已启用。"
        else
            warn "Alpine：未确认 $check_module 开机显式加载（可能由内核按需加载）。"
            warn "如需持久化，可登记到 /etc/modules 并确认 modules 服务在 boot/sysinit；此处只检测，不自动修改。"
        fi
    done
    return 0
}

detect_os() {
    OS_ID="unknown"
    OS_NAME="Unknown Linux"
    OS_LIKE=""
    OS_FAMILY="unknown"

    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_ID="${ID:-unknown}"
        OS_NAME="${PRETTY_NAME:-${NAME:-Unknown Linux}}"
        OS_LIKE="${ID_LIKE:-}"
    fi

    case "$OS_ID $OS_LIKE" in
        *debian*|*ubuntu*) OS_FAMILY="debian" ;;
        *rhel*|*centos*|*rocky*|*almalinux*|*fedora*) OS_FAMILY="rhel" ;;
        *alpine*) OS_FAMILY="alpine" ;;
        *arch*) OS_FAMILY="arch" ;;
        *) OS_FAMILY="unknown" ;;
    esac
}

detect_init() {
    INIT_SYSTEM="unknown"
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        INIT_SYSTEM="systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        INIT_SYSTEM="openrc"
    fi
}

detect_container() {
    IS_CONTAINER="0"
    CONTAINER_TYPE="none"

    if command -v systemd-detect-virt >/dev/null 2>&1; then
        detected="$(systemd-detect-virt --container 2>/dev/null || true)"
        if [ -n "$detected" ] && [ "$detected" != "none" ]; then
            IS_CONTAINER="1"
            CONTAINER_TYPE="$detected"
            return
        fi
    fi

    if grep -qaE 'docker|lxc|kubepods|containerd|podman|openvz' /proc/1/cgroup 2>/dev/null; then
        IS_CONTAINER="1"
        CONTAINER_TYPE="container"
    elif [ -f /.dockerenv ]; then
        IS_CONTAINER="1"
        CONTAINER_TYPE="docker"
    fi
}

detect_pkg_manager() {
    PKG_MANAGER="none"
    if command -v apt-get >/dev/null 2>&1; then
        PKG_MANAGER="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MANAGER="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MANAGER="yum"
    elif command -v apk >/dev/null 2>&1; then
        PKG_MANAGER="apk"
    elif command -v pacman >/dev/null 2>&1; then
        PKG_MANAGER="pacman"
    fi
}

detect_resources() {
    MEM_KB="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || true)"
    is_uint "$MEM_KB" || MEM_KB=0
    MEM_MB=$((MEM_KB / 1024))

    if command -v getconf >/dev/null 2>&1; then
        CPU_COUNT="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    else
        CPU_COUNT=""
    fi
    if ! is_uint "$CPU_COUNT" || [ "$CPU_COUNT" -lt 1 ]; then
        CPU_COUNT="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || true)"
    fi
    if ! is_uint "$CPU_COUNT" || [ "$CPU_COUNT" -lt 1 ]; then
        CPU_COUNT=1
    fi
}

APT_UPDATED="0"
install_pkg() {
    pkg="$1"
    [ "$DRY_RUN" = "0" ] || return 1

    info "安装依赖 $pkg（$PKG_MANAGER），显示实时进度。"
    pkg_rc=0
    case "$PKG_MANAGER" in
        apt)
            if [ "$APT_UPDATED" = "0" ]; then
                info "更新 apt 软件包索引..."
                if DEBIAN_FRONTEND=noninteractive apt-get update -y; then
                    APT_UPDATED="1"
                else
                    warn "apt 索引更新失败，将尝试使用现有索引。"
                fi
            fi
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$pkg" || pkg_rc=$?
            ;;
        dnf) dnf install -y "$pkg" || pkg_rc=$? ;;
        yum) yum install -y "$pkg" || pkg_rc=$? ;;
        apk) apk add --no-cache "$pkg" || pkg_rc=$? ;;
        pacman) pacman -Sy --noconfirm "$pkg" || pkg_rc=$? ;;
        *) pkg_rc=1 ;;
    esac
    if [ "$pkg_rc" -ne 0 ]; then
        warn "依赖安装失败：$pkg（退出码 $pkg_rc），请检查上方错误和软件源。"
        return "$pkg_rc"
    fi
    info "依赖安装完成：$pkg"
    return 0
}

ensure_tools() {
    if ! command -v sysctl >/dev/null 2>&1; then
        warn "未找到 sysctl，尝试安装。"
        case "$OS_FAMILY" in
            debian|alpine) install_pkg procps || true ;;
            rhel|arch) install_pkg procps-ng || true ;;
            *) install_pkg procps || true ;;
        esac
    fi

    if ! command -v modprobe >/dev/null 2>&1; then
        install_pkg kmod || true
    fi

    if ! command -v ss >/dev/null 2>&1; then
        case "$OS_FAMILY" in
            rhel) install_pkg iproute || true ;;
            *) install_pkg iproute2 || true ;;
        esac
    fi

    if [ -n "$FQ_IFACE" ] && ! command -v tc >/dev/null 2>&1; then
        case "$OS_FAMILY" in
            alpine) install_pkg iproute2-tc || true ;;
            rhel) install_pkg iproute-tc || true ;;
            *) install_pkg iproute2 || true ;;
        esac
    fi

    if ! command -v sysctl >/dev/null 2>&1; then
        error "sysctl 不可用，无法继续。"
        exit 1
    fi
}

kernel_version_ok() {
    major="$(uname -r | cut -d. -f1 | sed 's/[^0-9].*$//')"
    minor="$(uname -r | cut -d. -f2 | sed 's/[^0-9].*$//')"
    is_uint "$major" || major=0
    is_uint "$minor" || minor=0
    [ "$major" -gt 4 ] || { [ "$major" -eq 4 ] && [ "$minor" -ge 9 ]; }
}

detect_bbr() {
    BBR_AVAILABLE="0"
    if [ "$DRY_RUN" = "0" ] && command -v modprobe >/dev/null 2>&1; then
        modprobe tcp_bbr >/dev/null 2>&1 || true
    fi

    if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] && \
       grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        BBR_AVAILABLE="1"
    fi
}

choose_qdisc() {
    QDISC=""
    QDISC_ORIGINAL=""

    if [ "$DRY_RUN" = "1" ]; then
        QDISC="fq"
        return
    fi

    QDISC_ORIGINAL="$(sysctl -n net.core.default_qdisc 2>/dev/null || true)"

    if command -v modprobe >/dev/null 2>&1; then
        modprobe sch_fq >/dev/null 2>&1 || true
    fi
    if sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1; then
        QDISC="fq"
        return
    fi

    if command -v modprobe >/dev/null 2>&1; then
        modprobe sch_fq_codel >/dev/null 2>&1 || true
    fi
    if sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1; then
        QDISC="fq_codel"
        warn "内核不支持 fq，已回退到 fq_codel。"
        return
    fi

    if [ -n "$QDISC_ORIGINAL" ]; then
        sysctl -w "net.core.default_qdisc=$QDISC_ORIGINAL" >/dev/null 2>&1 || true
    fi

    warn "无法修改默认 qdisc；可能受容器权限或内核限制。"
}

select_profile() {
    EFFECTIVE_PROFILE="$PROFILE"
    if [ "$PROFILE" = "auto" ]; then
        if [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -lt 768 ]; then
            EFFECTIVE_PROFILE="small"
        elif [ "$MEM_MB" -ge 4096 ] && [ "$CPU_COUNT" -ge 4 ]; then
            EFFECTIVE_PROFILE="performance"
        else
            EFFECTIVE_PROFILE="balanced"
        fi
    fi

    case "$EFFECTIVE_PROFILE" in
        small)
            BASE_BUFFER_MIB=16
            PROFILE_BUFFER_CAP_MIB=32
            SOMAXCONN=4096
            SYN_BACKLOG=4096
            NETDEV_BACKLOG=4096
            FILE_MAX=262144
            NOFILE_LIMIT=131072
            TCP_WMEM_DEFAULT=32768
            ;;
        balanced)
            BASE_BUFFER_MIB=32
            PROFILE_BUFFER_CAP_MIB=64
            SOMAXCONN=8192
            SYN_BACKLOG=8192
            if [ "$CPU_COUNT" -ge 2 ]; then NETDEV_BACKLOG=16384; else NETDEV_BACKLOG=8192; fi
            FILE_MAX=524288
            NOFILE_LIMIT=262144
            TCP_WMEM_DEFAULT=65536
            ;;
        performance)
            BASE_BUFFER_MIB=64
            PROFILE_BUFFER_CAP_MIB=128
            SOMAXCONN=16384
            SYN_BACKLOG=16384
            if [ "$CPU_COUNT" -ge 4 ]; then NETDEV_BACKLOG=32768; else NETDEV_BACKLOG=16384; fi
            FILE_MAX=1048576
            NOFILE_LIMIT=524288
            TCP_WMEM_DEFAULT=65536
            ;;
    esac

    # Memory safety cap. This limits the maximum per-socket ceiling, not an immediate allocation.
    if [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -le 512 ]; then
        MEMORY_BUFFER_CAP_MIB=16
    elif [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -le 1024 ]; then
        MEMORY_BUFFER_CAP_MIB=32
    elif [ "$MEM_MB" -gt 0 ] && [ "$MEM_MB" -le 2048 ]; then
        MEMORY_BUFFER_CAP_MIB=64
    else
        MEMORY_BUFFER_CAP_MIB=128
    fi

    BUFFER_CAP_MIB="$PROFILE_BUFFER_CAP_MIB"
    if [ "$MEMORY_BUFFER_CAP_MIB" -lt "$BUFFER_CAP_MIB" ]; then
        BUFFER_CAP_MIB="$MEMORY_BUFFER_CAP_MIB"
    fi
}

next_buffer_tier() {
    requested="$1"
    for tier in 4 8 16 32 64 128 256; do
        if [ "$requested" -le "$tier" ]; then
            printf "%s" "$tier"
            return
        fi
    done
    printf "256"
}

calculate_buffer() {
    BUFFER_SOURCE="profile default"
    BUFFER_MIB="$BASE_BUFFER_MIB"
    REQUIRED_BUFFER_MIB=""

    if [ -n "$BANDWIDTH_MBPS" ] && [ -n "$RTT_MS" ]; then
        # BDP bytes = Mbps * ms * 125. Use 2x BDP as a practical ceiling target.
        REQUIRED_BUFFER_MIB="$(awk -v bw="$BANDWIDTH_MBPS" -v rtt="$RTT_MS" 'BEGIN {
            bytes = bw * rtt * 250;
            mib = int((bytes + 1048575) / 1048576);
            if (mib < 4) mib = 4;
            printf "%d", mib;
        }')"
        BUFFER_MIB="$(next_buffer_tier "$REQUIRED_BUFFER_MIB")"
        if [ "$BUFFER_MIB" -lt "$BASE_BUFFER_MIB" ]; then
            BUFFER_MIB="$BASE_BUFFER_MIB"
        fi
        BUFFER_SOURCE="bandwidth/RTT calculation"
    fi

    if [ -n "$BUFFER_OVERRIDE_MIB" ]; then
        BUFFER_MIB="$BUFFER_OVERRIDE_MIB"
        BUFFER_SOURCE="manual override"
    fi

    if [ "$BUFFER_MIB" -gt "$BUFFER_CAP_MIB" ]; then
        warn "请求值 ${BUFFER_MIB} MiB 超过当前内存/配置档位的安全上限 ${BUFFER_CAP_MIB} MiB，已限制。"
        BUFFER_MIB="$BUFFER_CAP_MIB"
    fi

    BUFFER_BYTES=$((BUFFER_MIB * 1024 * 1024))
}

sysctl_exists() {
    key_path="$(printf "%s" "$1" | tr '.' '/')"
    [ -e "/proc/sys/$key_path" ]
}

emit_sysctl() {
    key="$1"
    value="$2"
    file="$3"
    if sysctl_exists "$key"; then
        printf "%s = %s\n" "$key" "$value" >> "$file"
    else
        warn "内核不存在参数，跳过：$key"
    fi
}

backup_one() {
    path="$1"
    rel="${path#/}"
    if [ -e "$path" ]; then
        mkdir -p "$RUN_BACKUP/$(dirname "$rel")" || { error "无法创建备份目录。"; exit 1; }
        cp -p "$path" "$RUN_BACKUP/$rel" || { error "无法备份：$path"; exit 1; }
        printf "%s|present\n" "$path" >> "$RUN_BACKUP/manifest"
    else
        printf "%s|absent\n" "$path" >> "$RUN_BACKUP/manifest"
    fi
}

snapshot_runtime_sysctls() {
    : > "$RUN_BACKUP/runtime-sysctl"
    for key in \
        net.core.default_qdisc \
        net.ipv4.tcp_congestion_control \
        net.ipv4.tcp_fastopen \
        net.ipv4.tcp_slow_start_after_idle \
        net.ipv4.tcp_mtu_probing \
        net.ipv4.tcp_syncookies \
        net.ipv4.tcp_window_scaling \
        net.ipv4.tcp_moderate_rcvbuf \
        net.ipv4.tcp_keepalive_time \
        net.ipv4.tcp_keepalive_intvl \
        net.ipv4.tcp_keepalive_probes \
        net.core.somaxconn \
        net.core.netdev_max_backlog \
        net.ipv4.tcp_max_syn_backlog \
        net.ipv4.ip_local_port_range \
        net.core.rmem_max \
        net.core.wmem_max \
        net.ipv4.tcp_rmem \
        net.ipv4.tcp_wmem \
        fs.file-max; do
        if sysctl_exists "$key"; then
            value="$(sysctl -n "$key" 2>/dev/null || true)"
            [ -n "$value" ] && printf "%s|%s\n" "$key" "$value" >> "$RUN_BACKUP/runtime-sysctl"
        fi
    done
}

# Only one classless default root is eligible. Ignore volatile refcnt.
single_qdisc_signature() {
    qdisc_dump="$(tc qdisc show dev "$1" 2>/dev/null)" || return 1
    printf '%s\n' "$qdisc_dump" | awk '
        NF {
            count++
            if ($1 != "qdisc" || $4 != "root") invalid=1
            for (i=1; i<=NF; i++) {
                if ($i == "refcnt") {i++; continue}
                printf "%s%s", sep, $i
                sep=" "
            }
        }
        END { if (count != 1 || invalid) exit 1; print "" }
    '
}

plain_pfifo_signature() {
    [ "$1" = "qdisc pfifo_fast 0: root bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1" ]
}

preflight_fq_interface() {
    [ -n "$FQ_IFACE" ] || return 0
    if [ "$IS_CONTAINER" != "0" ] || [ ! -d "/sys/class/net/$FQ_IFACE" ]; then
        error "指定网卡不存在，或处于容器中：$FQ_IFACE"
        return 1
    fi
    if ! command -v tc >/dev/null 2>&1; then
        error "tc 不可用，无法安全检查网卡。"
        return 1
    fi
    FQ_BEFORE="$(single_qdisc_signature "$FQ_IFACE")" || {
        error "$FQ_IFACE 队列不可识别或包含多个队列，拒绝覆盖。"
        return 1
    }
    case "$FQ_BEFORE" in
        "qdisc fq "*)
            info "$FQ_IFACE 已使用 FQ，保留原有队列及参数。"
            return 0
            ;;
    esac
    if ! plain_pfifo_signature "$FQ_BEFORE"; then
        error "$FQ_IFACE 非未自定义的默认 pfifo_fast 队列，拒绝覆盖：$FQ_BEFORE"
        return 1
    fi
    info "$FQ_IFACE 当前为默认 pfifo_fast，可选运行时切换为 FQ。"
    return 0
}

apply_interface_fq() {
    [ -n "$FQ_IFACE" ] || return 0
    case "$FQ_BEFORE" in "qdisc fq "*) return 0 ;; esac
    if [ "$QDISC" != "fq" ]; then
        error "FQ 默认算法未成功启用，不修改实际网卡队列。"
        return 1
    fi
    fq_current="$(single_qdisc_signature "$FQ_IFACE")" || return 1
    if [ "$fq_current" != "$FQ_BEFORE" ]; then
        error "网卡队列在预检后发生变化，拒绝覆盖。"
        return 1
    fi
    printf '%s|%s\n' "$FQ_IFACE" "$FQ_BEFORE" > "$RUN_BACKUP/interface-fq-before" || return 1
    warn "即将切换 $FQ_IFACE 的实时队列，可能短暂丢包；不会创建开机切换任务。"
    if ! tc qdisc replace dev "$FQ_IFACE" root handle 1f01: fq; then
        error "实际网卡 FQ 切换失败，请检查 tc 输出。"
        return 1
    fi
    fq_after="$(single_qdisc_signature "$FQ_IFACE")" || return 1
    case "$fq_after" in
        "qdisc fq 1f01: root"|"qdisc fq 1f01: root "*) ;;
        *) error "未能确认实际 FQ 队列，保留快照供人工检查。"; return 1 ;;
    esac
    printf '%s\n' "$fq_after" > "$RUN_BACKUP/interface-fq-after" || return 1
    info "已切换 $FQ_IFACE 实际 root qdisc 为 FQ（仅运行时，支持受限回滚）。"
    return 0
}

restore_interface_fq() {
    [ -f "$latest/interface-fq-before" ] || return 0
    IFS='|' read -r restore_iface restore_before < "$latest/interface-fq-before" || return 1
    case "$restore_iface" in ""|lo|-*|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
    plain_pfifo_signature "$restore_before" || return 1
    restore_current="$(single_qdisc_signature "$restore_iface")" || return 1
    if [ "$restore_current" = "$restore_before" ]; then
        info "$restore_iface 已恢复原默认队列。"
        return 0
    fi
    restore_after="$(cat "$latest/interface-fq-after" 2>/dev/null || true)"
    case "$restore_after" in
        "qdisc fq 1f01: root"|"qdisc fq 1f01: root "*) ;;
        *) warn "缺少完整 FQ 切换记录，不自动修改 $restore_iface。"; return 1 ;;
    esac
    if [ "$restore_current" != "$restore_after" ]; then
        warn "$restore_iface 队列已被外部改变，不自动覆盖。"
        return 1
    fi
    if ! tc qdisc replace dev "$restore_iface" root pfifo_fast; then
        warn "$restore_iface 原队列类型恢复失败。"
        return 1
    fi
    restore_result="$(single_qdisc_signature "$restore_iface")" || return 1
    case "$restore_result" in
        "qdisc pfifo_fast "*" root bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1")
            info "$restore_iface 已恢复 pfifo_fast 默认队列类型（handle 可能不同）。"
            return 0 ;;
    esac
    return 1
}

qdisc_root_line() {
    tc qdisc show dev "$1" 2>/dev/null | awk '
        $1 == "qdisc" {
            for (i = 1; i <= NF; i++) {
                if ($i == "root") { print; exit }
            }
        }'
}

snapshot_runtime_qdiscs() {
    output="$1"
    : > "$output"
    command -v tc >/dev/null 2>&1 || return 0

    for iface_path in /sys/class/net/*; do
        [ -e "$iface_path" ] || continue
        iface="${iface_path##*/}"
        qline="$(qdisc_root_line "$iface")"
        printf "%s|%s\n" "$iface" "$qline" >> "$output"
    done
}

snapshot_persistence_state() {
    : > "$RUN_BACKUP/persistence-state"
    if [ "$INIT_SYSTEM" = "openrc" ] && command -v rc-update >/dev/null 2>&1; then
        for service in sysctl procps; do
            if rc-update show boot 2>/dev/null | awk '{print $1}' | grep -qx "$service"; then
                printf "%s|enabled\n" "$service" >> "$RUN_BACKUP/persistence-state"
            else
                printf "%s|disabled\n" "$service" >> "$RUN_BACKUP/persistence-state"
            fi
        done
    fi
}

guard_active_qdiscs() {
    before="$1"
    after="${RUN_BACKUP:-$STATE_DIR}/qdisc-after.$$"
    snapshot_runtime_qdiscs "$after"
    if ! command -v cmp >/dev/null 2>&1; then
        warn "cmp 不可用，无法核对调优前后的活动 root qdisc。"
    elif ! cmp -s "$before" "$after"; then
        warn "检测到调优期间活动 root qdisc 发生变化。本脚本未主动覆盖它，请用 --status 检查。"
        cp "$after" "$RUN_BACKUP/qdisc-after" 2>/dev/null || true
    else
        info "qdisc guard：活动 root qdisc 未被覆盖。"
    fi
    rm -f "$after"
}

create_backup() {
    timestamp="$(date +%Y%m%d-%H%M%S)"
    RUN_BACKUP="$BACKUP_DIR/${timestamp}-$$"
    mkdir -p "$RUN_BACKUP" || { error "无法创建快照：$RUN_BACKUP"; exit 1; }
    : > "$RUN_BACKUP/manifest"

    backup_one "$CONFIG_FILE"
    backup_one "$LEGACY_CONFIG"
    backup_one "/etc/sysctl.conf"
    backup_one "$LIMITS_FILE"
    backup_one "$SYSTEMD_SYSTEM_LIMITS"
    backup_one "$SYSTEMD_USER_LIMITS"
    backup_one "$PROFILE_FILE"
    snapshot_runtime_sysctls
    snapshot_runtime_qdiscs "$RUN_BACKUP/runtime-qdisc"
    snapshot_persistence_state

    printf "%s\n" "$SCRIPT_VERSION" > "$RUN_BACKUP/version"
    {
        echo "created=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "pid=$$"
        echo "profile=$EFFECTIVE_PROFILE"
        echo "buffer_mib=$BUFFER_MIB"
        echo "buffer_source=$BUFFER_SOURCE"
    } > "$RUN_BACKUP/metadata"
    info "已备份原配置和运行时参数：$RUN_BACKUP"
}

remove_marked_block() {
    file="$1"
    begin="$2"
    end="$3"
    [ -f "$file" ] || return 0

    tmp="$(mktemp "${TMPDIR:-/tmp}/vps-optimize.XXXXXX")" || return 1
    if ! sed "/$begin/,/$end/d" "$file" > "$tmp" 2>/dev/null || ! cat "$tmp" > "$file"; then
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
}

prepare_legacy_cleanup() {
    # Remove the legacy duplicate block created by the previous script.
    remove_marked_block "/etc/sysctl.conf" "# BEGIN CHATGPT_BBR_OPTIMIZE" "# END CHATGPT_BBR_OPTIMIZE" || true
    remove_marked_block "/etc/sysctl.conf" "# BEGIN VPS_NETWORK_OPTIMIZE" "# END VPS_NETWORK_OPTIMIZE" || true

    # A later, adaptive config replaces this fixed legacy file.
    rm -f "$LEGACY_CONFIG"
}

write_sysctl_config() {
    mkdir -p /etc/sysctl.d
    tmp="$(mktemp /etc/sysctl.d/.99-zz-vps-optimize.XXXXXX)" || {
        error "无法创建临时 sysctl 配置。"
        exit 1
    }
    : > "$tmp"

    {
        echo "# VPS Network Optimizer $SCRIPT_VERSION"
        echo "# Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "# OS: $OS_NAME"
        echo "# Profile: $EFFECTIVE_PROFILE"
        echo "# RAM: ${MEM_MB} MiB; CPU: $CPU_COUNT"
        echo "# Buffer: ${BUFFER_MIB} MiB ($BUFFER_SOURCE)"
        if [ -n "$BANDWIDTH_MBPS" ]; then
            echo "# Input: ${BANDWIDTH_MBPS} Mbps, RTT ${RTT_MS} ms, raw target ${REQUIRED_BUFFER_MIB} MiB"
        fi
        echo
    } >> "$tmp"

    if [ -n "$QDISC" ]; then
        emit_sysctl "net.core.default_qdisc" "$QDISC" "$tmp"
    fi
    if [ "$BBR_AVAILABLE" = "1" ]; then
        emit_sysctl "net.ipv4.tcp_congestion_control" "bbr" "$tmp"
    fi

    {
        echo
        echo "# TCP features"
    } >> "$tmp"
    emit_sysctl "net.ipv4.tcp_fastopen" "3" "$tmp"
    emit_sysctl "net.ipv4.tcp_slow_start_after_idle" "0" "$tmp"
    emit_sysctl "net.ipv4.tcp_mtu_probing" "1" "$tmp"
    emit_sysctl "net.ipv4.tcp_syncookies" "1" "$tmp"
    emit_sysctl "net.ipv4.tcp_window_scaling" "1" "$tmp"
    emit_sysctl "net.ipv4.tcp_moderate_rcvbuf" "1" "$tmp"

    {
        echo
        echo "# Keepalive probes (connection lifecycle timeouts remain kernel defaults)"
    } >> "$tmp"
    emit_sysctl "net.ipv4.tcp_keepalive_time" "600" "$tmp"
    emit_sysctl "net.ipv4.tcp_keepalive_intvl" "30" "$tmp"
    emit_sysctl "net.ipv4.tcp_keepalive_probes" "5" "$tmp"

    {
        echo
        echo "# Connection queues: deliberately bounded for common VPS sizes"
    } >> "$tmp"
    emit_sysctl "net.core.somaxconn" "$SOMAXCONN" "$tmp"
    emit_sysctl "net.core.netdev_max_backlog" "$NETDEV_BACKLOG" "$tmp"
    emit_sysctl "net.ipv4.tcp_max_syn_backlog" "$SYN_BACKLOG" "$tmp"
    emit_sysctl "net.ipv4.ip_local_port_range" "10240 65535" "$tmp"

    {
        echo
        echo "# Socket/TCP buffer ceilings; TCP receive auto-tuning remains enabled"
    } >> "$tmp"
    emit_sysctl "net.core.rmem_max" "$BUFFER_BYTES" "$tmp"
    emit_sysctl "net.core.wmem_max" "$BUFFER_BYTES" "$tmp"
    emit_sysctl "net.ipv4.tcp_rmem" "4096 131072 $BUFFER_BYTES" "$tmp"
    emit_sysctl "net.ipv4.tcp_wmem" "4096 $TCP_WMEM_DEFAULT $BUFFER_BYTES" "$tmp"

    {
        echo
        echo "# File handle ceiling"
    } >> "$tmp"
    emit_sysctl "fs.file-max" "$FILE_MAX" "$tmp"

    chmod 0644 "$tmp"
    mv -f "$tmp" "$CONFIG_FILE" || { error "无法写入：$CONFIG_FILE"; rm -f "$tmp"; exit 1; }
    info "已写入：$CONFIG_FILE"
}

write_openrc_fallback() {
    case "$OS_FAMILY:$INIT_SYSTEM" in
        alpine:*|*:openrc|unknown:*)
            [ -f /etc/sysctl.conf ] || : > /etc/sysctl.conf
            {
                echo
                echo "# BEGIN VPS_NETWORK_OPTIMIZE"
                cat "$CONFIG_FILE"
                echo "# END VPS_NETWORK_OPTIMIZE"
            } >> /etc/sysctl.conf
            info "已同步到 /etc/sysctl.conf，确保 OpenRC/精简系统重启后加载。"
            ;;
    esac
}

apply_sysctl_file() {
    file="$1"
    FAILED_KEYS=0

    while IFS= read -r raw || [ -n "$raw" ]; do
        line="$(printf "%s" "$raw" | sed 's/#.*$//')"
        case "$line" in
            *"="*)
                key="$(trim "$(printf "%s" "$line" | cut -d= -f1)")"
                value="$(trim "$(printf "%s" "$line" | sed 's/^[^=]*=//')")"
                [ -n "$key" ] || continue
                [ -n "$value" ] || continue
                if ! sysctl -w "$key=$value" >/dev/null 2>&1; then
                    warn "无法应用：$key（可能受容器或内核权限限制）"
                    FAILED_KEYS=$((FAILED_KEYS + 1))
                fi
                ;;
        esac
    done < "$file"
}

write_limits() {
    [ "$NO_LIMITS" = "0" ] || { info "按要求跳过文件句柄限制。"; return; }

    mkdir -p /etc/security/limits.d
    cat > "$LIMITS_FILE" <<EOF_LIMITS
# VPS Network Optimizer $SCRIPT_VERSION
* soft nofile $NOFILE_LIMIT
* hard nofile $NOFILE_LIMIT
root soft nofile $NOFILE_LIMIT
root hard nofile $NOFILE_LIMIT
EOF_LIMITS
    chmod 0644 "$LIMITS_FILE"

    if [ "$INIT_SYSTEM" = "systemd" ]; then
        mkdir -p /etc/systemd/system.conf.d /etc/systemd/user.conf.d
        cat > "$SYSTEMD_SYSTEM_LIMITS" <<EOF_SYSTEMD
[Manager]
DefaultLimitNOFILE=$NOFILE_LIMIT
EOF_SYSTEMD
        cat > "$SYSTEMD_USER_LIMITS" <<EOF_SYSTEMD_USER
[Manager]
DefaultLimitNOFILE=$NOFILE_LIMIT
EOF_SYSTEMD_USER
        systemctl daemon-reexec >/dev/null 2>&1 || true
    else
        mkdir -p /etc/profile.d
        cat > "$PROFILE_FILE" <<EOF_PROFILE
# Applied to future interactive login shells.
ulimit -n $NOFILE_LIMIT 2>/dev/null || true
EOF_PROFILE
        chmod 0644 "$PROFILE_FILE"
    fi

    info "文件句柄上限设置为：$NOFILE_LIMIT（新登录/服务重启后完全生效）"
}

restart_persistence_service() {
    if [ "$INIT_SYSTEM" = "systemd" ]; then
        systemctl restart systemd-sysctl >/dev/null 2>&1 || true
    elif [ "$INIT_SYSTEM" = "openrc" ]; then
        if command -v rc-update >/dev/null 2>&1; then
            if [ -x /etc/init.d/sysctl ]; then
                rc-update add sysctl boot >/dev/null 2>&1 || true
            elif [ -x /etc/init.d/procps ]; then
                rc-update add procps boot >/dev/null 2>&1 || true
            fi
        fi
    fi
}

show_plan() {
    echo
    echo "================================================="
    echo " VPS Network Optimizer $SCRIPT_VERSION - 配置计划"
    echo "================================================="
    echo "系统             : $OS_NAME"
    echo "内核             : $(uname -r)"
    echo "初始化系统       : $INIT_SYSTEM"
    echo "虚拟化/容器      : $CONTAINER_TYPE"
    echo "内存 / CPU       : ${MEM_MB} MiB / ${CPU_COUNT} vCPU"
    echo "配置档位         : $EFFECTIVE_PROFILE"
    echo "BBR 可用         : $BBR_AVAILABLE"
    echo "队列算法         : ${QDISC:-保持系统当前值}"
    echo "实际网卡 FQ      : ${FQ_IFACE:-不主动修改}（仅运行时）"
    echo "缓冲区上限       : ${BUFFER_MIB} MiB"
    echo "缓冲区来源       : $BUFFER_SOURCE"
    if [ -n "$REQUIRED_BUFFER_MIB" ]; then
        echo "BDP×2 原始需求   : ${REQUIRED_BUFFER_MIB} MiB"
    fi
    echo "somaxconn        : $SOMAXCONN"
    echo "SYN backlog      : $SYN_BACKLOG"
    echo "netdev backlog   : $NETDEV_BACKLOG"
    echo "文件句柄限制     : $NOFILE_LIMIT"
    echo "================================================="
}

show_status() {
    detect_os
    detect_init
    detect_container
    detect_resources

    echo "================================================="
    echo " VPS Network Optimizer - 当前状态"
    echo "================================================="
    echo "系统：$OS_NAME"
    echo "内核：$(uname -r)"
    echo "内存：${MEM_MB} MiB；CPU：${CPU_COUNT}"
    echo "容器：$CONTAINER_TYPE"
    check_kernel_modules
    check_alpine_module_persistence
    echo

    for key in \
        net.ipv4.tcp_available_congestion_control \
        net.ipv4.tcp_congestion_control \
        net.core.default_qdisc \
        net.core.rmem_max \
        net.core.wmem_max \
        net.ipv4.tcp_rmem \
        net.ipv4.tcp_wmem \
        net.core.somaxconn \
        net.core.netdev_max_backlog \
        net.ipv4.tcp_max_syn_backlog \
        fs.file-max; do
        sysctl "$key" 2>/dev/null || true
    done

    echo
    if [ -f "$CONFIG_FILE" ]; then
        echo "配置文件：$CONFIG_FILE"
        grep -E '^# (Profile|Buffer|Input):' "$CONFIG_FILE" 2>/dev/null || true
    else
        echo "未发现本脚本配置文件。"
    fi

    echo
    echo "活动 root qdisc（脚本默认不直接覆盖）："
    if command -v tc >/dev/null 2>&1; then
        for iface_path in /sys/class/net/*; do
            [ -e "$iface_path" ] || continue
            iface="${iface_path##*/}"
            qline="$(qdisc_root_line "$iface")"
            [ -n "$qline" ] && printf "  %s: %s\n" "$iface" "$qline"
        done
    else
        echo "  tc 命令不可用。"
    fi

    echo
    echo "活动 TCP 拥塞控制示例："
    if command -v ss >/dev/null 2>&1; then
        ss -tin 2>/dev/null | grep -m 5 -E 'bbr|cubic|reno' || echo "当前没有可显示的活动 TCP 连接。"
    else
        echo "ss 命令不可用。"
    fi

    find_latest_backup
    if [ -n "$LATEST_BACKUP" ]; then
        echo
        echo "可回滚快照：$LATEST_BACKUP"
    fi
}

find_latest_backup() {
    LATEST_BACKUP=""
    for candidate in "$BACKUP_DIR"/*; do
        [ -f "$candidate/manifest" ] || continue
        [ ! -f "$candidate/restored-at" ] || continue
        LATEST_BACKUP="$candidate"
    done
}

verify_current() {
    detect_os
    detect_init
    detect_container
    detect_resources
    check_kernel_modules
    check_alpine_module_persistence
    VERIFY_FAILURES=0
    VERIFY_WARNINGS=0

    echo "================================================="
    echo " VPS Network Optimizer - 验证"
    echo "================================================="

    if [ ! -f "$CONFIG_FILE" ]; then
        error "未找到配置文件：$CONFIG_FILE"
        return 1
    fi

    while IFS= read -r raw || [ -n "$raw" ]; do
        line="$(printf "%s" "$raw" | sed 's/#.*$//')"
        case "$line" in
            *"="*)
                key="$(trim "$(printf "%s" "$line" | cut -d= -f1)")"
                expected="$(trim "$(printf "%s" "$line" | sed 's/^[^=]*=//')")"
                [ -n "$key" ] || continue
                actual="$(sysctl -n "$key" 2>/dev/null || true)"
                actual="$(normalize_sysctl_value "$actual")"
                expected="$(normalize_sysctl_value "$expected")"
                if [ "$actual" = "$expected" ]; then
                    printf "  [OK]   %s = %s\n" "$key" "$actual"
                else
                    printf "  [FAIL] %s: 期望 '%s'，当前 '%s'\n" "$key" "$expected" "${actual:-<unavailable>}"
                    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
                fi
                ;;
        esac
    done < "$CONFIG_FILE"

    forbidden='net.ipv4.tcp_mem|vm.min_free_kbytes|net.ipv4.tcp_tw_reuse|net.ipv4.tcp_fin_timeout|net.ipv4.tcp_reordering|net.ipv4.tcp_notsent_lowat|net.core.netdev_budget|net.core.netdev_budget_usecs'
    if grep -Eq "^[[:space:]]*($forbidden)[[:space:]]*=" "$CONFIG_FILE"; then
        printf "  [FAIL] 配置文件含默认路径禁止参数\n"
        VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
    else
        printf "  [OK]   未覆盖 tcp_mem/内存阈值/连接生命周期/netdev budget\n"
    fi

    if command -v tc >/dev/null 2>&1; then
        echo
        echo "活动 root qdisc（仅观察）："
        for iface_path in /sys/class/net/*; do
            [ -e "$iface_path" ] || continue
            iface="${iface_path##*/}"
            qline="$(qdisc_root_line "$iface")"
            [ -n "$qline" ] && printf "  %s: %s\n" "$iface" "$qline"
        done
    else
        warn "tc 不可用，无法观察活动 qdisc。"
        VERIFY_WARNINGS=$((VERIFY_WARNINGS + 1))
    fi

    echo
    if [ "$VERIFY_FAILURES" -eq 0 ]; then
        info "验证通过；运行时参数与脚本配置一致（警告 $VERIFY_WARNINGS）。"
        return 0
    fi
    error "验证失败：$VERIFY_FAILURES 项不一致（警告 $VERIFY_WARNINGS）。"
    return 1
}

restore_latest() {
    if [ "$(id -u)" != "0" ]; then
        error "恢复配置需要 root 权限。"
        exit 1
    fi

    acquire_lock
    find_latest_backup
    latest="$LATEST_BACKUP"
    if [ -z "$latest" ]; then
        error "没有找到可恢复的备份。"
        exit 1
    fi

    info "正在恢复：$latest"
    RESTORE_FAILURES=0
    while IFS='|' read -r path state; do
        [ -n "$path" ] || continue
        rel="${path#/}"
        if [ "$state" = "present" ]; then
            if ! mkdir -p "$(dirname "$path")" || ! cp -p "$latest/$rel" "$path"; then
                warn "无法恢复文件：$path"
                RESTORE_FAILURES=$((RESTORE_FAILURES + 1))
            fi
        else
            if ! rm -f "$path"; then
                warn "无法移除调优后新建的文件：$path"
                RESTORE_FAILURES=$((RESTORE_FAILURES + 1))
            fi
        fi
    done < "$latest/manifest"

    if command -v sysctl >/dev/null 2>&1; then
        if sysctl --system >/dev/null 2>&1; then
            :
        else
            [ -f /etc/sysctl.conf ] && sysctl -p /etc/sysctl.conf >/dev/null 2>&1 || true
        fi

        # Restore the exact pre-run runtime values as far as the current environment permits.
        if [ -f "$latest/runtime-sysctl" ]; then
            while IFS='|' read -r key value; do
                [ -n "$key" ] || continue
                if ! sysctl -w "$key=$value" >/dev/null 2>&1; then
                    warn "无法恢复运行时参数：$key"
                    RESTORE_FAILURES=$((RESTORE_FAILURES + 1))
                fi
            done < "$latest/runtime-sysctl"
        fi
    fi

    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl daemon-reexec >/dev/null 2>&1 || true
        systemctl restart systemd-sysctl >/dev/null 2>&1 || true
    fi

    if [ -f "$latest/persistence-state" ] && command -v rc-update >/dev/null 2>&1; then
        while IFS='|' read -r service state; do
            [ -n "$service" ] || continue
            if [ "$state" = "enabled" ]; then
                if ! rc-update add "$service" boot >/dev/null 2>&1; then
                    warn "无法恢复 OpenRC 启动状态：$service"
                    RESTORE_FAILURES=$((RESTORE_FAILURES + 1))
                fi
            else
                if ! rc-update del "$service" boot >/dev/null 2>&1; then
                    warn "无法恢复 OpenRC 启动状态：$service"
                    RESTORE_FAILURES=$((RESTORE_FAILURES + 1))
                fi
            fi
        done < "$latest/persistence-state"
    fi

    if ! restore_interface_fq; then
        warn "实际网卡队列未能安全回滚，请检查快照和 tc qdisc。"
        RESTORE_FAILURES=$((RESTORE_FAILURES + 1))
    fi

    if [ "$RESTORE_FAILURES" -eq 0 ]; then
        date -u +%Y-%m-%dT%H:%M:%SZ > "$latest/restored-at"
    else
        error "恢复未完整完成：$RESTORE_FAILURES 项失败；快照保留为可再次恢复状态。"
        return 1
    fi

    info "恢复完成。已逐项写回运行时参数，包括调优前的默认 qdisc。"
    info "qdisc guard：只回滚本脚本明确记录的可选 FQ 切换，不重建其他自定义队列。"
}

main_apply() {
    info "VPS Network Optimizer $SCRIPT_VERSION：开始检查系统环境。"
    if [ "$DRY_RUN" = "0" ] && [ "$(id -u)" != "0" ]; then
        error "请使用 root 用户运行，例如：sudo sh optimize.sh"
        exit 1
    fi

    if [ "$DRY_RUN" = "0" ]; then
        acquire_lock
    fi

    detect_os
    detect_init
    detect_container
    detect_pkg_manager
    detect_resources
    info "系统：$OS_NAME；内核：$(uname -r)；初始化：$INIT_SYSTEM；内存：$MEM_MB MiB。"
    check_kernel_modules
    if [ "$KERNEL_MISMATCH" = "1" ] && [ "$DRY_RUN" = "0" ]; then
        error "Alpine 当前内核与已安装同类型模块版本不匹配，停止正式优化以保留原配置。重启并确认版本后重试。"
        return 1
    fi

    if [ "$DRY_RUN" = "0" ]; then
        info "检查依赖工具..."
        ensure_tools
    elif ! command -v sysctl >/dev/null 2>&1; then
        warn "dry-run：当前没有 sysctl，仅展示估算配置。"
    fi

    if ! kernel_version_ok; then
        warn "内核低于 4.9，BBR 很可能不可用。"
    fi

    if [ -n "$FQ_IFACE" ]; then
        preflight_fq_interface || return 1
    fi
    detect_bbr
    select_profile
    calculate_buffer

    if [ "$DRY_RUN" = "1" ]; then
        choose_qdisc
        show_plan
        if [ "$IS_CONTAINER" = "1" ]; then
            warn "检测到容器环境；部分 sysctl/BBR 由宿主机控制，实际运行时会逐项尝试并跳过无权限参数。"
        fi
        info "dry-run 完成，未修改系统。"
        return
    fi

    # Backup before probing/applying qdisc so rollback can restore the exact prior runtime state.
    create_backup
    choose_qdisc
    show_plan

    if [ "$IS_CONTAINER" = "1" ]; then
        warn "检测到容器环境；部分 sysctl/BBR 由宿主机控制，脚本会逐项尝试并跳过无权限参数。"
    fi

    prepare_legacy_cleanup
    write_sysctl_config
    write_openrc_fallback
    apply_sysctl_file "$CONFIG_FILE"
    write_limits
    restart_persistence_service
    guard_active_qdiscs "$RUN_BACKUP/runtime-qdisc"
    interface_rc=0
    apply_interface_fq || interface_rc=$?
    check_alpine_module_persistence

    echo
    if [ "$BBR_AVAILABLE" = "1" ]; then
        current_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
        if [ "$current_cc" = "bbr" ]; then
            info "BBR 已启用。"
        else
            warn "检测到 BBR，但当前未成功切换；请检查容器/内核权限。"
        fi
    else
        warn "当前运行内核未检测到可用 BBR，已保留原拥塞控制算法，其余优化仍已应用。"
    fi

    if [ "${FAILED_KEYS:-0}" -gt 0 ]; then
        warn "有 $FAILED_KEYS 个参数无法在当前环境应用。"
    fi

    info "优化完成。建议重启代理服务；无需强制重启 VPS。"
    echo "检查命令：sh $0 --status"
    echo "验证命令：sh $0 --verify"
    echo "回滚命令：sh $0 --restore"
    if [ "$interface_rc" -ne 0 ]; then
        error "常规优化已执行，但请求的实际网卡 FQ 切换未成功完成。"
        return 1
    fi
}

main() {
    parse_args "$@"
    case "$ACTION" in
        status) show_status ;;
        verify) verify_current ;;
        restore) restore_latest ;;
        apply) main_apply ;;
    esac
}

main "$@"
