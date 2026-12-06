#!/bin/sh
# MaoFan Web UI detached online upgrader
# Fetches GitHub Release assets of the fork with mandatory SHA-256 verification.
# Trusted checksums come from the GitHub release API JSON (per-asset "digest"),
# fetched directly from api.github.com over HTTPS, never through a mirror; only
# if it lacks a digest do we fall back to SHA256SUMS.txt fetched directly from
# github.com. Payload assets (.ipk / stun) try github.com first and fall back to
# the ghfast.top / gh-proxy.com mirrors; --mirror only puts the mirrors first.
# Every downloaded file must match a trusted checksum before it is used.
set -eu
trap '' HUP

REPO="cheneyveron/luci-theme-maofan"
API_BASE="https://api.github.com/repos/${REPO}/releases"
MIRRORS="https://ghfast.top/ https://gh-proxy.com/"
DEFAULT_REL="r1"
MANIFEST_FILE="/etc/maofan/installed-files.list"
LOCK_DIR="/tmp/maofan-upgrade.lock"
STATE_FILE="/tmp/maofan-upgrade.json"
STATE_TMP="/tmp/maofan-upgrade.json.new"
LOG_FILE="/tmp/maofan-upgrade.log"

USE_MIRROR=0
REQ_VER=""
TMP_DIR=""
TARGET_VER=""

while [ "$#" -gt 0 ]; do
	case "$1" in
		--mirror)
			USE_MIRROR=1
			shift
			;;
		--direct)
			USE_MIRROR=0
			shift
			;;
		--target)
			[ "$#" -ge 2 ] || exit 2
			REQ_VER="$2"
			shift 2
			;;
		*)
			shift
			;;
	esac
done

json_esc() {
	printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\r\n\t' '   '
}

log_line() {
	ts="$(date '+%H:%M:%S' 2>/dev/null || echo '--:--:--')"
	printf '[%s] %s\n' "$ts" "$*" >> "$LOG_FILE"
}

write_state() {
	st="$1"
	step="$2"
	pct="$3"
	msg="$4"
	ver="${5:-$TARGET_VER}"
	now_s="$(date +%s 2>/dev/null || echo 0)"
	esc_msg="$(json_esc "$msg")"
	esc_ver="$(json_esc "$ver")"
	printf '{"state":"%s","step":%s,"total":5,"percent":%s,"version":"%s","message":"%s","pid":%s,"updated":%s}\n' \
		"$st" "$step" "$pct" "$esc_ver" "$esc_msg" "$$" "$now_s" > "$STATE_TMP"
	mv -f "$STATE_TMP" "$STATE_FILE"
}

fail() {
	msg="$*"
	log_line "错误：${msg}"
	write_state "error" 0 0 "$msg" "$TARGET_VER"
	exit 1
}

cleanup() {
	[ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR"
	if [ -f "${LOCK_DIR}/pid" ] && [ "$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)" = "$$" ]; then
		rm -rf "$LOCK_DIR"
	fi
}
trap cleanup EXIT INT TERM

# Atomic lock with stale-PID recovery
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
	old_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
	if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
		exit 0
	fi
	rm -rf "$LOCK_DIR"
	mkdir "$LOCK_DIR" 2>/dev/null || exit 0
fi
printf '%s\n' "$$" > "${LOCK_DIR}/pid"

: > "$LOG_FILE"
log_line "开始 MaoFan 在线升级（PID $$）"
write_state "running" 1 10 "正在检查运行环境与磁盘空间…" ""

# Step 1: Environment & disk space checks
FETCH_TOOL=""
if command -v curl >/dev/null 2>&1; then
	FETCH_TOOL="curl"
elif command -v uclient-fetch >/dev/null 2>&1; then
	FETCH_TOOL="uclient-fetch"
elif command -v wget >/dev/null 2>&1; then
	FETCH_TOOL="wget"
fi
[ -n "$FETCH_TOOL" ] || fail "系统缺少 curl / uclient-fetch / wget，无法下载更新包"

avail_kb="$(df -k /overlay 2>/dev/null | awk 'NR==2 {print $4}')"
[ -n "$avail_kb" ] || avail_kb="$(df -k / 2>/dev/null | awk 'NR==2 {print $4}')"
if [ -n "$avail_kb" ] && [ "$avail_kb" -lt 400 ] 2>/dev/null; then
	fail "路由器闪存剩余空间不足（当前 ${avail_kb} KB，至少需要 400 KB）"
fi

tmp_kb="$(df -k /tmp 2>/dev/null | awk 'NR==2 {print $4}')"
if [ -n "$tmp_kb" ] && [ "$tmp_kb" -lt 1024 ] 2>/dev/null; then
	fail "/tmp 临时空间不足（当前 ${tmp_kb} KB，至少需要 1024 KB）"
fi

if command -v opkg >/dev/null 2>&1; then
	PKG_MGR="opkg"
elif command -v apk >/dev/null 2>&1; then
	PKG_MGR="apk"
else
	PKG_MGR="unpack"
fi
log_line "环境检查通过（包管理器：${PKG_MGR}，下载工具：${FETCH_TOOL}，镜像优先：${USE_MIRROR}）"

fetch_to_file() {
	url="$1"
	dest="$2"
	timeout="${3:-25}"
	case "$FETCH_TOOL" in
		curl)
			curl -fsSL --connect-timeout 8 --max-time "$timeout" -o "$dest" "$url" >/dev/null 2>&1
			;;
		uclient-fetch)
			uclient-fetch -q -T "$timeout" -O "$dest" "$url" >/dev/null 2>&1
			;;
		wget)
			wget -q -T "$timeout" -O "$dest" "$url" >/dev/null 2>&1
			;;
		*)
			return 1
			;;
	esac
}

# GitHub release API JSON helpers. JSON is parsed by ucode (a package
# dependency), never by sed. api_sums emits "<sha256>  <name>" only for assets
# whose digest matches ^sha256:[0-9a-f]{64}$ and whose name is a plain filename.
api_tag() {
	command -v ucode >/dev/null 2>&1 || return 0
	ucode -l fs -e 'let d; try { d = json(fs.stdin.read("all") ?? ""); } catch (e) { d = null; }
if (type(d?.tag_name) == "string") print(d.tag_name, "\n");' < "$1" 2>/dev/null || true
}

api_sums() {
	command -v ucode >/dev/null 2>&1 || return 0
	ucode -l fs -e 'let d; try { d = json(fs.stdin.read("all") ?? ""); } catch (e) { d = null; }
for (let a in (type(d?.assets) == "array" ? d.assets : [])) {
	let m = match(type(a?.digest) == "string" ? a.digest : "", /^sha256:([0-9a-f]{64})$/);
	if (m && type(a.name) == "string" && match(a.name, /^[A-Za-z0-9._+-]+$/))
		print(m[1], "  ", a.name, "\n");
}' < "$1" 2>/dev/null || true
}

TMP_DIR="$(mktemp -d /tmp/maofan-upgrade-work.XXXXXX)"
RELEASE_JSON="$TMP_DIR/release.json"
API_SUMS="$TMP_DIR/api.sums"
FILE_SUMS="$TMP_DIR/SHA256SUMS.txt"

# Step 2: Resolve version via the release API (direct api.github.com, HTTPS).
# The same JSON is the trusted checksum source, so only one request is made.
write_state "running" 2 22 "正在检测官方最新版本…" ""
if [ -n "$REQ_VER" ]; then
	clean_req="$(printf '%s' "$REQ_VER" | sed 's/^[vV]//')"
	if printf '%s' "$clean_req" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
		TARGET_VER="$clean_req"
	else
		fail "目标版本号格式无效"
	fi
	fetch_to_file "${API_BASE}/tags/v${TARGET_VER}" "$RELEASE_JSON" 20 || rm -f "$RELEASE_JSON"
else
	fetch_to_file "${API_BASE}/latest" "$RELEASE_JSON" 20 || rm -f "$RELEASE_JSON"
	if [ -s "$RELEASE_JSON" ]; then
		TARGET_VER="$(api_tag "$RELEASE_JSON" | head -n 1 | sed 's/^[vV]//')"
	fi
fi

if ! printf '%s' "$TARGET_VER" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
	fail "无法获取官方最新版本号，请检查路由器外网连接"
fi

: > "$API_SUMS"
[ -s "$RELEASE_JSON" ] && api_sums "$RELEASE_JSON" > "$API_SUMS"

PKG_VER="${TARGET_VER}-${DEFAULT_REL}"
TAG_VER="v${TARGET_VER}"
PKG1="maofan-data_${PKG_VER}_all.ipk"
PKG2="luci-app-maofan_${PKG_VER}_all.ipk"
PKG3="luci-theme-maofan_${PKG_VER}_all.ipk"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG_VER}"

log_line "目标版本：${TAG_VER}（${PKG_VER}）"
write_state "running" 3 35 "正在下载 ${TAG_VER} 安装包与校验清单…" "$TARGET_VER"

# Fallback checksum list: direct github.com HTTPS only, never through a mirror.
# (uclient-fetch cannot follow github.com's release redirect; curl/wget can.)
download_sums() {
	rm -f "$FILE_SUMS"
	fetch_to_file "${BASE_URL}/SHA256SUMS.txt" "$FILE_SUMS" 30 && [ -s "$FILE_SUMS" ]
}

# Trusted "<sha256>  <name>" line for an exact filename: API digest first,
# then the directly fetched SHA256SUMS.txt (if any). Empty when unknown.
sum_line() {
	for src in "$API_SUMS" "$FILE_SUMS"; do
		[ -s "$src" ] || continue
		line="$(awk -v f="$1" 'NF == 2 && $2 == f && $1 ~ /^[0-9a-fA-F]+$/ && length($1) == 64 { print $1 "  " $2; exit }' "$src" || true)"
		if [ -n "$line" ]; then
			printf '%s\n' "$line"
			return 0
		fi
	done
	return 0
}

# Payload assets: github.com direct first, then mirrors (mirrors first when
# opted in, or once a direct download has failed, to avoid repeated timeouts).
# Safe because every file is verified against trusted checksums.
DIRECT_FAILED=0
download_asset() {
	fname="$1"
	dest="$TMP_DIR/$fname"
	raw_url="${BASE_URL}/${fname}"
	if [ "$USE_MIRROR" -eq 1 ] || [ "$DIRECT_FAILED" -eq 1 ]; then
		sources="$MIRRORS direct"
	else
		sources="direct $MIRRORS"
	fi
	for m in $sources; do
		if [ "$m" = "direct" ]; then
			try_url="$raw_url"
		else
			try_url="${m}${raw_url}"
		fi
		rm -f "$dest"
		if fetch_to_file "$try_url" "$dest" 30 && [ -s "$dest" ]; then
			if [ "$m" = "direct" ]; then
				log_line "已从 GitHub 直连下载 ${fname}"
			else
				log_line "已通过加速镜像 ${m} 下载 ${fname}"
			fi
			return 0
		fi
		[ "$m" = "direct" ] && DIRECT_FAILED=1
	done
	return 1
}

detect_stun_arch() {
	m="$(uname -m 2>/dev/null || true)"
	darch="$(sed -n "s/^DISTRIB_ARCH=['\"]*\\([^'\"]*\\)['\"]*/\\1/p" /etc/openwrt_release 2>/dev/null | head -n 1 || true)"
	case "$m" in
		aarch64|arm64) echo "linux-arm64" ;;
		x86_64|amd64)  echo "linux-amd64" ;;
		i386|i686)     echo "linux-386" ;;
		armv7*|armv6*) echo "linux-armv7" ;;
		riscv64)       echo "linux-riscv64" ;;
		mips*)
			case "$darch" in
				mipsel*) echo "linux-mipsel" ;;
				mips_*)  echo "linux-mips" ;;
				*)
					ei="$(dd if=/bin/sh bs=1 skip=5 count=1 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n' || true)"
					if [ "$ei" = "01" ]; then echo "linux-mipsel"; else echo "linux-mips"; fi
					;;
			esac
			;;
		*) echo "" ;;
	esac
}

command -v sha256sum >/dev/null 2>&1 || fail "系统缺少 sha256sum，无法校验安装包，已中止升级"

STUN_ARCH="$(detect_stun_arch)"
STUN_ASSET=""
STUN_DOWNLOADED=0
[ -n "$STUN_ARCH" ] && STUN_ASSET="maofan-stun-${STUN_ARCH}"

# Resolve trusted checksums before downloading anything
api_count="$(grep -c . "$API_SUMS" 2>/dev/null || true)"
log_line "GitHub API（api.github.com 直连）提供 ${api_count:-0} 条 SHA-256 摘要"
need_sums=0
for f in "$PKG1" "$PKG2" "$PKG3" $STUN_ASSET; do
	[ -n "$(sum_line "$f")" ] || need_sums=1
done
if [ "$need_sums" -eq 1 ]; then
	log_line "GitHub API 摘要不完整，改为直连 GitHub 下载 SHA256SUMS.txt…"
	download_sums || log_line "提示：无法直连 GitHub 下载 SHA256SUMS.txt"
fi
for f in "$PKG1" "$PKG2" "$PKG3"; do
	[ -n "$(sum_line "$f")" ] || fail "无法从 GitHub API 或 SHA256SUMS.txt 获取 ${f} 的校验值（校验来源不经过加速镜像），已中止升级"
done

for f in "$PKG1" "$PKG2" "$PKG3"; do
	log_line "下载 ${f}…"
	download_asset "$f" || fail "下载 ${f} 失败（已尝试 GitHub 直连与加速镜像），请检查网络后重试"
done

if [ -n "$STUN_ASSET" ] && [ -z "$(sum_line "$STUN_ASSET")" ]; then
	log_line "提示：缺少 ${STUN_ASSET} 校验值，跳过下载并保留现有 STUN 工具"
elif [ -n "$STUN_ASSET" ]; then
	log_line "下载 ${STUN_ASSET}…"
	if download_asset "$STUN_ASSET"; then
		STUN_DOWNLOADED=1
	else
		log_line "提示：${STUN_ASSET} 下载失败，保留现有 STUN 工具"
	fi
fi

# Step 4: Mandatory SHA-256 & archive integrity verification
write_state "running" 4 62 "正在校验安装包 SHA-256 完整性…" "$TARGET_VER"
: > "$TMP_DIR/verify.sums"
verify_list="$PKG1 $PKG2 $PKG3"
[ "$STUN_DOWNLOADED" -eq 1 ] && verify_list="$verify_list $STUN_ASSET"
for f in $verify_list; do
	line="$(sum_line "$f")"
	[ -n "$line" ] || fail "GitHub API 与 SHA256SUMS.txt 中均缺少 ${f} 校验记录，已中止升级"
	printf '%s\n' "$line" >> "$TMP_DIR/verify.sums"
done
(cd "$TMP_DIR" && sha256sum -c verify.sums >> "$LOG_FILE" 2>&1) || fail "安装包 SHA-256 校验失败，已拒绝覆盖系统文件"
log_line "SHA-256 完整性校验通过"

# Step 5: Install packages cleanly (preserve /etc/config/maofan and active theme)
write_state "running" 5 80 "正在安装 ${TAG_VER} 三件套并刷新缓存…" "$TARGET_VER"

install_via_unpack() {
	log_line "以兼容解包模式安装三件套（${PKG_MGR}）…"
	mkdir -p /etc/maofan "$TMP_DIR/unpack"
	had_cfg=0
	[ -f /etc/config/maofan ] && had_cfg=1
	[ "$had_cfg" -eq 1 ] && cp -p /etc/config/maofan "$TMP_DIR/maofan.cfg.bak"

	: > "$TMP_DIR/manifest.raw"
	for pkgfile in "$PKG1" "$PKG2" "$PKG3"; do
		pdir="$TMP_DIR/unpack/${pkgfile%.ipk}"
		mkdir -p "$pdir"
		tar -xzf "$TMP_DIR/$pkgfile" -C "$pdir" || fail "解包 ${pkgfile} 失败"
		[ -f "$pdir/data.tar.gz" ] || fail "${pkgfile} 缺少 data.tar.gz"
		tar -tzf "$pdir/data.tar.gz" | sed -n 's:^\./:/:p' >> "$TMP_DIR/manifest.raw" || true
		tar -xzf "$pdir/data.tar.gz" -C / || fail "释放 ${pkgfile} 失败"
	done

	if [ "$had_cfg" -eq 1 ]; then
		mv -f "$TMP_DIR/maofan.cfg.bak" /etc/config/maofan
	fi

	: > "$TMP_DIR/manifest.new"
	while IFS= read -r fpath; do
		[ -n "$fpath" ] || continue
		if [ -f "$fpath" ] || [ -L "$fpath" ]; then
			printf '%s\n' "$fpath" >> "$TMP_DIR/manifest.new"
		fi
	done < "$TMP_DIR/manifest.raw"
	sort -u "$TMP_DIR/manifest.new" > "$MANIFEST_FILE"

	[ -x /etc/uci-defaults/30-luci-theme-maofan ] && /etc/uci-defaults/30-luci-theme-maofan >/dev/null 2>&1 || true
	[ -f /lib/apk/db/installed ] && touch /lib/apk/db/installed 2>/dev/null || true
	[ -f /usr/lib/opkg/status ] && touch /usr/lib/opkg/status 2>/dev/null || true
}

if [ "$PKG_MGR" = "opkg" ]; then
	log_line "正在通过 opkg 安装更新包…"
	if opkg install "$TMP_DIR/$PKG1" "$TMP_DIR/$PKG2" "$TMP_DIR/$PKG3" >> "$LOG_FILE" 2>&1; then
		log_line "opkg 安装完成"
	elif opkg install --nodeps "$TMP_DIR/$PKG1" "$TMP_DIR/$PKG2" "$TMP_DIR/$PKG3" >> "$LOG_FILE" 2>&1; then
		log_line "opkg --nodeps 安装完成"
	else
		log_line "opkg 安装受限，自动切换通用兼容解包模式…"
		install_via_unpack
	fi
else
	install_via_unpack
fi

# Update maofan-stun binary (checksum already verified above; only now is it executed)
if [ "$STUN_DOWNLOADED" -eq 1 ]; then
	chmod 0755 "$TMP_DIR/$STUN_ASSET" 2>/dev/null || true
	if "$TMP_DIR/$STUN_ASSET" -V >/dev/null 2>&1; then
		mkdir -p /usr/libexec
		cp -f "$TMP_DIR/$STUN_ASSET" /usr/libexec/maofan-stun.new
		chmod 0755 /usr/libexec/maofan-stun.new
		mv -f /usr/libexec/maofan-stun.new /usr/libexec/maofan-stun
		log_line "已更新内置 STUN 工具（${STUN_ARCH}）"
	fi
fi

# Clear LuCI caches and refresh static asset bust timestamp
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache /tmp/maofan-nat.json
[ -f /usr/lib/opkg/status ] && touch /usr/lib/opkg/status 2>/dev/null || true
[ -f /lib/apk/db/installed ] && touch /lib/apk/db/installed 2>/dev/null || true

log_line "MaoFan ${TAG_VER} 升级完成！正在后台重载服务…"
write_state "done" 5 100 "已成功升级到 ${TAG_VER}，即将自动刷新页面" "$TARGET_VER"

# Delay service reload slightly so the browser receives state=done cleanly first
(
	trap '' HUP
	sleep 2
	[ -x /etc/init.d/maofan-collector ] && /etc/init.d/maofan-collector restart >/dev/null 2>&1 || true
	[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1 || true
) </dev/null >/dev/null 2>&1 &

exit 0
