#!/bin/sh
set -eu

# OpenClash low-memory & leak-proof installer/optimizer for GL-MT3600BE (aarch64 / OpenWrt 21.02)
# POSIX /bin/sh compatible (OpenWrt BusyBox ash)

MODE="apply"
GOGC_VAL="25"
GOMEMLIMIT_VAL="32MiB"
PROXY_GROUP="PROXY"
MIN_OVERLAY_MB="80"
CORE_VERSION="latest"
OPENCLASH_VERSION="latest"
SKIP_INSTALL="0"

OPENCLASH_DIR="${OPENCLASH_DIR:-/etc/openclash}"
INIT_SCRIPT="${INIT_SCRIPT:-/etc/init.d/openclash}"
DNSMASQ_INIT="${DNSMASQ_INIT:-/etc/init.d/dnsmasq}"
BACKUP_DIR="${BACKUP_DIR:-/root}"
TMP_DIR="${TMP_DIR:-/tmp/oc-lowmem}"
OVERLAY_CHECK_PATH="${OVERLAY_CHECK_PATH:-/etc}"
ALLOW_NON_ROOT="${ALLOW_NON_ROOT:-0}"
TEST_FAST="${TEST_FAST:-0}"
PROC_ROOT="${PROC_ROOT:-/proc}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NEED_INSTALL="0"

log() {
  printf '[INFO] %s\n' "$*"
}

warn() {
  printf '[WARN] %s\n' "$*" >&2
}

die() {
  printf '[ERROR] %s\n' "$*" >&2
  exit 1
}

cleanup() {
  rm -rf "$TMP_DIR" 2>/dev/null || true
}

trap cleanup EXIT INT TERM

usage() {
  cat << 'EOF'
用法: sh optimize.sh [模式] [选项]

模式 (默认: --apply):
  --apply                  裸机全自动安装 OpenClash + 全部低内存/防泄漏优化
  --after-upgrade          OpenClash 插件升级后，仅补回 GOGC / GOMEMLIMIT 并重启
  --core-only              仅拉取并切换至官方无 UPX 压缩 Mihomo 内核
  --check                  只读状态体检 (内核、环境变量、RSS 内存、规则与 DNS 状态)
  --rollback               从 /root 备份回滚 clash_meta 与 /etc/init.d/openclash

选项:
  --gogc <N>               设置 Go GC 百分比阈值 (默认: 25)
  --gomemlimit <SIZE>      设置 Go 堆内存软上限 (默认: 32MiB)
  --proxy-group <NAME>     设置 mrs-no-geo 规则集拉取使用的策略组名 (默认: PROXY)
  --min-overlay-mb <MB>    要求最小可用闪存空间 MB (默认: 80)
  --core-version <VER>     指定 Mihomo 版本如 v1.19.35 (默认: latest)
  --openclash-version <V>  指定 OpenClash 版本如 v0.48.020 (默认: latest)
  --skip-install           跳过 opkg 依赖安装与 OpenClash .ipk 安装步骤
  -h, --help               显示本帮助信息
EOF
}

is_uint() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

parse_args() {
  mode_set="0"
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply|--after-upgrade|--core-only|--check|--rollback)
        if [ "$mode_set" = "1" ]; then
          die "只能指定一个运行模式参数 (重复模式: $1)"
        fi
        MODE="${1#--}"
        mode_set="1"
        shift
        ;;
      --gogc)
        [ $# -ge 2 ] || die "--gogc 缺少参数值"
        GOGC_VAL="$2"
        is_uint "$GOGC_VAL" && [ "$GOGC_VAL" -gt 0 ] || die "--gogc 必须为正整数: $GOGC_VAL"
        shift 2
        ;;
      --gomemlimit)
        [ $# -ge 2 ] || die "--gomemlimit 缺少参数值"
        GOMEMLIMIT_VAL="$2"
        case "$GOMEMLIMIT_VAL" in
          ''|*[!A-Za-z0-9]*) die "--gomemlimit 格式无效: $GOMEMLIMIT_VAL" ;;
        esac
        shift 2
        ;;
      --proxy-group)
        [ $# -ge 2 ] || die "--proxy-group 缺少参数值"
        PROXY_GROUP="$2"
        [ -n "$PROXY_GROUP" ] || die "--proxy-group 不能为空"
        shift 2
        ;;
      --min-overlay-mb)
        [ $# -ge 2 ] || die "--min-overlay-mb 缺少参数值"
        MIN_OVERLAY_MB="$2"
        is_uint "$MIN_OVERLAY_MB" || die "--min-overlay-mb 必须为非负整数: $MIN_OVERLAY_MB"
        shift 2
        ;;
      --core-version)
        [ $# -ge 2 ] || die "--core-version 缺少参数值"
        CORE_VERSION="$2"
        [ -n "$CORE_VERSION" ] || die "--core-version 不能为空"
        shift 2
        ;;
      --openclash-version)
        [ $# -ge 2 ] || die "--openclash-version 缺少参数值"
        OPENCLASH_VERSION="$2"
        [ -n "$OPENCLASH_VERSION" ] || die "--openclash-version 不能为空"
        shift 2
        ;;
      --skip-install)
        SKIP_INSTALL="1"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "未知参数: $1 (使用 --help 查看说明)"
        ;;
    esac
  done
}

check_root() {
  if [ "$ALLOW_NON_ROOT" = "1" ]; then
    return 0
  fi
  if [ "$(id -u)" != "0" ]; then
    die "请以 root 身份运行本脚本"
  fi
}

check_arch() {
  arch="$(uname -m)"
  case "$arch" in
    aarch64|arm64) ;;
    *)
      die "当前 CPU 架构为 '$arch'，本脚本仅适用于 aarch64 / linux-arm64 设备"
      ;;
  esac
}

get_free_mb() {
  target_path="$OVERLAY_CHECK_PATH"
  if [ ! -e "$target_path" ]; then
    target_path="/"
  fi
  (df -Pk "$target_path" 2>/dev/null || df -k "$target_path") | awk '
    NR > 1 && NF >= 4 { avail = $(NF - 2) }
    END { print int((avail + 0) / 1024) }
  '
}

check_overlay_space() {
  free_mb="$(get_free_mb)"
  if ! is_uint "$free_mb"; then
    die "无法读取可用磁盘空间 ($OVERLAY_CHECK_PATH)"
  fi
  if [ "$free_mb" -lt "$MIN_OVERLAY_MB" ]; then
    die "可用闪存空间仅 ${free_mb} MB，低于安全阈值 ${MIN_OVERLAY_MB} MB；已中止以防止写爆 /overlay"
  fi
  log "闪存空间检查通过: ${OVERLAY_CHECK_PATH} 可用 ${free_mb} MB (>= ${MIN_OVERLAY_MB} MB)"
}

check_clock() {
  year="$(date +%Y 2>/dev/null || printf '0')"
  if is_uint "$year" && [ "$year" -lt 2024 ]; then
    warn "系统当前年份为 $year，可能尚未同步 NTP 时间，HTTPS/GitHub 下载若报证书错误请先同步时间"
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少必需命令: $1"
}

check_github_connectivity() {
  require_cmd curl
  # Under upstream Fake-IP, ICMP ping always succeeds locally; verify real HTTPS reachability instead.
  curl -fsSI --connect-timeout 10 --max-time 20 https://api.github.com >/dev/null \
    || die "无法通过 HTTPS 访问 https://api.github.com，请检查上级网络或代理连接"
}

is_pkg_installed() {
  opkg list-installed 2>/dev/null | grep -q "^$1 "
}

extract_asset_url() {
  json_file="$1"
  pattern="$2"
  url=""
  if command -v jsonfilter >/dev/null 2>&1; then
    url="$(jsonfilter -i "$json_file" -e '@.assets[*].browser_download_url' 2>/dev/null | grep -E "$pattern" | head -n 1 || true)"
  fi
  if [ -z "$url" ]; then
    url="$(grep -oE 'https://[^"]+' "$json_file" | grep -E "$pattern" | head -n 1 || true)"
  fi
  printf '%s' "$url"
}

curl_fetch() {
  src_url="$1"
  dst_file="$2"
  curl -fsSL --retry 3 --connect-timeout 15 --max-time 180 "$src_url" -o "$dst_file" \
    || die "下载失败: $src_url"
  [ -s "$dst_file" ] || die "下载文件为空: $dst_file ($src_url)"
}

is_upx_packed() {
  bin_file="$1"
  dd if="$bin_file" bs=4096 count=1 2>/dev/null | tr -cd 'A-Za-z0-9!' | grep -q 'UPX'
}

download_remote_assets() {
  mkdir -p "$TMP_DIR"

  if [ "$NEED_INSTALL" = "1" ]; then
    if [ "$OPENCLASH_VERSION" = "latest" ]; then
      oc_api="https://api.github.com/repos/vernesong/OpenClash/releases/latest"
    else
      oc_api="https://api.github.com/repos/vernesong/OpenClash/releases/tags/${OPENCLASH_VERSION}"
    fi
    log "获取 OpenClash Release 信息: $oc_api"
    curl_fetch "$oc_api" "$TMP_DIR/openclash_release.json"
    oc_ipk_url="$(extract_asset_url "$TMP_DIR/openclash_release.json" '\.ipk$')"
    [ -n "$oc_ipk_url" ] || die "未在 OpenClash Release 中找到 .ipk 安装包"
    log "下载 OpenClash 安装包: $oc_ipk_url"
    curl_fetch "$oc_ipk_url" "$TMP_DIR/luci-app-openclash.ipk"
  fi

  if [ "$MODE" = "apply" ]; then
    log "预下载 .mrs 规则文件 (GitHub 源站)..."
    curl_fetch "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geosite/private.mrs" "$TMP_DIR/private.mrs"
    curl_fetch "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geoip/cn.mrs" "$TMP_DIR/cn-ip.mrs"
    curl_fetch "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geosite/cn.mrs" "$TMP_DIR/oc-cn-domain.mrs"
  fi

  if [ "$MODE" = "apply" ] || [ "$MODE" = "core-only" ]; then
    require_cmd gzip
    if [ "$CORE_VERSION" = "latest" ]; then
      core_api="https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"
    else
      core_api="https://api.github.com/repos/MetaCubeX/mihomo/releases/tags/${CORE_VERSION}"
    fi
    log "获取官方内核 Release 信息: $core_api"
    curl_fetch "$core_api" "$TMP_DIR/core_release.json"
    core_url="$(extract_asset_url "$TMP_DIR/core_release.json" 'mihomo-linux-arm64-v[0-9][^/"]*\.gz$')"
    [ -n "$core_url" ] || die "未在 Release 中找到 linux-arm64 .gz 内核包"
    log "下载官方无 UPX 内核: $core_url"
    curl_fetch "$core_url" "$TMP_DIR/clash_meta.new.gz"
    gzip -d "$TMP_DIR/clash_meta.new.gz"
    chmod 755 "$TMP_DIR/clash_meta.new"

    if is_upx_packed "$TMP_DIR/clash_meta.new"; then
      die "下载的内核意外包含 UPX 压缩壳，已中止替换"
    fi
    core_ver_out="$("$TMP_DIR/clash_meta.new" -v 2>&1)" || die "新内核无法在当前系统运行: $core_ver_out"
    log "新内核验证可用: $core_ver_out"
  fi
}

install_pkg_if_missing() {
  pkg="$1"
  strict="${2:-1}"
  if is_pkg_installed "$pkg"; then
    return 0
  fi
  log "安装依赖包: $pkg"
  if ! opkg install "$pkg"; then
    if [ "$strict" = "1" ]; then
      die "依赖包安装失败: $pkg"
    else
      warn "可选/防火墙包安装失败 (已跳过): $pkg"
    fi
  fi
}

install_openclash_and_deps() {
  if [ "$NEED_INSTALL" != "1" ]; then
    return 0
  fi

  require_cmd opkg
  log "刷新 opkg 软件源索引..."
  opkg update || die "opkg update 失败，请检查软件源连接"

  if ! is_pkg_installed "dnsmasq-full"; then
    mkdir -p "$TMP_DIR/opkg"
    log "预下载 dnsmasq-full 以避免切换期间断解析..."
    (cd "$TMP_DIR/opkg" && opkg download dnsmasq-full) || warn "opkg download dnsmasq-full 失败，将尝试直接在线安装"
    if is_pkg_installed "dnsmasq"; then
      log "卸载精简版 dnsmasq..."
      opkg remove dnsmasq || die "无法卸载 dnsmasq"
    fi
    downloaded_dnsmasq=""
    for f in "$TMP_DIR/opkg"/dnsmasq-full_*.ipk; do
      if [ -f "$f" ]; then
        downloaded_dnsmasq="$f"
        break
      fi
    done
    if [ -n "$downloaded_dnsmasq" ]; then
      opkg install "$downloaded_dnsmasq" || die "安装离线缓存的 dnsmasq-full 失败"
    else
      opkg install dnsmasq-full || die "安装 dnsmasq-full 失败"
    fi
    if [ -x "$DNSMASQ_INIT" ]; then
      "$DNSMASQ_INIT" restart >/dev/null 2>&1 || true
    fi
    if [ "$TEST_FAST" != "1" ]; then
      sleep 2
    fi
  fi

  for pkg in bash curl ca-bundle ip-full ruby ruby-yaml kmod-tun unzip luci-compat; do
    install_pkg_if_missing "$pkg" 1
  done

  if is_pkg_installed "firewall4"; then
    install_pkg_if_missing "kmod-nft-tproxy" 0
  else
    for pkg in ipset iptables-mod-tproxy iptables-mod-extra kmod-inet-diag; do
      install_pkg_if_missing "$pkg" 0
    done
  fi

  log "安装 luci-app-openclash..."
  opkg install "$TMP_DIR/luci-app-openclash.ipk" || die "安装 luci-app-openclash 失败"
  [ -f "$INIT_SCRIPT" ] || die "安装后未找到启动脚本: $INIT_SCRIPT"
}

emit_embedded_mrs_no_geo() {
# BEGIN_EMBEDDED_MRS_NO_GEO
  cat << 'EOF'
[YAML]
rule-providers:
  private-domain:
    type: http
    interval: 86400
    proxy: PROXY
    behavior: domain
    format: mrs
    url: https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geosite/private.mrs
    path: "./rule_provider/private.mrs"
  cn-ip:
    type: http
    interval: 43200
    proxy: PROXY
    behavior: ipcidr
    format: mrs
    url: https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geoip/cn.mrs
    path: "./rule_provider/cn-ip.mrs"

rules-:
  - 'GEOSITE,private,DIRECT'
  - 'GEOSITE,cn,DIRECT'
  - 'GEOIP,CN,DIRECT,no-resolve'
  - 'GEOIP,private,DIRECT,no-resolve'

+rules:
  # 如需强制让个别海外 STUN（如 blackberry）走代理，可取消下一行注释：
  # - 'DOMAIN,stun.voip.blackberry.com,PROXY'
  - 'RULE-SET,private-domain,DIRECT'
  - 'RULE-SET,oc-cn-domain,DIRECT'
  - 'RULE-SET,cn-ip,DIRECT,no-resolve'
  - 'IP-CIDR,127.0.0.0/8,DIRECT,no-resolve'
  - 'IP-CIDR,10.0.0.0/8,DIRECT,no-resolve'
  - 'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve'
  - 'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve'
  - 'IP-CIDR,169.254.0.0/16,DIRECT,no-resolve'
  - 'IP-CIDR,100.64.0.0/10,DIRECT,no-resolve'
  - 'IP-CIDR,224.0.0.0/4,DIRECT,no-resolve'
  - 'IP-CIDR,255.255.255.255/32,DIRECT,no-resolve'
  - 'IP-CIDR6,::1/128,DIRECT,no-resolve'
  - 'IP-CIDR6,fc00::/7,DIRECT,no-resolve'
  - 'IP-CIDR6,fe80::/10,DIRECT,no-resolve'

dns:
  # 兜底海外 DoH 配合 respect-rules: true 走代理隧道，防止非 A/AAAA 查询泄漏至国内 DNS
  nameserver!:
    - 'https://1.1.1.1/dns-query'
  default-nameserver!:
    - '223.5.5.5'
    - '119.29.29.29'
  proxy-server-nameserver!:
    - '223.5.5.5'
    - '119.29.29.29'
  nameserver-policy!:
    'rule-set:oc-cn-domain':
      - '223.5.5.5'
      - '119.29.29.29'
    'rule-set:private-domain':
      - '223.5.5.5'
      - '119.29.29.29'
    '+.googleapis.cn':
      - '223.5.5.5'
      - '119.29.29.29'
    '+.services.googleapis.cn':
      - '223.5.5.5'
      - '119.29.29.29'
    '+.xn--ngstr-lra8j.com':
      - '223.5.5.5'
      - '119.29.29.29'

profile:
  store-fake-ip: false
EOF
# END_EMBEDDED_MRS_NO_GEO
}

install_mrs_and_overwrite() {
  mkdir -p "$OPENCLASH_DIR/rule_provider" "$OPENCLASH_DIR/overwrite" "$OPENCLASH_DIR/core"

  cp "$TMP_DIR/private.mrs" "$OPENCLASH_DIR/rule_provider/private.mrs"
  cp "$TMP_DIR/cn-ip.mrs" "$OPENCLASH_DIR/rule_provider/cn-ip.mrs"
  cp "$TMP_DIR/oc-cn-domain.mrs" "$OPENCLASH_DIR/rule_provider/oc-cn-domain.mrs"
  chmod 644 "$OPENCLASH_DIR/rule_provider/private.mrs" "$OPENCLASH_DIR/rule_provider/cn-ip.mrs" "$OPENCLASH_DIR/rule_provider/oc-cn-domain.mrs"

  if [ -f "$SCRIPT_DIR/overwrite/mrs-no-geo.conf" ]; then
    cat "$SCRIPT_DIR/overwrite/mrs-no-geo.conf" > "$TMP_DIR/mrs-no-geo.src"
  else
    emit_embedded_mrs_no_geo > "$TMP_DIR/mrs-no-geo.src"
  fi

  PROXY_GROUP="$PROXY_GROUP" awk '
    {
      if ($0 == "    proxy: PROXY") {
        print "    proxy: " ENVIRON["PROXY_GROUP"]
      } else {
        print
      }
    }
  ' "$TMP_DIR/mrs-no-geo.src" > "$TMP_DIR/mrs-no-geo.rendered"

  mv "$TMP_DIR/mrs-no-geo.rendered" "$OPENCLASH_DIR/overwrite/mrs-no-geo"
  chmod 644 "$OPENCLASH_DIR/overwrite/mrs-no-geo"
  log "已写入 .mrs 规则缓存与覆写模块: $OPENCLASH_DIR/overwrite/mrs-no-geo (proxy: $PROXY_GROUP)"
}

configure_uci() {
  require_cmd uci
  log "写入 OpenClash 低内存与防泄漏 UCI 配置..."

  uci set openclash.config.core_version='linux-arm64'
  uci set openclash.config.core_type='Meta'
  uci set openclash.config.smart_enable='0'
  uci set openclash.config.small_flash_memory='0'

  uci set openclash.config.operation_mode='fake-ip'
  uci set openclash.config.en_mode='fake-ip'
  uci set openclash.config.proxy_mode='rule'

  uci set openclash.config.find_process_mode='off'
  uci set openclash.config.geodata_loader='memconservative'
  uci set openclash.config.enable_geoip_dat='0'
  uci set openclash.config.enable_meta_sniffer='0'
  uci set openclash.config.disable_quic_go_gso='1'
  uci set openclash.config.store_fakeip='0'
  uci set openclash.config.log_level='0'

  uci set openclash.config.geo_auto_update='0'
  uci set openclash.config.geoip_auto_update='0'
  uci set openclash.config.geosite_auto_update='0'
  uci set openclash.config.geoasn_auto_update='0'

  uci set openclash.config.china_ip_route='1'
  uci set openclash.config.china_ip_route_domain_source='mrs'
  uci set openclash.config.china_ip6_route='1'

  uci set openclash.config.ipv6_enable='1'
  uci set openclash.config.ipv6_mode='0'
  uci set openclash.config.ipv6_dns='1'
  uci set openclash.config.enable_udp_proxy='1'
  uci set openclash.config.enable_v6_udp_proxy='1'

  uci set openclash.config.enable_custom_dns='1'
  uci set openclash.config.enable_respect_rules='1'
  uci set openclash.config.enable_redirect_dns='1'
  uci set openclash.config.redirect_dns='1'
  uci set openclash.config.router_self_proxy='1'
  uci set openclash.config.default_dashboard='metacubexd'

  # Disable all fallback DNS entries (uses option enabled '0') so Country.mmdb is never loaded
  i=0
  first_ns_idx=""
  has_enabled_ns="0"
  while uci -q get "openclash.@dns_servers[$i]" >/dev/null 2>&1; do
    grp="$(uci -q get "openclash.@dns_servers[$i].group" || true)"
    en="$(uci -q get "openclash.@dns_servers[$i].enabled" || true)"
    if [ "$grp" = "fallback" ]; then
      uci set "openclash.@dns_servers[$i].enabled=0"
    elif [ "$grp" = "nameserver" ]; then
      if [ -z "$first_ns_idx" ]; then
        first_ns_idx="$i"
      fi
      if [ "$en" = "1" ]; then
        has_enabled_ns="1"
      fi
    fi
    i=$((i + 1))
  done
  if [ "$has_enabled_ns" = "0" ] && [ -n "$first_ns_idx" ]; then
    uci set "openclash.@dns_servers[$first_ns_idx].enabled=1"
  fi

  # Register/enable mrs-no-geo overwrite module (uses option enable '1', without trailing 'd')
  i=0
  found_mrs_idx=""
  max_order="0"
  while uci -q get "openclash.@config_overwrite[$i]" >/dev/null 2>&1; do
    ow_name="$(uci -q get "openclash.@config_overwrite[$i].name" || true)"
    ow_order="$(uci -q get "openclash.@config_overwrite[$i].order" || true)"
    if is_uint "$ow_order" && [ "$ow_order" -gt "$max_order" ]; then
      max_order="$ow_order"
    fi
    if [ "$ow_name" = "default" ]; then
      uci set "openclash.@config_overwrite[$i].enable=0"
    elif [ "$ow_name" = "mrs-no-geo" ]; then
      found_mrs_idx="$i"
      uci set "openclash.@config_overwrite[$i].type=file"
      uci set "openclash.@config_overwrite[$i].enable=1"
      uci -q delete "openclash.@config_overwrite[$i].config" || true
      uci add_list "openclash.@config_overwrite[$i].config=all"
    fi
    i=$((i + 1))
  done

  if [ -z "$found_mrs_idx" ]; then
    sec="$(uci add openclash config_overwrite)"
    uci set "openclash.${sec}.name=mrs-no-geo"
    uci set "openclash.${sec}.type=file"
    uci set "openclash.${sec}.order=$((max_order + 1))"
    uci add_list "openclash.${sec}.config=all"
    uci set "openclash.${sec}.enable=1"
  fi

  uci commit openclash
}

write_smoke_yaml() {
  cat << 'EOF' > "$1"
mixed-port: 7893
mode: rule
geodata-loader: memconservative
find-process-mode: 'off'
rule-providers:
  private-domain:
    type: file
    behavior: domain
    format: mrs
    path: "./rule_provider/private.mrs"
  oc-cn-domain:
    type: file
    behavior: domain
    format: mrs
    path: "./rule_provider/oc-cn-domain.mrs"
  cn-ip:
    type: file
    behavior: ipcidr
    format: mrs
    path: "./rule_provider/cn-ip.mrs"
rules:
  - RULE-SET,private-domain,DIRECT
  - RULE-SET,oc-cn-domain,DIRECT
  - RULE-SET,cn-ip,DIRECT,no-resolve
  - MATCH,DIRECT
EOF
}

swap_core() {
  mkdir -p "$OPENCLASH_DIR/core" "$BACKUP_DIR"

  if [ "$MODE" = "apply" ]; then
    write_smoke_yaml "$TMP_DIR/smoke.yaml"
    log "执行新内核与 .mrs 配置冒烟校验..."
    SAFE_PATHS="/usr/share/openclash:/etc/ssl" "$TMP_DIR/clash_meta.new" -t -d "$OPENCLASH_DIR" -f "$TMP_DIR/smoke.yaml" \
      || die "新内核冒烟校验失败，已中止替换"
  fi

  cfg_path="$(uci -q get openclash.config.config_path 2>/dev/null || true)"
  if [ -n "$cfg_path" ]; then
    rt_cfg="$OPENCLASH_DIR/$(basename "$cfg_path")"
    if [ -s "$rt_cfg" ]; then
      log "校验当前运行时配置: $rt_cfg"
      SAFE_PATHS="/usr/share/openclash:/etc/ssl" "$TMP_DIR/clash_meta.new" -t -d "$OPENCLASH_DIR" -f "$rt_cfg" \
        || die "运行时配置校验失败 ($rt_cfg)，已中止替换内核"
    fi
  fi

  if [ -f "$OPENCLASH_DIR/core/clash_meta" ] && [ ! -e "$BACKUP_DIR/clash_meta.upx.bak" ]; then
    cp "$OPENCLASH_DIR/core/clash_meta" "$BACKUP_DIR/clash_meta.upx.bak"
    log "已备份原内核至: $BACKUP_DIR/clash_meta.upx.bak"
  fi

  rm -f "$OPENCLASH_DIR/core/clash_meta"
  mv "$TMP_DIR/clash_meta.new" "$OPENCLASH_DIR/core/clash_meta"
  chmod 755 "$OPENCLASH_DIR/core/clash_meta"

  if [ ! -e "$OPENCLASH_DIR/clash" ]; then
    ln -sf "$OPENCLASH_DIR/core/clash_meta" "$OPENCLASH_DIR/clash"
  fi
  log "已完成无 UPX 内核原子替换: $OPENCLASH_DIR/core/clash_meta"
}

inject_go_env() {
  [ -f "$INIT_SCRIPT" ] || die "未找到启动脚本: $INIT_SCRIPT"
  mkdir -p "$TMP_DIR" "$BACKUP_DIR"

  if [ ! -e "$BACKUP_DIR/openclash.init.bak" ]; then
    cp "$INIT_SCRIPT" "$BACKUP_DIR/openclash.init.bak"
    log "已备份启动脚本至: $BACKUP_DIR/openclash.init.bak"
  elif ! grep -q 'procd_append_param env GOGC=' "$INIT_SCRIPT" && ! grep -q 'procd_append_param env GOMEMLIMIT=' "$INIT_SCRIPT"; then
    cp "$INIT_SCRIPT" "$BACKUP_DIR/openclash.init.bak"
    log "检测到纯净版启动脚本，已刷新备份: $BACKUP_DIR/openclash.init.bak"
  fi

  GOGC_VAL="$GOGC_VAL" GOMEMLIMIT_VAL="$GOMEMLIMIT_VAL" awk '
    /procd_append_param env GOGC=/ { next }
    /procd_append_param env GOMEMLIMIT=/ { next }
    /procd_set_param env / && !done {
      print
      match($0, /^[ \t]*/)
      indent = substr($0, RSTART, RLENGTH)
      print indent "procd_append_param env GOGC=" ENVIRON["GOGC_VAL"]
      print indent "procd_append_param env GOMEMLIMIT=" ENVIRON["GOMEMLIMIT_VAL"]
      done = 1
      next
    }
    { print }
    END {
      if (!done) {
        exit 2
      }
    }
  ' "$INIT_SCRIPT" > "$TMP_DIR/openclash.init.new" || die "未在 $INIT_SCRIPT 中找到 'procd_set_param env' 锚点，无法注入内存参数"

  grep -q "procd_append_param env GOGC=${GOGC_VAL}$" "$TMP_DIR/openclash.init.new" || die "GOGC 注入校验失败"
  grep -q "procd_append_param env GOMEMLIMIT=${GOMEMLIMIT_VAL}$" "$TMP_DIR/openclash.init.new" || die "GOMEMLIMIT 注入校验失败"
  sh -n "$TMP_DIR/openclash.init.new" || die "生成的启动脚本语法校验失败"

  mv "$TMP_DIR/openclash.init.new" "$INIT_SCRIPT"
  chmod 755 "$INIT_SCRIPT"
  log "已注入 Go 运行时内存控制: GOGC=$GOGC_VAL, GOMEMLIMIT=$GOMEMLIMIT_VAL"
}

has_active_subscription_config() {
  cfg_path="$(uci -q get openclash.config.config_path 2>/dev/null || true)"
  [ -n "$cfg_path" ] && [ -s "$cfg_path" ]
}

restart_openclash_if_ready() {
  if ! has_active_subscription_config; then
    return 1
  fi
  log "检测到已有订阅配置，正在重启 OpenClash..."
  "$INIT_SCRIPT" restart || die "重启 OpenClash 失败"
  if [ "$TEST_FAST" != "1" ]; then
    i=0
    while [ "$i" -lt 15 ]; do
      if pidof clash >/dev/null 2>&1; then
        sleep 2
        break
      fi
      sleep 1
      i=$((i + 1))
    done
  fi
  return 0
}

cmd_check() {
  printf '=== OpenClash 低内存状态体检 ===\n'
  if [ -x "$OPENCLASH_DIR/core/clash_meta" ]; then
    printf '内核版本: %s\n' "$("$OPENCLASH_DIR/core/clash_meta" -v 2>/dev/null || printf 'unknown')"
    if is_upx_packed "$OPENCLASH_DIR/core/clash_meta"; then
      printf '内核状态: UPX_PACKED (警告: 仍为 UPX 压缩壳)\n'
    else
      printf '内核状态: NO_UPX (未压缩原生二进制)\n'
    fi
  else
    printf '内核状态: 未找到 %s/core/clash_meta\n' "$OPENCLASH_DIR"
  fi

  if [ -f "$INIT_SCRIPT" ]; then
    init_env="$(grep -E 'procd_append_param env (GOGC|GOMEMLIMIT)=' "$INIT_SCRIPT" || true)"
    if [ -n "$init_env" ]; then
      printf '启动脚本注入:\n%s\n' "$init_env"
    else
      printf '启动脚本注入: 未注入 GOGC / GOMEMLIMIT\n'
    fi
  fi

  if [ -f "$OPENCLASH_DIR/overwrite/mrs-no-geo" ]; then
    printf '覆写模块文件: 存在 (%s/overwrite/mrs-no-geo)\n' "$OPENCLASH_DIR"
  else
    printf '覆写模块文件: 缺失\n'
  fi

  if command -v uci >/dev/null 2>&1; then
    ow_enable="not_found"
    i=0
    while uci -q get "openclash.@config_overwrite[$i]" >/dev/null 2>&1; do
      if [ "$(uci -q get "openclash.@config_overwrite[$i].name" || true)" = "mrs-no-geo" ]; then
        ow_enable="$(uci -q get "openclash.@config_overwrite[$i].enable" || printf 'unset')"
        break
      fi
      i=$((i + 1))
    done
    fb_enabled=0
    i=0
    while uci -q get "openclash.@dns_servers[$i]" >/dev/null 2>&1; do
      if [ "$(uci -q get "openclash.@dns_servers[$i].group" || true)" = "fallback" ] && [ "$(uci -q get "openclash.@dns_servers[$i].enabled" || true)" = "1" ]; then
        fb_enabled=$((fb_enabled + 1))
      fi
      i=$((i + 1))
    done
    printf 'UCI mrs-no-geo enable: %s\n' "$ow_enable"
    printf 'UCI 已启用 fallback DNS 数量: %s\n' "$fb_enabled"
    printf 'UCI geo 自动更新 (geo/geoip/geosite/asn): %s/%s/%s/%s\n' \
      "$(uci -q get openclash.config.geo_auto_update || printf '?')" \
      "$(uci -q get openclash.config.geoip_auto_update || printf '?')" \
      "$(uci -q get openclash.config.geosite_auto_update || printf '?')" \
      "$(uci -q get openclash.config.geoasn_auto_update || printf '?')"
  fi

  clash_pid="$(pidof clash 2>/dev/null | awk '{print $1}' || true)"
  if [ -n "$clash_pid" ] && [ -r "$PROC_ROOT/$clash_pid/status" ]; then
    printf '运行中 clash PID: %s\n' "$clash_pid"
    if [ -r "$PROC_ROOT/$clash_pid/environ" ]; then
      tr '\0' '\n' < "$PROC_ROOT/$clash_pid/environ" | grep -E '^(GOGC|GOMEMLIMIT)=' || true
    fi
    grep -E '^(Name|VmRSS|RssAnon|RssFile):' "$PROC_ROOT/$clash_pid/status" || true
  else
    printf '运行中 clash: 未运行\n'
  fi

  printf '磁盘空间:\n'
  df -h "$OPENCLASH_DIR" 2>/dev/null || df -h "$OVERLAY_CHECK_PATH"
  printf '系统内存 (free -m):\n'
  free -m
}

cmd_rollback() {
  restored="0"
  if [ -f "$BACKUP_DIR/clash_meta.upx.bak" ]; then
    mkdir -p "$OPENCLASH_DIR/core"
    rm -f "$OPENCLASH_DIR/core/clash_meta"
    cp "$BACKUP_DIR/clash_meta.upx.bak" "$OPENCLASH_DIR/core/clash_meta"
    chmod 755 "$OPENCLASH_DIR/core/clash_meta"
    log "已还原内核: $OPENCLASH_DIR/core/clash_meta"
    restored="1"
  else
    warn "未找到内核备份: $BACKUP_DIR/clash_meta.upx.bak"
  fi

  if [ -f "$BACKUP_DIR/openclash.init.bak" ]; then
    cp "$BACKUP_DIR/openclash.init.bak" "$INIT_SCRIPT"
    chmod 755 "$INIT_SCRIPT"
    log "已还原启动脚本: $INIT_SCRIPT"
    restored="1"
  else
    warn "未找到启动脚本备份: $BACKUP_DIR/openclash.init.bak"
  fi

  [ "$restored" = "1" ] || die "没有任何可回滚的备份文件"

  if has_active_subscription_config && [ "$(uci -q get openclash.config.enable 2>/dev/null || printf '0')" = "1" ]; then
    log "正在重启 OpenClash..."
    "$INIT_SCRIPT" restart || die "回滚后重启 OpenClash 失败"
  fi
  log "回滚完成"
}

main() {
  parse_args "$@"
  check_root

  case "$MODE" in
    check)
      cmd_check
      exit 0
      ;;
    rollback)
      cmd_rollback
      exit 0
      ;;
    after-upgrade)
      inject_go_env
      if restart_openclash_if_ready; then
        cmd_check
      else
        log "已重新注入 Go 环境变量。导入/启用订阅配置后即可生效。"
      fi
      exit 0
      ;;
    core-only)
      check_arch
      check_overlay_space
      check_clock
      check_github_connectivity
      download_remote_assets
      swap_core
      if restart_openclash_if_ready; then
        cmd_check
      else
        log "官方无 UPX 内核已就绪。"
      fi
      exit 0
      ;;
    apply)
      check_arch
      check_overlay_space
      check_clock
      check_github_connectivity
      if [ "$SKIP_INSTALL" = "0" ] && ! is_pkg_installed "luci-app-openclash"; then
        NEED_INSTALL="1"
      fi
      download_remote_assets
      install_openclash_and_deps
      install_mrs_and_overwrite
      configure_uci
      swap_core
      inject_go_env
      if restart_openclash_if_ready; then
        cmd_check
      else
        printf '\n=== 全部安装与优化已完成（等待导入订阅）===\n'
        printf '1. 打开路由器 OpenClash 网页端 ->「配置订阅」或「配置管理」，导入/上传你的订阅配置\n'
        printf '2. 点击页面底部「应用配置」启动 OpenClash\n'
        printf '3. 运行 sh %s --check 查看内存优化结果，并测试 DNS / WebRTC 防泄漏\n' "$0"
      fi
      exit 0
      ;;
  esac
}

main "$@"
