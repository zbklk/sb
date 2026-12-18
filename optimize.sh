#!/bin/sh
# VPS Network Optimizer. One POSIX shell script for Linux VMs.
# Root is required only for apply and restore. No downloads or service restarts.
set -u
umask 077
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
LC_ALL=C
export LC_ALL
SCRIPT_VERSION="2.2.1"
CONFIG_FILE="/etc/sysctl.d/99-zz-vps-optimize.conf"
MAIN_FILE="/etc/sysctl.conf"
STATE_DIR="/var/lib/vps-optimize"
BACKUP_DIR="$STATE_DIR/backups"
LOCK_DIR="$STATE_DIR/lock"
BEGIN_TAG="# BEGIN VPS_NETWORK_OPTIMIZE"
END_TAG="# END VPS_NETWORK_OPTIMIZE"
ACTION=apply
PROFILE=auto
BANDWIDTH_MBPS=""
RTT_MS=""
BUFFER_OVERRIDE_MIB=""
DRY_RUN=0
NO_LIMITS=0
PREFER_FQ=0
FQ_IFACE=""
RESTORE_ID=""
LOCK_HELD=0
TX=""
STAGE=""
ATOMIC_TMP=""
KERNEL_MISMATCH=0
info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
error() { printf '[ERROR] %s\n' "$*" >&2; }
bad_arg() { error "$*"; exit 2; }
usage() {
    cat <<'HELP'
VPS Network Optimizer 2.2.1
用法  sh optimize.sh [选项]
  无参数                 自动选择档位，备份并调优。已识别容器仅诊断。
  --dry-run              只读预览，不装软件、不加载模块、不修改系统
  --profile NAME         auto / tiny / small / standard / balanced / balanced-plus / performance
  --bandwidth N --rtt N  单流有效 Mbps 与 RTT 毫秒，按 2 倍带宽时延积估算
  --buffer-mib N         4 至 256 MiB 目标，仍受档位和内存上限约束，保留更高现值
  --no-limits            跳过 fs.file-max，所有档位均不改 PAM、登录和 systemd 限制
  --prefer-fq            允许将未被管理员指定的默认 fq_codel 改为 fq，不替换实时队列
  --fq-interface IFACE   仅显式切换默认单一 pfifo_fast，可能短暂掉包，建议保留 VNC
  --status               查看资源、内核参数和网卡实际队列
  --diagnose             只读检查网络计数、内存、Swap、句柄、模块和启动配置
  --verify               校验受管参数和可访问的快照，另列网卡根队列及子队列
  --list-backups         列出快照，默认保留最近五个完整新版快照
  --restore-preview [ID] 只读预览回滚范围、变更和冲突，不加锁、不写入
  --restore [ID]         回滚最近一次改动，或从最新回滚至指定快照之前
  --version              显示版本
  -h, --help             显示帮助

示例  sh optimize.sh --dry-run --bandwidth 400 --rtt 90
调优不会重启服务、更换内核、强制改写端口范围、Keepalive 或 Fast Open。
操作选项互斥。返回码 0 成功，1 失败或配置冲突，2 参数错误，3 已跳过写操作，
4 表示运行值符合配置，但因权限不足等原因未完成快照校验。
HELP
}

is_uint() {
    case "${1:-}" in ""|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

# Canonical decimal prevents shells interpreting 08 or 010 as octal.
decimal() {
    is_uint "$1" || return 1
    dec=$1
    while [ "${dec#0}" != "$dec" ]; do dec=${dec#0}; done
    [ -n "$dec" ] && [ "${#dec}" -le 8 ] && [ "$dec" -le "$2" ] || return 1
    printf '%s\n' "$dec"
}

select_action() {
    [ "$ACTION" = apply ] || bad_arg "操作选项不能混用或重复。"
    ACTION=$1
}

parse_args() {
    tuning=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --profile|--bandwidth|--rtt|--buffer-mib|--fq-interface)
                [ "$#" -ge 2 ] || bad_arg "$1 缺少参数。"
                tuning=1
                case "$1" in
                    --profile)
                        PROFILE=$2
                        case "$PROFILE" in
                            auto|tiny|small|standard|balanced|balanced-plus|performance) : ;;
                            balanced+) PROFILE=balanced-plus ;;
                            *) bad_arg "无效档位 $PROFILE" ;;
                        esac ;;
                    --bandwidth) BANDWIDTH_MBPS=$(decimal "$2" 10000000) || bad_arg "带宽须为 1 至 10000000 Mbps。" ;;
                    --rtt) RTT_MS=$(decimal "$2" 60000) || bad_arg "RTT 须为 1 至 60000 ms。" ;;
                    --buffer-mib)
                        BUFFER_OVERRIDE_MIB=$(decimal "$2" 256) || bad_arg "缓冲区须为 4 至 256 MiB。"
                        [ "$BUFFER_OVERRIDE_MIB" -ge 4 ] || bad_arg "缓冲区不能小于 4 MiB。" ;;
                    --fq-interface)
                        FQ_IFACE=$2
                        case "$FQ_IFACE" in ""|lo|.*|-*|*[!a-zA-Z0-9_.-]*) bad_arg "无效网卡名。" ;; esac
                        [ "${#FQ_IFACE}" -le 15 ] || bad_arg "网卡名过长。" ;;
                esac
                shift ;;
            --no-limits) NO_LIMITS=1; tuning=1 ;;
            --prefer-fq) PREFER_FQ=1; tuning=1 ;;
            --dry-run) DRY_RUN=1; tuning=1 ;;
            --status|--diagnose|--verify|--list-backups) select_action "${1#--}" ;;
            --restore|--restore-preview)
                select_action "${1#--}"
                case "${2:-}" in
                    ""|-*) : ;;
                    *) RESTORE_ID=$2; shift
                       valid_id "$RESTORE_ID" || bad_arg "请从 --list-backups 选择新版快照 ID。" ;;
                esac ;;
            --version) select_action version ;;
            -h|--help) select_action help ;;
            *) bad_arg "未知参数 $1" ;;
        esac
        shift
    done
    [ "$ACTION" = apply ] || [ "$tuning" = 0 ] || bad_arg "查询或恢复不能搭配调优参数或 --dry-run。"
    if [ -n "$BANDWIDTH_MBPS$RTT_MS" ]; then
        [ -n "$BANDWIDTH_MBPS" ] && [ -n "$RTT_MS" ] || bad_arg "--bandwidth 和 --rtt 必须同时使用。"
    fi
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

    if [ -r /etc/os-release ]; then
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

    if [ -f /run/.containerenv ] || [ -s /run/systemd/container ] ||
       { [ -d /proc/vz ] && [ ! -d /proc/bc ]; } || [ -n "${container:-}" ] ||
       grep -qaE 'docker|lxc|kubepods|containerd|podman|openvz|libpod' /proc/1/cgroup /proc/self/cgroup 2>/dev/null; then
        IS_CONTAINER="1"
        CONTAINER_TYPE="container"
    elif [ -f /.dockerenv ]; then
        IS_CONTAINER="1"
        CONTAINER_TYPE="docker"
    elif [ -r /proc/1/environ ] && tr '\000' '\n' < /proc/1/environ 2>/dev/null | grep -q '^container=.'; then
        IS_CONTAINER=1
        CONTAINER_TYPE=container
    fi
}

# Resolve the calling process's v1/v2 paths against mount roots, including
# namespace-relative paths. Never walk above the visible cgroup mount.
resource_limits() {
    awk -v ram="$HOST_MB" -v cpu="$HOST_CPUS" -v base="/sys/fs/cgroup" '
      function readval(p, line,ret) {
        ret=(getline line < p)
        close(p)
        return ret>0 ? line : ""
      }
      function cpus(list,  i,n,c,a,b) {
        if (list !~ /^[0-9,-]+$/) return
        n=split(list,a,",")
        for(i=1;i<=n;i++){
          split(a[i],b,"-")
          c+=(b[2]!="" ? b[2]-b[1]+1 : 1)
        }
        if(c>0 && c<cpu) cpu=c
      }
      function scan(mnt,root,path,kind,  dir,s,q,t,m,parts) {
        if (mnt !~ /^\//) return
        if (path ~ /(^|\/)\.\.(\/|$)/) path="/"
        if (root!="/" && (path==root || index(path,root "/")==1))
          path=substr(path,length(root)+1)
        dir=mnt (path=="/" ? "" : path)
        do {
          if (kind=="v2" || kind=="memory") {
            s=readval(dir (kind=="v2" ? "/memory.max" : "/memory.limit_in_bytes"))
            if(s~/^[0-9]+$/ && s+0<9e18) {
              m=int(s/1048576)
              if(m<1) m=1
              if(ram==0 || m<ram) ram=m
            }
          }
          if (kind=="v2" || kind=="cpu") {
            if(kind=="v2"){
              split(readval(dir "/cpu.max"),parts," ")
              q=parts[1]; t=parts[2]
            } else {
              q=readval(dir "/cpu.cfs_quota_us")
              t=readval(dir "/cpu.cfs_period_us")
            }
            if(q~/^[0-9]+$/ && t+0>0){
              m=int(q/t)
              if(m<1) m=1
              if(m<cpu) cpu=m
            }
          }
          if(kind=="v2" || kind=="cpuset")
            cpus(readval(dir (kind=="v2" ? "/cpuset.cpus.effective" : "/cpuset.cpus")))
          if(dir==mnt) break
          sub(/\/[^\/]+$/, "", dir)
        } while (length(dir)>=length(mnt) && dir!="")
      }
      BEGIN {
        while ((getline line < "/proc/self/status")>0)
          if(line~/^Cpus_allowed_list:/){sub(/^[^:]+:[ \t]*/,"",line); cpus(line)}
        while ((getline line < "/proc/self/cgroup")>0) {
          split(line,f,":")
          p=substr(line,length(f[1])+length(f[2])+3)
          if(f[2]=="") paths["v2"]=p
          else {n=split(f[2],m,","); for(i=1;i<=n;i++) paths[m[i]]=p}
        }
        while ((getline line < "/proc/self/mountinfo")>0) {
          if(line !~ / - cgroup2? /) continue
          n=split(line,f," ")
          if(line~/ - cgroup2 /) scan(f[5],f[4],paths["v2"],"v2")
          else for(k in paths) if(k~/^(memory|cpu|cpuset)$/ && index("," f[n] ",","," k ","))
            scan(f[5],f[4],paths[k],k)
        }
        scan(base,"/",paths["v2"],"v2")
        if ("memory" in paths) scan(base "/memory","/",paths["memory"],"memory")
        if ("cpu" in paths) scan(base "/cpu","/",paths["cpu"],"cpu")
        if ("cpuset" in paths) scan(base "/cpuset","/",paths["cpuset"],"cpuset")
        printf "%d %d\n", ram,cpu
      }' 2>/dev/null
}

detect_resources() {
    HOST_MB=$(awk '/^MemTotal:/ {print int($2/1024); exit}' /proc/meminfo 2>/dev/null || :)
    is_uint "$HOST_MB" || HOST_MB=0
    HOST_CPUS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || :)
    if ! is_uint "$HOST_CPUS" || [ "$HOST_CPUS" -lt 1 ]; then HOST_CPUS=1; fi
    res=$(resource_limits) || res=""
    MEM_MB=${res% *}
    CPU_COUNT=${res#* }
    if ! is_uint "$MEM_MB" || ! is_uint "$CPU_COUNT"; then
        warn "无法可靠读取资源限额，按最小档估算。"
        MEM_MB=0
        CPU_COUNT=1
    fi
    VIRT=$CONTAINER_TYPE
    if [ "$IS_CONTAINER" = 0 ]; then
        VIRT=$(systemd-detect-virt --vm 2>/dev/null || :)
        if [ -z "$VIRT" ] || [ "$VIRT" = none ]; then
            VIRT=$(cat /sys/class/dmi/id/product_name 2>/dev/null || :)
            VIRT=${VIRT:-未知或物理机}
        fi
    fi
}

select_profile() {
    if [ "$MEM_MB" -le 128 ]; then auto=tiny; memcap=4
    elif [ "$MEM_MB" -le 256 ]; then auto=tiny; memcap=8
    elif [ "$MEM_MB" -le 512 ]; then auto=small; memcap=16
    elif [ "$MEM_MB" -le 1024 ]; then auto=standard; memcap=32
    elif [ "$MEM_MB" -le 2048 ]; then auto=balanced; memcap=64
    elif [ "$MEM_MB" -le 4096 ]; then auto=balanced-plus; memcap=64
    else auto=balanced-plus; memcap=128
    fi
    EFFECTIVE_PROFILE=$PROFILE
    [ "$PROFILE" != auto ] || EFFECTIVE_PROFILE=$auto
    case "$EFFECTIVE_PROFILE" in
        # Baseline MiB, profile cap, listen/SYN queue, network backlog, file-max floor.
        tiny)          set -- 8 8 1024 1024 65536 ;;
        small)         set -- 16 16 4096 4096 262144 ;;
        standard)      set -- 16 32 4096 8192 262144 ;;
        balanced)      set -- 32 64 8192 8192 524288 ;;
        balanced-plus) set -- 32 64 8192 16384 524288 ;;
        performance)   set -- 64 128 16384 32768 1048576 ;;
    esac
    BASE_BUFFER_MIB=$1
    if [ "$EFFECTIVE_PROFILE" = tiny ] && [ "$memcap" -eq 4 ]; then BASE_BUFFER_MIB=4; fi
    BUFFER_CAP_MIB=$2
    SOMAXCONN=$3
    NETDEV_BACKLOG=$4
    FILE_MAX=$5
    [ "$BUFFER_CAP_MIB" -le "$memcap" ] || BUFFER_CAP_MIB=$memcap
    if [ "$CPU_COUNT" -lt 2 ] && [ "$NETDEV_BACKLOG" -gt 8192 ]; then NETDEV_BACKLOG=8192; fi
    if [ "$CPU_COUNT" -lt 4 ] && [ "$NETDEV_BACKLOG" -gt 16384 ]; then NETDEV_BACKLOG=16384; fi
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
    BUFFER_SOURCE="档位基线"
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
        BUFFER_SOURCE="带宽与 RTT"
    fi

    if [ -n "$BUFFER_OVERRIDE_MIB" ]; then
        BUFFER_MIB="$BUFFER_OVERRIDE_MIB"
        BUFFER_SOURCE="手动指定"
    fi

    if [ "$BUFFER_MIB" -gt "$BUFFER_CAP_MIB" ]; then
        warn "请求值 ${BUFFER_MIB} MiB 超过当前内存/配置档位的安全上限 ${BUFFER_CAP_MIB} MiB，已限制。"
        BUFFER_MIB="$BUFFER_CAP_MIB"
    fi

    BUFFER_BYTES=$((BUFFER_MIB * 1024 * 1024))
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
        error "$FQ_IFACE 可能包含多队列或附加规则，拒绝覆盖。"
        show_interface_queues "$FQ_IFACE" || :
        return 1
    }
    case "$FQ_BEFORE" in
        "qdisc fq "*)
            info "$FQ_IFACE 已使用 FQ，保留原有队列及参数。"
            return 0
            ;;
        "qdisc fq_codel "*)
            error "$FQ_IFACE 使用 fq_codel，保留实时队列。可单独用 --prefer-fq --dry-run 预览默认队列。"
            return 1 ;;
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
    fq_current="$(single_qdisc_signature "$FQ_IFACE")" || return 1
    if [ "$fq_current" != "$FQ_BEFORE" ]; then
        error "网卡队列在预检后发生变化，拒绝覆盖。"
        return 1
    fi
    printf '%s|%s\n' "$FQ_IFACE" "$FQ_BEFORE" > "$TX/interface-fq-before" || return 1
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
    printf '%s\n' "$fq_after" > "$TX/interface-fq-after" || return 1
    info "已切换 $FQ_IFACE 实际 root qdisc 为 FQ（仅运行时，支持受限回滚）。"
    return 0
}

restore_interface_fq() {
    [ -f "$snap/interface-fq-before" ] || return 0
    IFS='|' read -r restore_iface restore_before < "$snap/interface-fq-before" || return 1
    case "$restore_iface" in ""|lo|.*|-*|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
    plain_pfifo_signature "$restore_before" || return 1
    restore_current=$(projected_value "qdisc:$restore_iface" || single_qdisc_signature "$restore_iface") || {
        error "无法核对 $restore_iface 的单一根队列，保留当前队列。"; return 1
    }
    if [ "$restore_current" = "$restore_before" ]; then
        info "$restore_iface 已恢复原默认队列。"
        return 0
    fi
    if [ -f "$snap/interface-fq-restored" ] && [ "$restore_current" = "$(cat "$snap/interface-fq-restored")" ]; then return 0; fi
    restore_after="$(cat "$snap/interface-fq-after" 2>/dev/null || true)"
    case "$restore_after" in
        "qdisc fq 1f01: root"|"qdisc fq 1f01: root "*) ;;
        *) warn "缺少完整 FQ 切换记录，不自动修改 $restore_iface。"; return 1 ;;
    esac
    if [ "$restore_current" != "$restore_after" ]; then
        error "回滚冲突 $restore_iface 当前 [$restore_current]，快照 [$restore_after]，目标 [$restore_before]。"
        return 1
    fi
    if [ "$ACTION" = restore-preview ]; then
        info "网卡 $restore_iface：fq -> pfifo_fast（可能短暂掉包）"
        project_value "qdisc:$restore_iface" "$restore_before"
        return 0
    fi
    [ "$phase" = check ] && return 0
    if ! tc qdisc replace dev "$restore_iface" root pfifo_fast; then
        warn "$restore_iface 原队列类型恢复失败。"
        return 1
    fi
    restore_result="$(single_qdisc_signature "$restore_iface")" || return 1
    case "$restore_result" in
        "qdisc pfifo_fast "*" root bands 3 priomap 1 2 2 2 1 2 0 0 1 1 1 1 1 1 1 1")
            printf '%s\n' "$restore_result" > "$snap/interface-fq-restored" || return 1
            info "$restore_iface 已恢复 pfifo_fast 默认队列类型（handle 可能不同）。"
            return 0 ;;
    esac
    return 1
}

# One dump per interface. mq may have heterogeneous leaves plus ingress/clsact.
show_interface_queues() {
    iq_dump=$(tc qdisc show dev "$1" 2>/dev/null) || return 1
    printf '%s\n' "$iq_dump" | awk -v dev="$1" '
        $1=="qdisc" && $4=="root" {root=$2; rootline=$0; next}
        $1=="qdisc" && $4=="parent" {
            if ($2=="ingress" || $2=="clsact") extra[++nextra]=$0
            else {children[++n]=$0; if ($2=="fq") fq++}
        }
        END {
            if (!rootline) exit 1
            print "  " dev "  " rootline
            for (i=1;i<=n;i++) print "    子队列  " children[i]
            for (i=1;i<=nextra;i++) print "    附加队列  " extra[i]
            if (root=="mq") {
                if (n) printf "    mq 多队列：可见子队列 %d，使用 fq 的有 %d，保留根队列。\n", n, fq
                else print "    mq 多队列：未读到子队列，无法确认实际调度算法。"
            }
        }'
}

# Only accept known scalar/vector keys. Never evaluate a configuration or a backup as shell.
tunable() {
    case "$1" in
        net.core.default_qdisc|net.ipv4.tcp_congestion_control|net.ipv4.tcp_mtu_probing|\
        net.core.somaxconn|net.core.netdev_max_backlog|net.ipv4.tcp_max_syn_backlog|\
        net.core.rmem_max|net.core.wmem_max|net.ipv4.tcp_rmem|net.ipv4.tcp_wmem|fs.file-max) return 0 ;;
        *) return 1 ;;
    esac
}

read_key() {
    if command -v sysctl >/dev/null 2>&1; then
        rk=$(sysctl -n "$1" 2>/dev/null) || return 1
    else
        rk=$(cat "/proc/sys/$(printf '%s' "$1" | tr . /)" 2>/dev/null) || return 1
    fi
    [ -n "$rk" ] || return 1
    normalize_sysctl_value "$rk"
}

# Identify the file rather than the link, including aliases of our own drop-in.
# Keep the first readable path and line for each declaration, never its value.
file_identity() {
    stat -Lc '%d:%i' "$1" 2>/dev/null || readlink -f "$1" 2>/dev/null
}

admin_settings() {
    seen_files=""
    if [ -f "$CONFIG_FILE" ]; then
        seen_files=$(file_identity "$CONFIG_FILE") || return 1
    fi
    for f in "$MAIN_FILE" /etc/sysctl.d/*.conf /run/sysctl.d/*.conf; do
        [ -f "$f" ] && [ "$f" != "$CONFIG_FILE" ] || continue
        identity=$(file_identity "$f") || return 1
        if printf '%s\n' "$seen_files" | grep -Fqx "$identity"; then continue; fi
        seen_files="$seen_files
$identity"
        awk -v begin="$BEGIN_TAG" -v end="$END_TAG" '
            FNR==1 {path=FILENAME; gsub(/[[:cntrl:]]/,"?",path)}
            $0==begin {skip=1;next} $0==end {skip=0;next}
            !skip && /^[ \t]*-?(net[.\/]|fs[.\/])/ && /=/ {
                sub(/^[ \t]*-?/,""); sub(/[ \t=].*/,""); gsub("/",".")
                printf "%s\t%s:%d\n", $0, path, FNR
            }' "$f" || return 1
    done
}

admin_sources() {
    printf '%s\n' "$ADMIN_KEYS" | awk -F '\t' -v key="$1" '
        $1==key {printf "%s%s", sep, $2; sep=", "}'
}

managed_value() {
    printf '%s\n' "$MANAGED_INPUT" | awk -v key="$1" '
        $1==key && $2=="=" {for (i=3;i<=NF;i++) printf "%s%s", (i>3?" ":""), $i}'
}

# A dry run only reports loaded algorithms. Never test eligibility with sysctl -w.
propose() {
    pk=$1
    goal=$2
    mode=$3
    tunable "$pk" || return 1
    persist=""
    sources=$(admin_sources "$pk") || return 1
    if [ -n "$sources" ]; then
        info "保留管理员配置 $pk，来源 $sources"
        return 0
    fi
    if ! old=$(read_key "$pk"); then
        warn "当前内核未提供可读参数，跳过 $pk"
        return 0
    fi
    case "$mode" in
        floor|vector)
            field=$old
            if [ "$mode" = vector ]; then
                field=${old##* }
                prefix=${old% *}
                case "$prefix" in *" "*) : ;; *) return 1 ;; esac
                is_uint "${prefix% *}" && is_uint "${prefix#* }" || return 1
            fi
            is_uint "$field" || { error "无效的内核值 $pk"; return 1; }
            # awk also handles file-max values exceeding a 32-bit shell integer.
            if awk -v a="$field" -v b="$goal" 'BEGIN{exit !(a+0>b+0)}'; then
                info "保留更高现值 $pk = $old"
                # Keep runtime and boot policy separate. Do not import a temporary
                # high value into the config or drop the last persistent setting.
                persist=$(managed_value "$pk") || return 1
                [ -n "$persist" ] || return 0
                if [ "$persist" != "$old" ]; then
                    # A 2.1 migration never takes ownership of a different,
                    # higher host limit. Report retired 2.1 keys below.
                    case "$MANAGED_INPUT" in '# VPS Network Optimizer 2.1'*) return 0 ;; esac
                    warn "$pk 运行值与原持久化值不同。保留原持久化值 $persist，运行值不变。"
                fi
                goal=$field
            fi
            if [ "$mode" = vector ]; then goal="$prefix $goal"; fi ;;
        bbr)
            case "$old" in cubic|reno|bbr) : ;; *) info "保留现有拥塞控制 $old"; return 0 ;; esac
            if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
                if [ "$DRY_RUN" = 0 ] && command -v modprobe >/dev/null 2>&1; then
                    modprobe tcp_bbr >/dev/null 2>&1 || :
                fi
                if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
                    warn "尚未检测到 BBR，保留 $old。预览不加载模块。"
                    return 0
                fi
            fi ;;
        qdisc)
            case "$old" in
                fq) : ;;
                fq_codel|pfifo_fast)
                    if [ "$old" = fq_codel ] && [ "$PREFER_FQ" = 0 ]; then
                        goal=$old
                    elif [ "$DRY_RUN" = 1 ]; then
                        info "默认队列 $old，正式执行时确认 fq 支持，不自动替换已有网卡队列。"
                    elif [ ! -d /sys/module/sch_fq ] && ! modprobe sch_fq >/dev/null 2>&1; then
                        if [ "$old" = fq_codel ]; then
                            warn "未确认可用的 fq 模块，保留 $old。"
                            goal=$old
                        elif [ -d /sys/module/sch_fq_codel ] || modprobe sch_fq_codel >/dev/null 2>&1; then
                            goal=fq_codel
                        else
                            warn "未确认可用的 fq 模块，保留 $old。"
                            return 0
                        fi
                    fi ;;
                *) info "保留原默认队列 $old"; return 0 ;;
            esac
            if [ "$old" = fq_codel ] && [ "$goal" = "$old" ]; then
                info "保留原默认队列 $old"
                [ "$(managed_value "$pk")" = "$old" ] || return 0
            fi ;;
    esac
    PLAN="${PLAN}${pk}|${old}|${goal}
"
    PERSIST="${PERSIST}${pk} = ${persist:-$goal}
"
    if [ "$old" = "$goal" ]; then info "已符合 $pk = $goal"
    else info "$pk  $old -> $goal"
    fi
    return 0
}

build_plan() {
    PLAN=""
    PERSIST=""
    ADMIN_KEYS=$(admin_settings) || { error "无法检查现有 sysctl 配置。"; return 1; }
    propose net.ipv4.tcp_congestion_control bbr bbr || return 1
    propose net.core.default_qdisc fq qdisc || return 1
    propose net.ipv4.tcp_mtu_probing 1 floor || return 1
    propose net.core.somaxconn "$SOMAXCONN" floor || return 1
    propose net.ipv4.tcp_max_syn_backlog "$SOMAXCONN" floor || return 1
    propose net.core.netdev_max_backlog "$NETDEV_BACKLOG" floor || return 1
    propose net.core.rmem_max "$BUFFER_BYTES" floor || return 1
    propose net.core.wmem_max "$BUFFER_BYTES" floor || return 1
    propose net.ipv4.tcp_rmem "$BUFFER_BYTES" vector || return 1
    propose net.ipv4.tcp_wmem "$BUFFER_BYTES" vector || return 1
    if [ "$NO_LIMITS" = 0 ]; then propose fs.file-max "$FILE_MAX" floor || return 1; fi
    [ -n "$PLAN" ] || { error "没有可校验的受管参数，未应用。"; return 1; }
    # Make removals visible even in a dry run (legacy migration, administrator
    # taking over a setting, --no-limits, or a missing kernel feature).
    printf '%s\n' "$MANAGED_INPUT" | awk -v keep="$PERSIST" '
        BEGIN {
            n=split(keep, lines, "\n")
            for (i=1;i<=n;i++) {split(lines[i], parts, " "); keys[parts[1]]=1}
        }
        $2=="=" && !($1 in keys) {
            print "[WARN] 新配置将移除受管项 " $1 "，本次不改该项运行值。"
        }' >&2
}


# Old Alpine versions also stored a copy in sysctl.conf. Work only on a
# complete, unambiguous block. Unrelated lines are never selected by sed ranges.
block_filter() {
    [ -e "$MAIN_FILE" ] || { if [ "$1" = count ]; then echo 0; fi; return 0; }
    awk -v b="$BEGIN_TAG" -v e="$END_TAG" -v mode="$1" '
        $0==b { if(inside || n) bad=1; inside=1; n++; next }
        $0==e { if(!inside) bad=1; inside=0; next }
        /# (BEGIN|END) (VPS_NETWORK_OPTIMIZE|CHATGPT_BBR_OPTIMIZE)/ { bad=1 }
        (inside && mode=="block") || (!inside && mode=="outside") {print}
        END { if(bad || inside) exit 1; if(mode=="count") print n+0 }
    ' "$MAIN_FILE"
}

# Reject unexpected lines even under a familiar header. Accept known 2.1
# keys when migrating, without re-enabling its system-wide TCP/limits policy.
managed_format() {
    awk '
        NR==1 && /^# VPS Network Optimizer 2[.][12]([.][0-9]+)?$/ {header=1; next}
        /^# (Generated|OS|Profile|RAM|Buffer|Input): / || /^$/ {next}
        /^# (TCP features|Keepalive probes |Connection queues:|Socket\/TCP buffer ceilings|File handle ceiling)/ {next}
        $2!="=" || NF<3 || seen[$1]++ {exit 1}
        $1 !~ /^(net[.]core[.](default_qdisc|somaxconn|netdev_max_backlog|rmem_max|wmem_max)|net[.]ipv4[.](tcp_(congestion_control|fastopen|slow_start_after_idle|mtu_probing|syncookies|window_scaling|moderate_rcvbuf|keepalive_time|keepalive_intvl|keepalive_probes|max_syn_backlog|rmem|wmem)|ip_local_port_range)|fs[.]file-max)$/ {exit 1}
        {for(i=3;i<=NF;i++) if($i !~ /^[0-9]+$/ && $i !~ /^(fq|fq_codel|bbr)$/) exit 1; total++}
        END {if(!header || !total) exit 1}
    '
}

valid_id() {
    case "$1" in
        v22-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}

snapshots() {
    for entry in "$BACKUP_DIR"/v22-*; do
        [ -d "$entry" ] && [ ! -L "$entry" ] && [ -f "$entry/ready" ] || continue
        valid_id "${entry##*/}" && printf '%s\n' "${entry##*/}"
    done | sort -r
}

active_ids() {
    for id in $(snapshots); do
        [ -f "$BACKUP_DIR/$id/restored-at" ] || printf '%s\n' "$id"
    done
}

# A failed glob looks exactly like an empty directory to the shell. Check
# access before enumeration so a restricted reader cannot silently pass.
snapshot_access() {
    for sd in "$STATE_DIR" "$BACKUP_DIR" "$BACKUP_DIR"/v22-*; do
        if [ -L "$sd" ]; then warn "拒绝通过软链接读取快照目录 $sd"; return 1; fi
        [ -e "$sd" ] || continue
        if [ ! -d "$sd" ] || [ ! -r "$sd" ] || [ ! -x "$sd" ]; then
            warn "无法读取快照目录 $sd，请以 root 核对。"
            return 1
        fi
    done
    return 0
}

list_backups() {
    snapshot_access || return 1
    ids=$(snapshots)
    [ -n "$ids" ] || info "没有新版快照。"
    for id in $ids; do
        dir="$BACKUP_DIR/$id"
        status=可回滚
        if [ -f "$dir/restored-at" ]; then status=已恢复
        elif [ ! -f "$dir/committed" ]; then status=中断待恢复
        fi
        printf '%s  %s  %s\n' "$id" "$status" "$(cat "$dir/summary" 2>/dev/null || :)"
    done
    for dir in "$BACKUP_DIR"/*; do
        [ -f "$dir/manifest" ] || continue
        printf '%s  旧版快照，仅供人工核对，缺少修改后记录\n' "${dir##*/}"
    done
    return 0
}

prune_backups() {
    count=0
    for id in $(snapshots); do
        dir="$BACKUP_DIR/$id"
        [ -f "$dir/committed" ] || continue
        [ "$(cat "$dir/format" 2>/dev/null)" = v22 ] || continue
        count=$((count + 1))
        if [ "$count" -gt 5 ]; then
            rm -rf "$dir" || warn "清理旧快照失败 $id"
        fi
    done
}

acquire_lock() {
    for d in "$STATE_DIR" "$BACKUP_DIR"; do
        if [ -L "$d" ] || ! mkdir -p "$d" || ! chmod 0700 "$d"; then error "无法保护快照目录 $d"; return 1; fi
    done
    # Serialize stale-PID cleanup if flock is present. Keep the 2.1.x
    # directory lock as well, including on minimal systems without flock.
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$STATE_DIR/transaction.lock"
        flock -n 9 || { error "另一个优化任务正在运行。"; return 1; }
        if [ -d "$LOCK_DIR" ] && [ ! -L "$LOCK_DIR" ] && [ -f "$LOCK_DIR/pid" ]; then
            owner=$(sed -n '1p' "$LOCK_DIR/pid")
            if is_uint "$owner" && [ "${#owner}" -le 9 ] && [ "$owner" -gt 1 ] &&
               ! kill -0 "$owner" 2>/dev/null && [ ! -d "/proc/$owner" ]; then
                rm -f "$LOCK_DIR/pid" && rmdir "$LOCK_DIR" || return 1
                info "已清理失效的任务锁。"
            fi
        fi
    fi
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        error "已有任务或残留锁 $LOCK_DIR，请先核实其中的 PID。"
        return 1
    fi
    LOCK_HELD=1
    trap 'finish "$?"' EXIT
    trap 'exit 130' HUP INT TERM
    printf '%s\n' "$$" > "$LOCK_DIR/pid" || return 1
}

new_stage() {
    for id in $(active_ids); do
        if [ ! -f "$BACKUP_DIR/$id/committed" ]; then
            error "检测到中断的调优记录 $id，请先执行 --restore。"
            return 1
        fi
    done
    stamp=$(date -u +%Y%m%d-%H%M%S) || return 1
    stamp="v22-$stamp"
    last=$(snapshots | sed -n '1p')
    if [ -n "$last" ]; then
        stamp=$(printf '%s\n' "$stamp" "${last%-*}" | sort -r | sed -n '1p')
    fi
    seq=0
    if [ "${last%-*}" = "$stamp" ]; then
        seq=$(awk -v n="${last##*-}" 'BEGIN{print n+1}')
    fi
    while [ "$seq" -lt 10000 ]; do
        candidate=$(printf '%s-%04d' "$stamp" "$seq")
        valid_id "$candidate" || return 1
        if [ ! -e "$BACKUP_DIR/$candidate" ]; then
            mkdir "$BACKUP_DIR/$candidate" || return 1
            STAGE="$BACKUP_DIR/$candidate"
            break
        fi
        seq=$((seq + 1))
    done
    [ -n "$STAGE" ] || return 1
    printf 'v22\n' > "$STAGE/format" &&
        printf '%s\n' "$SCRIPT_VERSION" > "$STAGE/version" &&
        printf '%s %s MiB\n' "$EFFECTIVE_PROFILE" "$BUFFER_MIB" > "$STAGE/summary" &&
        : > "$STAGE/runtime"
}

# Files in snapshots have a fixed role, never a path supplied by a manifest.
role_path() {
    case "$1" in
        dropin) dest="$CONFIG_FILE" ;;
        main) dest="$MAIN_FILE" ;;
        *) return 1 ;;
    esac
}

matches() {
    [ ! -L "$dest" ] || return 1
    if [ -f "$1.absent" ]; then [ ! -e "$dest" ] || return 1; return 0; fi
    [ -f "$dest" ] && [ -f "$1" ] && cmp -s "$1" "$dest" &&
        [ "$(stat -c '%a:%u:%g' "$1")" = "$(stat -c '%a:%u:%g' "$dest")" ]
}

# Compare again immediately before commit, then rename within the same directory.
install_image() {
    from=$1
    to=$2
    if matches "$to"; then return 0; fi
    matches "$from" || { error "文件已被外部修改，保留 $dest"; return 1; }
    if [ -f "$to.absent" ]; then rm -f "$dest" || return 1; return 0; fi
    (umask 022; mkdir -p "${dest%/*}") || return 1
    ATOMIC_TMP=$(mktemp "${dest%/*}/.vps-optimize.XXXXXX") || return 1
    cp -p "$to" "$ATOMIC_TMP" && matches "$from" && mv -f "$ATOMIC_TMP" "$dest" || return 1
    ATOMIC_TMP=""
    matches "$to"
}

# A snapshot records only files that change. An omitted role is never restored.
stage_image() {
    role_path "$1" || return 1
    base="$STAGE/$1"
    [ ! -L "$dest" ] || { error "拒绝替换符号链接 $dest"; return 1; }
    if [ -e "$dest" ]; then
        [ -f "$dest" ] && cp -p "$dest" "$base.before" || return 1
        if [ -n "$2" ] && cmp -s "$2" "$dest"; then
            rm -f "$base.before"
            return
        fi
    else
        [ -n "$2" ] || return 0
        : > "$base.before.absent" || return 1
    fi
    if [ -z "$2" ]; then
        : > "$base.after.absent" || return 1
    else
        if [ -f "$base.before" ]; then
            cp -p "$base.before" "$base.after" || return 1
        else
            : > "$base.after" && chmod 0644 "$base.after" || return 1
        fi
        cat "$2" > "$base.after" || return 1
    fi
    : > "$base.changed"
}


check_inputs() {
    USE_MAIN=0
    BOOT_SERVICE=""
    if [ "$INIT_SYSTEM" = openrc ]; then
        for svc in sysctl procps; do
            [ -x "/etc/init.d/$svc" ] || continue
            BOOT_SERVICE=$svc
            if grep -Fq '/etc/sysctl.conf' "/etc/init.d/$svc" && ! grep -Fq 'sysctl.d' "/etc/init.d/$svc"; then
                USE_MAIN=1
            fi
            break
        done
    fi
    BLOCK_COUNT=$(block_filter count) || { error "$MAIN_FILE 存在异常或旧式标记，保留原文件并停止。"; return 1; }
    if [ -L "$CONFIG_FILE" ] || { [ -e "$CONFIG_FILE" ] && [ ! -f "$CONFIG_FILE" ]; }; then
        error "配置路径不是普通文件 $CONFIG_FILE"; return 1
    fi
    if [ -f "$CONFIG_FILE" ] && ! managed_format < "$CONFIG_FILE"; then
        error "同名配置不属于脚本或内容异常，保留 $CONFIG_FILE"; return 1
    fi
    existing_block=""
    if [ "$BLOCK_COUNT" = 1 ]; then
        existing_block=$(block_filter block) || return 1
        printf '%s\n' "$existing_block" | managed_format || { error "主文件中的标记块无法确认来源。"; return 1; }
        if [ -f "$CONFIG_FILE" ] && [ "$existing_block" != "$(cat "$CONFIG_FILE")" ]; then
            error "两处旧配置不一致，停止自动迁移。"; return 1
        fi
    fi
    MANAGED_INPUT=$existing_block
    if [ -f "$CONFIG_FILE" ]; then
        MANAGED_INPUT=$(cat "$CONFIG_FILE") || return 1
    fi
    if [ "$BLOCK_COUNT" = 1 ] || [ "$USE_MAIN" = 1 ]; then
        [ ! -L "$MAIN_FILE" ] || { error "拒绝替换主配置符号链接。"; return 1; }
        if [ -s "$MAIN_FILE" ] && [ -n "$(tail -c 1 "$MAIN_FILE")" ]; then
            error "主文件末行没有换行，请先核对。"; return 1
        fi
    fi
    return 0
}

check_managed_files() {
    # Verify previous after-images, never adopt hand edits as a generated config.
    snapshot_partial=0
    seen_dropin=0
    seen_main=0
    if ! snapshot_access; then
        if [ "$ACTION" = verify ] || [ "$DRY_RUN" = 1 ]; then
            snapshot_partial=1
            warn "已跳过快照一致性校验，无法确认受管文件是否被外部修改。"
            return 0
        fi
        return 1
    fi
    for id in $(active_ids); do
        record="$BACKUP_DIR/$id"
        if [ "$seen_dropin" = 0 ] && [ -f "$record/dropin.changed" ]; then
            seen_dropin=1
            role_path dropin
            matches "$record/dropin.after" || { error "$dest 与最近快照不一致，未覆盖。"; return 1; }
        fi
        if [ "$seen_main" = 0 ] && [ -f "$record/main.changed" ]; then
            seen_main=1
            # Changes to unrelated main-file lines after migration do not block new drop-ins.
            if [ "$USE_MAIN" = 1 ] || [ "$BLOCK_COUNT" = 1 ]; then
                role_path main
                matches "$record/main.after" || { error "$dest 已修改，未覆盖。"; return 1; }
            fi
        fi
    done
    return 0
}

stage_configs() {
    target="$STAGE/generated"
    printf '# VPS Network Optimizer %s\n# Profile: %s\n# Buffer: %s MiB\n' \
        "$SCRIPT_VERSION" "$EFFECTIVE_PROFILE" "$BUFFER_MIB" > "$target" || return 1
    printf '%s' "$PERSIST" >> "$target" || return 1
    managed_format < "$target" || return 1
    if [ "$USE_MAIN" = 1 ] || [ "$BLOCK_COUNT" = 1 ]; then
        block_filter outside > "$STAGE/merged" || return 1
        if [ "$USE_MAIN" = 1 ]; then
            printf '%s\n' "$BEGIN_TAG" >> "$STAGE/merged" &&
                cat "$target" >> "$STAGE/merged" &&
                printf '%s\n' "$END_TAG" >> "$STAGE/merged" || return 1
        fi
        stage_image main "$STAGE/merged" || return 1
        rm -f "$STAGE/merged" || return 1
    fi
    if [ "$USE_MAIN" = 1 ]; then stage_image dropin "" || return 1
    else stage_image dropin "$target" || return 1
    fi
    rm -f "$target"
}

service_state() {
    case "$1" in sysctl|procps) : ;; *) return 1 ;; esac
    [ -x "/etc/init.d/$1" ] && command -v rc-update >/dev/null 2>&1 || return 1
    levels=$(rc-update show boot 2>/dev/null) || return 1
    if printf '%s\n' "$levels" | awk -v s="$1" '$1==s {found=1} END{exit !found}'; then
        echo enabled
    else echo disabled
    fi
}

enable_openrc() {
    [ "$INIT_SYSTEM" = openrc ] || return 0
    if [ -z "$BOOT_SERVICE" ]; then warn "未找到 sysctl 启动服务，重启加载需核实。"; return 0; fi
    state=$(service_state "$BOOT_SERVICE") || { warn "无法确认 OpenRC 运行级别，保留原状。"; return 0; }
    [ "$state" = disabled ] || return 0
    printf '%s\n' "$BOOT_SERVICE" > "$TX/added-service" || return 1
    rc-update add "$BOOT_SERVICE" boot && [ "$(service_state "$BOOT_SERVICE")" = enabled ]
}

apply_values() {
    while IFS='|' read -r k prior requested; do
        [ -n "$k" ] || continue
        [ "$prior" != "$requested" ] || continue
        current=$(read_key "$k") && [ "$current" = "$prior" ] || { error "预检后数值变化 $k"; return 1; }
        # Record intent before changing the running kernel. Restores are idempotent.
        printf '%s|%s|%s\n' "$k" "$prior" "$requested" >> "$TX/runtime" || return 1
        if ! sysctl -w "$k=$requested" >/dev/null || [ "$(read_key "$k")" != "$requested" ]; then
            error "参数写入或读回失败 $k"
            return 1
        fi
    done <<PLAN_END
$PLAN
PLAN_END
    return 0
}

verify_plan() {
    checked=0
    while IFS='|' read -r k _ expected; do
        [ -n "$k" ] || continue
        current=$(read_key "$k") && [ "$current" = "$expected" ] || { error "复核不一致 $k"; return 1; }
        checked=$((checked + 1))
    done <<PLAN_END
$PLAN
PLAN_END
    [ "$checked" -gt 0 ]
}

# Previewing a chain must compare older records with the state left by undoing
# each newer record. Keep that projection in memory, including file images.
project_value() {
    projected="$1|$2
${projected}"
}

projected_value() {
    [ "$ACTION" = restore-preview ] || return 1
    printf '%s\n' "$projected" | awk -F '|' -v key="$1" '
        $1==key {print $2; found=1; exit}
        END {if (!found) exit 1}'
}

check_restore_record() {
    snap=$1
    [ ! -L "$snap" ] && [ -f "$snap/ready" ] && [ -f "$snap/runtime" ] &&
        [ "$(cat "$snap/format" 2>/dev/null)" = v22 ] || { error "快照不完整 $snap"; return 1; }
    phase=check
    conflicts=0
    for role in main dropin; do
        [ -f "$snap/$role.changed" ] || continue
        role_path "$role" || return 1
        real_path=$dest
        for image in "$snap/$role.before" "$snap/$role.after"; do
            if [ -L "$image" ] || [ -L "$image.absent" ] ||
                { [ ! -f "$image" ] && [ ! -f "$image.absent" ]; } ||
                { [ -f "$image" ] && [ -f "$image.absent" ]; }; then
                error "快照文件不完整 $image"; return 1
            fi
        done
        if [ "$ACTION" = restore-preview ]; then
            dest=$(projected_value "file:$role") || dest=$real_path
        fi
        if matches "$snap/$role.before"; then
            change="已是原状态"
        elif matches "$snap/$role.after"; then
            if [ -f "$snap/$role.before.absent" ]; then change="将删除本次新增文件"
            else change="将恢复原文件及其权限"
            fi
        else
            error "回滚冲突 $real_path 的内容、权限或归属与快照前后均不一致。"
            conflicts=1
            continue
        fi
        if [ "$ACTION" = restore-preview ]; then
            info "文件 $real_path：$change"
            project_value "file:$role" "$snap/$role.before"
        fi
    done
    while IFS='|' read -r k before after; do
        tunable "$k" && [ -n "$before" ] && [ -n "$after" ] || {
            error "快照包含无效参数记录 $snap/runtime"; return 1
        }
        now=$(projected_value "$k" || read_key "$k") || {
            error "无法读取 $k，目标 [$before]。"; conflicts=1; continue
        }
        if [ "$now" != "$before" ] && [ "$now" != "$after" ]; then
            error "回滚冲突 $k 当前 [$now]，快照 [$after]，目标 [$before]。"
            conflicts=1
        elif [ "$ACTION" = restore-preview ]; then
            if [ "$now" = "$before" ]; then info "$k 已是目标值 [$before]"
            else info "$k  $now -> $before"
            fi
            project_value "$k" "$before"
        fi
    done < "$snap/runtime" || return 1
    if [ -f "$snap/added-service" ]; then
        svc=$(cat "$snap/added-service") || return 1
        state=$(projected_value "service:$svc" || service_state "$svc") || {
            error "无法核对 OpenRC 服务 $svc"; return 1
        }
        if [ "$ACTION" = restore-preview ] && [ "$state" = enabled ]; then
            info "OpenRC：将撤销本次新增的 $svc 开机启动项"
            project_value "service:$svc" disabled
        fi
    fi
    restore_interface_fq || { error "网卡快照检查未通过。"; conflicts=1; }
    [ "$conflicts" = 0 ]
}

restore_record() {
    # Preflight the entire record. Recheck before each write to protect later edits.
    check_restore_record "$1" || return 1
    phase=write
    for role in main dropin; do
        [ -f "$snap/$role.changed" ] || continue
        role_path "$role" || return 1
        install_image "$snap/$role.after" "$snap/$role.before" || return 1
    done
    while IFS='|' read -r k before after; do
        tunable "$k" && [ -n "$before" ] && [ -n "$after" ] || return 1
        now=$(read_key "$k") || { error "无法读取 $k"; return 1; }
        [ "$now" != "$before" ] || continue
        if [ "$now" != "$after" ]; then
            error "回滚冲突 $k 当前 [$now]，快照 [$after]，目标 [$before]。"; return 1
        fi
        sysctl -w "$k=$before" >/dev/null && [ "$(read_key "$k")" = "$before" ] || return 1
    done < "$snap/runtime" || return 1
    if [ -f "$snap/added-service" ]; then
        svc=$(cat "$snap/added-service") || return 1
        state=$(service_state "$svc") || return 1
        if [ "$state" = enabled ]; then
            rc-update del "$svc" boot && [ "$(service_state "$svc")" = disabled ] || return 1
        fi
    fi
    restore_interface_fq || return 1
    while IFS='|' read -r k before after; do
        [ "$(read_key "$k")" = "$before" ] || { error "恢复后校验失败 $k"; return 1; }
    done < "$snap/runtime"
    date -u +%Y-%m-%dT%H:%M:%SZ > "$snap/restored-at"
}

finish() {
    rc=$1
    trap - EXIT
    trap '' HUP INT TERM
    [ -z "$ATOMIC_TMP" ] || rm -f "$ATOMIC_TMP"
    if [ -n "$TX" ] && [ -f "$TX/ready" ] && [ ! -f "$TX/committed" ]; then
        warn "调优未完成，正在撤销本次改动。"
        if restore_record "$TX"; then
            info "已撤销本次改动。"
            rm -rf "$TX"
        else
            error "自动恢复未完整完成，已保留快照 $TX，请核对后用 --restore 重试。"
        fi
        rc=1
    fi
    if [ -n "$STAGE" ] && [ ! -f "$STAGE/ready" ]; then rm -rf "$STAGE"; fi
    if [ "$LOCK_HELD" = 1 ]; then
        rm -f "$LOCK_DIR/pid"
        rmdir "$LOCK_DIR" 2>/dev/null || :
    fi
    exit "$rc"
}

restore_selected() {
    snapshot_access || return 1
    if [ "$ACTION" = restore-preview ]; then
        projected=""
        info "只读回滚预览，正式回滚时将重新检查。"
        if [ -d "$LOCK_DIR" ]; then warn "检测到任务锁，预览可能受到并发修改影响。"; fi
    else
        acquire_lock || return 1
    fi
    available=$(active_ids)
    [ -n "$available" ] || { error "没有可自动恢复的新版快照。请用 --list-backups 核对。"; return 1; }
    if [ -n "$RESTORE_ID" ] && ! printf '%s\n' "$available" | grep -Fxq "$RESTORE_ID"; then
        error "未找到可用快照 $RESTORE_ID"; return 1
    fi
    for wanted in $available; do
        if [ "$ACTION" = restore-preview ]; then
            info "预览快照 $wanted"
            check_restore_record "$BACKUP_DIR/$wanted" || { error "预览停止在 $wanted，未执行回滚。"; return 1; }
        else
            restore_record "$BACKUP_DIR/$wanted" || { error "恢复停止在 $wanted，保留快照。"; return 1; }
            info "已恢复至 $wanted 调优前。"
        fi
        [ -n "$RESTORE_ID" ] && [ "$RESTORE_ID" != "$wanted" ] || break
    done
    if [ "$ACTION" = restore-preview ]; then info "预览结束，未发现冲突，未写入系统。"; fi
    return 0
}


show_system() {
    info "VPS Network Optimizer $SCRIPT_VERSION"
    printf '系统  %s   内核 %s   %s   %s\n' "$OS_NAME" "$(uname -r)" "$INIT_SYSTEM" "$VIRT"
    printf '系统可见  %s MiB / %s CPU    选档依据  %s MiB / %s CPU\n' "$HOST_MB" "$HOST_CPUS" "$MEM_MB" "$CPU_COUNT"
    if [ "$ACTION" != apply ]; then
        printf '按当前资源估算的配置档位  %s （已保存的参数另列）\n' "$EFFECTIVE_PROFILE"
        return 0
    fi
    printf '配置档位  %s    缓冲区目标  %s MiB（%s）\n' "$EFFECTIVE_PROFILE" "$BUFFER_MIB" "$BUFFER_SOURCE"
    if [ -n "$REQUIRED_BUFFER_MIB" ]; then printf '两倍带宽时延积  %s MiB（最低按 4 计算）\n' "$REQUIRED_BUFFER_MIB"; fi
    if [ "$MEM_MB" = 0 ]; then warn "无法读取内存信息，禁止正式调优。"; fi
}

show_qdiscs() {
    if ! command -v tc >/dev/null 2>&1; then warn "缺少 tc，无法核对实际队列。"; return 0; fi
    printf '\n活动网卡根队列及子队列（单独列示，不计入 sysctl 校验）\n'
    found=0
    for iface_path in /sys/class/net/*; do
        [ -e "$iface_path" ] || continue
        iface=${iface_path##*/}
        if show_interface_queues "$iface"; then found=1
        else warn "无法读取 $iface 的实际根队列。"
        fi
    done
    [ "$found" = 1 ] || warn "未读到活动网卡队列。"
}

old_limits_notice() {
    for lf in /etc/security/limits.d/99-vps-optimize.conf /etc/profile.d/99-vps-optimize.sh \
        /etc/systemd/system.conf.d/99-vps-optimize.conf /etc/systemd/user.conf.d/99-vps-optimize.conf; do
        if [ -f "$lf" ]; then warn "发现历史句柄配置，保留原状 $lf"; fi
    done
}

boot_report() {
    if [ -f "$CONFIG_FILE" ]; then
        info "独立配置 $CONFIG_FILE"
        grep -E '^# (Profile|Buffer|Input):' "$CONFIG_FILE" || :
        if [ -f "/run/sysctl.d/${CONFIG_FILE##*/}" ]; then warn "发现同名临时配置，请核对启动加载顺序。"; fi
    elif [ -f "$MAIN_FILE" ] && grep -Fxq "$BEGIN_TAG" "$MAIN_FILE"; then
        info "系统主配置中存在受管块。"
    else
        info "尚无脚本生成的配置。"
    fi
    case "$INIT_SYSTEM" in
        systemd)
            bootstate=$(systemctl is-enabled systemd-sysctl.service 2>/dev/null || :)
            case "$bootstate" in
                static|enabled|indirect) info "systemd-sysctl.service 状态 $bootstate" ;;
                *) warn "未确认 systemd-sysctl 开机加载，状态 ${bootstate:-未知}。" ;;
            esac ;;
        openrc)
            if [ "$(service_state sysctl)" = enabled ] || [ "$(service_state procps)" = enabled ]; then
                info "OpenRC 的 boot 运行级别已有参数加载服务。"
            else warn "未确认 OpenRC 的 boot 运行级别加载 sysctl。"
            fi ;;
        *) warn "无法判断本机启动加载方式。" ;;
    esac
    check_alpine_module_persistence
    old_limits_notice
    info "启动检查仅核对配置与服务，实际重启后可用 --verify 再核实。"
}

show_status() {
    ADMIN_KEYS=$(admin_settings) || { ADMIN_KEYS=""; warn "未能完整读取管理员配置来源。"; }
    printf '\n当前内核参数\n'
    for k in net.ipv4.tcp_available_congestion_control net.ipv4.tcp_congestion_control net.core.default_qdisc \
        net.ipv4.tcp_mtu_probing \
        net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.core.somaxconn \
        net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog fs.file-max; do
        current=$(read_key "$k") || current=不可读
        printf '  %s = %s\n' "$k" "$current"
        sources=$(admin_sources "$k")
        if [ -n "$sources" ]; then printf '    管理员配置来源 %s\n' "$sources"; fi
    done
    show_qdiscs
    if command -v ss >/dev/null 2>&1; then
        printf '\n活动 TCP 拥塞算法样本\n'
        ss -tin 2>/dev/null | awk '$1~/^(cubic|reno|bbr[0-9]*|vegas|dctcp)$/ {hits[$1]++;if(++n==50) exit}
            END {for(a in hits) print "  "a,hits[a]; if(!n)print "  未取到可识别样本"}'
    else warn "缺少 ss，无法核实活动 TCP 连接的算法。"
    fi
    boot_report
    snapshot_access || return 0
    latest_id=$(active_ids | sed -n '1p')
    if [ -n "$latest_id" ]; then info "最近可恢复快照 $latest_id"; fi
    return 0
}

diagnose() {
    show_status
    case "$(read_key net.ipv4.tcp_congestion_control)" in
        bbr|bbr[0-9]*) info "BBR 已作为新建 TCP 连接的默认算法。" ;;
        *) if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
               info "BBR 可用，当前默认使用其他算法。"
           else warn "当前没有检测到已注册的 BBR。"
           fi ;;
    esac
    printf '\n资源和网络累计计数\n'
    if [ -r /proc/meminfo ]; then
        awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/ {printf "  %-15s %.1f MiB\n",$1,$2/1024}' /proc/meminfo
    fi
    printf '  当前进程句柄软上限 %s    硬上限 %s\n' "$(ulimit -Sn)" "$(ulimit -Hn)"
    if [ -r /proc/sys/fs/file-nr ]; then
        awk 'NF>=3 {print "  系统句柄使用量 / 上限", $1-$2, "/", $3}' /proc/sys/fs/file-nr
    fi
    if [ -r /proc/net/snmp ]; then
        awk '$1=="Tcp:" && !header {for(i=2;i<=NF;i++) pos[$i]=i;header=1;next}
            $1=="Tcp:" && pos["RetransSegs"] && pos["OutSegs"] {
                print "  TCP 重传段数",$(pos["RetransSegs"]),"  发出段数",$(pos["OutSegs"]); exit
            }' /proc/net/snmp
    fi
    if [ -r /proc/net/dev ]; then
        awk 'NR>2 {sub(/^[ \t]+/,"");gsub(/:/," "); if(NF>=17) print "  "$1,"接收丢弃",$5,"发送丢弃",$13,"接收错误",$4,"发送错误",$12}' /proc/net/dev
    fi
    info "以上为累计计数，不能直接当作当前链路丢包率。"
}

verify_current() {
    check_inputs && check_managed_files || return 1
    if [ -z "$MANAGED_INPUT" ]; then
        error "未找到可验证的配置。"
        return 1
    fi
    failures=0
    checked=0
    while IFS='=' read -r lhs rhs; do
        case "$lhs" in ""|\#*) continue ;; esac
        k=$(normalize_sysctl_value "$lhs")
        expected=$(normalize_sysctl_value "$rhs")
        if now=$(read_key "$k") && [ "$now" = "$expected" ]; then
            printf '  [OK] %s = %s\n' "$k" "$now"
        else
            error "$k 期望 $expected，当前 ${now:-不可读}"
            failures=$((failures + 1))
        fi
        checked=$((checked + 1))
    done <<VERIFY_END
$MANAGED_INPUT
VERIFY_END
    show_qdiscs
    boot_report
    if [ "$checked" -lt 1 ] || [ "$failures" -gt 0 ]; then
        error "校验失败，检查 $checked 项，异常 $failures 项。"
        return 1
    fi
    if [ "$snapshot_partial" = 1 ]; then
        warn "仅完成部分校验：$checked 项运行值符合配置，快照未核对。"
        return 4
    fi
    if [ "$seen_dropin" = 0 ] && [ "$seen_main" = 0 ]; then
        info "没有可对照的受管文件快照。"
    fi
    info "参数验证通过，$checked 项运行值符合当前配置。"
}

run_apply() {
    check_inputs && check_managed_files && preflight_fq_interface || return 1
    old_limits_notice
    if [ "$DRY_RUN" = 1 ]; then
        if [ "$IS_CONTAINER" = 1 ]; then warn "容器中仅预览估算，正式执行只诊断。"; fi
        build_plan || return 1
        info "预览完成。未写入系统，模块和写权限未实际测试。"
        return 0
    fi
    [ "$MEM_MB" -gt 0 ] || return 1
    [ "$KERNEL_MISMATCH" = 0 ] || { error "Alpine 同类内核与模块版本不一致，请先核对运行内核。"; return 1; }
    acquire_lock && check_inputs && check_managed_files && new_stage || return 1
    build_plan && stage_configs || return 1
    TX=$STAGE
    : > "$TX/ready" || return 1
    apply_values && verify_plan || return 1
    for role in dropin main; do
        [ -f "$TX/$role.changed" ] || continue
        role_path "$role"
        install_image "$TX/$role.before" "$TX/$role.after" || return 1
    done
    enable_openrc && apply_interface_fq && verify_plan || return 1
    if [ ! -s "$TX/runtime" ] && [ ! -f "$TX/dropin.changed" ] && [ ! -f "$TX/main.changed" ] &&
        [ ! -f "$TX/added-service" ] && [ ! -f "$TX/interface-fq-before" ]; then
        rm -f "$TX/ready" || return 1
        TX=""
        info "现有配置已符合目标，无变更，不占用快照。"
    else
        : > "$TX/committed" || return 1
        info "调优完成，已复核 $checked 项。快照 ${TX##*/}。"
        TX=""
        STAGE=""
        prune_backups
    fi
    check_alpine_module_persistence
    info "检查 sh $0 --verify    诊断 sh $0 --diagnose    回滚预览 sh $0 --restore-preview"
}

main() {
    parse_args "$@"
    case "$ACTION" in
        version) printf '%s\n' "$SCRIPT_VERSION"; return 0 ;;
        help) usage; return 0 ;;
        list-backups) list_backups; return ;;
        restore-preview) restore_selected; return ;;
    esac
    [ "$(uname -s)" = Linux ] || { error "仅支持 Linux。"; return 1; }
    detect_os
    detect_init
    detect_container
    detect_resources
    select_profile
    calculate_buffer
    show_system
    check_kernel_modules
    case "$ACTION" in
        diagnose) diagnose; return ;;
        status) show_status; return ;;
        verify) verify_current; return ;;
    esac
    if [ "$DRY_RUN" = 0 ]; then
        if [ "$IS_CONTAINER" = 1 ]; then
            warn "检测到容器，已跳过写操作和模块加载。"
            diagnose
            return 3
        fi
        if awk '$5=="/proc/sys" && $6~/^ro(,|$)/ {ro=1} END{exit !ro}' /proc/self/mountinfo 2>/dev/null; then
            warn "内核参数目录为只读，已跳过写操作。"
            diagnose
            return 3
        fi
        [ "$(id -u)" = 0 ] || { error "写入需要 root。可先运行 --dry-run。"; return 1; }
        for tool in sysctl awk sed grep cmp cp stat mktemp sort; do
            command -v "$tool" >/dev/null 2>&1 || { error "缺少 $tool，请用本机包管理器安装后重试。"; return 1; }
        done
    fi
    if [ "$ACTION" = restore ]; then restore_selected; else run_apply; fi
}

main "$@"
