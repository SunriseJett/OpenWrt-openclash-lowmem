#!/bin/sh
set -eu

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OPT_SCRIPT="$REPO_DIR/optimize.sh"
CONF_FILE="$REPO_DIR/overwrite/mrs-no-geo.conf"

TMP_TEST="$(mktemp -d "${TMPDIR:-/tmp}/oc-test.XXXXXX")"
cleanup() {
  rm -rf "$TMP_TEST"
}
trap cleanup EXIT INT TERM

fail() {
  printf '[FAIL] %s\n' "$*" >&2
  exit 1
}

pass() {
  printf '[PASS] %s\n' "$*"
}

# 1. Shell syntax checks
sh -n "$OPT_SCRIPT" || fail "sh -n failed"
if command -v bash >/dev/null 2>&1; then
  bash -n "$OPT_SCRIPT" || fail "bash -n failed"
fi
pass "Shell syntax check (sh -n / bash -n)"

# 2. POSIX / BusyBox ash lint (no bashisms, no sed -i, no smart quotes)
if grep -nE '(set -o pipefail|\[\[|echo -e|sed -i)' "$OPT_SCRIPT"; then
  fail "Found non-POSIX / BusyBox-unsafe construct in optimize.sh"
fi
python3 - "$OPT_SCRIPT" "$CONF_FILE" << 'PY'
import sys

bad_chars = ["\u2018", "\u2019", "\u201c", "\u201d"]
for path in sys.argv[1:]:
    with open(path, "r", encoding="utf-8") as f:
        data = f.read()
    for ch in bad_chars:
        if ch in data:
            raise SystemExit(f"Smart quote {repr(ch)} found in {path}")
PY
pass "POSIX / BusyBox ash compatibility & straight-quote check"

# 3. Verify embedded mrs-no-geo.conf matches overwrite/mrs-no-geo.conf verbatim
python3 - "$OPT_SCRIPT" "$CONF_FILE" << 'PY'
import sys

opt_path, conf_path = sys.argv[1], sys.argv[2]
with open(opt_path, "r", encoding="utf-8") as f:
    opt_text = f.read()
with open(conf_path, "r", encoding="utf-8") as f:
    conf_text = f.read()

start_marker = "# BEGIN_EMBEDDED_MRS_NO_GEO\n  cat << 'EOF'\n"
end_marker = "\nEOF\n# END_EMBEDDED_MRS_NO_GEO"
s = opt_text.find(start_marker)
e = opt_text.find(end_marker)
if s == -1 or e == -1:
    raise SystemExit("Embedded markers not found in optimize.sh")
embedded = opt_text[s + len(start_marker):e] + "\n"
if embedded != conf_text:
    raise SystemExit("Embedded mrs-no-geo content drifted from overwrite/mrs-no-geo.conf")
PY
pass "Embedded mrs-no-geo matches overwrite/mrs-no-geo.conf"

# 4. PII / personal leak scan across public repo
python3 - "$REPO_DIR" << 'PY'
import os, sys

repo = sys.argv[1]
forbidden = [
    "112.32.5.139",
    "144.34.224.21",
    "2607:8700",
    "2409:8a30",
    "GL-inet.yaml",
    "192.168.9.0",
    "192.168.10.0",
]
for root, dirs, files in os.walk(repo):
    dirs[:] = [d for d in dirs if d != ".git"]
    for fn in files:
        p = os.path.join(root, fn)
        if os.path.abspath(p) == os.path.abspath(os.path.join(repo, "tests", "test_optimize.sh")):
            continue
        with open(p, "r", encoding="utf-8", errors="ignore") as f:
            text = f.read()
        for pat in forbidden:
            if pat in text:
                raise SystemExit(f"Forbidden PII pattern '{pat}' found in {p}")
PY
pass "PII / secret leak scan"

# Build isolated sandbox for mocked execution tests
MOCK_BIN="$TMP_TEST/bin"
STATE_DIR="$TMP_TEST/state"
ROOTFS="$TMP_TEST/rootfs"
mkdir -p "$MOCK_BIN" "$STATE_DIR" "$ROOTFS/etc/openclash" "$ROOTFS/etc/init.d" "$ROOTFS/root" "$ROOTFS/proc/9999"

cat << 'EOF' > "$STATE_DIR/uci_state.json"
{
  "openclash": {
    "config": {
      ".type": "openclash",
      "enable": "0",
      "config_path": "/etc/openclash/config/MySub.yaml"
    },
    "dns_servers": [
      {"group": "nameserver", "type": "udp", "ip": "119.29.29.29", "enabled": "0"},
      {"group": "fallback", "type": "https", "ip": "dns.google/dns-query", "enabled": "1"},
      {"group": "fallback", "type": "https", "ip": "dns.cloudflare.com/dns-query", "enabled": "1"}
    ],
    "config_overwrite": [
      {"name": "default", "type": "http", "order": "1", "enable": "1"}
    ]
  }
}
EOF

printf 'dnsmasq 2.85-8\n' > "$STATE_DIR/installed_pkgs"
printf 'aarch64\n' > "$STATE_DIR/arch"
printf '200000\n' > "$STATE_DIR/avail_kb"

cat << 'EOF' > "$MOCK_BIN/uname"
#!/bin/sh
if [ "${1:-}" = "-m" ]; then
  cat "$MOCK_STATE_DIR/arch"
  exit 0
fi
/usr/bin/uname "$@"
EOF

cat << 'EOF' > "$MOCK_BIN/df"
#!/bin/sh
avail_kb="$(cat "$MOCK_STATE_DIR/avail_kb")"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'overlayfs:/overlay 350000 50000 %s 15%% /overlay\n' "$avail_kb"
EOF

cat << 'EOF' > "$MOCK_BIN/free"
#!/bin/sh
printf '              total        used        free      shared  buff/cache   available\n'
printf 'Mem:         492824      316448       72012        2628      104364      123260\n'
EOF

cat << 'EOF' > "$MOCK_BIN/pidof"
#!/bin/sh
if [ "${1:-}" = "clash" ] && [ -f "$MOCK_STATE_DIR/clash_running" ]; then
  printf '9999\n'
  exit 0
fi
exit 1
EOF

cat << 'EOF' > "$ROOTFS/proc/9999/status"
Name:	clash
VmRSS:	   45388 kB
RssAnon:	   11900 kB
RssFile:	   33488 kB
EOF
printf 'GOGC=25\0GOMEMLIMIT=32MiB\0' > "$ROOTFS/proc/9999/environ"

cat << 'EOF' > "$MOCK_BIN/uci"
#!/usr/bin/env python3
import json, os, re, sys

state_file = os.path.join(os.environ["MOCK_STATE_DIR"], "uci_state.json")
with open(state_file, "r", encoding="utf-8") as f:
    db = json.load(f)

args = sys.argv[1:]
quiet = False
if args and args[0] == "-q":
    quiet = True
    args = args[1:]

def save():
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(db, f, indent=2)

def resolve_path(spec):
    m = re.match(r'^([^.]+)\.([^.]+)(?:\.([^.]+))?$', spec)
    if not m:
        raise ValueError(f"Unsupported spec: {spec}")
    pkg, sec, opt = m.group(1), m.group(2), m.group(3)
    if pkg not in db:
        raise KeyError(pkg)
    ma = re.match(r'^@([A-Za-z0-9_]+)\[(\d+)\]$', sec)
    if ma:
        stype, idx = ma.group(1), int(ma.group(2))
        lst = db[pkg].get(stype, [])
        if idx < 0 or idx >= len(lst):
            raise KeyError(spec)
        return lst[idx], opt
    if sec not in db[pkg]:
        raise KeyError(spec)
    return db[pkg][sec], opt

cmd = args[0]
try:
    if cmd == "get":
        sec_obj, opt = resolve_path(args[1])
        if opt is None:
            print(sec_obj.get(".type", "section"))
        elif opt in sec_obj:
            v = sec_obj[opt]
            print(" ".join(v) if isinstance(v, list) else v)
        else:
            sys.exit(1)
    elif cmd == "set":
        spec, val = args[1].split("=", 1)
        sec_obj, opt = resolve_path(spec)
        sec_obj[opt] = val
        save()
    elif cmd == "add":
        pkg, stype = args[1], args[2]
        lst = db.setdefault(pkg, {}).setdefault(stype, [])
        idx = len(lst)
        lst.append({})
        save()
        print(f"@{stype}[{idx}]")
    elif cmd == "add_list":
        spec, val = args[1].split("=", 1)
        sec_obj, opt = resolve_path(spec)
        lst = sec_obj.setdefault(opt, [])
        if not isinstance(lst, list):
            lst = [lst]
        lst.append(val)
        sec_obj[opt] = lst
        save()
    elif cmd == "delete":
        sec_obj, opt = resolve_path(args[1])
        if opt in sec_obj:
            del sec_obj[opt]
            save()
        else:
            sys.exit(1)
    elif cmd == "commit":
        save()
    else:
        raise ValueError(f"Unknown uci cmd: {cmd}")
except KeyError:
    if not quiet:
        print("uci: Entry not found", file=sys.stderr)
    sys.exit(1)
EOF

cat << 'EOF' > "$MOCK_BIN/opkg"
#!/bin/sh
set -eu
STATE="$MOCK_STATE_DIR"
ROOTFS="$MOCK_ROOTFS"
LOG="$STATE/opkg.log"
printf '%s\n' "$*" >> "$LOG"

cmd="${1:-}"
shift || true

case "$cmd" in
  list-installed)
    cat "$STATE/installed_pkgs"
    ;;
  update)
    exit 0
    ;;
  download)
    pkg="$1"
    printf 'fake-ipk-%s\n' "$pkg" > "${pkg}_1.0.ipk"
    ;;
  remove)
    pkg="$1"
    grep -v "^${pkg} " "$STATE/installed_pkgs" > "$STATE/installed_pkgs.tmp" || true
    mv "$STATE/installed_pkgs.tmp" "$STATE/installed_pkgs"
    ;;
  install)
    target="$1"
    case "$target" in
      *luci-app-openclash.ipk)
        printf 'luci-app-openclash 0.48.020\n' >> "$STATE/installed_pkgs"
        mkdir -p "$ROOTFS/etc/openclash/core" "$ROOTFS/etc/init.d"
        cat << 'CORE' > "$ROOTFS/etc/openclash/core/clash_meta"
#!/bin/sh
# UPX! fake original packed core
if [ "${1:-}" = "-v" ]; then
  printf 'Mihomo Meta alpha-old UPX linux arm64\n'
  exit 0
fi
exit 0
CORE
        chmod 755 "$ROOTFS/etc/openclash/core/clash_meta"
        cat << 'INIT' > "$ROOTFS/etc/init.d/openclash"
#!/bin/sh
case "${1:-}" in
  restart)
    printf 'restarted\n' >> "$MOCK_STATE_DIR/init.log"
    : > "$MOCK_STATE_DIR/clash_running"
    ;;
esac
procd_open_instance() { :; }
procd_set_param() { :; }
procd_append_param() { :; }
start_mock() {
   procd_open_instance "openclash"
   procd_set_param env SAFE_PATHS=/usr/share/openclash:/etc/ssl
   procd_append_param env OIX_PARAMS="x"
}
INIT
        chmod 755 "$ROOTFS/etc/init.d/openclash"
        ;;
      *dnsmasq-full*.ipk|dnsmasq-full)
        printf 'dnsmasq-full 2.92-16\n' >> "$STATE/installed_pkgs"
        ;;
      *)
        printf '%s 1.0\n' "$target" >> "$STATE/installed_pkgs"
        ;;
    esac
    ;;
esac
EOF

cat << 'EOF' > "$MOCK_BIN/curl"
#!/bin/sh
set -eu
out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    --retry|--connect-timeout|--max-time)
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done

case "$url" in
  https://api.github.com)
    exit 0
    ;;
  https://api.github.com/repos/vernesong/OpenClash/releases/*)
    printf '{"tag_name":"v0.48.020","assets":[{"browser_download_url":"https://github.com/vernesong/OpenClash/releases/download/v0.48.020/luci-app-openclash_0.48.020_all.ipk"}]}\n' > "$out"
    ;;
  https://github.com/vernesong/OpenClash/releases/download/*.ipk)
    printf 'FAKE_OPENCLASH_IPK\n' > "$out"
    ;;
  https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/*.mrs)
    printf 'FAKE_MRS_%s\n' "$url" > "$out"
    ;;
  https://api.github.com/repos/MetaCubeX/mihomo/releases/*)
    printf '{"tag_name":"v1.19.35","assets":[{"browser_download_url":"https://github.com/MetaCubeX/mihomo/releases/download/v1.19.35/mihomo-linux-arm64-v1.19.35.gz"}]}\n' > "$out"
    ;;
  https://github.com/MetaCubeX/mihomo/releases/download/*/mihomo-linux-arm64-*.gz)
    cat "$MOCK_STATE_DIR/mock_mihomo.gz" > "$out"
    ;;
  *)
    printf 'Unexpected URL in mock curl: %s\n' "$url" >&2
    exit 1
    ;;
esac
EOF

cat << 'EOF' > "$TMP_TEST/mock_mihomo"
#!/bin/sh
if [ "${1:-}" = "-v" ]; then
  printf 'Mihomo Meta v1.19.35 linux arm64 with go1.26.12\n'
  exit 0
fi
if [ "${1:-}" = "-t" ]; then
  printf 'test is successful\n'
  exit 0
fi
exit 0
EOF
chmod 755 "$TMP_TEST/mock_mihomo"
gzip -c "$TMP_TEST/mock_mihomo" > "$STATE_DIR/mock_mihomo.gz"

chmod +x "$MOCK_BIN"/*

export PATH="$MOCK_BIN:$PATH"
export MOCK_STATE_DIR="$STATE_DIR"
export MOCK_ROOTFS="$ROOTFS"
export OPENCLASH_DIR="$ROOTFS/etc/openclash"
export INIT_SCRIPT="$ROOTFS/etc/init.d/openclash"
export DNSMASQ_INIT="$ROOTFS/etc/init.d/dnsmasq_nonexistent"
export BACKUP_DIR="$ROOTFS/root"
export TMP_DIR="$TMP_TEST/work"
export OVERLAY_CHECK_PATH="$ROOTFS/etc"
export ALLOW_NON_ROOT="1"
export TEST_FAST="1"
export PROC_ROOT="$ROOTFS/proc"

# Test 1: Non-aarch64 architecture rejected
printf 'x86_64\n' > "$STATE_DIR/arch"
if sh "$OPT_SCRIPT" --apply >/dev/null 2>&1; then
  fail "Test 1: x86_64 should have been rejected"
fi
printf 'aarch64\n' > "$STATE_DIR/arch"
pass "Test 1: Non-aarch64 rejection"

# Test 2: Low overlay space rejected
printf '40960\n' > "$STATE_DIR/avail_kb"
if sh "$OPT_SCRIPT" --apply >/dev/null 2>&1; then
  fail "Test 2: low overlay space should have been rejected"
fi
printf '200000\n' > "$STATE_DIR/avail_kb"
pass "Test 2: Low overlay space rejection"

# Test 3: Bare-metal full --apply with custom proxy group
sh "$OPT_SCRIPT" --apply --proxy-group MyProxy >/dev/null
python3 - "$STATE_DIR/opkg.log" "$ROOTFS" "$STATE_DIR/uci_state.json" << 'PY'
import json, os, sys

opkg_log = open(sys.argv[1], "r", encoding="utf-8").read().splitlines()
rootfs = sys.argv[2]
uci = json.load(open(sys.argv[3], "r", encoding="utf-8"))["openclash"]

dl_idx = next((i for i, l in enumerate(opkg_log) if l == "download dnsmasq-full"), -1)
rm_idx = next((i for i, l in enumerate(opkg_log) if l == "remove dnsmasq"), -1)
assert dl_idx != -1 and rm_idx != -1 and dl_idx < rm_idx, f"opkg order wrong: {opkg_log}"

for fn in ["private.mrs", "cn-ip.mrs", "oc-cn-domain.mrs"]:
    p = os.path.join(rootfs, "etc/openclash/rule_provider", fn)
    assert os.path.isfile(p) and os.path.getsize(p) > 0, f"missing {p}"

ow_file = os.path.join(rootfs, "etc/openclash/overwrite/mrs-no-geo")
ow_text = open(ow_file, "r", encoding="utf-8").read()
assert "    proxy: MyProxy\n" in ow_text, "proxy-group replacement failed"
assert "    proxy: PROXY\n" not in ow_text, "unreplaced PROXY remained"

cfg = uci["config"]
assert cfg["geodata_loader"] == "memconservative"
assert cfg["find_process_mode"] == "off"
assert cfg["geo_auto_update"] == "0"
assert cfg["geoip_auto_update"] == "0"
assert cfg["geosite_auto_update"] == "0"
assert cfg["geoasn_auto_update"] == "0"
assert cfg["store_fakeip"] == "0"
assert cfg["ipv6_enable"] == "1"
assert cfg["china_ip_route_domain_source"] == "mrs"

dns = uci["dns_servers"]
assert dns[0]["enabled"] == "1", "nameserver should be auto-enabled when none enabled"
assert all(d["enabled"] == "0" for d in dns if d["group"] == "fallback"), "fallback not disabled"

ow_list = uci["config_overwrite"]
assert ow_list[0]["name"] == "default" and ow_list[0]["enable"] == "0"
mrs_entries = [x for x in ow_list if x.get("name") == "mrs-no-geo"]
assert len(mrs_entries) == 1
assert mrs_entries[0]["enable"] == "1"
assert mrs_entries[0]["type"] == "file"
assert mrs_entries[0]["config"] == ["all"]

assert os.path.isfile(os.path.join(rootfs, "root/clash_meta.upx.bak"))
assert "UPX!" in open(os.path.join(rootfs, "root/clash_meta.upx.bak"), "r").read()
assert "v1.19.35" in open(os.path.join(rootfs, "etc/openclash/core/clash_meta"), "r").read()

init_text = open(os.path.join(rootfs, "etc/init.d/openclash"), "r").read()
assert init_text.count("procd_append_param env GOGC=25") == 1
assert init_text.count("procd_append_param env GOMEMLIMIT=32MiB") == 1
PY
sh -n "$INIT_SCRIPT" || fail "Patched init script failed sh -n"
pass "Test 3: Bare-metal --apply + dnsmasq-full pre-download + UCI + core swap + Go env"

# Test 4: Idempotent re-run with updated GOGC/GOMEMLIMIT preserves original UPX backup
sh "$OPT_SCRIPT" --apply --gogc 50 --gomemlimit 48MiB >/dev/null
python3 - "$ROOTFS" "$STATE_DIR/uci_state.json" << 'PY'
import json, os, sys
rootfs = sys.argv[1]
uci = json.load(open(sys.argv[2], "r", encoding="utf-8"))["openclash"]
ow_list = [x for x in uci["config_overwrite"] if x.get("name") == "mrs-no-geo"]
assert len(ow_list) == 1, "Duplicate mrs-no-geo overwrite section created"
assert "UPX!" in open(os.path.join(rootfs, "root/clash_meta.upx.bak"), "r").read(), "Original UPX backup was overwritten"
init_text = open(os.path.join(rootfs, "etc/init.d/openclash"), "r").read()
assert init_text.count("GOGC=50") == 1 and "GOGC=25" not in init_text
assert init_text.count("GOMEMLIMIT=48MiB") == 1 and "GOMEMLIMIT=32MiB" not in init_text
PY
pass "Test 4: Idempotent re-run & backup preservation"

# Test 5: --after-upgrade after simulated OpenClash plugin upgrade resets init script
cat << 'INIT' > "$INIT_SCRIPT"
#!/bin/sh
start_mock() {
   procd_open_instance "openclash"
   procd_set_param env SAFE_PATHS=/usr/share/openclash:/etc/ssl
   procd_append_param env OIX_PARAMS="new_upstream"
}
INIT
chmod 755 "$INIT_SCRIPT"
sh "$OPT_SCRIPT" --after-upgrade --gogc 25 --gomemlimit 32MiB >/dev/null
grep -q "OIX_PARAMS=\"new_upstream\"" "$BACKUP_DIR/openclash.init.bak" || fail "Test 5: backup not refreshed after upgrade"
grep -q "procd_append_param env GOGC=25" "$INIT_SCRIPT" || fail "Test 5: GOGC not restored"
grep -q "procd_append_param env GOMEMLIMIT=32MiB" "$INIT_SCRIPT" || fail "Test 5: GOMEMLIMIT not restored"
pass "Test 5: --after-upgrade restores Go env and refreshes init backup"

# Test 6: --core-only updates core cleanly
sh "$OPT_SCRIPT" --core-only >/dev/null
grep -q "v1.19.35" "$OPENCLASH_DIR/core/clash_meta" || fail "Test 6: core-only failed"
pass "Test 6: --core-only"

# Test 7: --check when config & running clash exist
mkdir -p "$ROOTFS/etc/openclash/config"
printf 'mixed-port: 7893\n' > "$ROOTFS/etc/openclash/config/MySub.yaml"
: > "$STATE_DIR/clash_running"
check_out="$(sh "$OPT_SCRIPT" --check)"
printf '%s\n' "$check_out" | grep -q "NO_UPX" || fail "Test 7: --check missing NO_UPX"
printf '%s\n' "$check_out" | grep -q "GOGC=25" || fail "Test 7: --check missing GOGC=25"
printf '%s\n' "$check_out" | grep -q "VmRSS:" || fail "Test 7: --check missing VmRSS"
pass "Test 7: --check"

# Test 8: --rollback restores original UPX core & init script
sh "$OPT_SCRIPT" --rollback >/dev/null
grep -q "UPX!" "$OPENCLASH_DIR/core/clash_meta" || fail "Test 8: original core not restored"
! grep -q "GOGC=" "$INIT_SCRIPT" || fail "Test 8: init script not restored"
pass "Test 8: --rollback"

printf '\nALL TESTS PASSED\n'
