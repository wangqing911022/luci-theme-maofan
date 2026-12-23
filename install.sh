#!/bin/sh
# MaoFan（猫点饭）OpenWrt / ImmortalWrt 一键安装、升级与卸载脚本
# 兼容 OpenWrt / ImmortalWrt / iStoreOS 23.05 / 24.10 (opkg) 及 25.12+ (apk)
# 项目主页：https://github.com/huladabang/luci-theme-maofan

set -eu

REPO="wangqing911022/luci-theme-maofan"
DEFAULT_VER="1.3.5"
DEFAULT_REL="r1"
META_URL="https://raw.githubusercontent.com/wangqing911022/luci-theme-maofan/main/latest.json"
API_URL="https://api.github.com/repos/${REPO}/releases/latest"
MANIFEST_FILE="/etc/maofan/installed-files.list"

ACTION="install"
REQ_VER=""
CUSTOM_MIRROR="${MIRROR:-}"
AUTO_ENABLE=1
TMP_DIR=""

log()  { printf '[MaoFan] %s\n' "$*"; }
warn() { printf '[MaoFan] 注意：%s\n' "$*" >&2; }
die()  { printf '[MaoFan] 错误：%s\n' "$*" >&2; exit 1; }

cleanup() {
	[ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ] && rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

usage() {
	cat <<'EOF'
MaoFan（猫点饭）OpenWrt 主题与仪表盘一键安装脚本

用法:
  sh install.sh [选项]

选项:
  --version <版本>   安装指定版本（例如 1.1.0，默认自动检测最新版）
  --mirror <前缀>    指定自定义 GitHub 下载镜像前缀（默认依次尝试 gh-proxy 镜像与 GitHub 直连）
  --no-enable        仅安装/升级，不自动切换当前 LuCI 主题
  --uninstall        卸载 MaoFan 三件套并恢复默认主题（不改动网络配置）
  -h, --help         显示帮助信息
EOF
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--version)
			[ "$#" -ge 2 ] || die "--version 缺少参数"
			REQ_VER="$2"
			shift 2
			;;
		--mirror)
			[ "$#" -ge 2 ] || die "--mirror 缺少参数"
			CUSTOM_MIRROR="$2"
			shift 2
			;;
		--no-enable)
			AUTO_ENABLE=0
			shift
			;;
		--uninstall)
			ACTION="uninstall"
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			die "未知参数：$1（使用 --help 查看用法）"
			;;
	esac
done

# 基础环境校验
[ "$(id -u)" -eq 0 ] || die "请使用 root 权限在 OpenWrt 路由器上运行此脚本"
[ -f /etc/openwrt_release ] || [ -d /usr/lib/lua/luci ] || [ -d /usr/share/ucode/luci ] || \
	die "未检测到 OpenWrt / ImmortalWrt 环境，请在路由器 SSH 中运行"

# 选择下载工具
FETCH_TOOL=""
if command -v curl >/dev/null 2>&1; then
	FETCH_TOOL="curl"
elif command -v uclient-fetch >/dev/null 2>&1; then
	FETCH_TOOL="uclient-fetch"
elif command -v wget >/dev/null 2>&1; then
	FETCH_TOOL="wget"
fi

fetch_to_file() {
	url="$1"
	dest="$2"
	timeout="${3:-15}"
	case "$FETCH_TOOL" in
		curl)
			curl -fsSL --connect-timeout 5 --max-time "$timeout" -o "$dest" "$url" >/dev/null 2>&1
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

fetch_text() {
	url="$1"
	timeout="${2:-8}"
	case "$FETCH_TOOL" in
		curl)
			curl -fsSL --connect-timeout 5 --max-time "$timeout" "$url" 2>/dev/null
			;;
		uclient-fetch)
			uclient-fetch -q -T "$timeout" -O - "$url" 2>/dev/null
			;;
		wget)
			wget -q -T "$timeout" -O - "$url" 2>/dev/null
			;;
		*)
			return 1
			;;
	esac
}

# 检测包管理器：优先识别真实包库（兼容 OpenWrt 23.05/24.10 opkg、25.12+/SNAPSHOT apk 以及双包管理器共存固件）
PKG_MGR=""
if command -v apk >/dev/null 2>&1 && [ -s /lib/apk/db/installed ]; then
	PKG_MGR="apk"
elif command -v opkg >/dev/null 2>&1 && [ -s /usr/lib/opkg/status ]; then
	PKG_MGR="opkg"
elif command -v apk >/dev/null 2>&1; then
	PKG_MGR="apk"
elif command -v opkg >/dev/null 2>&1; then
	PKG_MGR="opkg"
else
	PKG_MGR="unpack"
fi

# 一键卸载
do_uninstall() {
	log "开始卸载 MaoFan 主题与仪表盘..."
	if command -v uci >/dev/null 2>&1; then
		cur_theme="$(uci -q get luci.main.mediaurlbase || true)"
		if [ "$cur_theme" = "/luci-static/maofan" ]; then
			if [ -d /www/luci-static/argon ]; then
				uci set luci.main.mediaurlbase='/luci-static/argon'
				log "已将主题切回 Argon"
			else
				uci set luci.main.mediaurlbase='/luci-static/bootstrap'
				log "已将主题切回 Bootstrap"
			fi
		fi
		uci -q delete luci.themes.Maofan || true
		uci commit luci >/dev/null 2>&1 || true
	fi

	[ -x /etc/init.d/maofan-collector ] && /etc/init.d/maofan-collector stop >/dev/null 2>&1 || true
	[ -x /etc/init.d/maofan-collector ] && /etc/init.d/maofan-collector disable >/dev/null 2>&1 || true

	if command -v opkg >/dev/null 2>&1; then
		opkg remove luci-theme-maofan luci-app-maofan maofan-data >/dev/null 2>&1 || true
	fi

	if [ -f "$MANIFEST_FILE" ]; then
		while IFS= read -r fpath; do
			[ -n "$fpath" ] || continue
			case "$fpath" in
				/etc/config/maofan) continue ;;
			esac
			rm -f "$fpath" 2>/dev/null || true
		done < "$MANIFEST_FILE"
		rm -f "$MANIFEST_FILE"
	fi

	rm -rf /usr/libexec/maofan-stun /tmp/maofan-history.json /tmp/maofan-history.json.new /tmp/maofan-nat.json /tmp/maofan-wallpapers.json /tmp/luci-indexcache* /tmp/luci-modulecache
	[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1 || true
	log "卸载完成（已保留 /etc/config/maofan 及全部网络配置）。"
	exit 0
}

[ "$ACTION" = "uninstall" ] && do_uninstall

[ -n "$FETCH_TOOL" ] || die "未找到 curl / uclient-fetch / wget，无法下载安装包"

# 严格检查 ucode LuCI 模板引擎（区分 OpenWrt 23.05+ 与旧版 21.02 / 22.03 Lua LuCI）
if [ ! -d /usr/share/ucode/luci/template ]; then
	die "当前固件使用的是旧版 Lua LuCI（未找到 /usr/share/ucode/luci/template），例如 OpenWrt 21.02 / 22.03 或部分原厂旧底座固件。MaoFan 仅支持基于 ucode LuCI 的 OpenWrt / ImmortalWrt 23.05 / 24.10 / 25.12+。"
fi

# 检查可用磁盘空间（至少保留 300 KB）
avail_kb="$(df -k /overlay 2>/dev/null | awk 'NR==2 {print $4}')"
if [ -z "$avail_kb" ]; then
	avail_kb="$(df -k / 2>/dev/null | awk 'NR==2 {print $4}')"
fi
if [ -n "$avail_kb" ] && [ "$avail_kb" -lt 300 ] 2>/dev/null; then
	die "路由器剩余存储空间不足（当前约 ${avail_kb} KB，至少需要 300 KB）"
fi

# 解析版本号
detect_latest_version() {
	raw="$(fetch_text "$META_URL" 5 || true)"
	ver="$(printf '%s' "$raw" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' | head -n 1)"
	if [ -n "$ver" ]; then
		printf '%s\n' "$ver"
		return 0
	fi
	raw="$(fetch_text "$API_URL" 6 || true)"
	ver="$(printf '%s' "$raw" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' | head -n 1)"
	if [ -n "$ver" ]; then
		printf '%s\n' "$ver"
		return 0
	fi
	printf '%s\n' "$DEFAULT_VER"
}

if [ -n "$REQ_VER" ]; then
	VERSION="$(printf '%s' "$REQ_VER" | sed 's/^[vV]//')"
else
	log "正在检测最新版本..."
	VERSION="$(detect_latest_version)"
fi

case "$VERSION" in
	*-r*)
		PKG_VER="$VERSION"
		TAG_VER="v$(printf '%s' "$VERSION" | sed 's/-r[0-9]*$//')"
		;;
	*)
		PKG_VER="${VERSION}-${DEFAULT_REL}"
		TAG_VER="v${VERSION}"
		;;
esac

log "准备安装 MaoFan ${PKG_VER}（包管理器：${PKG_MGR}，下载工具：${FETCH_TOOL}）"

TMP_DIR="$(mktemp -d /tmp/maofan-install.XXXXXX)"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG_VER}"
CDN_BASE="https://mao.fan/openwrt/theme/releases/${TAG_VER}"
PREFERRED_CHANNEL=""

channel_url() {
	ch="$1"
	fname="$2"
	case "$ch" in
		custom)
			m_prefix="$(printf '%s' "$CUSTOM_MIRROR" | sed 's:/*$::')"
			printf '%s/%s/%s' "$m_prefix" "$BASE_URL" "$fname"
			;;
		maofan)  printf '%s/%s' "$CDN_BASE" "$fname" ;;
		ghproxy) printf 'https://gh-proxy.com/%s/%s' "$BASE_URL" "$fname" ;;
		direct)  printf '%s/%s' "$BASE_URL" "$fname" ;;
		*)       return 1 ;;
	esac
}

channel_label() {
	case "$1" in
		custom)  printf '%s' "$CUSTOM_MIRROR" ;;
		maofan)  printf 'mao.fan CDN' ;;
		ghproxy) printf 'gh-proxy.com 镜像' ;;
		direct)  printf 'GitHub 官方直连' ;;
		*)       printf '%s' "$1" ;;
	esac
}

download_asset() {
	fname="$1"
	dest="$TMP_DIR/$fname"
	if [ -n "$CUSTOM_MIRROR" ]; then
		base_order="custom ghproxy direct"
	else
		base_order="ghproxy direct"
	fi
	order="$base_order"
	if [ -n "$PREFERRED_CHANNEL" ]; then
		order="$PREFERRED_CHANNEL $base_order"
	fi
	tried=""
	for ch in $order; do
		case " $tried " in
			*" $ch "*) continue ;;
		esac
		tried="$tried $ch"
		try_url="$(channel_url "$ch" "$fname")" || continue
		rm -f "$dest"
		if fetch_to_file "$try_url" "$dest" 15 && [ -s "$dest" ]; then
			if [ "$PREFERRED_CHANNEL" != "$ch" ]; then
				PREFERRED_CHANNEL="$ch"
				log "已连通下载源：$(channel_label "$ch")"
			fi
			return 0
		fi
	done
	return 1
}

PKG1="maofan-data_${PKG_VER}_all.ipk"
PKG2="luci-app-maofan_${PKG_VER}_all.ipk"
PKG3="luci-theme-maofan_${PKG_VER}_all.ipk"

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

STUN_ARCH="$(detect_stun_arch)"
STUN_ASSET=""
if [ -n "$STUN_ARCH" ]; then
	STUN_ASSET="maofan-stun-${STUN_ARCH}"
fi

for f in "$PKG1" "$PKG2" "$PKG3"; do
	log "正在下载 ${f}..."
	download_asset "$f" || die "下载 ${f} 失败，请检查网络或尝试设置自定义 MIRROR 前缀"
done

STUN_DOWNLOADED=0
if [ -n "$STUN_ASSET" ]; then
	log "正在下载内置 STUN 探测工具 ${STUN_ASSET}（约 60 KB，零依赖）..."
	if download_asset "$STUN_ASSET"; then
		STUN_DOWNLOADED=1
	else
		warn "下载 ${STUN_ASSET} 失败，将回退使用系统 ucode-mod-socket（如有）"
	fi
fi

# 可选 SHA256 完整性校验（仅校验当前已下载的文件）
if command -v sha256sum >/dev/null 2>&1 && download_asset "SHA256SUMS.txt"; then
	log "正在校验安装包 SHA256..."
	: > "$TMP_DIR/verify.sums"
	for f in "$PKG1" "$PKG2" "$PKG3"; do
		grep "  ${f}\$" "$TMP_DIR/SHA256SUMS.txt" >> "$TMP_DIR/verify.sums" || true
	done
	if [ "$STUN_DOWNLOADED" -eq 1 ]; then
		grep "  ${STUN_ASSET}\$" "$TMP_DIR/SHA256SUMS.txt" >> "$TMP_DIR/verify.sums" || true
	fi
	if [ -s "$TMP_DIR/verify.sums" ]; then
		(cd "$TMP_DIR" && sha256sum -c verify.sums >/dev/null 2>&1) || \
			die "安装包 SHA256 校验失败，已中止安装"
	fi
fi

# 通过真实运行能力检测核心依赖（仅需 LuCI 自带的 ucode + fs/ubus/uci + rpcd，零额外依赖）
MISSING_DEPS=""
check_runtime_deps() {
	MISSING_DEPS=""
	if ! command -v ucode >/dev/null 2>&1; then
		MISSING_DEPS="ucode ucode-mod-fs ucode-mod-ubus ucode-mod-uci"
	else
		ucode -e "require('fs')" >/dev/null 2>&1 || MISSING_DEPS="$MISSING_DEPS ucode-mod-fs"
		ucode -e "require('ubus')" >/dev/null 2>&1 || MISSING_DEPS="$MISSING_DEPS ucode-mod-ubus"
		ucode -e "require('uci')" >/dev/null 2>&1 || MISSING_DEPS="$MISSING_DEPS ucode-mod-uci"
	fi
	if ! command -v rpcd >/dev/null 2>&1 && [ ! -x /sbin/rpcd ] && [ ! -x /etc/init.d/rpcd ]; then
		MISSING_DEPS="$MISSING_DEPS rpcd"
	fi
	MISSING_DEPS="$(printf '%s' "$MISSING_DEPS" | sed 's/^ *//')"
}

ensure_deps() {
	check_runtime_deps

	# 如果系统残留了版本/符号不兼容的 ucode-mod-socket（常见于 SNAPSHOT 跨日期安装），自动清理
	if [ -f /usr/lib/ucode/socket.so ] && ! ucode -e "require('socket')" >/dev/null 2>&1; then
		warn "检测到不兼容的旧版 ucode-mod-socket 残包，正在自动清理..."
		if [ "$PKG_MGR" = "apk" ]; then
			apk del ucode-mod-socket >/dev/null 2>&1 || true
		elif [ "$PKG_MGR" = "opkg" ]; then
			opkg remove ucode-mod-socket >/dev/null 2>&1 || true
		fi
	fi

	[ -z "$MISSING_DEPS" ] && return 0

	case "$PKG_MGR" in
		opkg)
			opkg update >/dev/null 2>&1 || warn "opkg update 失败，尝试直接安装依赖"
			log "正在通过 opkg 安装缺失核心依赖：${MISSING_DEPS}..."
			# shellcheck disable=SC2086
			opkg install $MISSING_DEPS || die "必要依赖安装失败：${MISSING_DEPS}（请先检查软件源网络或手动安装）"
			;;
		apk)
			apk update >/dev/null 2>&1 || warn "apk update 失败，尝试直接安装依赖"
			log "正在通过 apk 安装缺失核心依赖：${MISSING_DEPS}..."
			# shellcheck disable=SC2086
			apk add $MISSING_DEPS || die "必要依赖安装失败：${MISSING_DEPS}（请先检查软件源网络或手动安装）"
			;;
		*)
			die "当前系统缺少必要运行组件：${MISSING_DEPS}，且未检测到可用包管理器"
			;;
	esac
}

install_stun_bin() {
	[ "$STUN_DOWNLOADED" -eq 1 ] || return 0
	chmod 0755 "$TMP_DIR/$STUN_ASSET" 2>/dev/null || return 0
	if "$TMP_DIR/$STUN_ASSET" -V >/dev/null 2>&1; then
		mkdir -p /usr/libexec
		cp -f "$TMP_DIR/$STUN_ASSET" /usr/libexec/maofan-stun.new
		chmod 0755 /usr/libexec/maofan-stun.new
		mv -f /usr/libexec/maofan-stun.new /usr/libexec/maofan-stun
		log "已安装内置零依赖 STUN 工具（/usr/libexec/maofan-stun，${STUN_ARCH}）"
	else
		warn "${STUN_ASSET} 与当前 CPU 架构不兼容，已跳过"
	fi
}

install_via_unpack() {
	log "正在以通用兼容模式解包安装三件套（${PKG_MGR}）..."
	mkdir -p /etc/maofan "$TMP_DIR/unpack"
	had_cfg=0
	[ -f /etc/config/maofan ] && had_cfg=1
	[ "$had_cfg" -eq 1 ] && cp -p /etc/config/maofan "$TMP_DIR/maofan.cfg.bak"

	: > "$TMP_DIR/manifest.raw"
	for pkgfile in "$PKG1" "$PKG2" "$PKG3"; do
		pdir="$TMP_DIR/unpack/${pkgfile%.ipk}"
		mkdir -p "$pdir"
		tar -xzf "$TMP_DIR/$pkgfile" -C "$pdir" || die "解包 ${pkgfile} 失败"
		[ -f "$pdir/data.tar.gz" ] || die "${pkgfile} 格式异常（缺少 data.tar.gz）"
		tar -tzf "$pdir/data.tar.gz" | sed -n 's:^\./:/:p' >> "$TMP_DIR/manifest.raw" || true
		tar -xzf "$pdir/data.tar.gz" -C / || die "释放 ${pkgfile} 文件失败"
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

	[ -x /etc/uci-defaults/30-luci-theme-maofan ] && /etc/uci-defaults/30-luci-theme-maofan || true
	[ -x /etc/init.d/maofan-collector ] && /etc/init.d/maofan-collector enable >/dev/null 2>&1 || true
	[ -x /etc/init.d/maofan-collector ] && /etc/init.d/maofan-collector restart >/dev/null 2>&1 || true
	# 刷新包数据库时间戳以触发 LuCI 自动更新前端静态资源 ?v= 缓存后缀
	[ -f /lib/apk/db/installed ] && touch /lib/apk/db/installed 2>/dev/null || true
	[ -f /usr/lib/opkg/status ] && touch /usr/lib/opkg/status 2>/dev/null || true
}

install_via_opkg() {
	log "正在通过 opkg 安装三件套..."
	# 注意：禁止使用 --force-reinstall，避免触发旧主题 postrm 重置主题配置
	if opkg install "$TMP_DIR/$PKG1" "$TMP_DIR/$PKG2" "$TMP_DIR/$PKG3"; then
		return 0
	fi
	warn "opkg 标准安装失败（可能是 SNAPSHOT/定制固件包数据库与系统内置组件不一致），由于已验证运行环境完整，尝试 --nodeps 安装..."
	if opkg install --nodeps "$TMP_DIR/$PKG1" "$TMP_DIR/$PKG2" "$TMP_DIR/$PKG3"; then
		return 0
	fi
	warn "opkg --nodeps 仍失败，自动回退为通用兼容解包模式..."
	install_via_unpack
}

ensure_deps
if [ "$PKG_MGR" = "opkg" ]; then
	install_via_opkg
else
	install_via_unpack
fi
install_stun_bin

# 清理 LuCI 缓存并重载 rpcd（若新注册的 ubus 接口未生效则自动 restart）
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
if [ -x /etc/init.d/rpcd ]; then
	/etc/init.d/rpcd reload >/dev/null 2>&1 || true
	if command -v ubus >/dev/null 2>&1 && ! ubus list maofan >/dev/null 2>&1; then
		/etc/init.d/rpcd restart >/dev/null 2>&1 || true
	fi
fi

# 默认启用 MaoFan 主题（保留老用户已有配置）
if [ "$AUTO_ENABLE" -eq 1 ] && command -v uci >/dev/null 2>&1; then
	uci set luci.themes.Maofan='/luci-static/maofan'
	uci set luci.main.mediaurlbase='/luci-static/maofan'
	uci commit luci
	log "已自动启用 MaoFan 主题"
fi

# 清理旧的 NAT 缓存，使升级后立即按最新逻辑重新探测
rm -f /tmp/maofan-nat.json

# 提示单设备流量统计引擎
if ! command -v nlbw >/dev/null 2>&1; then
	if [ -r /proc/net/nf_conntrack ]; then
		log "未检测到 nlbwmon，已自动启用内置 conntrack 轻量单设备流量统计（开箱即用，零额外依赖）"
	elif [ "$PKG_MGR" = "apk" ]; then
		warn "未检测到 nlbwmon 或 conntrack，单设备流量统计将不可用（可选执行：apk add nlbwmon luci-app-nlbwmon）"
	else
		warn "未检测到 nlbwmon 或 conntrack，单设备流量统计将不可用（可选执行：opkg install nlbwmon luci-app-nlbwmon）"
	fi
fi

lan_ip="$(uci -q get network.lan.ipaddr 2>/dev/null | awk '{print $1}' | cut -d/ -f1 || true)"
log "=============================================="
log "MaoFan ${PKG_VER} 安装完成！"
if [ -n "$lan_ip" ]; then
	log "请刷新或重新登录 LuCI：http://${lan_ip}/"
else
	log "请刷新或重新登录您的路由器 LuCI 管理后台"
fi
log "提示：首次升级若页面提示权限不足，退出重新登录即可生效。"
log "=============================================="
