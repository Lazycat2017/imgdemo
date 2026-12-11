#!/bin/bash
#############################################################
# 多功能隧道转发管理脚本 v1.2
# 核心功能：
#   1. IPv4 / IPv6 GRE (ip6gre) 隧道创建、状态监控与持久化
#   2. 直连端口转发 (iptables DNAT/SNAT + DDNS 动态解析守护)
#   3. GRE 隧道端口转发 (nftables + TCP MSS 自动钳制)
#   4. BBR / BBR v3 (XanMod) 拥塞控制与高带宽跨境 TCP 缓冲区调优
#   5. 首次运行自动安装快捷命令，输入 r 随时打开管理菜单
#############################################################

red="\033[31m"
green="\033[32m"
yellow="\033[33m"
cyan="\033[36m"
bold="\033[1m"
reset="\033[0m"

BASE_DIR=/etc/tunnel-forward
FORWARD_CONF=$BASE_DIR/forward.conf                        # iptables 直连转发规则
GRE_CONF=$BASE_DIR/gre-forward.conf                        # GRE 隧道转发规则
TUNNEL_CONF=$BASE_DIR/tunnels.conf                         # 已创建的隧道记录
BBR_SYSCTL_CONF=/etc/sysctl.d/95-tunnel-forward-bbr.conf   # BBR 与 TCP 调优配置
BBR_MODULES_CONF=/etc/modules-load.d/tunnel-forward-bbr.conf
BBR_ORIG_CONF=$BASE_DIR/bbr-orig.conf                      # BBR 启用前内核参数快照
XANMOD_KEY_URL=https://dl.xanmod.org/archive.key
XANMOD_REPO=https://deb.xanmod.org
XANMOD_KEYRING=/etc/apt/keyrings/xanmod-archive-keyring.gpg
XANMOD_LIST=/etc/apt/sources.list.d/xanmod-release.list

# ======================== 输出与目录辅助 ========================

msg_info() { printf '%b%s%b\n' "${cyan}>> " "$*" "${reset}"; }
msg_ok()   { printf '%b%s%b\n' "${green}✓ " "$*" "${reset}"; }
msg_warn() { printf '%b%s%b\n' "${yellow}警告: " "$*" "${reset}" >&2; }
msg_hint() { printf '%b%s%b\n' "${yellow}提示: " "$*" "${reset}"; }
msg_err()  { printf '%b%s%b\n' "${red}错误: " "$*" "${reset}" >&2; }

# 全局 umask 为 077（保护 $BASE_DIR 私有配置），创建系统公共目录时须显式使用 022。
ensure_public_dir() {
    local dir
    for dir in "$@"; do
        (umask 022 && mkdir -p -- "$dir") || return 1
    done
}

# ======================== 依赖检查 ========================

check_and_install() {
    local cmd=$1 pkg_debian=$2 pkg_rhel=$3 pkg_arch=${4:-$2}
    if command -v "$cmd" &>/dev/null; then
        return 0
    fi
    msg_info "未检测到依赖命令 ${cmd}，正在自动安装..."
    if command -v apt-get &>/dev/null; then
        if [[ "${_apt_updated:-0}" == 0 ]]; then
            apt-get update -qq >/dev/null 2>&1
            _apt_updated=1
        fi
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg_debian" >/dev/null 2>&1
    elif command -v dnf &>/dev/null; then
        dnf install -y -q "$pkg_rhel" >/dev/null 2>&1
    elif command -v yum &>/dev/null; then
        yum install -y -q "$pkg_rhel" >/dev/null 2>&1
    elif command -v pacman &>/dev/null; then
        pacman -S --needed --noconfirm "$pkg_arch" >/dev/null 2>&1
    else
        msg_err "无法识别系统包管理器，请手动安装 $cmd"
        return 1
    fi
    if command -v "$cmd" &>/dev/null; then
        msg_ok "依赖 $cmd 安装成功"
    else
        msg_err "依赖 $cmd 自动安装失败，请手动安装后重试"
        return 1
    fi
}

# ======================== 工具与校验函数 ========================

get_local_ipv4() {
    local addrs pub_ip
    addrs=$(ip -o -4 addr show scope global 2>/dev/null \
        | awk '$2 !~ /^(lo|docker|br-|veth|tun|tap|virbr|wg|tailscale|gre|ip6gre|sit)/ { sub(/\/.*/, "", $4); print $4 }')
    pub_ip=$(printf '%s\n' "$addrs" \
        | grep -Ev '(^$)|(^127\.)|(^10\.)|(^169\.254\.)|(^172\.(1[6-9]|2[0-9]|3[01])\.)|(^192\.168\.)|(^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)' \
        | head -n1)
    if [[ -n "$pub_ip" ]]; then
        printf '%s\n' "$pub_ip"
    else
        printf '%s\n' "$addrs" | grep -v '^$' | head -n1
    fi
}

get_local_ipv6() {
    ip -o -6 addr show scope global 2>/dev/null \
        | grep -v ' deprecated ' \
        | awk '$2 !~ /^(lo|docker|br-|veth|tun|tap|virbr|wg|tailscale|gre|ip6gre|sit)/ { sub(/\/.*/, "", $4); print $4; exit }'
}

is_valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

is_valid_port_range() {
    [[ "$1" =~ ^[0-9]{1,5}-[0-9]{1,5}$ ]] || return 1
    local first=${1%-*} last=${1#*-}
    is_valid_port "$first" && is_valid_port "$last" && (( 10#$first <= 10#$last ))
}

is_valid_port_spec() {
    is_valid_port "$1" || is_valid_port_range "$1"
}

normalize_port_spec() {
    is_valid_port_spec "$1" || return 1
    if [[ "$1" == *-* ]]; then
        local first=${1%-*} last=${1#*-}
        if (( 10#$first == 10#$last )); then
            printf '%d\n' "$((10#$first))"
        else
            printf '%d-%d\n' "$((10#$first))" "$((10#$last))"
        fi
    else
        printf '%d\n' "$((10#$1))"
    fi
}

is_valid_ipv4() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local octet parts=()
    IFS=. read -r -a parts <<< "$1"
    for octet in "${parts[@]}"; do
        [[ "$octet" == 0 || "$octet" != 0* ]] || return 1
        (( 10#$octet <= 255 )) || return 1
    done
}

is_valid_ipv6() {
    local addr=$1 tail left right group count=0 parts=()
    # IPv4 嵌入地址占两个 16 位分组。
    if [[ "$addr" == *.* ]]; then
        tail=${addr##*:}
        is_valid_ipv4 "$tail" || return 1
        addr="${addr%:*}:0:0"
    fi
    [[ "$addr" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    if [[ "$addr" == *::* ]]; then
        left=${addr%%::*}
        right=${addr#*::}
        [[ "$right" != *::* && "$left" != :* && "$left" != *: && "$right" != :* && "$right" != *: ]] || return 1
        for tail in "$left" "$right"; do
            [[ -z "$tail" ]] && continue
            IFS=: read -r -a parts <<< "$tail"
            for group in "${parts[@]}"; do
                [[ "$group" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                ((count+=1))
            done
        done
        (( count < 8 ))
    else
        [[ "$addr" != :* && "$addr" != *: ]] || return 1
        IFS=: read -r -a parts <<< "$addr"
        [[ ${#parts[@]} -eq 8 ]] || return 1
        for group in "${parts[@]}"; do
            [[ "$group" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        done
    fi
}

is_valid_tunnel_name() {
    [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ ]] || return 1
    case "$1" in
        lo|gre0|gretap0|erspan0|ip6gre0|ip6gretap0|ip6tnl0|sit0|tunl0) return 1 ;;
    esac
}

is_valid_ipv4_cidr() {
    [[ "$1" == */* ]] || return 1
    local addr=${1%/*} prefix=${1##*/}
    is_valid_ipv4 "$addr" && [[ "$prefix" =~ ^[0-9]{1,2}$ ]] && (( 10#$prefix >= 1 && 10#$prefix <= 32 ))
}

prefix_to_netmask() {
    local prefix=$1 mask
    [[ "$prefix" =~ ^[0-9]{1,2}$ ]] && (( 10#$prefix <= 32 )) || return 1
    mask=$(( (0xffffffff << (32 - 10#$prefix)) & 0xffffffff ))
    printf '%d.%d.%d.%d\n' "$(( (mask >> 24) & 255 ))" "$(( (mask >> 16) & 255 ))" "$(( (mask >> 8) & 255 ))" "$(( mask & 255 ))"
}

enable_ip_forward() {
    # 本脚本转发 IPv4 载荷；GRE 外层使用 IPv6 无需开启全局 IPv6 路由。
    local conf=/etc/sysctl.d/90-tunnel-forward.conf tmp
    msg_info "开启 IPv4 内核转发 (net.ipv4.ip_forward=1)..."
    ensure_public_dir /etc/sysctl.d || {
        msg_err "无法创建 /etc/sysctl.d 目录"
        return 1
    }
    tmp=$(mktemp "${conf}.XXXXXX") || return 1
    if ! printf 'net.ipv4.ip_forward=1\n' > "$tmp" ||
       ! sysctl -w net.ipv4.ip_forward=1 >/dev/null ||
       ! chmod 0644 "$tmp" || ! mv -f -- "$tmp" "$conf"; then
        rm -f -- "$tmp"
        msg_err "无法开启或持久化 IPv4 内核转发配置"
        return 1
    fi
}

# 检测已有 GRE 隧道并返回列表（过滤系统默认虚拟接口和 @NONE 后缀）
list_gre_tunnels() {
    {
        ip -d link show type gre 2>/dev/null
        ip -d link show type ip6gre 2>/dev/null
    } | grep -E "^[0-9]+:" \
      | awk -F'[: @]+' '{print $2}' \
      | grep -Ev '^(lo|gre0|gretap0|erspan0|ip6gre0|ip6gretap0|ip6tnl0|sit0|tunl0)$' \
      | grep -v '^$' \
      | sort -u
}

# 获取隧道类型: gre 或 ip6gre
get_tunnel_type() {
    ip -d link show "$1" 2>/dev/null | awk '
        $1 == "link/gre6" { print "ip6gre"; found=1; exit }
        $1 == "link/gre" { print "gre"; found=1; exit }
        END { if (!found) print "unknown" }
    '
}

# 获取隧道内网 CIDR (例如 10.10.1.1/24)
get_tunnel_cidr() {
    ip -4 addr show dev "$1" 2>/dev/null | awk '$1 == "inet" { print $2; exit }'
}

# 获取隧道内网 IPv4 地址 (不含掩码前缀)
get_tunnel_ip() {
    local cidr
    cidr=$(get_tunnel_cidr "$1")
    printf '%s\n' "${cidr%/*}"
}

show_banner() {
    local ipv4 ipv6 tunnels
    ipv4=$(get_local_ipv4)
    ipv6=$(get_local_ipv6)
    tunnels=$(list_gre_tunnels)

    clear
    echo -e "${bold}${cyan}"
    echo "╔════════════════════════════════════════════════════════════╗"
    echo "║               多功能隧道转发管理脚本 v1.2                  ║"
    echo "║                                                            ║"
    echo "║  功能: GRE 隧道管理 / 直连转发 / GRE 隧道转发 / BBR 加速   ║"
    echo "║  引擎: IPv4 GRE / IPv6 GRE (ip6gre) / iptables / nftables  ║"
    echo "╚════════════════════════════════════════════════════════════╝"
    echo -e "${reset}"
    echo -e "  本机 IPv4: ${ipv4:+${green}${ipv4}${reset}}${ipv4:-${yellow}未检测到${reset}}"
    echo -e "  本机 IPv6: ${ipv6:+${green}${ipv6}${reset}}${ipv6:-${yellow}未检测到${reset}}"
    echo -e "  TCP 加速:  $(get_bbr_banner_status)"
    if [[ -n "$tunnels" ]]; then
        echo -e "  已有隧道:  ${yellow}${tunnels//$'\n'/, }${reset}"
    fi
    echo -e "  快捷命令:  输入 ${green}r${reset} 可随时打开本管理菜单"
    echo ""
}

# ======================== 模块1: GRE 隧道管理 ========================

create_ipv4_gre() { create_gre_tunnel gre; }
create_ipv6_gre() { create_gre_tunnel ip6gre; }

create_gre_tunnel() {
    local tun_type=$1 tun_label tun_name local_addr remote_addr local_inner prefix mtu_val default_addr tmp
    if [[ "$tun_type" == gre ]]; then
        tun_label="IPv4 GRE"
    else
        tun_label="IPv6 GRE (ip6gre)"
    fi
    echo -e "\n${bold}=== 创建 $tun_label 隧道 ===${reset}\n"

    read -r -p "隧道接口名称 (1-15 位字符) [默认: tun-gre]: " tun_name || return 1
    tun_name=${tun_name:-tun-gre}
    if ! is_valid_tunnel_name "$tun_name"; then
        msg_err "接口名称须为 1-15 位字母、数字、点、下划线或连字符，且不能使用系统保留接口名"
        return 1
    fi
    if ip link show "$tun_name" &>/dev/null; then
        msg_err "网络接口 $tun_name 已存在，请更换名称或先删除旧隧道"
        return 1
    fi

    if [[ "$tun_type" == gre ]]; then
        default_addr=$(get_local_ipv4)
        read -r -p "本端外层 IPv4 地址 (NAT 机型请填网卡内网 IP)${default_addr:+ [默认: $default_addr]}: " local_addr || return 1
        local_addr=${local_addr:-$default_addr}
        read -r -p "对端外层公网 IPv4 地址: " remote_addr || return 1
        if ! is_valid_ipv4 "$local_addr" || ! is_valid_ipv4 "$remote_addr"; then
            msg_err "本端或对端 IPv4 地址格式无效"
            return 1
        fi
    else
        default_addr=$(get_local_ipv6)
        read -r -p "本端外层 IPv6 地址${default_addr:+ [默认: $default_addr]}: " local_addr || return 1
        local_addr=${local_addr:-$default_addr}
        read -r -p "对端外层 IPv6 地址: " remote_addr || return 1
        if ! is_valid_ipv6 "$local_addr" || ! is_valid_ipv6 "$remote_addr"; then
            msg_err "本端或对端 IPv6 地址格式无效"
            return 1
        fi
    fi
    if [[ "$local_addr" == "$remote_addr" ]]; then
        msg_err "对端外层地址不能与本端外层地址相同"
        return 1
    fi

    msg_hint "两端隧道内网 IP 须处于同一网段且互不冲突 (例如本端 10.10.1.1/24，对端 10.10.1.2/24)"
    read -r -p "本端隧道内网 IP (CIDR 格式) [默认: 10.10.1.1/24]: " local_inner || return 1
    local_inner=${local_inner:-10.10.1.1/24}
    if ! is_valid_ipv4_cidr "$local_inner"; then
        msg_err "隧道内网地址须为有效 IPv4/前缀长度 (例如 10.10.1.1/24 或 10.10.1.1/30)"
        return 1
    fi
    prefix=$((10#${local_inner##*/}))
    if (( prefix < 8 )); then
        msg_err "隧道内网掩码前缀长度过小 (建议 /24 或 /30，最小 /8)，以免覆盖公网路由"
        return 1
    fi
    local_inner="${local_inner%/*}/$prefix"

    [[ "$tun_type" == gre ]] && mtu_val=1450 || mtu_val=1400
    read -r -p "隧道 MTU (68-65535) [默认: $mtu_val]: " tmp || return 1
    mtu_val=${tmp:-$mtu_val}
    if ! [[ "$mtu_val" =~ ^[0-9]{2,5}$ ]] || (( 10#$mtu_val < 68 || 10#$mtu_val > 65535 )); then
        msg_err "隧道 MTU 须为 68-65535 之间的整数 (建议 IPv4 GRE 填 1450，ip6gre 填 1400)"
        return 1
    fi
    mtu_val=$((10#$mtu_val))

    with_forward_lock create_gre_tunnel_unlocked "$tun_type" "$tun_name" "$local_addr" "$remote_addr" "$local_inner" "$mtu_val" || return 1
    msg_ok "隧道创建成功: $tun_name ($tun_type) | $local_addr → $remote_addr | 内网 $local_inner | MTU $mtu_val"
    ask_persist_tunnel "$tun_name" "$tun_type" "$local_addr" "$remote_addr" "$local_inner" "$mtu_val" || {
        msg_warn "隧道已在当前系统生效，但开机持久化配置未完成"
        return 1
    }
}

# 调用方持有共享锁，接口检查、创建和记录提交不能与另一个创建或删除交错。
create_gre_tunnel_unlocked() {
    local tun_type=$1 tun_name=$2 local_addr=$3 remote_addr=$4 local_inner=$5 mtu_val=$6 module tmp
    if ip link show "$tun_name" &>/dev/null; then
        msg_err "网络接口 $tun_name 已存在"
        return 1
    fi
    [[ "$tun_type" == gre ]] && module=ip_gre || module=ip6_gre
    modprobe "$module" || {
        msg_err "无法加载内核模块 ${module}，请确认当前内核支持 $tun_type 隧道"
        return 1
    }
    if [[ "$tun_type" == gre ]]; then
        ip tunnel add "$tun_name" mode gre remote "$remote_addr" local "$local_addr" ttl 255 || {
            msg_err "创建 IPv4 GRE 隧道接口 $tun_name 失败"
            return 1
        }
    else
        ip link add "$tun_name" type ip6gre local "$local_addr" remote "$remote_addr" ttl 255 encaplimit none || {
            msg_err "创建 IPv6 GRE (ip6gre) 隧道接口 $tun_name 失败"
            return 1
        }
    fi
    if ! ip addr add "$local_inner" dev "$tun_name" || ! ip link set "$tun_name" mtu "$mtu_val" up; then
        msg_err "配置隧道内网地址或 MTU 失败，正在清理新接口 $tun_name"
        ip link del "$tun_name" || msg_err "清理接口失败，请手动检查接口 $tun_name"
        return 1
    fi

    tmp=$(mktemp "${TUNNEL_CONF}.XXXXXX") || { ip link del "$tun_name"; return 1; }
    if ! awk -F'|' -v name="$tun_name" '$1 != name' "$TUNNEL_CONF" > "$tmp" ||
       ! printf '%s|%s|%s|%s|%s|%s\n' "$tun_name" "$tun_type" "$local_addr" "$remote_addr" "$local_inner" "$mtu_val" >> "$tmp" ||
       ! mv "$tmp" "$TUNNEL_CONF"; then
        rm -f "$tmp"
        ip link del "$tun_name"
        msg_err "保存隧道配置记录失败，已回滚新接口 $tun_name"
        return 1
    fi
}

render_tunnel_netdev() {
    local tun_name=$1 tun_type=$2 local_addr=$3 remote_addr=$4 mtu_val=$5
    printf '%s\n' \
        "[NetDev]" \
        "Name=$tun_name" \
        "Kind=$tun_type" \
        "MTUBytes=$mtu_val" \
        "" \
        "[Tunnel]" \
        "Independent=yes" \
        "Local=$local_addr" \
        "Remote=$remote_addr" \
        "TTL=255"
    [[ "$tun_type" != ip6gre ]] || printf '%s\n' 'EncapsulationLimit=none'
}

render_tunnel_ifupdown() {
    local tun_name=$1 tun_type=$2 local_addr=$3 remote_addr=$4 inner_ip=$5 mtu_val=$6 mask
    mask=$(prefix_to_netmask "${inner_ip##*/}") || return 1
    printf '%s\n' \
        "auto $tun_name" \
        "iface $tun_name inet static" \
        "    address ${inner_ip%/*}" \
        "    netmask $mask"
    if [[ "$tun_type" == gre ]]; then
        printf '%s\n' "    pre-up ip link show dev $tun_name >/dev/null 2>&1 || ip tunnel add $tun_name mode gre remote $remote_addr local $local_addr ttl 255"
    else
        printf '%s\n' "    pre-up ip link show dev $tun_name >/dev/null 2>&1 || ip link add $tun_name type ip6gre local $local_addr remote $remote_addr ttl 255 encaplimit none"
    fi
    printf '%s\n' \
        "    post-up ip link set dev $tun_name mtu $mtu_val" \
        "    post-down ip link del $tun_name"
}

ask_persist_tunnel() {
    local tun_name=$1 tun_type=$2 local_addr=$3 remote_addr=$4 inner_ip=$5 mtu_val=$6 persist_choice
    echo ""
    echo -e "${bold}请选择隧道持久化方式（确保系统重启后自动恢复）:${reset}"
    echo "  1) systemd-networkd (推荐 Ubuntu 18.04+ / Debian 11+ 等现代系统)"
    echo "  2) ifupdown (适用于使用 /etc/network/interfaces 的传统 Debian 系统)"
    echo "  3) 不持久化 (仅当前运行有效，重启后失效)"
    read -r -p "请输入编号 [默认: 3]: " persist_choice || return 1
    with_forward_lock persist_tunnel_unlocked "$tun_name" "$tun_type" "$local_addr" "$remote_addr" "$inner_ip" "$mtu_val" "${persist_choice:-3}"
}

persist_tunnel_unlocked() {
    local tun_name=$1 tun_type=$2 local_addr=$3 remote_addr=$4 inner_ip=$5 mtu_val=$6 persist_choice=$7
    ip link show "$tun_name" &>/dev/null || {
        msg_err "隧道 $tun_name 已不存在，未写入持久化配置"
        return 1
    }
    case ${persist_choice:-3} in
    1)
        command -v systemctl >/dev/null && systemctl cat systemd-networkd.service >/dev/null 2>&1 || {
            msg_err "当前系统未安装 systemd-networkd，无法使用此持久化方式"
            return 1
        }
        local netdev_file="/etc/systemd/network/10-${tun_name}.netdev"
        local network_file="/etc/systemd/network/10-${tun_name}.network" tmp_dir
        if [[ -e "$netdev_file" || -e "$network_file" ]]; then
            msg_err "同名 systemd-networkd 配置文件已存在，为安全起见未覆盖原文件"
            return 1
        fi
        ensure_public_dir /etc/systemd/network || {
            msg_err "无法创建 /etc/systemd/network 目录"
            return 1
        }
        tmp_dir=$(mktemp -d /etc/systemd/network/.tunnel-forward.XXXXXX) || return 1
        if ! render_tunnel_netdev "$tun_name" "$tun_type" "$local_addr" "$remote_addr" "$mtu_val" > "$tmp_dir/tunnel.netdev" ||
           ! printf '[Match]\nName=%s\n\n[Network]\nAddress=%s\n' "$tun_name" "$inner_ip" > "$tmp_dir/tunnel.network" ||
           ! chmod 0644 "$tmp_dir/tunnel.netdev" "$tmp_dir/tunnel.network" ||
           ! mv "$tmp_dir/tunnel.netdev" "$netdev_file" || ! mv "$tmp_dir/tunnel.network" "$network_file" ||
           ! systemctl enable systemd-networkd >/dev/null 2>&1; then
            rm -f "$tmp_dir/tunnel.netdev" "$tmp_dir/tunnel.network" "$netdev_file" "$network_file"
            rmdir "$tmp_dir"
            msg_err "写入或启用 systemd-networkd 持久化配置失败"
            return 1
        fi
        rmdir "$tmp_dir"
        msg_ok "已保存 systemd-networkd 持久化配置，并设为开机自启"
        ;;
    2)
        command -v ifup >/dev/null && [[ -f /etc/network/interfaces ]] || {
            msg_err "当前系统未配置 ifupdown (/etc/network/interfaces 不存在)"
            return 1
        }
        local iface_file="/etc/network/interfaces.d/$tun_name" tmp has_glob_src=0 has_dir_src=0
        [[ ! -e "$iface_file" ]] || {
            msg_err "同名 ifupdown 配置文件 ($iface_file) 已存在，未覆盖原文件"
            return 1
        }
        grep -Eq '^[[:space:]]*source[[:space:]]+["'\'']?/etc/network/interfaces\.d/\*["'\'']?([[:space:]]|$)' /etc/network/interfaces && has_glob_src=1
        grep -Eq '^[[:space:]]*source-directory[[:space:]]+["'\'']?/etc/network/interfaces\.d/?["'\'']?([[:space:]]|$)' /etc/network/interfaces && has_dir_src=1
        if [[ "$has_dir_src" == 1 && "$has_glob_src" == 0 && "$tun_name" == *.* ]]; then
            msg_err "当前系统使用 source-directory 加载 interfaces.d，不支持接口名包含点号 (.)；请改用 systemd-networkd 或不含点号的接口名"
            return 1
        fi
        ensure_public_dir /etc/network/interfaces.d || {
            msg_err "无法创建 /etc/network/interfaces.d 目录"
            return 1
        }
        tmp=$(mktemp "${iface_file}.XXXXXX") || return 1
        if ! render_tunnel_ifupdown "$tun_name" "$tun_type" "$local_addr" "$remote_addr" "$inner_ip" "$mtu_val" > "$tmp" ||
           ! chmod 0644 "$tmp" || ! mv "$tmp" "$iface_file"; then
            rm -f "$tmp"
            msg_err "写入 ifupdown 配置文件 ($iface_file) 失败"
            return 1
        fi
        if [[ "$has_glob_src" == 0 && "$has_dir_src" == 0 ]]; then
            if ! printf '\nsource /etc/network/interfaces.d/*\n' >> /etc/network/interfaces; then
                rm -f "$iface_file"
                msg_err "更新 /etc/network/interfaces 引入规则失败"
                return 1
            fi
        fi
        msg_ok "已通过 ifupdown 保存持久化配置 ($iface_file)"
        ;;
    3|'') msg_hint "未配置持久化，隧道将在系统重启后失效" ;;
    *) msg_err "无效的持久化选项: $persist_choice"; return 1 ;;
    esac
}

delete_tunnel() {
    echo -e "\n${bold}=== 删除 GRE 隧道 ===${reset}\n"
    local tunnels tun ttype tcidr choice confirm del_tun
    local tun_arr=()
    tunnels=$(list_gre_tunnels)
    [[ -n "$tunnels" ]] || { msg_hint "当前没有已创建的 GRE 隧道"; return 0; }
    while IFS= read -r tun; do
        tun_arr+=("$tun")
        ttype=$(get_tunnel_type "$tun")
        tcidr=$(get_tunnel_cidr "$tun")
        printf '  %s) %s  [类型: %s, 内网: %s]\n' "${#tun_arr[@]}" "$tun" "$ttype" "${tcidr:-未配置}"
    done <<< "$tunnels"
    echo ""
    read -r -p "请选择要删除的隧道编号: " choice || return 1
    if ! [[ "$choice" =~ ^[0-9]{1,6}$ ]] || (( 10#$choice < 1 || 10#$choice > ${#tun_arr[@]} )); then
        msg_err "无效的隧道编号"
        return 1
    fi
    del_tun=${tun_arr[$((10#$choice-1))]}
    is_valid_tunnel_name "$del_tun" || {
        msg_err "接口名称 $del_tun 不受本脚本支持，请手动处理"
        return 1
    }
    read -r -p "确认删除隧道 $del_tun 及其关联的 GRE 转发规则？[y/N]: " confirm || return 1
    [[ "$confirm" == y || "$confirm" == Y ]] || { msg_hint "已取消删除操作"; return 0; }

    with_forward_lock delete_selected_tunnel "$del_tun"
}

delete_selected_tunnel() {
    local del_tun=$1 candidate backup records changed=0
    ip link show "$del_tun" &>/dev/null || {
        msg_err "隧道 $del_tun 已不存在"
        return 1
    }
    backup=$(mktemp "$BASE_DIR/.gre-delete-backup.XXXXXX") || return 1
    candidate=$(mktemp "$BASE_DIR/.gre-delete.XXXXXX") || { rm -f "$backup"; return 1; }
    records=$(mktemp "$BASE_DIR/.tunnels-delete.XXXXXX") || { rm -f "$backup" "$candidate"; return 1; }
    if ! cp "$GRE_CONF" "$backup" ||
       ! awk -F'|' -v name="$del_tun" '$4 != name' "$GRE_CONF" > "$candidate" ||
       ! awk -F'|' -v name="$del_tun" '$1 != name' "$TUNNEL_CONF" > "$records"; then
        rm -f "$backup" "$candidate" "$records"
        msg_err "准备隧道删除事务文件失败"
        return 1
    fi
    # 先移除实时与开机转发规则，失败则保留接口和原记录。
    if ! cmp -s "$candidate" "$GRE_CONF"; then
        if ! commit_gre_config_unlocked "$candidate"; then
            rm -f "$backup" "$candidate" "$records"
            return 1
        fi
        changed=1
    fi
    if ! ip link del "$del_tun" || ip link show "$del_tun" &>/dev/null; then
        msg_err "删除隧道接口 $del_tun 失败，正在恢复关联转发规则"
        if [[ "$changed" == 1 ]]; then
            commit_gre_config_unlocked "$backup" || msg_err "恢复转发规则失败，请立即手动检查防火墙配置"
        fi
        rm -f "$backup" "$candidate" "$records"
        return 1
    fi
    rm -f "$backup" "$candidate"
    if ! rm -f "/etc/systemd/network/10-${del_tun}.netdev" "/etc/systemd/network/10-${del_tun}.network" "/etc/network/interfaces.d/${del_tun}" ||
       ! mv "$records" "$TUNNEL_CONF"; then
        rm -f "$records"
        msg_err "隧道接口已删除，但清理持久化文件或记录失败，请检查 $del_tun 的残留文件"
        return 1
    fi
    msg_ok "隧道 $del_tun 及其关联转发规则与持久化配置已全部移除"
}

show_tunnels() {
    echo -e "\n${bold}=== 当前 GRE 隧道状态 ===${reset}\n"
    local tunnels tun ttype tcidr detail flags state_str mtu remote_ep local_ep
    tunnels=$(list_gre_tunnels)
    if [[ -z "$tunnels" ]]; then
        msg_hint "当前没有已创建的 GRE 隧道"
        return 0
    fi

    while IFS= read -r tun; do
        ttype=$(get_tunnel_type "$tun")
        tcidr=$(get_tunnel_cidr "$tun")
        detail=$(ip -d link show "$tun" 2>/dev/null)
        flags=$(printf '%s\n' "$detail" | head -n1 | sed -n 's/.*<\([^>]*\)>.*/\1/p')
        if [[ ",$flags," == *,UP,* ]]; then
            state_str="${green}已启用 (UP)${reset}"
        else
            state_str="${yellow}未启用 (DOWN)${reset}"
        fi
        mtu=$(printf '%s\n' "$detail" | grep -oE 'mtu [0-9]+' | awk '{print $2}' | head -n1)
        local_ep=$(printf '%s\n' "$detail" | grep -oE 'local [0-9a-fA-F.:]+' | head -n1)
        remote_ep=$(printf '%s\n' "$detail" | grep -oE 'remote [0-9a-fA-F.:]+' | head -n1)

        echo -e "  ${bold}${cyan}$tun${reset}"
        echo -e "    隧道类型: $ttype"
        echo -e "    运行状态: $state_str"
        echo -e "    内网地址: ${tcidr:-未配置}"
        echo -e "    接口 MTU: ${mtu:-未知}"
        [[ -n "$local_ep" ]] && echo -e "    本端外层: ${local_ep#local }"
        [[ -n "$remote_ep" ]] && echo -e "    对端外层: ${remote_ep#remote }"
        echo ""
    done <<< "$tunnels"
}

# ======================== 模块2: 直连端口转发 (iptables) ========================

# 同号范围省略 DNAT 目标端口；偏移范围用 /baseport 保持逐端口偏移。
# 单独的 IP:起点-终点 是端口池，不能用于一一映射。
is_valid_forward_mapping() {
    is_valid_port_spec "$1" && is_valid_port_spec "$2" || return 1
    local localport remoteport local_first local_last remote_first remote_last
    localport=$(normalize_port_spec "$1"); remoteport=$(normalize_port_spec "$2")
    local_first=${localport%-*}; local_last=${localport#*-}
    remote_first=${remoteport%-*}; remote_last=${remoteport#*-}
    (( local_last - local_first == remote_last - remote_first ))
}

is_valid_forward_host() {
    is_valid_ipv4 "$1" && return 0
    [[ "$1" =~ ^[0-9.]+$ ]] && return 1
    local hostname=${1%.} label
    [[ -n "$hostname" && ${#hostname} -le 253 && "$1" != *..* && "$hostname" != .* && "$hostname" != *. ]] || return 1
    local labels=()
    IFS=. read -r -a labels <<< "$hostname"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || return 1
    done
}

resolve_forward_host() {
    local hostname=$1 ip resolver
    if is_valid_ipv4 "$hostname"; then
        printf '%s\n' "$hostname"
        return 0
    fi
    # 按顺序尝试系统解析和可用的 DNS 工具，兼容不支持 ahostsv4 的 getent。
    for resolver in getent dig host; do
        command -v "$resolver" >/dev/null 2>&1 || continue
        while IFS= read -r ip; do
            if is_valid_ipv4 "$ip"; then
                printf '%s\n' "$ip"
                return 0
            fi
        done < <(
            if [[ "$resolver" == getent ]]; then
                getent ahostsv4 "$hostname" 2>/dev/null | awk '{print $1}'
            elif [[ "$resolver" == dig ]]; then
                dig +time=3 +tries=1 +short "$hostname" A 2>/dev/null
            else
                host -W 3 -t A "$hostname" 2>/dev/null | awk '/has address/ {print $NF}'
            fi
        )
    done
    return 1
}

# 锁覆盖读取配置、内核更新与保存，防止菜单和后台服务互相覆盖。
with_forward_lock() (
    flock -x 9 || return 1
    "$@"
) 9>"$BASE_DIR/forward.lock"

# 输出当前快照中本模块的规则；不匹配相似名称或他人的 comment。
forward_owned_rules() {
    local snapshot=$1 table=$2
    awk -v wanted="$table" '
        /^\*/ { active = (substr($0, 2) == wanted); next }
        /^COMMIT/ { active = 0 }
        active && /^-A / {
            owned = ($2 == "TF_DNAT" || $2 == "TF_SNAT" || $2 == "TF_FORWARD")
            hook = ($2 == "PREROUTING" || $2 == "POSTROUTING" || $2 == "FORWARD") &&
                ($0 ~ /--comment "?tf:managed"?( |$)/) &&
                ($0 ~ /-j TF_(DNAT|SNAT|FORWARD)( |$)/)
            legacy = wanted == "nat" && ($2 == "PREROUTING" || $2 == "POSTROUTING") &&
                ($0 ~ /--comment "?tf:[0-9]+(-[0-9]+)?"?( |$)/)
            if (owned || hook || legacy) print
        }
    ' "$snapshot"
}

# 只替换本模块的链、入口和旧版 tf:端口 规则；--noflush 保留其它规则和策略。
write_forward_table() {
    local table=$1 current=$2 rules=$3
    printf '*%s\n' "$table"
    if [[ "$table" == nat ]]; then
        printf ':TF_DNAT - [0:0]\n:TF_SNAT - [0:0]\n-F TF_DNAT\n-F TF_SNAT\n'
    else
        printf ':TF_FORWARD - [0:0]\n-F TF_FORWARD\n'
    fi
    forward_owned_rules "$current" "$table" | awk '
        $2 != "TF_DNAT" && $2 != "TF_SNAT" && $2 != "TF_FORWARD" { sub(/^-A /, "-D "); print }
    '
    # 入口放在前面，让本模块的精确放行规则能在已有 DROP 之前生效。
    awk '
        $2 == "PREROUTING" || $2 == "POSTROUTING" || $2 == "FORWARD" {
            if ($0 ~ /--comment "?tf:managed"?( |$)/) {
                sub(/^-A /, "-I "); sub(/^(-I [^ ]+)/, "& 1")
            }
        }
        { print }
    ' "$rules"
    printf 'COMMIT\n'
}

build_forward_rule_files() {
    local state=$1 nat_rules=$2 filter_rules=$3
    local line mapping ip localport target remoteport match_local match_remote proto destination
    : > "$nat_rules"
    : > "$filter_rules"
    printf '%s\n' '-A PREROUTING -m addrtype --dst-type LOCAL -m comment --comment tf:managed -j TF_DNAT' \
        '-A POSTROUTING -m comment --comment tf:managed -j TF_SNAT' >> "$nat_rules"
    printf '%s\n' '-A FORWARD -m comment --comment tf:managed -j TF_FORWARD' >> "$filter_rules"
    while IFS= read -r line; do
        mapping=${line%|*}; ip=${line##*|}
        localport=${mapping%%>*}; target=${mapping#*>}; remoteport=${target##*:}
        match_local=${localport/-/:}; match_remote=${remoteport/-/:}
        destination="$ip:$remoteport"
        if [[ "$localport" == *-* ]]; then
            if [[ "$localport" == "$remoteport" ]]; then
                destination="$ip"
            else
                # Linux >= 4.18: 原端口减去本地区间起点，再加上目标区间起点。
                destination="$ip:$remoteport/${localport%-*}"
            fi
        fi
        for proto in tcp udp; do
            printf -- '-A TF_DNAT -p %s --dport %s -j DNAT --to-destination %s\n' \
                "$proto" "$match_local" "$destination" >> "$nat_rules"
            printf -- '-A TF_SNAT -p %s -d %s --dport %s -m conntrack --ctstate DNAT --ctdir ORIGINAL --ctorigdstport %s -j MASQUERADE\n' \
                "$proto" "$ip" "$match_remote" "$match_local" >> "$nat_rules"
            printf -- '-A TF_FORWARD -p %s -d %s --dport %s -m conntrack --ctstate DNAT --ctdir ORIGINAL --ctorigdstport %s -j ACCEPT\n' \
                "$proto" "$ip" "$match_remote" "$match_local" >> "$filter_rules"
            printf -- '-A TF_FORWARD -p %s -s %s --sport %s -m conntrack --ctstate DNAT --ctdir REPLY --ctorigdstport %s -j ACCEPT\n' \
                "$proto" "$ip" "$match_remote" "$match_local" >> "$filter_rules"
        done
    done < "$state"
}

build_forward_state() {
    local conf=$1 state=$2 line localport target hostname remoteport ip previous_start previous_end start end
    local intervals=() interval gre_ports _gre_rest
    : > "$state"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        [[ "$line" == *'>'* && "${line#*>}" == *:* ]] || {
            msg_err "直连转发配置格式无效: $line"
            return 1
        }
        localport=${line%%>*}; target=${line#*>}; hostname=${target%:*}; remoteport=${target##*:}
        if ! is_valid_forward_mapping "$localport" "$remoteport" || ! is_valid_forward_host "$hostname"; then
            msg_err "直连转发目标或端口映射无效: $line"
            return 1
        fi
        localport=$(normalize_port_spec "$localport"); remoteport=$(normalize_port_spec "$remoteport")
        start=${localport%-*}; end=${localport#*-}
        for interval in "${intervals[@]}"; do
            previous_start=${interval%-*}; previous_end=${interval#*-}
            if (( start <= previous_end && end >= previous_start )); then
                msg_err "本地监听端口范围重叠: $localport 与 $interval"
                return 1
            fi
        done
        intervals+=("$start-$end")
        if [[ -f "$GRE_CONF" ]]; then
            while IFS='|' read -r gre_ports _gre_rest || [[ -n "$gre_ports" ]]; do
                [[ -z "$gre_ports" ]] && continue
                if gre_ports_overlap "$localport" "$gre_ports"; then
                    msg_err "直连转发端口 $localport 与已有 GRE 隧道转发端口 $gre_ports 重叠，请先调整已有规则"
                    return 1
                fi
            done < "$GRE_CONF"
        fi
        line="$localport>$hostname:$remoteport"
        ip=$(resolve_forward_host "$hostname") || ip=""
        if [[ -z "$ip" && -f "$BASE_DIR/forward.state" ]]; then
            ip=$(awk -F '|' -v key="$line" '$1 == key {print $2; exit}' "$BASE_DIR/forward.state")
            if is_valid_ipv4 "$ip"; then
                msg_warn "域名 $hostname 暂时解析失败，继续沿用上次成功解析的地址 $ip"
            else
                ip=""
            fi
        fi
        [[ -n "$ip" ]] || {
            msg_err "无法解析目标域名 ${hostname}，已保留当前生效的转发规则"
            return 1
        }
        printf '%s|%s\n' "$line" "$ip" >> "$state"
    done < "$conf"
}

# 调用方必须持有 forward.lock。配置和 DNS 缓存只在内核更新成功后提交。
sync_iptables_forward() {
    local source_conf=$1 commit_config=${2:-no} work result=1
    work=$(mktemp -d "$BASE_DIR/.iptables.XXXXXX") || return 1
    if ! cp "$FORWARD_CONF" "$work/config.old" ||
       ! build_forward_state "$source_conf" "$work/state" ||
       ! build_forward_rule_files "$work/state" "$work/nat.new" "$work/filter.new" ||
       ! iptables-save > "$work/before"; then
        rm -rf -- "$work"
        return 1
    fi
    forward_owned_rules "$work/before" nat > "$work/nat.old"
    forward_owned_rules "$work/before" filter > "$work/filter.old"
    # 先同时允许旧、新连接，再切换 NAT，最后收窄过滤；每个表使用一次原子提交。
    cat "$work/filter.new" > "$work/filter.transition"
    awk '$2 == "TF_FORWARD"' "$work/filter.old" >> "$work/filter.transition"
    {
        write_forward_table filter "$work/before" "$work/filter.transition"
        write_forward_table nat "$work/before" "$work/nat.new"
    } > "$work/update"
    # 最后只收窄链内规则，保留第一次提交建立的入口；--test 无须模拟前次提交。
    {
        printf '*filter\n:TF_FORWARD - [0:0]\n-F TF_FORWARD\n'
        awk '$2 == "TF_FORWARD"' "$work/filter.new"
        printf 'COMMIT\n'
    } >> "$work/update"
    if ! iptables-restore --wait 5 --noflush --test < "$work/update"; then
        msg_err "iptables 规则预检未通过，现有转发规则保持不变"
        rm -rf -- "$work"
        return 1
    fi
    if iptables-restore --wait 5 --noflush < "$work/update"; then
        if [[ "$commit_config" != yes ]] || mv "$source_conf" "$FORWARD_CONF"; then
            if mv "$work/state" "$BASE_DIR/forward.state"; then
                result=0
            fi
        fi
    fi
    if (( result != 0 )); then
        msg_err "更新 iptables 规则失败，正在回滚至本模块原有规则与配置"
        if iptables-save > "$work/after"; then
            {
                write_forward_table filter "$work/after" "$work/filter.old"
                write_forward_table nat "$work/after" "$work/nat.old"
            } > "$work/rollback"
            iptables-restore --wait 5 --noflush < "$work/rollback" || msg_err "严重: iptables 规则回滚失败，请检查系统日志与防火墙状态"
        else
            msg_err "严重: 无法读取当前 iptables 快照进行回滚，请立即检查防火墙状态"
        fi
        [[ "$commit_config" != yes ]] || mv "$work/config.old" "$FORWARD_CONF" || msg_err "严重: 恢复转发配置文件失败"
    fi
    rm -rf -- "$work"
    return "$result"
}

update_forward_configuration() {
    local operation=$1 localport=$2 hostname=${3:-} remoteport=${4:-} candidate
    candidate=$(mktemp "$BASE_DIR/.forward.conf.XXXXXX") || return 1
    awk -F '>' -v port="$localport" '$1 != port' "$FORWARD_CONF" > "$candidate" || { rm -f -- "$candidate"; return 1; }
    if [[ "$operation" == add ]]; then
        printf '%s>%s:%s\n' "$localport" "$hostname" "$remoteport" >> "$candidate"
    fi
    if sync_iptables_forward "$candidate" yes; then
        return 0
    fi
    rm -f -- "$candidate"
    return 1
}

# 旧版后台进程会按 tf: 注释删除新规则；变更前先停止并升级仍在运行的旧服务。
ensure_forward_service_current() {
    command -v systemctl >/dev/null 2>&1 || return 0
    systemctl is-active --quiet tunnel-forward.service || return 0
    local exec_start
    exec_start=$(systemctl show -p ExecStart tunnel-forward.service) || return 1
    if [[ "$exec_start" == *--forward-daemon* ]] &&
       write_forward_service_script | cmp -s - /usr/local/bin/tunnel-forward-dnat.sh; then
        return 0
    fi
    msg_info "检测到运行中的旧版转发守护服务，正在升级以避免覆盖新规则..."
    setup_forward_service
}

add_iptables_forward() {
    echo -e "\n${bold}=== 添加直连端口转发规则 (iptables, TCP + UDP) ===${reset}\n"
    echo "  支持单端口 (如 443)、同号端口段 (如 10000-20000) 或等长偏移端口段。"
    echo ""
    local localport remoteport remotehost
    read -r -p "本地监听端口或范围 (例如 8080 或 10000-20000): " localport || return 1
    if ! is_valid_port_spec "$localport"; then
        msg_err "请输入 1-65535 范围内的单端口或递增端口范围"
        return 1
    fi
    localport=$(normalize_port_spec "$localport")

    read -r -p "目标 IPv4 地址或域名 (支持公网 IP、内网/CCN IP 或 DDNS 域名): " remotehost || return 1
    if ! is_valid_forward_host "$remotehost"; then
        msg_err "目标 IPv4 地址或域名格式无效"
        return 1
    fi

    read -r -p "目标端口或等长范围 [默认: $localport]: " remoteport || return 1
    remoteport=${remoteport:-$localport}
    if ! is_valid_forward_mapping "$localport" "$remoteport"; then
        msg_err "本地与目标端口数量必须一致；仅支持单端口或等长端口段映射"
        return 1
    fi
    remoteport=$(normalize_port_spec "$remoteport")
    if [[ "$localport" == *-* && "$localport" != "$remoteport" ]]; then
        msg_hint "偏移端口段映射需 Linux 4.18+ 及支持 /baseport 的 iptables；若预检不通过将保留原规则"
    fi

    ensure_forward_service_current || return 1
    enable_ip_forward || return 1
    if with_forward_lock update_forward_configuration add "$localport" "$remotehost" "$remoteport"; then
        if ! setup_forward_service; then
            msg_err "转发规则已在当前系统生效，但开机守护服务配置未完成；请通过主菜单「8) 安装/同步转发守护服务」重试"
            return 1
        fi
        msg_ok "直连转发规则已生效并启用开机恢复: $localport → $remotehost:$remoteport (TCP + UDP)"
    else
        return 1
    fi
}

del_iptables_forward() {
    echo -e "\n${bold}=== 删除直连端口转发规则 ===${reset}\n"
    [[ -s "$FORWARD_CONF" ]] || { msg_hint "当前没有已配置的直连端口转发规则"; return 0; }
    local line choice target_line="" i=1
    local rules=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        printf '  %s) %s → %s\n' "$i" "${line%%>*}" "${line#*>}"
        rules+=("$line")
        ((i+=1))
    done < "$FORWARD_CONF"
    echo ""
    read -r -p "请输入要删除的规则编号，或 p:本地端口/范围 (例如 p:10000-20000): " choice || return 1
    if [[ "$choice" =~ ^[0-9]{1,6}$ ]] && (( 10#$choice >= 1 && 10#$choice <= ${#rules[@]} )); then
        target_line=${rules[$((10#$choice-1))]}
    elif [[ "$choice" == p:* ]] && is_valid_port_spec "${choice#p:}"; then
        choice=$(normalize_port_spec "${choice#p:}")
        target_line=$(awk -F '>' -v port="$choice" '$1 == port {print; exit}' "$FORWARD_CONF")
    fi
    [[ -n "$target_line" ]] || {
        msg_err "未找到匹配的直连转发规则"
        return 1
    }
    # 按持久化规则键重建，不需要重新解析被删除规则的域名。
    ensure_forward_service_current || return 1
    if with_forward_lock update_forward_configuration delete "${target_line%%>*}"; then
        msg_ok "已删除直连转发规则: ${target_line%%>*} → ${target_line#*>}"
    else
        return 1
    fi
}

list_iptables_forward() {
    echo -e "\n${bold}=== 当前直连端口转发规则 (iptables, TCP + UDP) ===${reset}\n"
    if [[ ! -s "$FORWARD_CONF" ]]; then
        msg_hint "当前没有已配置的直连端口转发规则"
        return 0
    fi
    local line localport target hostname resolved_ip
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        localport=${line%%>*}
        target=${line#*>}
        hostname=${target%:*}
        resolved_ip=""
        if ! is_valid_ipv4 "$hostname" && [[ -f "$BASE_DIR/forward.state" ]]; then
            resolved_ip=$(awk -F '|' -v key="$line" '$1 == key {print $2; exit}' "$BASE_DIR/forward.state")
        fi
        if [[ -n "$resolved_ip" ]]; then
            printf '  端口 %-13s → %s (当前解析: %s)\n' "$localport" "$target" "$resolved_ip"
        else
            printf '  端口 %-13s → %s\n' "$localport" "$target"
        fi
    done < "$FORWARD_CONF"
    if iptables -t nat -L TF_DNAT -n >/dev/null 2>&1; then
        echo ""
        echo -e "${cyan}--- 内核生效规则 (iptables nat/TF_DNAT) ---${reset}"
        iptables -t nat -L TF_DNAT -n --line-numbers 2>/dev/null
    fi
}

run_forward_daemon() {
    enable_ip_forward || return 1
    while true; do
        if ! with_forward_lock sync_iptables_forward "$FORWARD_CONF"; then
            msg_warn "[$(date '+%Y-%m-%d %H:%M:%S')] 转发规则同步失败，60 秒后自动重试"
        fi
        sleep 60
    done
}

# bash <(curl ...) 的源文件是管道；从已加载的定义生成后台脚本，避免再次读取管道。
write_forward_service_script() {
    printf '#!/bin/bash\n' || return 1
    declare -p red green yellow cyan bold reset BASE_DIR FORWARD_CONF GRE_CONF TUNNEL_CONF BBR_SYSCTL_CONF BBR_MODULES_CONF BBR_ORIG_CONF XANMOD_KEY_URL XANMOD_REPO XANMOD_KEYRING XANMOD_LIST || return 1
    declare -f || return 1
    printf '%s\n' \
        'if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then' \
        '    run_tunnel_forward "$@"' \
        'fi'
}

install_local_command() (
    local manager_dir=/usr/local/lib/tunnel-forward launcher=/usr/local/bin/r
    local manager="$manager_dir/manager.sh" existing_command staged_script changed=0
    exec 8>"$BASE_DIR/launcher.lock" || return 1
    flock -x 8 || return 1
    existing_command=$(command -v r) || existing_command=""
    if [[ -n "$existing_command" && "$existing_command" != "$launcher" ]] ||
       { [[ -e "$launcher" || -L "$launcher" ]] &&
         { [[ ! -L "$launcher" ]] || [[ "$(readlink "$launcher")" != "$manager" ]]; }; }; then
        msg_err "快捷命令 r 已被其他程序占用 ($existing_command)，未覆盖；请先处理冲突命令"
        return 1
    fi
    umask 022
    ensure_public_dir "$manager_dir" /usr/local/bin || return 1
    staged_script=$(mktemp "$manager_dir/.manager.XXXXXX") || return 1
    trap 'rm -f -- "$staged_script"' EXIT
    write_forward_service_script > "$staged_script" &&
        bash -n "$staged_script" && chmod 0755 "$staged_script" || return 1
    if [[ ! -f "$manager" || -L "$manager" ]] || ! cmp -s "$staged_script" "$manager"; then
        mv -f -- "$staged_script" "$manager" || return 1
        changed=1
    fi
    chmod 0755 "$manager" || return 1
    if [[ ! -L "$launcher" ]]; then
        ln -s "$manager" "$launcher" || return 1
        changed=1
    fi
    if [[ "$changed" == 1 ]]; then
        msg_ok "管理脚本已安装至本机，今后直接输入 r 即可打开管理菜单"
    fi
)

restore_forward_service_install() {
    local work=$1 restore_active=$2 enabled_state=$3 enable_attempted=$4 failed=0
    if systemctl is-active --quiet tunnel-forward.service; then
        systemctl stop tunnel-forward.service || failed=1
    fi
    if [[ "$enable_attempted" == 1 ]]; then
        systemctl disable tunnel-forward.service >/dev/null 2>&1 || failed=1
    fi
    if [[ -e "$work/script.old" || -L "$work/script.old" ]]; then
        mv -f -- "$work/script.old" /usr/local/bin/tunnel-forward-dnat.sh || failed=1
    else
        rm -f /usr/local/bin/tunnel-forward-dnat.sh || failed=1
    fi
    if [[ -e "$work/unit.old" || -L "$work/unit.old" ]]; then
        mv -f -- "$work/unit.old" /etc/systemd/system/tunnel-forward.service || failed=1
    else
        rm -f /etc/systemd/system/tunnel-forward.service || failed=1
    fi
    systemctl daemon-reload || failed=1
    if [[ "$enable_attempted" == 1 ]]; then
        case "$enabled_state" in
        enabled) systemctl enable tunnel-forward.service >/dev/null 2>&1 || failed=1 ;;
        enabled-runtime) systemctl enable --runtime tunnel-forward.service >/dev/null 2>&1 || failed=1 ;;
        esac
    fi
    # 旧版无限循环会覆盖新规则，失败时只恢复已知使用锁和自有链的后台版本。
    if [[ "$restore_active" == 1 ]]; then
        systemctl restart tunnel-forward.service && systemctl is-active --quiet tunnel-forward.service || failed=1
    fi
    return "$failed"
}

setup_forward_service() (
    # 在停服务前确认 systemd 可用、安装目录可写并准备完整文件。
    if ! command -v systemctl >/dev/null 2>&1 || ! systemctl show-environment >/dev/null 2>&1; then
        msg_err "当前环境 systemd 不可用，未修改转发守护服务或现有规则"
        return 1
    fi
    local staged_script staged_unit work was_active=0 safe_active=0 enabled_state exec_start
    local rollback_needed=0 enable_attempted=0 install_status=0 keep_work=0
    exec 8>"$BASE_DIR/forward-service.lock" || return 1
    flock -x 8 || return 1
    ensure_public_dir /usr/local/bin /etc/systemd/system || return 1
    staged_script=$(mktemp /usr/local/bin/.tunnel-forward-dnat.XXXXXX) || return 1
    staged_unit=$(mktemp /etc/systemd/system/.tunnel-forward.XXXXXX) || { rm -f -- "$staged_script"; return 1; }
    work=$(mktemp -d "$BASE_DIR/.forward-service.XXXXXX") || { rm -f -- "$staged_script" "$staged_unit"; return 1; }
    trap 'install_status=$?
        if [[ "$install_status" != 0 && "$rollback_needed" == 1 ]]; then
            if ! restore_forward_service_install "$work" "$safe_active" "$enabled_state" "$enable_attempted"; then
                keep_work=1
                msg_err "转发守护服务回滚失败，备份已保留在 ${work}；请检查 systemctl status tunnel-forward.service"
            fi
            if [[ "$was_active" == 1 && "$safe_active" == 0 ]]; then
                msg_warn "旧版守护服务已保持停止状态，以免覆盖当前转发规则；请排查后重新安装服务"
            fi
        fi
        rm -f -- "$staged_script" "$staged_unit"
        if [[ "$keep_work" == 0 ]]; then rm -rf -- "$work"; fi
        exit "$install_status"' EXIT
    write_forward_service_script > "$staged_script" &&
        bash -n "$staged_script" && chmod 0755 "$staged_script" || return 1
    printf '%s\n' \
        '[Unit]' \
        'Description=Tunnel Forward - iptables Port Forwarding and DDNS Daemon' \
        'After=network-online.target' \
        'Wants=network-online.target' \
        '' \
        '[Service]' \
        'ExecStart=/bin/bash /usr/local/bin/tunnel-forward-dnat.sh --forward-daemon' \
        'Restart=always' \
        'RestartSec=10' \
        '' \
        '[Install]' \
        'WantedBy=multi-user.target' > "$staged_unit" || return 1
    chmod 0644 "$staged_unit" || return 1
    enable_ip_forward || return 1
    enabled_state=$(systemctl is-enabled tunnel-forward.service 2>/dev/null) || :
    if systemctl is-active --quiet tunnel-forward.service; then
        was_active=1
        exec_start=$(systemctl show -p ExecStart tunnel-forward.service) || return 1
        if [[ "$exec_start" == *--forward-daemon* ]] &&
           grep -Eq '^sync_iptables_forward[[:space:]]*\(\)' /usr/local/bin/tunnel-forward-dnat.sh 2>/dev/null; then
            safe_active=1
        fi
        if [[ "$safe_active" == 1 && "$enabled_state" == enabled ]] &&
           cmp -s "$staged_script" /usr/local/bin/tunnel-forward-dnat.sh &&
           cmp -s "$staged_unit" /etc/systemd/system/tunnel-forward.service; then
            with_forward_lock sync_iptables_forward "$FORWARD_CONF" || return 1
            msg_ok "转发守护服务已处于最新运行状态，转发规则已同步"
            return 0
        fi
    fi
    if [[ -e /usr/local/bin/tunnel-forward-dnat.sh || -L /usr/local/bin/tunnel-forward-dnat.sh ]]; then
        cp -a -- /usr/local/bin/tunnel-forward-dnat.sh "$work/script.old" || return 1
    fi
    if [[ -e /etc/systemd/system/tunnel-forward.service || -L /etc/systemd/system/tunnel-forward.service ]]; then
        cp -a -- /etc/systemd/system/tunnel-forward.service "$work/unit.old" || return 1
    fi
    rollback_needed=1
    if [[ "$was_active" == 1 ]]; then
        systemctl stop tunnel-forward.service || return 1
    fi
    if ! with_forward_lock sync_iptables_forward "$FORWARD_CONF"; then
        msg_err "转发规则同步失败，正在恢复安装前的守护服务状态"
        return 1
    fi
    if mv "$staged_script" /usr/local/bin/tunnel-forward-dnat.sh &&
       mv "$staged_unit" /etc/systemd/system/tunnel-forward.service &&
       systemctl daemon-reload; then
        enable_attempted=1
        if systemctl enable tunnel-forward.service >/dev/null 2>&1 &&
           systemctl restart tunnel-forward.service && systemctl is-active --quiet tunnel-forward.service; then
            msg_ok "转发守护服务已安装并启动 (支持开机自启与 DDNS 60 秒动态解析)"
            return 0
        fi
    fi
    msg_err "转发守护服务安装或启动失败，正在恢复安装前的服务状态"
    return 1
)

# ======================== 模块3: GRE 隧道端口转发 (nftables) ========================

# GRE 允许逗号分隔的单端口/范围；公共端口函数处理每一项。
normalize_gre_ports() {
    local input="$1" item result="" items=()
    [[ "$input" != ,* && "$input" != *, && "$input" != *,,* ]] || return 1
    IFS=',' read -r -a items <<< "$input"
    [ "${#items[@]}" -gt 0 ] || return 1
    for item in "${items[@]}"; do
        item=$(normalize_port_spec "$item") || return 1
        result="${result:+$result,}$item"
    done
    printf '%s\n' "$result"
}

gre_ports_overlap() {
    awk -v left="$1" -v right="$2" 'BEGIN {
        n = split(left, a, ","); m = split(right, b, ",");
        for (i = 1; i <= n; i++) {
            na = split(a[i], x, "-"); lo = x[1]; hi = (na == 2 ? x[2] : x[1]);
            for (j = 1; j <= m; j++) {
                nb = split(b[j], y, "-"); low = y[1]; high = (nb == 2 ? y[2] : y[1]);
                if (lo + 0 <= high + 0 && low + 0 <= hi + 0) exit 0;
            }
        }
        exit 1;
    }'
}

validate_gre_route() {
    local peer=$1 tun=$2 local_tun_ip route_dev
    local_tun_ip=$(get_tunnel_ip "$tun")
    if [[ -n "$local_tun_ip" && "$peer" == "$local_tun_ip" ]]; then
        msg_err "对端内网地址 $peer 与隧道 $tun 的本端内网地址相同，请填写隧道另一端的内网 IP"
        return 1
    fi
    route_dev=$(ip -4 route get "$peer" 2>/dev/null | awk '
        NR == 1 { for (i=1; i<NF; i++) if ($i == "dev") { print $(i+1); exit } }
    ')
    if [[ "$route_dev" != "$tun" ]]; then
        msg_err "到对端 $peer 的路由出口为 ${route_dev:-不可达}，而非所选隧道 ${tun}；请先检查隧道内网网段配置"
        return 1
    fi
}

# 菜单配置量小，逐对检查端口区间；大量规则时再改为排序扫描。
validate_gre_config() {
    local config="$1" line port peer proto tun _extra previous_port previous_proto index
    local ports=() protocols=() forward_ports=() forward_line forward_port
    [ -f "$config" ] || return 1
    if [ -f "$FORWARD_CONF" ]; then
        while IFS= read -r forward_line || [ -n "$forward_line" ]; do
            [ -z "$forward_line" ] && continue
            forward_port=$(normalize_port_spec "${forward_line%%>*}") || {
                msg_err "直连转发配置中存在无效本地端口，请先检查 $FORWARD_CONF"
                return 1
            }
            forward_ports+=("$forward_port")
        done < "$FORWARD_CONF"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        if [ "$(printf '%s\n' "$line" | awk -F'|' '{print NF}')" -ne 4 ]; then
            msg_err "GRE 转发配置字段数量异常: $line"
            return 1
        fi
        IFS='|' read -r port peer proto tun _extra <<< "$line"
        port=$(normalize_gre_ports "$port") || {
            msg_err "GRE 转发端口须在 1-65535 范围内，且区间起点不能大于终点"
            return 1
        }
        if ! is_valid_ipv4 "$peer" || ! is_valid_tunnel_name "$tun" || [[ ! "$proto" =~ ^[123]$ ]]; then
            msg_err "GRE 转发配置中的对端地址、协议编号或隧道名称无效"
            return 1
        fi
        validate_gre_route "$peer" "$tun" || return 1
        for ((index=0; index<${#ports[@]}; index++)); do
            previous_port="${ports[$index]}"; previous_proto="${protocols[$index]}"
            if { [ "$proto" = 1 ] || [ "$previous_proto" = 1 ] || [ "$proto" = "$previous_proto" ]; } && \
                    gre_ports_overlap "$port" "$previous_port"; then
                msg_err "GRE 转发端口 $port 与已有同协议规则重叠，同一入口端口只能指向唯一目标"
                return 1
            fi
        done
        for forward_port in "${forward_ports[@]}"; do
            if gre_ports_overlap "$port" "$forward_port"; then
                msg_err "GRE 转发端口 $port 与直连转发端口 $forward_port 重叠，请先调整冲突规则"
                return 1
            fi
        done
        ports+=("$port"); protocols+=("$proto")
    done < "$config"
}

# 候选文件与 GRE_CONF 位于同一目录，成功应用后才提交配置。
commit_gre_config() {
    with_forward_lock commit_gre_config_unlocked "$@"
}

commit_gre_config_unlocked() {
    local candidate="$1"
    rebuild_nftables "$candidate" || return 1
    if ! mv -- "$candidate" "$GRE_CONF"; then
        msg_err "保存 GRE 转发配置文件失败，正在恢复原有防火墙规则"
        rebuild_nftables "$GRE_CONF" || msg_err "严重: 恢复原有 GRE 规则失败，请立即检查防火墙配置"
        return 1
    fi
}

# 调用方持有共享锁，在锁内读取最新配置，防止并发菜单覆盖其他更新。
update_gre_configuration() {
    local operation="$1" record="$2" candidate line removed=0
    candidate=$(mktemp "$BASE_DIR/.gre-config.XXXXXX") || return 1
    case "$operation" in
    add)
        if ! { awk 'NF' "$GRE_CONF"; printf '%s\n' "$record"; } > "$candidate"; then
            rm -f -- "$candidate"
            return 1
        fi
        ;;
    delete)
        while IFS= read -r line || [ -n "$line" ]; do
            [ -z "$line" ] && continue
            if [ "$removed" = 0 ] && [ "$line" = "$record" ]; then
                removed=1
            elif ! printf '%s\n' "$line" >> "$candidate"; then
                rm -f -- "$candidate"
                return 1
            fi
        done < "$GRE_CONF"
        if [ "$removed" = 0 ]; then
            msg_err "所选 GRE 转发规则已被其他操作修改或删除，请刷新列表后重试"
            rm -f -- "$candidate"
            return 1
        fi
        ;;
    *) rm -f -- "$candidate"; return 1 ;;
    esac
    if ! commit_gre_config_unlocked "$candidate"; then
        rm -f -- "$candidate"
        return 1
    fi
}

add_gre_forward() {
    echo -e "\n${bold}=== 添加 GRE 隧道端口转发规则 (nftables + MSS 钳制) ===${reset}\n"
    local tunnels tun_name tun_type tun tcidr local_tun_ip choice peer_ip port_input proto_choice proto_str
    local tun_arr=()
    tunnels=$(list_gre_tunnels)
    if [[ -z "$tunnels" ]]; then
        msg_err "当前未检测到可用 GRE 隧道，请先创建隧道"
        return 1
    fi
    echo "检测到以下可用 GRE 隧道:"
    while IFS= read -r tun; do
        tun_arr+=("$tun")
        tcidr=$(get_tunnel_cidr "$tun")
        echo -e "  ${bold}${#tun_arr[@]})${reset} $tun  [类型: $(get_tunnel_type "$tun"), 本端内网: ${tcidr:-未配置}]"
    done <<< "$tunnels"
    if [[ "${#tun_arr[@]}" -eq 1 ]]; then
        tun_name="${tun_arr[0]}"
        echo -e "  已自动选择唯一隧道: ${green}$tun_name${reset}"
    else
        echo ""
        read -r -p "请选择隧道编号: " choice || return 1
        if [[ ! "$choice" =~ ^[1-9][0-9]*$ ]] || (( ${#choice} > 6 || 10#$choice > ${#tun_arr[@]} )); then
            msg_err "无效的隧道编号"
            return 1
        fi
        tun_name="${tun_arr[$((10#$choice-1))]}"
    fi
    tun_type=$(get_tunnel_type "$tun_name")
    local_tun_ip=$(get_tunnel_ip "$tun_name")
    echo ""
    read -r -p "对端隧道内网 IPv4 地址 (例如 10.10.1.2): " peer_ip || return 1
    if ! is_valid_ipv4 "$peer_ip"; then
        msg_err "对端隧道内网 IPv4 地址格式无效"
        return 1
    fi
    if [[ -n "$local_tun_ip" && "$peer_ip" == "$local_tun_ip" ]]; then
        msg_err "对端隧道内网 IP ($peer_ip) 不能与本端隧道内网 IP 相同"
        return 1
    fi

    read -r -p "转发端口 (例如 443、10000-20000 或 443,8080,10000-20000): " port_input || return 1
    port_input=$(normalize_gre_ports "$port_input") || {
        msg_err "转发端口格式或范围无效 (端口须在 1-65535 内，多个端口用英文逗号分隔)"
        return 1
    }

    echo "转发协议:  1) TCP + UDP   2) 仅 TCP   3) 仅 UDP"
    read -r -p "请选择协议编号 [默认: 1]: " proto_choice || return 1
    proto_choice=${proto_choice:-1}
    if [[ ! "$proto_choice" =~ ^[123]$ ]]; then
        msg_err "无效的协议编号，请输入 1、2 或 3"
        return 1
    fi
    proto_str="TCP + UDP"
    [[ "$proto_choice" == 2 ]] && proto_str="仅 TCP"
    [[ "$proto_choice" == 3 ]] && proto_str="仅 UDP"

    with_forward_lock update_gre_configuration add "$port_input|$peer_ip|$proto_choice|$tun_name" || return 1
    msg_ok "GRE 隧道转发规则已添加并持久化: 端口 $port_input → $peer_ip ($proto_str, 经由 $tun_name/$tun_type)"
}

del_gre_forward() {
    echo -e "\n${bold}=== 删除 GRE 隧道转发规则 ===${reset}\n"
    if [[ ! -s "$GRE_CONF" ]]; then
        msg_hint "当前没有已配置的 GRE 隧道转发规则"
        return 0
    fi
    local line port peer proto tun_name proto_str choice i=0
    local rules=()
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        IFS='|' read -r port peer proto tun_name <<< "$line"
        proto_str="TCP+UDP"
        [ "$proto" = 2 ] && proto_str="TCP"
        [ "$proto" = 3 ] && proto_str="UDP"
        i=$((i+1))
        rules+=("$line")
        echo -e "  ${bold}$i)${reset} 端口 $port → $peer [$proto_str] (经由 $tun_name)"
    done < "$GRE_CONF"
    [[ "$i" -gt 0 ]] || { msg_hint "当前没有已配置的 GRE 隧道转发规则"; return 0; }
    echo ""
    read -r -p "请选择要删除的规则编号: " choice || return 1
    if [[ ! "$choice" =~ ^[1-9][0-9]*$ ]] || [ "${#choice}" -gt 6 ] || [ "$choice" -gt "$i" ]; then
        msg_err "无效的规则编号"
        return 1
    fi
    # 以展示时的完整记录定位；锁内重新读取文件，保留选择期间加入的规则。
    with_forward_lock update_gre_configuration delete "${rules[$((choice-1))]}" || return 1
    msg_ok "GRE 隧道转发规则已删除"
}

list_gre_forward() {
    echo -e "\n${bold}=== 当前 GRE 隧道转发规则 (nftables + MSS 钳制) ===${reset}\n"
    if [[ ! -s "$GRE_CONF" ]]; then
        msg_hint "当前没有已配置的 GRE 隧道转发规则"
        return 0
    fi
    local line port peer proto tun_name proto_str count=0
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        IFS='|' read -r port peer proto tun_name <<< "$line"
        proto_str="TCP+UDP"
        [ "$proto" = 2 ] && proto_str="TCP"
        [ "$proto" = 3 ] && proto_str="UDP"
        count=$((count+1))
        echo -e "  端口 ${bold}$port${reset} → $peer [$proto_str]  (隧道: $tun_name, 类型: $(get_tunnel_type "$tun_name" 2>/dev/null))"
    done < "$GRE_CONF"
    if [[ "$count" -eq 0 ]]; then
        msg_hint "当前没有已配置的 GRE 隧道转发规则"
        return 0
    fi
    echo ""
    echo -e "${cyan}--- 内核生效规则 (nftables tunnel_forward / mss_clamp) ---${reset}"
    nft list table ip tunnel_forward 2>/dev/null
    nft list table inet mss_clamp 2>/dev/null
}

setup_gre_nft_service() (
    local loader="$BASE_DIR/load-gre-forward.sh" unit="/etc/systemd/system/tunnel-gre-nft.service"
    local work unit_work was_enabled enable_attempted=0 rollback_failed=0 cleanup=1
    command -v systemctl >/dev/null && systemctl show-environment >/dev/null 2>&1 || {
        msg_err "当前环境 systemd 不可用，未修改 GRE 转发开机服务"
        return 1
    }
    was_enabled=$(systemctl is-enabled tunnel-gre-nft.service 2>/dev/null) || :
    case "$was_enabled" in
        masked|masked-runtime)
            msg_err "服务 tunnel-gre-nft.service 已被屏蔽 (masked)，请先执行 systemctl unmask"
            return 1
            ;;
    esac
    ensure_public_dir /etc/systemd/system || return 1
    work=$(mktemp -d "$BASE_DIR/.gre-service.XXXXXX") || return 1
    unit_work=$(mktemp -d /etc/systemd/system/.tunnel-gre-nft.XXXXXX) || { rmdir "$work"; return 1; }
    trap 'if [ "$cleanup" = 1 ]; then rm -rf -- "$work" "$unit_work"; fi' EXIT
    if { [[ -e "$loader" || -L "$loader" ]] && ! cp -a -- "$loader" "$work/loader.old"; } ||
       { [[ -e "$unit" || -L "$unit" ]] && ! cp -a -- "$unit" "$unit_work/unit.old"; }; then
        return 1
    fi
    {
        printf '#!/bin/bash\nset -euo pipefail\nexport PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"\nBASE_DIR=%q\n' "$BASE_DIR"
        printf '%s\n' \
            'exec 9>"$BASE_DIR/forward.lock"' \
            'flock -x 9' \
            'sysctl -w net.ipv4.ip_forward=1 >/dev/null' \
            '[ "$(sysctl -n net.ipv4.ip_forward)" = 1 ]' \
            'nft -f "$BASE_DIR/nftables-gre.conf"' \
            'if [ -f "$BASE_DIR/gre-forward-filter.rules" ]; then' \
            '    {' \
            '        sed '\''$d'\'' "$BASE_DIR/gre-forward-filter.rules"' \
            '        if ! iptables -w 5 -C FORWARD -j TF_GRE_FORWARD 2>/dev/null; then' \
            '            printf '\''%s\n'\'' '\''-I FORWARD 1 -j TF_GRE_FORWARD'\''' \
            '        fi' \
            '        printf '\''%s\n'\'' COMMIT' \
            '    } | iptables-restore -w 5 --noflush' \
            'fi'
    } > "$work/loader.new" || return 1
    bash -n "$work/loader.new" && chmod 0700 "$work/loader.new" || return 1
    printf '%s\n' \
        '[Unit]' \
        'Description=Tunnel Forward - GRE nftables Rules Loader' \
        'After=network-online.target nftables.service' \
        'Wants=network-online.target' \
        '' \
        '[Service]' \
        'Type=oneshot' \
        'RemainAfterExit=yes' \
        "ExecStart=/bin/bash $loader" \
        "ExecReload=/bin/bash $loader" \
        '' \
        '[Install]' \
        'WantedBy=multi-user.target' > "$unit_work/unit.new" || return 1
    chmod 0644 "$unit_work/unit.new" || return 1
    if mv -- "$work/loader.new" "$loader" && mv -- "$unit_work/unit.new" "$unit" && systemctl daemon-reload; then
        enable_attempted=1
        systemctl enable tunnel-gre-nft.service >/dev/null 2>&1 && return 0
    fi

    msg_err "GRE 转发开机服务安装失败，正在恢复原有服务状态"
    if [ "$enable_attempted" = 1 ]; then
        systemctl disable tunnel-gre-nft.service >/dev/null 2>&1 || rollback_failed=1
    fi
    if [[ -e "$work/loader.old" || -L "$work/loader.old" ]]; then
        mv -- "$work/loader.old" "$loader" || rollback_failed=1
    else
        rm -f -- "$loader" || rollback_failed=1
    fi
    if [[ -e "$unit_work/unit.old" || -L "$unit_work/unit.old" ]]; then
        mv -- "$unit_work/unit.old" "$unit" || rollback_failed=1
    else
        rm -f -- "$unit" || rollback_failed=1
    fi
    systemctl daemon-reload || rollback_failed=1
    if [ "$enable_attempted" = 1 ]; then
        case "$was_enabled" in
            enabled) systemctl enable tunnel-gre-nft.service >/dev/null 2>&1 || rollback_failed=1 ;;
            enabled-runtime) systemctl enable --runtime tunnel-gre-nft.service >/dev/null 2>&1 || rollback_failed=1 ;;
        esac
    fi
    if [ "$rollback_failed" != 0 ]; then
        cleanup=0
        msg_err "GRE 转发服务回滚未完成，请检查 $work 与 $unit_work 中的备份文件"
    fi
    return 1
)

# 仅恢复本模块两个 nft 表与 TF_GRE_FORWARD 链，不触碰其他规则或默认策略。
restore_gre_snapshot() {
    local work="$1" filter_applied="$2" failed=0
    nft -f "$work/nft.rollback" || failed=1
    if [ "$filter_applied" = 1 ]; then
        iptables-restore -w 5 --noflush < "$work/filter.rollback" || failed=1
    fi
    if [ "$failed" != 0 ]; then
        msg_err "严重: 防火墙规则回滚失败，请立即检查 GRE 转发规则状态"
    fi
    return "$failed"
}

rebuild_nftables() {
    local config="${1:-$GRE_CONF}" work line port peer proto tun port_expr item protocol family table
    local prerouting="" postrouting="" mss="" filter_rules="" protocols items=()
    local filter_exists=0 hook_exists=0 filter_applied=0
    validate_gre_config "$config" || return 1
    command -v nft >/dev/null && command -v iptables >/dev/null && command -v iptables-restore >/dev/null || {
        msg_err "缺少 nftables 或 iptables 组件，请先安装对应依赖"
        return 1
    }
    work=$(mktemp -d "$BASE_DIR/.gre-rebuild.XXXXXX") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$line" ] && continue
        IFS='|' read -r port peer proto tun <<< "$line"
        port=$(normalize_gre_ports "$port") || { rm -rf -- "$work"; return 1; }
        port_expr="$port"
        [[ "$port" == *,* ]] && port_expr="{ $port }"
        protocols="tcp udp"
        [ "$proto" = 2 ] && protocols="tcp"
        [ "$proto" = 3 ] && protocols="udp"
        for protocol in $protocols; do
            prerouting+="        fib daddr type local $protocol dport $port_expr dnat to $peer\n"
            postrouting+="        ct status dnat ip daddr $peer oifname \"$tun\" $protocol dport $port_expr masquerade\n"
            IFS=',' read -r -a items <<< "$port"
            for item in "${items[@]}"; do
                item=${item/-/:}
                filter_rules+="-A TF_GRE_FORWARD -p $protocol -o $tun -d $peer --dport $item -m conntrack --ctstate DNAT --ctdir ORIGINAL --ctorigdstport $item -j ACCEPT\n"
                filter_rules+="-A TF_GRE_FORWARD -p $protocol -i $tun -s $peer --sport $item -m conntrack --ctstate DNAT --ctdir REPLY --ctorigdstport $item -j ACCEPT\n"
            done
            if [ "$protocol" = tcp ]; then
                mss+="        ct status dnat oifname \"$tun\" ip daddr $peer tcp dport $port_expr tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu\n"
                mss+="        ct status dnat iifname \"$tun\" ip saddr $peer tcp sport $port_expr tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu\n"
            fi
        done
    done < "$config"
    if ! {
        printf '%s\n' \
            '#!/usr/sbin/nft -f' \
            '# 本文件以一个 nft 事务替换脚本自己的表；可重复加载。' \
            'add table ip tunnel_forward' \
            'delete table ip tunnel_forward' \
            'add table inet mss_clamp' \
            'delete table inet mss_clamp' \
            'table ip tunnel_forward {' \
            '    chain prerouting {' \
            '        type nat hook prerouting priority dstnat; policy accept;'
        [[ -z "$prerouting" ]] || printf '%b' "$prerouting"
        printf '%s\n' \
            '    }' \
            '    chain postrouting {' \
            '        type nat hook postrouting priority srcnat; policy accept;'
        [[ -z "$postrouting" ]] || printf '%b' "$postrouting"
        printf '%s\n' \
            '    }' \
            '}' \
            'table inet mss_clamp {' \
            '    chain forward {' \
            '        type filter hook forward priority mangle; policy accept;'
        [[ -z "$mss" ]] || printf '%b' "$mss"
        printf '%s\n' \
            '    }' \
            '}'
    } > "$work/nft.new"; then
        rm -rf -- "$work"
        return 1
    fi
    {
        printf '%s\n' '*filter' ':TF_GRE_FORWARD - [0:0]' '-F TF_GRE_FORWARD'
        printf '%b' "$filter_rules"
        printf '%s\n' COMMIT
    } > "$work/filter.new"
    # 同一 restore 批次创建链并插入入口；持久化文件不包含入口，服务启动时检查一次。
    sed '$d' "$work/filter.new" > "$work/filter.apply"
    if iptables -w 5 -C FORWARD -j TF_GRE_FORWARD 2>/dev/null; then
        hook_exists=1
    else
        printf '%s\n' '-I FORWARD 1 -j TF_GRE_FORWARD' >> "$work/filter.apply"
    fi
    printf '%s\n' COMMIT >> "$work/filter.apply"
    if ! nft -c -f "$work/nft.new" || ! iptables-restore -w 5 --noflush --test < "$work/filter.apply"; then
        msg_err "GRE 转发规则预检未通过，原有防火墙规则保持不变"
        rm -rf -- "$work"
        return 1
    fi
    # 保存内核当前状态，用于跨 nft/iptables 后端或持久化失败时恢复。
    : > "$work/nft.rollback"
    for family in ip inet; do
        table=tunnel_forward; [ "$family" = inet ] && table=mss_clamp
        printf 'add table %s %s\ndelete table %s %s\n' "$family" "$table" "$family" "$table" >> "$work/nft.rollback"
        if nft list table "$family" "$table" > "$work/table.old" 2>/dev/null; then
            cat "$work/table.old" >> "$work/nft.rollback"
        fi
    done
    if iptables -w 5 -S TF_GRE_FORWARD > "$work/filter.old" 2>/dev/null; then
        filter_exists=1
    fi
    {
        printf '%s\n' '*filter' ':TF_GRE_FORWARD - [0:0]' '-F TF_GRE_FORWARD'
        if [ "$filter_exists" = 1 ]; then
            sed -n '/^-A TF_GRE_FORWARD /p' "$work/filter.old"
        fi
        [ "$hook_exists" = 1 ] || printf '%s\n' '-D FORWARD -j TF_GRE_FORWARD'
        [ "$filter_exists" = 1 ] || printf '%s\n' '-X TF_GRE_FORWARD'
        printf '%s\n' COMMIT
    } > "$work/filter.rollback"
    for item in nftables-gre.conf gre-forward-filter.rules; do
        if [ -e "$BASE_DIR/$item" ] && ! cp -p -- "$BASE_DIR/$item" "$work/$item.old"; then
            rm -rf -- "$work"
            return 1
        fi
    done
    if ! enable_ip_forward || ! nft -f "$work/nft.new"; then
        msg_err "应用 GRE nftables 规则失败，原有规则保持不变"
        rm -rf -- "$work"
        return 1
    fi
    if ! iptables-restore -w 5 --noflush < "$work/filter.apply"; then
        restore_gre_snapshot "$work" 0
        rm -rf -- "$work"
        return 1
    fi
    filter_applied=1
    if ! mv -- "$work/nft.new" "$BASE_DIR/nftables-gre.conf" || \
            ! mv -- "$work/filter.new" "$BASE_DIR/gre-forward-filter.rules" || ! setup_gre_nft_service; then
        msg_err "持久化 GRE 转发规则失败，正在回滚至原有规则"
        restore_gre_snapshot "$work" "$filter_applied"
        for item in nftables-gre.conf gre-forward-filter.rules; do
            if [ -e "$work/$item.old" ]; then
                cp -p -- "$work/$item.old" "$BASE_DIR/$item" || msg_err "严重: 无法恢复备份文件 $item"
            else
                rm -f -- "$BASE_DIR/$item"
            fi
        done
        rm -rf -- "$work"
        return 1
    fi
    rm -rf -- "$work"
    msg_ok "GRE 隧道转发规则已应用并启用开机自启"
}

# ======================== 模块4: BBR 拥塞控制与 TCP 调优 ========================

# 独立于 forward.lock，避免与每 60 秒运行的 DDNS 转发守护服务相互阻塞。
with_bbr_lock() (
    flock -x 9 || return 1
    "$@"
) 9>"$BASE_DIR/bbr.lock"

kernel_supports_bbr_version() {
    local kver=${1:-$(uname -r)} major minor
    if [[ "$kver" =~ ^([0-9]+)\.([0-9]+) ]]; then
        major=${BASH_REMATCH[1]}
        minor=${BASH_REMATCH[2]}
        (( 10#$major > 4 || (10#$major == 4 && 10#$minor >= 9) ))
        return $?
    fi
    return 1
}

format_bytes_human() {
    local bytes=$1
    [[ "$bytes" =~ ^[0-9]+$ ]] || { printf '%s\n' "${bytes:-未知}"; return 0; }
    if (( 10#$bytes >= 1048576 && 10#$bytes % 1048576 == 0 )); then
        printf '%d MiB\n' "$(( 10#$bytes / 1048576 ))"
    elif (( 10#$bytes >= 1048576 )); then
        awk -v b="$bytes" 'BEGIN { printf "%.1f MiB\n", b / 1048576 }'
    elif (( 10#$bytes >= 1024 && 10#$bytes % 1024 == 0 )); then
        printf '%d KiB\n' "$(( 10#$bytes / 1024 ))"
    elif (( 10#$bytes >= 1024 )); then
        awk -v b="$bytes" 'BEGIN { printf "%.1f KiB\n", b / 1024 }'
    else
        printf '%d B\n' "$(( 10#$bytes ))"
    fi
}

is_container_env() {
    if command -v systemd-detect-virt &>/dev/null; then
        systemd-detect-virt -cq 2>/dev/null && return 0
        [[ "$(systemd-detect-virt 2>/dev/null)" == "openvz" ]] && return 0
    fi
    [[ -f /.dockerenv || -f /run/.containerenv ]] && return 0
    [[ -d /proc/vz && ! -d /proc/bc ]] && return 0
    [[ -r /proc/1/environ ]] && LC_ALL=C grep -qa 'container=' /proc/1/environ 2>/dev/null && return 0
    return 1
}

is_xanmod_running() {
    local kver=${1:-$(uname -r)}
    [[ "$kver" == *[xX][aA][nN][mM][oO][dD]* ]]
}

is_xanmod_installed() {
    command -v dpkg-query &>/dev/null || return 1
    dpkg-query -W -f='${Status} ${Package}\n' 'linux-image-*xanmod*' 2>/dev/null | grep -q '^install ok installed '
}

get_current_cc() {
    sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | awk 'NR == 1 { print $1 }'
}

get_current_qdisc() {
    sysctl -n net.core.default_qdisc 2>/dev/null | awk 'NR == 1 { print $1 }'
}

get_tcp_rmem_max() {
    sysctl -n net.ipv4.tcp_rmem 2>/dev/null | awk 'NR == 1 { print $3 }'
}

get_tcp_wmem_max() {
    sysctl -n net.ipv4.tcp_wmem 2>/dev/null | awk 'NR == 1 { print $3 }'
}

get_available_cc() {
    if [[ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]]; then
        awk '{ $1 = $1; print }' /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null
    else
        sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | awk '{ $1 = $1; print }'
    fi
}

get_bbr_kernel_tag() {
    local kver=${1:-$(uname -r)} tags="" bbr_ver=""
    if [[ -r /sys/module/tcp_bbr/version ]]; then
        bbr_ver=$(awk 'NR == 1 { print $1 }' /sys/module/tcp_bbr/version 2>/dev/null)
    fi
    if is_xanmod_running "$kver"; then
        tags="XanMod${bbr_ver:+ / BBR v$bbr_ver}"
    else
        [[ -n "$bbr_ver" ]] && tags="BBR v$bbr_ver"
        if is_xanmod_installed; then
            tags="${tags:+$tags, }已安装 XanMod，待重启生效"
        fi
    fi
    if is_container_env; then
        tags="${tags:+$tags, }容器环境"
    fi
    [[ -n "$tags" ]] && printf '[%s]\n' "$tags"
}

get_bbr_managed_mode() {
    local conf=${1:-$BBR_SYSCTL_CONF}
    [[ -f "$conf" ]] || { printf 'none\n'; return 0; }
    if grep -Eq '^[[:space:]]*net\.(core\.(r|w)mem_max|ipv4\.tcp_(r|w)mem)[[:space:]]*=' "$conf" 2>/dev/null; then
        printf 'tuned\n'
    elif grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=' "$conf" 2>/dev/null; then
        printf 'basic\n'
    else
        printf 'none\n'
    fi
}

# 结合配置文件实际写入项与内核实时生效值评估缓冲区调优状态: unmanaged | none | full | partial | staged
get_bbr_buffer_state() {
    local conf=${1:-$BBR_SYSCTL_CONF} has_core=0 has_tcp=0 cc rmem wmem tcp_rmem tcp_wmem
    [[ -f "$conf" ]] || { printf 'unmanaged\n'; return 0; }
    grep -Eq '^[[:space:]]*net\.core\.rmem_max[[:space:]]*=' "$conf" 2>/dev/null &&
        grep -Eq '^[[:space:]]*net\.core\.wmem_max[[:space:]]*=' "$conf" 2>/dev/null && has_core=1
    grep -Eq '^[[:space:]]*net\.ipv4\.tcp_rmem[[:space:]]*=' "$conf" 2>/dev/null &&
        grep -Eq '^[[:space:]]*net\.ipv4\.tcp_wmem[[:space:]]*=' "$conf" 2>/dev/null && has_tcp=1
    if (( has_core == 0 && has_tcp == 0 )) &&
       ! grep -Eq '^[[:space:]]*net\.(core\.(r|w)mem_max|ipv4\.tcp_(r|w)mem)[[:space:]]*=' "$conf" 2>/dev/null; then
        printf 'none\n'
        return 0
    fi
    cc=$(get_current_cc)
    if [[ "$cc" != bbr* ]]; then
        printf 'staged\n'
        return 0
    fi
    rmem=$(sysctl -n net.core.rmem_max 2>/dev/null | awk 'NR == 1 { print $1 }')
    wmem=$(sysctl -n net.core.wmem_max 2>/dev/null | awk 'NR == 1 { print $1 }')
    tcp_rmem=$(get_tcp_rmem_max)
    tcp_wmem=$(get_tcp_wmem_max)
    if (( has_core == 1 && has_tcp == 1 )) &&
       [[ "$rmem" =~ ^[0-9]+$ && "$wmem" =~ ^[0-9]+$ && "$tcp_rmem" =~ ^[0-9]+$ && "$tcp_wmem" =~ ^[0-9]+$ ]] &&
       (( 10#$rmem >= 33554432 && 10#$wmem >= 33554432 && 10#$tcp_rmem >= 33554432 && 10#$tcp_wmem >= 33554432 )); then
        printf 'full\n'
    else
        printf 'partial\n'
    fi
}

get_bbr_banner_status() {
    local cc qdisc buf_state rmem
    cc=$(get_current_cc)
    qdisc=$(get_current_qdisc)
    buf_state=$(get_bbr_buffer_state)
    if [[ "$cc" == bbr* ]]; then
        case "$buf_state" in
        full)
            printf '%b\n' "${green}已启用${reset} (${cc}${qdisc:+ + $qdisc}，32 MiB 缓冲区调优)"
            ;;
        partial)
            rmem=$(sysctl -n net.core.rmem_max 2>/dev/null | awk 'NR == 1 { print $1 }')
            if [[ "$rmem" =~ ^[0-9]+$ ]]; then
                printf '%b\n' "${green}已启用${reset} (${cc}${qdisc:+ + $qdisc}，TCP 缓冲区部分调优，核心上限 $(format_bytes_human "$rmem"))"
            else
                printf '%b\n' "${green}已启用${reset} (${cc}${qdisc:+ + $qdisc}，TCP 缓冲区部分调优)"
            fi
            ;;
        *)
            printf '%b\n' "${green}已启用${reset} (${cc}${qdisc:+ + $qdisc})"
            ;;
        esac
    elif [[ -f "$BBR_SYSCTL_CONF" ]]; then
        printf '%b\n' "${yellow}待重启生效${reset} (当前: ${cc:-未知}${qdisc:+ + $qdisc}，已写入 BBR 预设)"
    else
        printf '%b\n' "${yellow}未启用${reset} (当前: ${cc:-未知}${qdisc:+ + $qdisc})"
    fi
}

render_bbr_sysctl_conf() {
    local pair key val
    printf '%s\n' \
        '# Managed by tunnel-forward.sh — BBR & TCP forwarding optimization' \
        '# Use command "r" -> menu 13 to switch profile or restore defaults.'
    for pair in "$@"; do
        key=${pair%%=*}
        val=${pair#*=}
        printf '%s = %s\n' "$key" "$val"
    done
}

# 查找除本脚本 BBR 配置以外的 /etc/sysctl.d/*.conf 与 /etc/sysctl.conf 中最后生效的键值。
find_external_sysctl_value() {
    local target_key=$1 sysctl_d_dir=${2:-/etc/sysctl.d} sysctl_main=${3:-/etc/sysctl.conf}
    local file val="" found=""
    local files=("$sysctl_d_dir"/*.conf "$sysctl_main")
    for file in "${files[@]}"; do
        [[ -f "$file" && "$file" != "$BBR_SYSCTL_CONF" ]] || continue
        val=$(awk -v key="$target_key" '
            /^[[:space:]]*[#;]/ { next }
            index($0, "=") > 0 {
                k = substr($0, 1, index($0, "=") - 1)
                v = substr($0, index($0, "=") + 1)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
                if (k == key) {
                    gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                    gsub(/[[:space:]]+/, " ", v)
                    hit = v
                }
            }
            END { if (hit != "") print hit }
        ' "$file" 2>/dev/null)
        [[ -n "$val" ]] && found=$val
    done
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

lookup_restore_sysctl_value() {
    local key=$1 val="" avail item
    if val=$(find_external_sysctl_value "$key"); then
        printf '%s\n' "$val"
        return 0
    fi
    if [[ -f "$BBR_ORIG_CONF" ]]; then
        val=$(awk -v key="$key" '
            index($0, "=") > 0 {
                k = substr($0, 1, index($0, "=") - 1)
                if (k == key) {
                    print substr($0, index($0, "=") + 1)
                    exit
                }
            }
        ' "$BBR_ORIG_CONF" 2>/dev/null)
        if [[ -n "$val" ]]; then
            printf '%s\n' "$val"
            return 0
        fi
    fi
    case "$key" in
    net.ipv4.tcp_congestion_control)
        avail=" $(get_available_cc) "
        if [[ "$avail" == *" cubic "* ]]; then
            printf 'cubic\n'
            return 0
        fi
        for item in $avail; do
            if [[ "$item" != bbr* ]]; then
                printf '%s\n' "$item"
                return 0
            fi
        done
        ;;
    net.core.default_qdisc)
        printf 'fq_codel\n'
        return 0
        ;;
    esac
    return 1
}

ensure_bbr_kernel_ready() {
    if [[ ! -e /proc/sys/net/ipv4/tcp_congestion_control ]] && [[ -z "$(get_current_cc)" ]]; then
        msg_err "当前内核未暴露 TCP 拥塞控制接口 (/proc/sys/net/ipv4/tcp_congestion_control)"
        return 1
    fi
    local avail
    avail=" $(get_available_cc) "
    if [[ "$avail" != *" bbr "* ]]; then
        modprobe tcp_bbr >/dev/null 2>&1 || true
        avail=" $(get_available_cc) "
    fi
    if [[ "$avail" != *" bbr "* ]]; then
        if is_container_env; then
            msg_err "当前处于共享内核容器环境 ($(uname -r))，宿主机未加载 tcp_bbr 模块；请联系宿主机启用 BBR"
        elif ! kernel_supports_bbr_version; then
            msg_err "当前内核版本 ($(uname -r)) 低于 4.9，不支持原生 BBR；请先将系统内核升级至 4.9+"
        else
            msg_err "当前内核 ($(uname -r)) 未编译或无法加载 tcp_bbr 模块 (当前可用算法:${avail:- 无})"
        fi
        return 1
    fi
}

# 仅在首次启用前保存一次系统初始快照，确保多次切换调优档位后仍能还原至最初状态。
save_bbr_orig_state_unlocked() {
    [[ ! -f "$BBR_ORIG_CONF" ]] || return 0
    local tmp key val
    local keys=(
        net.core.default_qdisc
        net.ipv4.tcp_congestion_control
        net.core.rmem_max
        net.core.wmem_max
        net.ipv4.tcp_rmem
        net.ipv4.tcp_wmem
    )
    tmp=$(mktemp "$BASE_DIR/.bbr-orig.XXXXXX") || return 1
    for key in "${keys[@]}"; do
        val=$(sysctl -n "$key" 2>/dev/null | awk '{ $1 = $1; print }')
        if [[ -n "$val" ]]; then
            if ! printf '%s=%s\n' "$key" "$val" >> "$tmp"; then
                rm -f -- "$tmp"
                return 1
            fi
        fi
    done
    if ! mv -f -- "$tmp" "$BBR_ORIG_CONF"; then
        rm -f -- "$tmp"
        return 1
    fi
}

apply_bbr_profile_unlocked() {
    local mode=${1:-tuned} created_orig=0 buf_applied=0
    local key val cur tmp_sysctl tmp_mod mod i cc qdisc
    local all_keys=(
        net.core.default_qdisc
        net.ipv4.tcp_congestion_control
        net.core.rmem_max
        net.core.wmem_max
        net.ipv4.tcp_rmem
        net.ipv4.tcp_wmem
    )
    local buffer_pairs=(
        "net.core.rmem_max=33554432"
        "net.core.wmem_max=33554432"
        "net.ipv4.tcp_rmem=4096 131072 33554432"
        "net.ipv4.tcp_wmem=4096 16384 33554432"
    )
    local pre_keys=() pre_vals=() persisted_pairs=() modules_to_load=("tcp_bbr") skipped_keys=()

    ensure_bbr_kernel_ready || return 1

    # 记录本次调用前的实时值，若持久化写入失败可完整回滚内存态。
    for key in "${all_keys[@]}"; do
        cur=$(sysctl -n "$key" 2>/dev/null | awk '{ $1 = $1; print }')
        if [[ -n "$cur" ]]; then
            pre_keys+=("$key")
            pre_vals+=("$cur")
        fi
    done

    if [[ ! -f "$BBR_ORIG_CONF" ]]; then
        save_bbr_orig_state_unlocked || {
            msg_err "无法保存内核参数初始快照 ($BBR_ORIG_CONF)"
            return 1
        }
        created_orig=1
    fi

    # 1. 尝试开启 fq 公平队列（容器只读时优雅降级，不阻塞 BBR 主流程，也不写入持久化文件避免开机报错）
    modprobe sch_fq >/dev/null 2>&1 || true
    if sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 &&
       [[ "$(get_current_qdisc)" == fq ]]; then
        persisted_pairs+=("net.core.default_qdisc=fq")
        modules_to_load+=("sch_fq")
    else
        skipped_keys+=("net.core.default_qdisc")
    fi

    # 2. 应用核心必需项 tcp_congestion_control=bbr
    if ! sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 ||
       [[ "$(get_current_cc)" != bbr ]]; then
        for ((i=0; i<${#pre_keys[@]}; i++)); do
            sysctl -w "${pre_keys[$i]}=${pre_vals[$i]}" >/dev/null 2>&1 || true
        done
        if [[ "$created_orig" == 1 && ! -f "$BBR_SYSCTL_CONF" ]]; then
            rm -f -- "$BBR_ORIG_CONF"
        fi
        msg_err "无法将 TCP 拥塞控制切换为 bbr（当前环境可能将 /proc/sys 挂载为只读或权限受限）"
        return 1
    fi
    persisted_pairs+=("net.ipv4.tcp_congestion_control=bbr")

    # 3. 处理高带宽跨境 TCP 缓冲区参数 (吸收自 snell.sh: 32 MiB 收发上限)
    if [[ "$mode" == tuned ]]; then
        for cur in "${buffer_pairs[@]}"; do
            key=${cur%%=*}
            val=${cur#*=}
            if sysctl -w "${key}=${val}" >/dev/null 2>&1 &&
               [[ "$(sysctl -n "$key" 2>/dev/null | awk '{ $1 = $1; print }')" == "$val" ]]; then
                persisted_pairs+=("${key}=${val}")
                buf_applied=1
            else
                skipped_keys+=("$key")
            fi
        done
    else
        # 从调优档位切换至基础档位时，将 4 项缓冲区参数恢复至启用前/外部配置值。
        for cur in "net.ipv4.tcp_rmem" "net.ipv4.tcp_wmem" "net.core.rmem_max" "net.core.wmem_max"; do
            if val=$(lookup_restore_sysctl_value "$cur"); then
                sysctl -w "${cur}=${val}" >/dev/null 2>&1 || true
            fi
        done
    fi

    # 4. 原子写入独立 /etc/sysctl.d/95-tunnel-forward-bbr.conf（绝不触碰 /etc/sysctl.conf 与 90-tunnel-forward.conf）
    if ! ensure_public_dir "${BBR_SYSCTL_CONF%/*}" ||
       ! tmp_sysctl=$(mktemp "${BBR_SYSCTL_CONF}.XXXXXX"); then
        for ((i=0; i<${#pre_keys[@]}; i++)); do
            sysctl -w "${pre_keys[$i]}=${pre_vals[$i]}" >/dev/null 2>&1 || true
        done
        [[ "$created_orig" == 1 && ! -f "$BBR_SYSCTL_CONF" ]] && rm -f -- "$BBR_ORIG_CONF"
        msg_err "无法在 /etc/sysctl.d 创建临时配置文件，已回滚当前内核参数"
        return 1
    fi
    if ! render_bbr_sysctl_conf "${persisted_pairs[@]}" > "$tmp_sysctl" ||
       ! chmod 0644 "$tmp_sysctl" ||
       ! mv -f -- "$tmp_sysctl" "$BBR_SYSCTL_CONF"; then
        rm -f -- "$tmp_sysctl"
        for ((i=0; i<${#pre_keys[@]}; i++)); do
            sysctl -w "${pre_keys[$i]}=${pre_vals[$i]}" >/dev/null 2>&1 || true
        done
        [[ "$created_orig" == 1 && ! -f "$BBR_SYSCTL_CONF" ]] && rm -f -- "$BBR_ORIG_CONF"
        msg_err "持久化 BBR sysctl 配置文件失败，已回滚当前内核参数"
        return 1
    fi

    # 5. 非容器环境下原子写入开机自动加载模块配置
    if ! is_container_env; then
        if ensure_public_dir "${BBR_MODULES_CONF%/*}" &&
           tmp_mod=$(mktemp "${BBR_MODULES_CONF}.XXXXXX"); then
            {
                printf '# Managed by tunnel-forward.sh\n'
                for mod in "${modules_to_load[@]}"; do
                    printf '%s\n' "$mod"
                done
            } > "$tmp_mod"
            if ! chmod 0644 "$tmp_mod" || ! mv -f -- "$tmp_mod" "$BBR_MODULES_CONF"; then
                rm -f -- "$tmp_mod"
                msg_warn "未能写入开机模块加载配置 ($BBR_MODULES_CONF)，sysctl 持久化不受影响"
            fi
        else
            msg_warn "未能创建开机模块加载配置 ($BBR_MODULES_CONF)，sysctl 持久化不受影响"
        fi
    fi

    if (( ${#skipped_keys[@]} > 0 )); then
        msg_warn "当前环境不支持修改部分内核参数 (${skipped_keys[*]})，已自动跳过，避免重启时 systemd-sysctl 报错"
    fi
    cc=$(get_current_cc)
    qdisc=$(get_current_qdisc)
    cur=$(get_bbr_buffer_state)
    if [[ "$mode" == tuned && "$cur" == full ]]; then
        msg_ok "BBR 加速与 TCP 缓冲区调优已启用并持久化 (算法: $cc, 队列: ${qdisc:-默认}, 缓冲上限: 32 MiB)"
    elif [[ "$mode" == tuned && "$buf_applied" == 1 ]]; then
        val=$(sysctl -n net.core.rmem_max 2>/dev/null | awk 'NR == 1 { print $1 }')
        msg_ok "BBR 加速与可用 TCP 缓冲区参数已启用并持久化 (算法: $cc, 队列: ${qdisc:-默认}${val:+, 核心缓冲上限: $(format_bytes_human "$val")})"
    elif [[ "$mode" == tuned ]]; then
        msg_ok "BBR 加速已启用并持久化 (算法: $cc, 队列: ${qdisc:-默认}；当前环境不支持调整 TCP 缓冲区)"
    else
        msg_ok "BBR 基础加速已启用并持久化 (算法: $cc, 队列: ${qdisc:-默认}，保持系统默认 TCP 缓冲区)"
    fi
}

disable_bbr_unlocked() {
    local key val cc qdisc ext_files=""
    local restore_keys=(
        net.ipv4.tcp_rmem
        net.ipv4.tcp_wmem
        net.core.rmem_max
        net.core.wmem_max
        net.ipv4.tcp_congestion_control
        net.core.default_qdisc
    )

    if [[ ! -e "$BBR_SYSCTL_CONF" && ! -e "$BBR_MODULES_CONF" && ! -e "$BBR_ORIG_CONF" ]]; then
        msg_hint "未检测到本脚本托管的 BBR 与 TCP 调优配置，无需恢复"
        if [[ "$(get_current_cc)" == bbr* ]]; then
            ext_files=$(grep -El '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*bbr' /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null || true)
            if [[ -n "$ext_files" ]]; then
                msg_hint "当前 BBR 由系统其他配置文件启用: ${ext_files//$'\n'/, }"
            fi
        fi
        if is_xanmod_installed; then
            msg_hint "检测到系统已安装 XanMod 内核；如需卸载可执行: apt-get remove 'linux-image-*xanmod*' 'linux-headers-*xanmod*' 并重启系统"
        fi
        return 0
    fi

    if ! rm -f -- "$BBR_SYSCTL_CONF" "$BBR_MODULES_CONF"; then
        msg_err "移除 BBR 持久化配置文件失败"
        return 1
    fi

    # 精确逐项还原 6 项 BBR/TCP 参数，绝不执行全局 sysctl --system，确保不影响 ip_forward 等其他参数。
    for key in "${restore_keys[@]}"; do
        if val=$(lookup_restore_sysctl_value "$key"); then
            sysctl -w "${key}=${val}" >/dev/null 2>&1 || true
        fi
    done
    rm -f -- "$BBR_ORIG_CONF"

    cc=$(get_current_cc)
    qdisc=$(get_current_qdisc)
    msg_ok "已移除本脚本的 BBR 与 TCP 调优配置 (当前拥塞控制: ${cc:-未知}, 默认队列: ${qdisc:-未知})"
    if [[ "$cc" == bbr* ]]; then
        ext_files=$(grep -El '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*bbr' /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null || true)
        if [[ -n "$ext_files" ]]; then
            msg_hint "系统其他配置文件 (${ext_files//$'\n'/, }) 仍启用了 BBR；如需关闭请手动修改对应文件"
        else
            msg_hint "当前内核初始/默认拥塞控制算法即为 $cc"
        fi
    fi
    if is_xanmod_installed; then
        msg_hint "检测到系统已安装 XanMod 内核；如需卸载可执行: apt-get remove 'linux-image-*xanmod*' 'linux-headers-*xanmod*' 并重启系统"
    fi
}

is_secure_boot_enabled() {
    local pattern=${1:-/sys/firmware/efi/efivars/SecureBoot-*} f last_byte
    for f in $pattern; do
        [[ -r "$f" ]] || continue
        last_byte=$(od -An -t u1 "$f" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) last = $i } END { print last }')
        [[ "$last_byte" == "1" ]] && return 0
    done
    return 1
}

is_debian_family() {
    local os_release=${1:-/etc/os-release} os_ids
    command -v apt-get &>/dev/null && command -v dpkg-query &>/dev/null && [[ -r "$os_release" ]] || return 1
    os_ids=$(
        . "$os_release" 2>/dev/null
        printf ' %s %s \n' "${ID:-}" "${ID_LIKE:-}" | tr '[:upper:]' '[:lower:]'
    )
    [[ "$os_ids" == *" debian "* || "$os_ids" == *" ubuntu "* ]]
}

get_os_codename() {
    local os_release=${1:-/etc/os-release} code=""
    if [[ -r "$os_release" ]]; then
        code=$(
            . "$os_release" 2>/dev/null
            printf '%s\n' "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}" | tr '[:upper:]' '[:lower:]'
        )
    fi
    if [[ -z "$code" ]] && command -v lsb_release &>/dev/null; then
        code=$(lsb_release -cs 2>/dev/null | tr '[:upper:]' '[:lower:]')
    fi
    [[ "$code" =~ ^[a-z][a-z0-9-]*$ ]] || return 1
    printf '%s\n' "$code"
}

# 按 /proc/cpuinfo 指令集标志检测 x86-64-v1 ~ v4 微架构等级（无嵌套函数，避免污染 declare -f）。
detect_x86_64_cpu_level() {
    local cpuinfo=${1:-/proc/cpuinfo} flags flag
    local v2_flags="cx16 lahf_lm popcnt pni sse4_1 sse4_2 ssse3"
    local v3_flags="avx avx2 bmi1 bmi2 f16c fma abm movbe xsave"
    local v4_flags="avx512f avx512bw avx512cd avx512dq avx512vl"
    flags=" $(awk -F: '/^[[:space:]]*flags[[:space:]]*:/ { print $2; exit }' "$cpuinfo" 2>/dev/null) "
    for flag in $v2_flags; do
        if [[ "$flag" == pni ]]; then
            [[ "$flags" == *" pni "* || "$flags" == *" sse3 "* ]] || { printf '1\n'; return 0; }
        else
            [[ "$flags" == *" $flag "* ]] || { printf '1\n'; return 0; }
        fi
    done
    for flag in $v3_flags; do
        [[ "$flags" == *" $flag "* ]] || { printf '2\n'; return 0; }
    done
    for flag in $v4_flags; do
        [[ "$flags" == *" $flag "* ]] || { printf '3\n'; return 0; }
    done
    printf '4\n'
}

select_xanmod_package() {
    local level=$1 packages=$2 candidates cand
    case "$level" in
    1)   candidates="lts-x64v1" ;;
    2)   candidates="x64v2 lts-x64v2 lts-x64v1" ;;
    3|4) candidates="x64v3 lts-x64v3 x64v2 lts-x64v2 lts-x64v1" ;;
    *)   return 1 ;;
    esac
    for cand in $candidates; do
        if printf '%s\n' "$packages" | grep -Fxq "linux-xanmod-${cand}"; then
            printf 'linux-xanmod-%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

wait_for_apt_lock() {
    command -v fuser &>/dev/null || return 0
    local waited=0
    while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
        if (( waited == 0 )); then
            msg_info "检测到其他进程正在占用 APT/DPKG 锁，正在等待释放..."
        fi
        (( waited >= 60 )) && break
        sleep 2
        (( waited += 2 ))
    done
}

ensure_xanmod_local_deps() {
    local pkgs=()
    command -v curl &>/dev/null || pkgs+=(curl)
    command -v gpg &>/dev/null || pkgs+=(gnupg)
    command -v gzip &>/dev/null || pkgs+=(gzip)
    command -v od &>/dev/null || pkgs+=(coreutils)
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] || pkgs+=(ca-certificates)
    (( ${#pkgs[@]} == 0 )) && return 0

    # 若遗留已下线 404 的旧版 xanmod releases 源，先清理以免阻塞基础依赖安装。
    if [[ -f "$XANMOD_LIST" ]] && grep -Eq 'deb\.xanmod\.org/?[[:space:]]+releases([[:space:]]|$)' "$XANMOD_LIST" 2>/dev/null; then
        rm -f -- "$XANMOD_LIST"
    fi
    msg_info "正在按需安装 XanMod 源所需组件 (${pkgs[*]})..."
    wait_for_apt_lock
    if ! apt-get -o DPkg::Lock::Timeout=60 update -qq >/dev/null 2>&1 ||
       ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y -qq "${pkgs[@]}" >/dev/null 2>&1; then
        msg_err "安装依赖组件 (${pkgs[*]}) 失败，请检查系统 APT 软件源网络状态"
        return 1
    fi
}

restore_xanmod_apt_repo() {
    local work=$1
    if [[ -f "$work/keyring.old" ]]; then
        mv -f -- "$work/keyring.old" "$XANMOD_KEYRING"
    else
        rm -f -- "$XANMOD_KEYRING"
    fi
    if [[ -f "$work/list.old" ]]; then
        mv -f -- "$work/list.old" "$XANMOD_LIST"
    else
        rm -f -- "$XANMOD_LIST"
    fi
}

# XanMod 安装完成后的 BBR 配置落盘：当前内核支持 bbr 则立即应用，旧内核则预设待重启生效。
stage_bbr_preset_for_reboot_unlocked() {
    local avail tmp_sysctl tmp_mod
    avail=" $(get_available_cc) "
    if [[ "$avail" != *" bbr "* ]]; then
        modprobe tcp_bbr >/dev/null 2>&1 || true
        avail=" $(get_available_cc) "
    fi
    if [[ "$avail" == *" bbr "* ]]; then
        apply_bbr_profile_unlocked tuned
        return $?
    fi
    save_bbr_orig_state_unlocked || return 1
    ensure_public_dir "${BBR_SYSCTL_CONF%/*}" "${BBR_MODULES_CONF%/*}" || return 1
    tmp_sysctl=$(mktemp "${BBR_SYSCTL_CONF}.XXXXXX") || return 1
    if ! render_bbr_sysctl_conf \
            "net.core.default_qdisc=fq" \
            "net.ipv4.tcp_congestion_control=bbr" \
            "net.core.rmem_max=33554432" \
            "net.core.wmem_max=33554432" \
            "net.ipv4.tcp_rmem=4096 131072 33554432" \
            "net.ipv4.tcp_wmem=4096 16384 33554432" > "$tmp_sysctl" ||
       ! chmod 0644 "$tmp_sysctl" ||
       ! mv -f -- "$tmp_sysctl" "$BBR_SYSCTL_CONF"; then
        rm -f -- "$tmp_sysctl"
        return 1
    fi
    if tmp_mod=$(mktemp "${BBR_MODULES_CONF}.XXXXXX"); then
        printf '# Managed by tunnel-forward.sh\ntcp_bbr\nsch_fq\n' > "$tmp_mod"
        if ! chmod 0644 "$tmp_mod" || ! mv -f -- "$tmp_mod" "$BBR_MODULES_CONF"; then
            rm -f -- "$tmp_mod"
        fi
    fi
    msg_ok "已写入 BBR v3 + FQ + 32 MiB 缓冲区预设配置，重启进入 XanMod 内核后将自动生效"
}

install_xanmod_kernel() {
    echo -e "\n${bold}=== 安装 XanMod 内核 (BBR v3，Debian / Ubuntu x86_64) ===${reset}\n"
    if is_container_env; then
        msg_err "当前处于容器环境，与宿主机共享内核，无法独立更换内核；请使用选项 1 或 2 开启 BBR"
        return 1
    fi
    if [[ "$(uname -m)" != "x86_64" ]]; then
        msg_err "XanMod 官方仓库仅提供 x86_64 架构内核包 (当前架构: $(uname -m))；请使用选项 1 或 2 开启原生 BBR"
        return 1
    fi
    if ! is_debian_family; then
        msg_err "XanMod 内核自动安装仅支持 Debian / Ubuntu 系统；其他发行版请使用选项 1 或 2 开启原生 BBR"
        return 1
    fi
    if command -v od &>/dev/null && is_secure_boot_enabled; then
        msg_err "检测到当前机器已启用 UEFI Secure Boot；安装未签名的 XanMod 内核会导致系统无法引导，请先关闭安全启动或使用原生 BBR"
        return 1
    fi

    ensure_xanmod_local_deps || return 1
    if is_secure_boot_enabled; then
        msg_err "检测到当前机器已启用 UEFI Secure Boot；安装未签名的 XanMod 内核会导致系统无法引导，请先关闭安全启动或使用原生 BBR"
        return 1
    fi

    local codename http_code level packages pkg confirm do_reboot work tmp_key tmp_list
    codename=$(get_os_codename) || {
        msg_err "无法从 /etc/os-release 识别当前 Debian / Ubuntu 发行版代号"
        return 1
    }
    msg_info "正在探测 XanMod 官方仓库 ($codename) 与当前 CPU 指令集..."
    http_code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 15 "${XANMOD_REPO}/dists/${codename}/Release") || http_code=""
    if [[ "$http_code" != "200" ]]; then
        msg_err "XanMod 官方仓库暂不支持当前发行版代号 (${codename}，HTTP ${http_code:-连接失败})；请使用选项 1 或 2 开启原生 BBR"
        return 1
    fi

    level=$(detect_x86_64_cpu_level)
    packages=$(curl -fsSL --max-time 30 "${XANMOD_REPO}/dists/${codename}/main/binary-amd64/Packages.gz" 2>/dev/null \
        | gzip -dc 2>/dev/null \
        | awk '/^Package: linux-xanmod-[a-z0-9-]+$/ { print $2 }' \
        | sort -u) || packages=""
    pkg=$(select_xanmod_package "$level" "$packages") || {
        msg_err "未能在 XanMod 仓库 ($codename) 中匹配到适配当前 CPU (x86-64-v$level) 的内核包"
        return 1
    }

    echo ""
    echo -e "  发行版代号:  ${cyan}$codename${reset}"
    echo -e "  CPU 指令集:  ${cyan}x86-64-v$level${reset}"
    echo -e "  目标内核包:  ${green}$pkg${reset} (含 BBR v3)"
    echo -e "  当前运行中:  $(uname -r)"
    echo ""
    if is_xanmod_running; then
        msg_hint "当前系统已在运行 XanMod 内核；继续操作将检查并更新 $pkg"
    fi
    msg_warn "更换第三方内核在部分专有云定制驱动 (特殊 VirtIO/NVMe/网卡) 或自定义引导环境下存在无法启动风险！建议操作前先创建云主机快照备份（原系统内核将保留作为备用启动项）。"
    read -r -p "确认添加 XanMod 官方 APT 源并安装内核 ${pkg}？[y/N]: " confirm || return 1
    [[ "$confirm" == "y" || "$confirm" == "Y" ]] || {
        msg_hint "已取消安装 XanMod 内核"
        return 0
    }

    work=$(mktemp -d "$BASE_DIR/.xanmod.XXXXXX") || return 1
    if [[ -f "$XANMOD_KEYRING" ]] && ! cp -p -- "$XANMOD_KEYRING" "$work/keyring.old"; then
        rm -rf -- "$work"
        return 1
    fi
    if [[ -f "$XANMOD_LIST" ]] &&
       ! grep -Eq 'deb\.xanmod\.org/?[[:space:]]+releases([[:space:]]|$)' "$XANMOD_LIST" 2>/dev/null; then
        if ! cp -p -- "$XANMOD_LIST" "$work/list.old"; then
            rm -rf -- "$work"
            return 1
        fi
    fi

    if ! ensure_public_dir "${XANMOD_KEYRING%/*}" "${XANMOD_LIST%/*}"; then
        rm -rf -- "$work"
        msg_err "无法创建 /etc/apt/keyrings 或 /etc/apt/sources.list.d 目录"
        return 1
    fi

    msg_info "正在导入 XanMod GPG 公钥并配置 APT 软件源..."
    tmp_key=$(mktemp "${XANMOD_KEYRING}.XXXXXX") || { rm -rf -- "$work"; return 1; }
    if ! curl -fsSL --max-time 20 "$XANMOD_KEY_URL" -o "$work/archive.key" ||
       ! gpg --batch --yes --dearmor -o "$tmp_key" < "$work/archive.key" 2>/dev/null ||
       [[ ! -s "$tmp_key" ]] ||
       ! chmod 0644 "$tmp_key" ||
       ! mv -f -- "$tmp_key" "$XANMOD_KEYRING"; then
        rm -f -- "$tmp_key"
        restore_xanmod_apt_repo "$work"
        rm -rf -- "$work"
        msg_err "下载或导入 XanMod GPG 公钥失败，已回滚 APT 源配置"
        return 1
    fi

    tmp_list=$(mktemp "${XANMOD_LIST}.XXXXXX") || {
        restore_xanmod_apt_repo "$work"
        rm -rf -- "$work"
        return 1
    }
    if ! printf 'deb [signed-by=%s] %s %s main\n' "$XANMOD_KEYRING" "$XANMOD_REPO" "$codename" > "$tmp_list" ||
       ! chmod 0644 "$tmp_list" ||
       ! mv -f -- "$tmp_list" "$XANMOD_LIST"; then
        rm -f -- "$tmp_list"
        restore_xanmod_apt_repo "$work"
        rm -rf -- "$work"
        msg_err "写入 XanMod APT 源文件失败，已回滚 APT 源配置"
        return 1
    fi

    msg_info "正在刷新 APT 软件包索引并安装 ${pkg}（耗时视网络与磁盘速度而定，请勿中断）..."
    wait_for_apt_lock
    if ! apt-get -o DPkg::Lock::Timeout=60 update -qq ||
       ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y "$pkg"; then
        restore_xanmod_apt_repo "$work"
        rm -rf -- "$work"
        msg_err "XanMod 内核 ($pkg) 安装失败，已自动回滚 XanMod APT 源配置，当前内核未受影响"
        return 1
    fi
    rm -rf -- "$work"

    with_bbr_lock stage_bbr_preset_for_reboot_unlocked || \
        msg_warn "内核已安装完成，但写入 BBR 调优配置失败；重启系统后可在 BBR 菜单中重新启用"

    msg_ok "XanMod 内核 ($pkg) 已安装完成！重启系统后即可启用新内核 (BBR v3)"
    read -r -p "是否立即重启系统以加载新内核？[y/N]: " do_reboot || return 0
    if [[ "$do_reboot" == "y" || "$do_reboot" == "Y" ]]; then
        msg_info "正在重启系统..."
        reboot
    else
        msg_hint "请稍后手动执行 reboot 重启系统以启用 XanMod 内核 (BBR v3)"
    fi
}

show_bbr_status_card() {
    local kver ktag cc avail qdisc rmem wmem tcp_rmem buf_state fq_part="" cc_str buf_str mode_str
    kver=$(uname -r)
    ktag=$(get_bbr_kernel_tag "$kver")
    cc=$(get_current_cc)
    avail=$(get_available_cc)
    qdisc=$(get_current_qdisc)
    rmem=$(sysctl -n net.core.rmem_max 2>/dev/null | awk 'NR == 1 { print $1 }')
    wmem=$(sysctl -n net.core.wmem_max 2>/dev/null | awk 'NR == 1 { print $1 }')
    tcp_rmem=$(get_tcp_rmem_max)
    buf_state=$(get_bbr_buffer_state)

    if [[ "$cc" == bbr* ]]; then
        cc_str="${green}${cc}${reset}"
    else
        cc_str="${yellow}${cc:-未知}${reset}"
    fi

    if [[ -f "$BBR_SYSCTL_CONF" ]] &&
       grep -Eq '^[[:space:]]*net\.core\.default_qdisc[[:space:]]*=[[:space:]]*fq([[:space:]]|$)' "$BBR_SYSCTL_CONF" 2>/dev/null &&
       [[ "$qdisc" == "fq" ]]; then
        fq_part=" + FQ"
    fi

    if [[ -n "$tcp_rmem" && "$rmem" != "$tcp_rmem" ]]; then
        buf_str="核心读 $(format_bytes_human "$rmem") / 写 $(format_bytes_human "$wmem") (TCP 栈配置上限: $(format_bytes_human "$tcp_rmem"))"
    else
        buf_str="读 $(format_bytes_human "$rmem") / 写 $(format_bytes_human "$wmem")${rmem:+ (rmem_max=$rmem, wmem_max=$wmem)}"
    fi

    if [[ ! -f "$BBR_SYSCTL_CONF" ]]; then
        mode_str="${yellow}未由本脚本托管${reset}"
    elif [[ "$cc" != bbr* ]]; then
        mode_str="${yellow}已写入预设配置 (待重启进入新内核后自动生效)${reset}"
    else
        case "$buf_state" in
        full)    mode_str="${green}已托管 (BBR${fq_part} + 32 MiB 缓冲区调优)${reset}" ;;
        partial) mode_str="${green}已托管 (BBR${fq_part} + TCP 缓冲区部分调优，部分宿主机参数只读跳过)${reset}" ;;
        *)       mode_str="${green}已托管 (BBR${fq_part} 基础模式)${reset}" ;;
        esac
    fi

    echo -e "  内核版本:  ${cyan}${kver}${reset}${ktag:+ $ktag}"
    echo -e "  拥塞控制:  ${cc_str}${avail:+ (可用: $avail)}"
    echo -e "  默认队列:  ${qdisc:-未知}"
    echo -e "  缓冲上限:  $buf_str"
    echo -e "  托管状态:  $mode_str"
}

show_bbr_details() {
    echo -e "\n${bold}=== 当前内核 TCP 与缓冲区详细参数 ===${reset}\n"
    local key val
    local keys=(
        net.ipv4.tcp_congestion_control
        net.ipv4.tcp_available_congestion_control
        net.core.default_qdisc
        net.core.rmem_max
        net.core.wmem_max
        net.ipv4.tcp_rmem
        net.ipv4.tcp_wmem
        net.ipv4.ip_forward
    )
    for key in "${keys[@]}"; do
        val=$(sysctl -n "$key" 2>/dev/null | awk '{ $1 = $1; print }')
        printf '  %-42s = %s\n' "$key" "${val:-不可读/不支持}"
    done
    if [[ -f "$BBR_SYSCTL_CONF" ]]; then
        echo ""
        echo -e "${cyan}--- 持久化配置文件 ($BBR_SYSCTL_CONF) ---${reset}"
        cat "$BBR_SYSCTL_CONF"
    fi
    if [[ -f "$BBR_MODULES_CONF" ]]; then
        echo ""
        echo -e "${cyan}--- 开机加载模块 ($BBR_MODULES_CONF) ---${reset}"
        cat "$BBR_MODULES_CONF"
    fi
    if [[ -f "$BBR_ORIG_CONF" ]]; then
        echo ""
        echo -e "${cyan}--- 启用前初始参数快照 ($BBR_ORIG_CONF) ---${reset}"
        cat "$BBR_ORIG_CONF"
    fi
    if [[ -f "$XANMOD_LIST" ]]; then
        echo ""
        echo -e "${cyan}--- XanMod APT 软件源 ($XANMOD_LIST) ---${reset}"
        cat "$XANMOD_LIST"
    fi
}

bbr_menu() {
    local sub_choice
    while true; do
        clear
        echo -e "\n${bold}=== BBR 拥塞控制与 TCP 调优管理 ===${reset}\n"
        show_bbr_status_card
        echo ""
        echo -e "${bold}请选择操作:${reset}"
        echo "  1) 开启 BBR + FQ + TCP 缓冲区调优 (32 MiB 上限，推荐跨境/高带宽转发机)"
        echo "  2) 仅开启 BBR + FQ (保持系统默认 TCP 缓冲区，适合小内存机器)"
        echo "  3) 安装 XanMod 内核 (BBR v3，仅限 Debian / Ubuntu x86_64)"
        echo "  4) 查看当前 TCP 与缓冲区详细参数"
        echo "  5) 恢复默认配置 (移除本脚本托管的 BBR 与 TCP 调优配置)"
        echo "  0) 返回主菜单"
        echo ""
        read -r -p "请输入编号 [0-5]: " sub_choice || return 0
        echo ""
        case "$sub_choice" in
        1) with_bbr_lock apply_bbr_profile_unlocked tuned ;;
        2) with_bbr_lock apply_bbr_profile_unlocked basic ;;
        3) install_xanmod_kernel ;;
        4) show_bbr_details ;;
        5) with_bbr_lock disable_bbr_unlocked ;;
        0) return 0 ;;
        *) msg_err "无效的编号，请输入 0-5" ;;
        esac
        echo ""
        read -r -p "按 Enter 键返回 BBR 管理菜单..." || return 0
    done
}

# ======================== 模块5: 一键部署向导 ========================

one_key_transit() {
    local tun_choice do_forward more do_bbr
    echo -e "\n${bold}=== 一键部署隧道转发机 (GRE 隧道 + 端口转发 + BBR 优化) ===${reset}\n"
    echo "  本向导将依次引导你完成:"
    echo "    1. 创建并持久化 IPv4 / IPv6 GRE 隧道"
    echo "    2. 配置经由该隧道的端口转发规则 (nftables + MSS 自动钳制)"
    echo "    3. 按需开启 BBR 与高带宽 TCP 缓冲区调优"
    echo ""
    msg_hint "转发流量需双向互通，请确保对端（落地机）也已配置对应的反向 GRE 隧道"
    echo ""

    echo -e "${bold}请选择要创建的隧道类型:${reset}"
    echo "  1) IPv4 GRE 隧道"
    echo "  2) IPv6 GRE (ip6gre) 隧道"
    read -r -p "请输入编号 [默认: 2]: " tun_choice || return 1
    tun_choice=${tun_choice:-2}

    case "$tun_choice" in
    1) create_ipv4_gre || return 1 ;;
    2) create_ipv6_gre || return 1 ;;
    *) msg_err "无效的隧道类型编号"; return 1 ;;
    esac

    echo ""
    read -r -p "是否立即配置 GRE 隧道端口转发规则？[Y/n]: " do_forward || return 1
    if [[ "$do_forward" != "n" && "$do_forward" != "N" ]]; then
        while true; do
            add_gre_forward || return 1
            echo ""
            read -r -p "是否继续添加下一条 GRE 转发规则？[y/N]: " more || return 1
            [[ "$more" == "y" || "$more" == "Y" ]] || break
        done
    fi

    if [[ "$(get_current_cc)" != bbr* ]]; then
        echo ""
        read -r -p "检测到当前尚未开启 BBR 加速，是否立即启用 BBR + TCP 缓冲区调优？[Y/n]: " do_bbr || return 1
        if [[ "$do_bbr" != "n" && "$do_bbr" != "N" ]]; then
            with_bbr_lock apply_bbr_profile_unlocked tuned || \
                msg_warn "BBR 自动启用未完成，稍后可通过主菜单「13) BBR 加速与 TCP 调优管理」单独配置"
        fi
    fi

    echo ""
    msg_ok "隧道转发机一键部署流程已完成！"
}

# ======================== 主菜单 ========================

main_menu() {
    local action
    while true; do
        show_banner
        echo -e "${bold}请选择操作:${reset}"
        echo ""
        echo -e "  ${cyan}【GRE 隧道管理】${reset}"
        echo "     1) 创建 IPv4 GRE 隧道"
        echo "     2) 创建 IPv6 GRE (ip6gre) 隧道"
        echo "     3) 查看 GRE 隧道状态"
        echo "     4) 删除 GRE 隧道"
        echo ""
        echo -e "  ${cyan}【直连 / 内网端口转发 (iptables，支持公网 / CCN / VPC 专线)】${reset}"
        echo "     5) 添加直连转发规则 (支持单端口 / 等长端口段 / 域名)"
        echo "     6) 删除直连转发规则"
        echo "     7) 查看直连转发规则"
        echo "     8) 安装/同步转发守护服务 (开机自启与 DDNS 动态解析)"
        echo ""
        echo -e "  ${cyan}【GRE 隧道端口转发 (nftables + MSS 钳制)】${reset}"
        echo "     9) 添加 GRE 隧道转发规则"
        echo "    10) 删除 GRE 隧道转发规则"
        echo "    11) 查看 GRE 隧道转发规则"
        echo ""
        echo -e "  ${cyan}【快捷部署与系统优化】${reset}"
        echo "    12) 一键部署隧道转发机 (建隧道 + 配转发 + BBR)"
        echo "    13) BBR 加速与 TCP 调优管理"
        echo ""
        echo "     0) 退出脚本"
        echo ""
        read -r -p "请输入菜单编号 [0-13]: " action || return 0

        case "$action" in
        1)  create_ipv4_gre ;;
        2)  create_ipv6_gre ;;
        3)  show_tunnels ;;
        4)  delete_tunnel ;;
        5)  add_iptables_forward ;;
        6)  del_iptables_forward ;;
        7)  list_iptables_forward ;;
        8)  setup_forward_service ;;
        9)  add_gre_forward ;;
        10) del_gre_forward ;;
        11) list_gre_forward ;;
        12) one_key_transit ;;
        13) bbr_menu; continue ;;
        0)  echo -e "\n${green}感谢使用，再见！${reset}"; exit 0 ;;
        *)  msg_err "无效的菜单编号，请输入 0-13" ;;
        esac

        echo ""
        read -r -p "按 Enter 键返回主菜单..." || return 0
    done
}

# ======================== 入口 ========================

initialize() {
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
    [[ "$(uname -s)" == Linux ]] || { msg_err "本脚本仅支持 Linux 系统"; return 1; }
    (( BASH_VERSINFO[0] >= 4 )) || { msg_err "运行本脚本需要 Bash 4.0 或更高版本"; return 1; }
    [[ "$EUID" -eq 0 ]] || { msg_err "请以 root 权限运行本脚本 (例如 sudo bash $0)"; return 1; }
    umask 077
    mkdir -p "$BASE_DIR" || return 1
    touch "$FORWARD_CONF" "$GRE_CONF" "$TUNNEL_CONF" || return 1
    local file _apt_updated=0
    for file in "$GRE_CONF" "$TUNNEL_CONF"; do
        if grep -q '@NONE' "$file"; then
            sed -i 's/@NONE//g' "$file" || return 1
        fi
    done
    check_and_install sysctl procps procps-ng procps-ng || return 1
    check_and_install iptables iptables iptables iptables || return 1
    check_and_install iptables-save iptables iptables iptables || return 1
    check_and_install iptables-restore iptables iptables iptables || return 1
    check_and_install nft nftables nftables nftables || return 1
    check_and_install ip iproute2 iproute iproute2 || return 1
    check_and_install flock util-linux util-linux util-linux || return 1
    check_and_install modprobe kmod kmod kmod || return 1
}

run_tunnel_forward() {
    case ${1:-} in
    ''|--forward-daemon)
        initialize || return 1
        if [[ ${1:-} == --forward-daemon ]]; then
            run_forward_daemon
        else
            install_local_command || return 1
            main_menu
        fi
        ;;
    *) msg_err "用法: bash $0 [--forward-daemon]"; return 2 ;;
    esac
}

# source 时只加载函数，便于隔离检查；直接运行才初始化系统。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    run_tunnel_forward "$@"
fi
