#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$PWD"

# 消除预编译宿主机 OpenSSL 硬编码路径 (/mnt/disk/openwrt-25.12/.../openssl.cnf) 告警
if [ -z "${OPENSSL_CONF:-}" ] && [ -f /etc/ssl/openssl.cnf ]; then
  export OPENSSL_CONF=/etc/ssl/openssl.cnf
fi

# SDK 版本线：25.12-snapshot（apk）或 24.10-release（ipk）
SDK_LINE="${SDK_LINE:-25.12-snapshot}"
SDK_RELEASE="${SDK_RELEASE:-24.10.3}"

case "$SDK_LINE" in
  24.10*)
    IB_RELEASE="$SDK_RELEASE"
    ;;
  *)
    IB_RELEASE="25.12-SNAPSHOT"
    ;;
esac

VERSION="${VERSION:-$IB_RELEASE}"
TARGET="${TARGET:-x86/64}"
PROFILE="${PROFILE:-generic}"
IMAGEBUILDER_URL="${IMAGEBUILDER_URL:-https://downloads.immortalwrt.org/releases/$IB_RELEASE/targets/x86/64/immortalwrt-imagebuilder-$IB_RELEASE-x86-64.Linux-x86_64.tar.zst}"
EXTRA_IMAGE_NAME="${EXTRA_IMAGE_NAME:-daede}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"
PREFLIGHT="${PREFLIGHT:-1}"
KERNEL_PARTSIZE="${KERNEL_PARTSIZE:-128}"
ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-1024}"
INSTALL_DAEDE="${INSTALL_DAEDE:-0}"
DAEDE_REPO="${DAEDE_REPO:-kenzok8/openwrt-daede}"
DAEDE_RELEASE_TAG="${DAEDE_RELEASE_TAG:-latest}"
DAEDE_ARCH="${DAEDE_ARCH:-x86_64}"
DAEDE_PKG_URL="${DAEDE_PKG_URL:-${DAEDE_APK_URL:-}}"
DISABLED_SERVICES="${DISABLED_SERVICES:-}"
ENABLE_BUILD_SHIMS="${ENABLE_BUILD_SHIMS:-1}"

# 参数合法性校验（x86 内核分区最小允许 16 MB，根分区最小允许 128 MB）
if ! [[ "$KERNEL_PARTSIZE" =~ ^[0-9]+$ ]] || [ "$KERNEL_PARTSIZE" -lt 16 ]; then
  echo "ERROR: KERNEL_PARTSIZE must be an integer >= 16 (got: '$KERNEL_PARTSIZE')" >&2
  exit 1
fi

if ! [[ "$ROOTFS_PARTSIZE" =~ ^[0-9]+$ ]] || [ "$ROOTFS_PARTSIZE" -lt 128 ]; then
  echo "ERROR: ROOTFS_PARTSIZE must be an integer >= 128 (got: '$ROOTFS_PARTSIZE')" >&2
  exit 1
fi

is_truthy() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

# 安全写入或更新 ImageBuilder 的 .config 选项
set_config_val() {
  local key="$1"
  local val="$2"
  local cfg="${3:-.config}"

  if grep -qE "^(${key}=|# ${key} is not set)" "$cfg"; then
    sed -i -E "s/^(${key}=.*|# ${key} is not set)\$/${key}=${val}/" "$cfg"
  else
    printf '%s=%s\n' "$key" "$val" >> "$cfg"
  fi
}

# 宿主机临时伪装垫片状态追踪与自动清理（确保任何退出路径都不会污染宿主机）
CREATED_HOST_FILES=()
CREATED_HOST_DIRS=()
HOST_SUDO=""

cleanup_build_shims() {
  local idx
  if [ "${#CREATED_HOST_FILES[@]}" -gt 0 ]; then
    for (( idx=${#CREATED_HOST_FILES[@]}-1; idx>=0; idx-- )); do
      ${HOST_SUDO:+$HOST_SUDO }rm -f "${CREATED_HOST_FILES[$idx]}" 2>/dev/null || true
    done
  fi
  if [ "${#CREATED_HOST_DIRS[@]}" -gt 0 ]; then
    for (( idx=${#CREATED_HOST_DIRS[@]}-1; idx>=0; idx-- )); do
      ${HOST_SUDO:+$HOST_SUDO }rmdir "${CREATED_HOST_DIRS[$idx]}" 2>/dev/null || true
    done
  fi
}
trap cleanup_build_shims EXIT

# 通用宿主机工具透明包装器：精确过滤指定无害告警，完整保留 stdout、真实 stderr 与退出码
wrap_host_tool_filter() {
  local target_bin="$1"
  local real_bin="$2"
  local filter_regex="$3"

  cat > "$target_bin" <<WRAPEOF
#!/usr/bin/env bash
set -u
REAL_BIN=$(printf '%q' "$real_bin")
FILTER_REGEX=$(printf '%q' "$filter_regex")
err_file="\$(mktemp)"
trap 'rm -f "\$err_file"' EXIT
"\$REAL_BIN" "\$@" 2>"\$err_file"
rc=\$?
if [ -s "\$err_file" ]; then
  grep -Ev "\$FILTER_REGEX" "\$err_file" >&2 || true
fi
exit "\$rc"
WRAPEOF
  chmod +x "$target_bin"
}

setup_build_shims() {
  if ! is_truthy "$ENABLE_BUILD_SHIMS"; then
    return
  fi

  local ib_dir="$1"
  local host_bin="$ib_dir/staging_dir/host/bin"
  local shim_bin="$WORK_DIR/shims/bin"
  mkdir -p "$shim_bin"

  # 伪装 1：离线构建阶段提供哑 uci 垫片（仅存在于宿主机构建环境，绝不进入固件）
  # 消除 homeproxy / unblockneteasemusic / vlmcsd 在 init.d 顶层直接调用 uci 触发的 command not found
  cat > "$shim_bin/uci" <<'SHIMEOF'
#!/usr/bin/env bash
# Offline ImageBuilder host shim for third-party init.d scripts
exit 0
SHIMEOF
  chmod +x "$shim_bin/uci"
  export PATH="$PATH:$shim_bin"
  if [ -d "$host_bin" ] && [ ! -e "$host_bin/uci" ]; then
    ln -sf "$shim_bin/uci" "$host_bin/uci"
  fi

  # 伪装 2：在宿主机临时创建 OpenClash 硬编码的绝对路径空壳文件，退出时通过 trap 自动清理
  # 说明：rc.common 在加载 init.d 前已加载 ${IPKG_INSTROOT}/lib/functions.sh，
  #       空壳文件仅满足硬编码的 `. /lib/functions.sh` 等语句，不会覆盖已有函数，也不进入固件。
  if [ "$(id -u)" -eq 0 ]; then
    HOST_SUDO=""
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    HOST_SUDO="sudo -n"
  else
    HOST_SUDO="__UNAVAILABLE__"
  fi

  if [ "$HOST_SUDO" != "__UNAVAILABLE__" ]; then
    if [ ! -e /usr/share/openclash ]; then
      ${HOST_SUDO:+$HOST_SUDO }mkdir -p /usr/share/openclash
      CREATED_HOST_DIRS+=("/usr/share/openclash")
    fi

    local stub_file
    for stub_file in \
      /lib/functions.sh \
      /usr/share/openclash/log.sh \
      /usr/share/openclash/openclash_etag.sh; do
      if [ ! -e "$stub_file" ]; then
        printf '# Temporary ImageBuilder offline shim (auto-removed on exit)\n' \
          | ${HOST_SUDO:+$HOST_SUDO }tee "$stub_file" >/dev/null
        CREATED_HOST_FILES+=("$stub_file")
      fi
    done
  else
    echo "Notice: non-root environment without passwordless sudo; skipping host-path shims for OpenClash."
  fi

  # 伪装 3：过滤 grub-bios-setup 的无害 <1 MiB BIOS Boot 分区警告（不改动分区表与引导镜像）
  local grub_bin="$host_bin/grub-bios-setup"
  if [ -x "$grub_bin" ] && [ ! -e "${grub_bin}.real" ]; then
    mv "$grub_bin" "${grub_bin}.real"
    wrap_host_tool_filter "$grub_bin" "${grub_bin}.real" \
      'Your BIOS Boot Partition is under 1 MiB, please increase its size'
  fi

  # 伪装 4：过滤 mkfs.fat 的小写卷标警告（上游 gen_image_generic.sh 固定传 -n kernel）
  local mkfs_fat_bin="$host_bin/mkfs.fat"
  if [ -x "$mkfs_fat_bin" ] && [ ! -e "${mkfs_fat_bin}.real" ]; then
    mv "$mkfs_fat_bin" "${mkfs_fat_bin}.real"
    wrap_host_tool_filter "$mkfs_fat_bin" "${mkfs_fat_bin}.real" \
      'mkfs\.fat: Warning: lowercase labels might not work properly on some systems'
  elif [ -d "$host_bin" ] && [ ! -e "$mkfs_fat_bin" ]; then
    local sys_mkfs_fat
    sys_mkfs_fat="$(PATH="$PATH:/usr/sbin:/sbin" command -v mkfs.fat || true)"
    if [ -n "$sys_mkfs_fat" ]; then
      wrap_host_tool_filter "$mkfs_fat_bin" "$sys_mkfs_fat" \
        'mkfs\.fat: Warning: lowercase labels might not work properly on some systems'
    fi
  fi

  # 伪装 5：过滤 mksquashfs4 因上游同时存在 root-x86/dev 与 -p /dev 触发的无害重复伪文件提示
  local mksquashfs_bin="$host_bin/mksquashfs4"
  if [ -x "$mksquashfs_bin" ] && [ ! -e "${mksquashfs_bin}.real" ]; then
    mv "$mksquashfs_bin" "${mksquashfs_bin}.real"
    wrap_host_tool_filter "$mksquashfs_bin" "${mksquashfs_bin}.real" \
      '^(Pseudo file "dev" exists in source filesystem|Ignoring, exclude it \(-e/-ef\) to override\.)'
  fi

  echo "Build shims enabled (uci stub, host path stubs, grub/mkfs.fat/mksquashfs4 warning filters)."
}

# 默认预装软件包（完整保留你当前精简后的配置，可通过外部 EXTRA_PACKAGES 环境变量覆盖）
if [ -z "${EXTRA_PACKAGES:-}" ]; then
  DEFAULT_PACKAGES=(
    # 基础与中文界面
    luci luci-i18n-base-zh-cn luci-i18n-package-manager-zh-cn luci-i18n-firewall-zh-cn
    luci-theme-argon luci-app-argon-config luci-i18n-argon-config-zh-cn
    curl nano bash openssh-sftp-server
    uhttpd uhttpd-mod-ubus luci-app-uhttpd luci-i18n-uhttpd-zh-cn
    ttyd luci-app-ttyd luci-i18n-ttyd-zh-cn
    -attendedsysupgrade-common -luci-app-attendedsysupgrade -luci-i18n-attendedsysupgrade-zh-cn

    # dae / daed eBPF 内核依赖与管理界面（luci-app-daede 由 INSTALL_DAEDE 开关自动控制）
    luci-app-daede kmod-sched-core kmod-sched-bpf kmod-veth kmod-xdp-sockets-diag

    # 网络与代理工具
    -luci-app-openclash
    luci-app-homeproxy luci-i18n-homeproxy-zh-cn
    ddns-go luci-app-ddns-go luci-i18n-ddns-go-zh-cn
    npc nps luci-app-nps luci-i18n-nps-zh-cn
    -luci-app-openvpn -luci-i18n-openvpn-zh-cn
    zerotier luci-app-zerotier luci-i18n-zerotier-zh-cn
    libminiupnpc miniupnpd-nftables luci-app-upnp luci-i18n-upnp-zh-cn
    banip luci-app-banip luci-i18n-banip-zh-cn
    luci-app-adblock luci-i18n-adblock-zh-cn
    luci-app-arpbind luci-i18n-arpbind-zh-cn
    wakeonlan etherwake luci-app-wol luci-i18n-wol-zh-cn
    luci-app-timewol luci-i18n-timewol-zh-cn
    watchcat luci-app-watchcat luci-i18n-watchcat-zh-cn

    # 存储、文件与打印共享
    luci-app-diskman luci-i18n-diskman-zh-cn
    luci-app-filemanager luci-i18n-filemanager-zh-cn
    luci-app-cifs-mount luci-i18n-cifs-mount-zh-cn
    samba4-libs samba4-server luci-app-samba4 luci-i18n-samba4-zh-cn
    luci-app-vsftpd luci-i18n-vsftpd-zh-cn
    kmod-usb-printer luci-app-usb-printer luci-i18n-usb-printer-zh-cn

    # 系统监控与实用工具
    netdata luci-app-netdata luci-i18n-netdata-zh-cn
    vnstat2 luci-app-vnstat2 luci-i18n-vnstat2-zh-cn
    luci-app-statistics luci-i18n-statistics-zh-cn
    luci-app-autoreboot luci-i18n-autoreboot-zh-cn
    luci-app-ramfree luci-i18n-ramfree-zh-cn
    vlmcsd luci-app-vlmcsd luci-i18n-vlmcsd-zh-cn
    luci-app-unblockneteasemusic

    # 显式排除的软件包
    -docker -docker-compose -dockerd -luci-app-dockerman -luci-i18n-dockerman-zh-cn -luci-lib-docker
    -luci-app-smartdns -luci-i18n-smartdns-zh-cn
    -luci-app-passwall -luci-i18n-passwall-zh-cn
  )
  EXTRA_PACKAGES="${DEFAULT_PACKAGES[*]}"
fi

# 根据 INSTALL_DAEDE 开关同步处理 luci-app-daede，避免关闭开关时仍尝试安装导致报错
reconcile_daede_package() {
  local result=()
  local pkg has_daede=0
  for pkg in $EXTRA_PACKAGES; do
    if [ "$pkg" = "luci-app-daede" ]; then
      if is_truthy "$INSTALL_DAEDE"; then
        has_daede=1
        result+=("$pkg")
      fi
    else
      result+=("$pkg")
    fi
  done
  if is_truthy "$INSTALL_DAEDE" && [ "$has_daede" -eq 0 ]; then
    result+=("luci-app-daede")
  fi
  EXTRA_PACKAGES="${result[*]}"
}
reconcile_daede_package

WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
DL_CACHE_DIR="$WORK_DIR/dl"
IB_CACHE_DIR="$WORK_DIR/ib-cache"
CLEAN_IB_URL="${IMAGEBUILDER_URL%%\?*}"
IB_URL_HASH="$(printf '%s' "$IMAGEBUILDER_URL" | sha256sum | cut -c1-12)"
case "$CLEAN_IB_URL" in
  *.tar.xz)       IB_ARCHIVE="$IB_CACHE_DIR/imagebuilder-${IB_URL_HASH}.tar.xz" ;;
  *.tar.gz|*.tgz) IB_ARCHIVE="$IB_CACHE_DIR/imagebuilder-${IB_URL_HASH}.tar.gz" ;;
  *)              IB_ARCHIVE="$IB_CACHE_DIR/imagebuilder-${IB_URL_HASH}.tar.zst" ;;
esac

mkdir -p "$WORK_DIR" "$DL_CACHE_DIR" "$IB_CACHE_DIR"
# 清理旧输出目录，防止残留历史产物或临时文件
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# 在 GitHub Release 里按前缀/后缀找资产，找不到就报错并列出候选
resolve_release_asset() {
  local prefix="$1" suffix="$2" label="$3"

  local release_api
  if [ "$DAEDE_RELEASE_TAG" = "latest" ]; then
    release_api="https://api.github.com/repos/$DAEDE_REPO/releases/latest"
  else
    release_api="https://api.github.com/repos/$DAEDE_REPO/releases/tags/$DAEDE_RELEASE_TAG"
  fi

  python3 - "$release_api" "$prefix" "$suffix" "$label" <<'PY'
import json
import os
import sys
import urllib.request

release_api, prefix, suffix, label = sys.argv[1:5]
request = urllib.request.Request(
    release_api,
    headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "immortalwrt-imagebuilder",
    },
)
token = os.environ.get("GITHUB_TOKEN")
if token:
    request.add_header("Authorization", f"Bearer {token}")

with urllib.request.urlopen(request, timeout=30) as response:
    release = json.load(response)

assets = release.get("assets", [])
names = [asset.get("name", "") for asset in assets]
matches = [
    asset.get("browser_download_url") or asset.get("url")
    for asset, name in zip(assets, names)
    if name.startswith(prefix) and name.endswith(suffix)
]

if not matches:
    tag = release.get("tag_name", release_api)
    candidates = sorted({n for n in names if n.startswith(prefix.split("_")[0])})
    detail = "\n  " + "\n  ".join(candidates[:12]) if candidates else ""
    raise SystemExit(f"{label} not found in {tag} (prefix={prefix}, suffix={suffix}){detail}")

print(matches[0])
PY
}

# ImageBuilder 自带 apk 工具就是 apk 线（25.12），否则是 opkg 线（<=24.10）
detect_pkg_format() {
  local ib="$1"
  if find "$ib/staging_dir/host/bin" -maxdepth 1 -name '*apk*' 2>/dev/null | grep -q .; then
    echo apk
  else
    echo ipk
  fi
}

install_daede_apk() {
  if ! is_truthy "$INSTALL_DAEDE"; then
    echo "Skipping luci-app-daede release APK download."
    return
  fi

  local packages_dir="$WORK_DIR/imagebuilder/packages"
  local daede_url
  if [ -n "$DAEDE_PKG_URL" ]; then
    daede_url="$DAEDE_PKG_URL"
  else
    daede_url="$(resolve_release_asset "luci-app-daede-" "-${DAEDE_ARCH}.apk" "luci-app-daede APK for ${DAEDE_ARCH}")"
  fi
  mkdir -p "$packages_dir"

  # 仅当文件名确含 -<arch>.apk 后缀时才剥离架构后缀，避免自定义 URL 出现 .apk.apk
  local clean_url="${daede_url%%\?*}"
  local fname="${clean_url##*/}"
  if [[ "$fname" == *-"${DAEDE_ARCH}".apk ]]; then
    fname="${fname%-${DAEDE_ARCH}.apk}.apk"
  fi

  echo "Downloading luci-app-daede APK: $daede_url -> $fname"
  curl -fSL --retry 8 --retry-delay 5 --connect-timeout 30 \
    -o "$packages_dir/$fname" "$daede_url"
}

# 24.10 线：包格式是 opkg/ipk，dae / daed 与 kmod 从所选 ImmortalWrt feed 取。
# 24.10.3 内核自带 CONFIG_DEBUG_INFO_BTF，不需要额外的 vmlinux-btf。
install_daede_ipk() {
  if ! is_truthy "$INSTALL_DAEDE"; then
    echo "Skipping luci-app-daede release IPK download."
    return
  fi

  local packages_dir="$WORK_DIR/imagebuilder/packages"
  local daede_url
  if [ -n "$DAEDE_PKG_URL" ]; then
    daede_url="$DAEDE_PKG_URL"
  else
    daede_url="$(resolve_release_asset "luci-app-daede_" "_all.ipk" "luci-app-daede IPK (noarch)")"
  fi
  mkdir -p "$packages_dir"

  local clean_url="${daede_url%%\?*}"
  local fname="${clean_url##*/}"
  echo "Downloading luci-app-daede IPK: $daede_url -> $fname"
  curl -fSL --retry 8 --retry-delay 5 --connect-timeout 30 \
    -o "$packages_dir/$fname" "$daede_url"
}

if [ -s "$IB_ARCHIVE" ]; then
  echo "Reusing cached ImageBuilder archive: $(basename "$IB_ARCHIVE")"
else
  # 清理缓存目录内不同 URL 的旧压缩包或残缺 .part 文件，避免缓存体积膨胀
  rm -f "$IB_CACHE_DIR"/imagebuilder-*.tar.*
  echo "Downloading ImageBuilder: $IMAGEBUILDER_URL"
  curl -fSL --retry 8 --retry-delay 5 --connect-timeout 30 \
    -o "${IB_ARCHIVE}.part" "$IMAGEBUILDER_URL"
  mv -f "${IB_ARCHIVE}.part" "$IB_ARCHIVE"
fi

rm -rf "$WORK_DIR/imagebuilder"
mkdir -p "$WORK_DIR/imagebuilder"

case "$IB_ARCHIVE" in
  *.tar.zst)
    tar --use-compress-program=unzstd -xf "$IB_ARCHIVE" -C "$WORK_DIR/imagebuilder" --strip-components=1
    ;;
  *.tar.xz)
    tar -xJf "$IB_ARCHIVE" -C "$WORK_DIR/imagebuilder" --strip-components=1
    ;;
  *.tar.gz|*.tgz)
    tar -xzf "$IB_ARCHIVE" -C "$WORK_DIR/imagebuilder" --strip-components=1
    ;;
  *)
    tar -xf "$IB_ARCHIVE" -C "$WORK_DIR/imagebuilder" --strip-components=1
    ;;
esac

# 将 ImageBuilder 的 dl/ 挂载到持久化缓存目录，加速同日/同版本重复构建
if [ -d "$WORK_DIR/imagebuilder/dl" ] && [ ! -L "$WORK_DIR/imagebuilder/dl" ]; then
  cp -an "$WORK_DIR/imagebuilder/dl/." "$DL_CACHE_DIR/" 2>/dev/null || true
  rm -rf "$WORK_DIR/imagebuilder/dl"
fi
ln -s "$DL_CACHE_DIR" "$WORK_DIR/imagebuilder/dl"

# 容错拷贝自定义 files/ 目录
mkdir -p "$WORK_DIR/imagebuilder/files"
if [ -d "$ROOT_DIR/files" ]; then
  cp -a "$ROOT_DIR/files/." "$WORK_DIR/imagebuilder/files/"
fi

PKG_FORMAT="$(detect_pkg_format "$WORK_DIR/imagebuilder")"
case "$PKG_FORMAT" in
  apk)
    install_daede_apk
    ;;
  ipk)
    install_daede_ipk
    ;;
  *)
    echo "ERROR: unsupported package format $PKG_FORMAT" >&2
    exit 1
    ;;
esac

cd "$WORK_DIR/imagebuilder"

# 统一为 apk 与 ipk 两条线预生成本地密钥与本地软件源索引（-s 静默内部长命令回显），
# 既让 preflight 能识别本地 packages/ 中的包，也消除 packages.adb 缺失告警。
echo "Preparing local signing keys and ${PKG_FORMAT} package index..."
make _check_keys
make -s package_index

echo "SDK line: $SDK_LINE ($IB_RELEASE)"
echo "Package format: $PKG_FORMAT"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "ib_release=$IB_RELEASE" >> "$GITHUB_OUTPUT"
  echo "pkg_format=$PKG_FORMAT" >> "$GITHUB_OUTPUT"
fi
echo "Version: $VERSION"
echo "Target: $TARGET"
echo "Profile: $PROFILE"
echo "Kernel part size: ${KERNEL_PARTSIZE}MB"
echo "Rootfs part size: ${ROOTFS_PARTSIZE}MB"
echo "Extra packages: $EXTRA_PACKAGES"
echo "Disabled services: ${DISABLED_SERVICES:-<none>}"
echo "Build shims: $ENABLE_BUILD_SHIMS"
echo "Install daede: $INSTALL_DAEDE"
echo "Daede release: $DAEDE_REPO@$DAEDE_RELEASE_TAG ($DAEDE_ARCH)"

diagnose_failure() {
  cat >&2 <<'EOF'

ImageBuilder failed.

Common causes for this daede image:
- The selected ImmortalWrt snapshot ImageBuilder and package feeds are out of sync.
  Example: base packages require a newer libubox/libblobmsg-json than the public feed provides.
- luci-app-daede or one of the dae/daed eBPF dependencies
  (kmod-sched-bpf / kmod-veth / kmod-xdp-sockets-diag)
  is missing from the selected target's kmod feed for the current kernel version.
- The luci-app-daede release package was not copied into the local ImageBuilder packages
  directory, or its architecture does not match the selected target.

About BTF:
- ImmortalWrt 24.10 and 25.12 kernels both enable CONFIG_KERNEL_DEBUG_INFO_BTF, so
  dae/daed reads /sys/kernel/btf/vmlinux directly and needs no extra package.
- Do not add vmlinux-btf to EXTRA_PACKAGES: it is not published in the feed and
  ImageBuilder cannot compile packages.

Next choices:
- Retry later with the same SDK line URL after ImmortalWrt feeds finish syncing.
- Override DAEDE_RELEASE_TAG, DAEDE_ARCH, or DAEDE_APK_URL if you need a specific
  luci-app-daede release asset.
- Verify kmod-* packages exist for the target+kernel combo via:
    make manifest PROFILE="$PROFILE" PACKAGES="$EXTRA_PACKAGES"
EOF
}

if is_truthy "$PREFLIGHT"; then
  echo "Running package manifest preflight..."
  if ! make manifest PROFILE="$PROFILE" PACKAGES="$EXTRA_PACKAGES"; then
    diagnose_failure
    exit 1
  fi
fi

# 精简镜像格式：仅保留 squashfs EFI img.gz + qcow2 + vmdk
sed -i \
  -e 's/^CONFIG_TARGET_ROOTFS_EXT4FS=y/# CONFIG_TARGET_ROOTFS_EXT4FS is not set/' \
  -e 's/^CONFIG_TARGET_ROOTFS_TARGZ=y/# CONFIG_TARGET_ROOTFS_TARGZ is not set/' \
  -e 's/^CONFIG_VDI_IMAGES=y/# CONFIG_VDI_IMAGES is not set/' \
  -e 's/^CONFIG_VHDX_IMAGES=y/# CONFIG_VHDX_IMAGES is not set/' \
  -e 's/^CONFIG_ISO_IMAGES=y/# CONFIG_ISO_IMAGES is not set/' \
  -e 's/^CONFIG_GRUB_IMAGES=y/# CONFIG_GRUB_IMAGES is not set/' \
  .config

# 写入分区大小配置：ImageBuilder 的 Makefile 仅支持 ROOTFS_PARTSIZE 命令行参数，
# 内核分区大小（CONFIG_TARGET_KERNEL_PARTSIZE）必须直接修改 .config 才会生效。
set_config_val CONFIG_TARGET_KERNEL_PARTSIZE "$KERNEL_PARTSIZE" .config
set_config_val CONFIG_TARGET_ROOTFS_PARTSIZE "$ROOTFS_PARTSIZE" .config
echo "Applied partition sizes in .config:"
grep -E '^CONFIG_TARGET_(KERNEL|ROOTFS)_PARTSIZE=' .config

# 预创建可选 boot 目录，消除 x86 打包镜像时三次无害的 cp: cannot stat '.../root-x86/boot/.' 提示
if [[ "$TARGET" == x86/* ]]; then
  for target_dir in staging_dir/target-*; do
    [ -d "$target_dir" ] && mkdir -p "$target_dir/root-x86/boot"
  done
fi

# 启用离线构建伪装垫片（退出时自动清理）
setup_build_shims "$WORK_DIR/imagebuilder"

MAKE_IMAGE_ARGS=(
  PROFILE="$PROFILE"
  PACKAGES="$EXTRA_PACKAGES"
  FILES=files
  BIN_DIR="$OUT_DIR"
  EXTRA_IMAGE_NAME="$EXTRA_IMAGE_NAME"
  ROOTFS_PARTSIZE="$ROOTFS_PARTSIZE"
)
if [ -n "$DISABLED_SERVICES" ]; then
  MAKE_IMAGE_ARGS+=(DISABLED_SERVICES="$DISABLED_SERVICES")
fi

if ! make image "${MAKE_IMAGE_ARGS[@]}"; then
  diagnose_failure
  exit 1
fi

# 统一重命名为简短友好的文件名（含 squashfs-rootfs.img.gz）
cd "$OUT_DIR"
rename_first() {
  local pattern="$1" target="$2" f
  for f in $pattern; do
    [ -f "$f" ] || continue
    if [ "$f" != "$target" ]; then
      mv -f "$f" "$target"
    fi
    break
  done
}

rename_first "*-squashfs-combined-efi.img.gz" "${EXTRA_IMAGE_NAME}-squashfs-efi.img.gz"
rename_first "*-squashfs-combined-efi.qcow2"  "${EXTRA_IMAGE_NAME}-squashfs-efi.qcow2"
rename_first "*-squashfs-combined-efi.vmdk"   "${EXTRA_IMAGE_NAME}-squashfs-efi.vmdk"
rename_first "*-squashfs-rootfs.img.gz"       "${EXTRA_IMAGE_NAME}-squashfs-rootfs.img.gz"
rename_first "*-kernel.bin"                   "${EXTRA_IMAGE_NAME}-kernel.bin"
rename_first "*-rootfs.tar.gz"                "${EXTRA_IMAGE_NAME}-rootfs.tar.gz"
rename_first "*.manifest"                     "${EXTRA_IMAGE_NAME}.manifest"
rename_first "*.bom.cdx.json"                 "${EXTRA_IMAGE_NAME}.bom.cdx.json"

# 校验实际生成的 GPT 镜像分区表（仅流式读取前 64 KiB，耗时毫秒级），确保内核与根分区大小生效
if [ -f "${EXTRA_IMAGE_NAME}-squashfs-efi.img.gz" ]; then
  python3 - "${EXTRA_IMAGE_NAME}-squashfs-efi.img.gz" "$KERNEL_PARTSIZE" "$ROOTFS_PARTSIZE" <<'PY'
import gzip
import struct
import sys

img_path, exp_kernel, exp_rootfs = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with gzip.open(img_path, "rb") as f:
    header_bytes = f.read(65536)

if len(header_bytes) < 1024 or header_bytes[512:520] != b"EFI PART":
    print("Note: GPT header not found at LBA 1; skipping partition table verification.")
    sys.exit(0)

part_lba, num_entries, entry_size = struct.unpack_from("<QII", header_bytes, 512 + 72)
offset = part_lba * 512
parts = []
for i in range(num_entries):
    pos = offset + i * entry_size
    if pos + 56 > len(header_bytes):
        break
    type_guid = header_bytes[pos:pos + 16]
    if type_guid == b"\x00" * 16:
        continue
    first_lba, last_lba = struct.unpack_from("<QQ", header_bytes, pos + 32)
    size_mib = (last_lba - first_lba + 1) * 512 / (1024 * 1024)
    parts.append((i + 1, first_lba, last_lba, size_mib))

print(f"Verified GPT layout of {img_path}:")
for idx, start, end, mib in parts:
    print(f"  Partition {idx}: LBA {start}..{end} ({mib:.2f} MiB)")

sizes = [round(p[3]) for p in parts]
if exp_kernel not in sizes or exp_rootfs not in sizes:
    raise SystemExit(
        f"ERROR: Partition size mismatch! Expected kernel={exp_kernel} MiB and "
        f"rootfs={exp_rootfs} MiB, but found partitions: {sizes} MiB"
    )
PY
fi

# 在全部重命名完成后生成 sha256sums，覆盖所有发布文件（含 profiles.json）
{
  for f in *.img.gz *.qcow2 *.vmdk *.bin *.tar.gz *.manifest *.bom.cdx.json profiles.json; do
    [ -f "$f" ] || continue
    sha256sum "$f"
  done
} | LC_ALL=C sort -k2 > sha256sums

# 动态生成 Release / 汇总说明，确保文档与实际产物严格一致
BUILD_DATE="$(TZ='Asia/Shanghai' date '+%F %H:%M CST')"
DAEDE_STATUS="否（未打包 luci-app-daede）"
if is_truthy "$INSTALL_DAEDE"; then
  DAEDE_STATUS="是（${DAEDE_REPO}@${DAEDE_RELEASE_TAG}）"
fi

EXTRA_FILES_NOTE=""
if [ -f "${EXTRA_IMAGE_NAME}-rootfs.tar.gz" ]; then
  EXTRA_FILES_NOTE+=$'\n'"> 额外：\`${EXTRA_IMAGE_NAME}-rootfs.tar.gz\` 裸文件系统，可用于 LXC 容器转换。"
fi
if [ -f "${EXTRA_IMAGE_NAME}-squashfs-rootfs.img.gz" ]; then
  EXTRA_FILES_NOTE+=$'\n'"> 额外：\`${EXTRA_IMAGE_NAME}-squashfs-rootfs.img.gz\` 为纯 squashfs 根文件系统镜像。"
fi

DISABLED_NOTE=""
if [ -n "$DISABLED_SERVICES" ]; then
  DISABLED_NOTE="- **默认禁用自启的服务**：\`${DISABLED_SERVICES}\`（已预装，可在 LuCI 中按需手动开启，避免多代理内核冲突）"
fi

NETKIT_NOTE=""
IPK_NOTE=""
if [ "$PKG_FORMAT" = "ipk" ]; then
  NETKIT_NOTE="- **Netkit**：不可用（内核 6.6 < 6.7），dae 自动回落 veth"
  IPK_NOTE="### 24.10 线说明

- 内核 6.6，低于 netkit 需要的 6.7，\`dae\` / \`daed\` 走 veth 转发，没有 netkit 的快速路径。
- 适合千兆家用 / PPPoE 宽带；万兆网卡或大量小包并发才会显出差距。
- 包格式为 opkg/ipk，只把 \`luci-app-daede\` 的 IPK 打进固件，\`dae\` / \`daed\` 和 kmod 来自所选 ImmortalWrt feed。
- 内核自带 BTF，不需要额外的 \`vmlinux-btf\`。
"
fi

cat > BUILD-MANIFEST.txt <<BODYEOF
## ${EXTRA_IMAGE_NAME} 固件 · ${IB_RELEASE}

基于 ImmortalWrt ${IB_RELEASE}，x86-64 通用镜像，squashfs-only。

### 推荐下载

| 格式 | 适用场景 | 文件 |
|------|----------|------|
| **img.gz** | 物理机 dd 写盘 / PVE 导入 | ${EXTRA_IMAGE_NAME}-squashfs-efi.img.gz |
| **qcow2** | QEMU / Proxmox VE | ${EXTRA_IMAGE_NAME}-squashfs-efi.qcow2 |
| **vmdk** | VMware ESXi / Workstation | ${EXTRA_IMAGE_NAME}-squashfs-efi.vmdk |
${EXTRA_FILES_NOTE}

### 镜像详情

- **系统类型**：squashfs（只读根 + overlay 可写层，抗断电）
- **分区**：combined（含分区表 + 引导，直接 dd）
- **启动**：EFI
- **内核/启动分区大小**：${KERNEL_PARTSIZE} MB
- **根分区大小**：${ROOTFS_PARTSIZE} MB
- **SDK 线**：${SDK_LINE} · ${IB_RELEASE} · ${PKG_FORMAT}
- **包含 luci-app-daede**：${DAEDE_STATUS}
${DISABLED_NOTE}
${NETKIT_NOTE}
- **构建日期**：${BUILD_DATE}
- **ImageBuilder**：${IMAGEBUILDER_URL}

${IPK_NOTE}
### 预装软件

\`${EXTRA_PACKAGES}\`

### 校验

\`\`\`bash
sha256sum -c sha256sums --ignore-missing
\`\`\`
BODYEOF

# 移除连续空行，保持 Release 文本整洁
python3 - <<'PY'
from pathlib import Path
import re
p = Path("BUILD-MANIFEST.txt")
text = re.sub(r"\n{3,}", "\n\n", p.read_text(encoding="utf-8")).strip() + "\n"
p.write_text(text, encoding="utf-8")
PY

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat BUILD-MANIFEST.txt >> "$GITHUB_STEP_SUMMARY"
fi

ls -lh "$OUT_DIR"
