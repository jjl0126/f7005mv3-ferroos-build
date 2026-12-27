#!/usr/bin/env bash
set -euo pipefail
umask 022

export PYTHONDONTWRITEBYTECODE=1
UPSTREAM_REPO=https://github.com/Heroicus/ZWRT-G100S-17N3.git
UPSTREAM_COMMIT=c4b47756c67e81ae40b1cf77810e10e1c7f99922
BUILD_REPO_DIR="$PWD"
exec > >(tee -a "$BUILD_REPO_DIR/build-full.log") 2>&1
on_exit() {
  rc=$?
  if [ "$rc" -ne 0 ]; then
    sleep 2
    { echo "exit code: $rc"; df -h; free -h; echo '--- log tail ---'; tail -n 400 "$BUILD_REPO_DIR/build-full.log"; } > "$BUILD_REPO_DIR/failure.log" || true
    [ -n "${GH_TOKEN:-}" ] && gh release create "failure-${GITHUB_RUN_NUMBER:-0}-${GITHUB_RUN_ATTEMPT:-1}" "$BUILD_REPO_DIR/failure.log" \
      --repo "$GITHUB_REPOSITORY" \
      --title "F7005MV3 build failure ${GITHUB_RUN_NUMBER:-0}" \
      --notes "Build failed; see failure.log" || true
  fi
}
trap on_exit EXIT

echo '::group::Free disk space'
sudo rm -rf /usr/share/dotnet /opt/ghc /usr/local/lib/android /opt/hostedtoolcache/CodeQL || true
sudo apt-get clean || true
df -h .
echo '::endgroup::'

echo '::group::Install build dependencies'
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ack antlr3 asciidoc autoconf automake autopoint binutils bison build-essential \
  bzip2 ccache clang cmake cpio curl device-tree-compiler file flex gawk gettext \
  git gnutls-dev gperf haveged help2man intltool kmod libelf-dev libglib2.0-dev \
  libgmp3-dev libltdl-dev libmpc-dev libmpfr-dev libncurses-dev libpython3-dev \
  libreadline-dev libssl-dev libtool libyaml-dev libz-dev lld llvm mkisofs \
  ninja-build openssl p7zip p7zip-full patch pkgconf python3 python3-nacl \
  libjson-c-dev python3-pip python3-ply python3-docutils python3-pyelftools \
  qemu-utils re2c rsync scons squashfs-tools subversion swig texinfo uglifyjs \
  upx-ucl unzip wget xmlto xxd xz-utils zlib1g-dev zstd
echo '::endgroup::'

echo '::group::Install Go and Rust target'
curl -fsSL -o /tmp/go.tgz https://go.dev/dl/go1.24.6.linux-amd64.tar.gz
sudo tar -C /usr/local -xzf /tmp/go.tgz
export PATH="/usr/local/go/bin:$HOME/.cargo/bin:$PATH"
go version
if ! command -v rustup >/dev/null 2>&1; then
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
  export PATH="$HOME/.cargo/bin:$PATH"
fi
rustup target add aarch64-unknown-linux-musl
echo '::endgroup::'

echo '::group::Clone upstream and apply F7005MV3 changes'
git clone --filter=blob:none "$UPSTREAM_REPO" src
cd src
git checkout "$UPSTREAM_COMMIT"
git apply "$BUILD_REPO_DIR/patch/f7005mv3.patch"
rm -f package/zte/ferro-web/src/views/wireless/radios.js package/zte/ferro-web/src/views/wireless/fttr.js
cp "$BUILD_REPO_DIR/files/f7005mv3-istoreos-25.12.defconfig" configs/
mkdir -p target/linux/zte/zx279133/base-files/etc/uci-defaults
cp "$BUILD_REPO_DIR/files/95-f7005mv3-defaults" \
   target/linux/zte/zx279133/base-files/etc/uci-defaults/
chmod 755 target/linux/zte/zx279133/base-files/etc/uci-defaults/95-f7005mv3-defaults
git status --short
echo '::endgroup::'

echo '::group::Restore build cache (dl + ccache from cache-v1 release)'
export CCACHE_DIR="$BUILD_REPO_DIR/.ccache"
mkdir -p "$CCACHE_DIR" dl
if [ -n "${GH_TOKEN:-}" ] && gh release download cache-v1 --repo "$GITHUB_REPOSITORY" --pattern 'dl-cache.tar' --dir /tmp/cache-dl 2>/dev/null; then
  tar -xf /tmp/cache-dl/dl-cache.tar -C dl && echo "dl cache restored: $(du -sh dl | cut -f1)"
else
  echo 'no dl cache yet (first cached build will seed it)'
fi
if [ -n "${GH_TOKEN:-}" ] && gh release download cache-v1 --repo "$GITHUB_REPOSITORY" --pattern 'ccache.tar.zst' --dir /tmp/cache-cc 2>/dev/null; then
  tar --zstd -xf /tmp/cache-cc/ccache.tar.zst -C "$CCACHE_DIR" && echo "ccache restored: $(du -sh "$CCACHE_DIR" | cut -f1)"
else
  echo 'no ccache yet (first cached build will seed it)'
fi
ccache -M 3G || true
if [ -n "${GH_TOKEN:-}" ] && gh release download cache-v1 --repo "$GITHUB_REPOSITORY" --pattern 'staging-cache.tar.zst' --dir /tmp/cache-st 2>/dev/null; then
  mkdir -p staging_dir
  tar --zstd -xf /tmp/cache-st/staging-cache.tar.zst -C staging_dir && echo "staging (host+toolchain) cache restored: $(du -sh staging_dir | cut -f1)"
else
  echo 'no staging cache yet'
fi
if [ -n "${GH_TOKEN:-}" ] && gh release download cache-v1 --repo "$GITHUB_REPOSITORY" --pattern 'feeds-cache.tar.zst' --dir /tmp/cache-feeds 2>/dev/null; then
  mkdir -p feeds
  tar --zstd -xf /tmp/cache-feeds/feeds-cache.tar.zst -C feeds && echo "feeds cache restored: $(du -sh feeds | cut -f1)"
else
  echo 'no feeds cache yet'
fi
echo '::endgroup::'

echo '::group::Configure F7005MV3'
# Restored feeds cache may carry prepare-script edits (e.g. luci wireless.js)
# that block `feeds update` merging upstream changes. Reset feed worktrees
# first; prepare scripts below re-apply their edits.
for d in feeds/*/; do [ "$d" = "feeds/base/" ] && continue; git -C "$d" checkout -- . 2>/dev/null || true; done
./scripts/feeds update -a
./scripts/feeds install -a
python3 -B scripts/zwrt/prepare-ksmbd.py --root "$PWD"
tools/g100s-17n3/prepare-cpufreq.sh
tools/g100s-17n3/prepare-luci-wireless.sh
tools/g100s-17n3/prepare-luci-theme.sh
tools/g100s-17n3/prepare-ttyd.sh
if [ ! -f private-key.pem ]; then
  (umask 077; openssl ecparam -name prime256v1 -genkey -noout -out private-key.pem)
  openssl ec -in private-key.pem -pubout -out public-key.pem 2>/dev/null
fi
cp configs/f7005mv3-istoreos-25.12.defconfig .config
{
  printf 'CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="%s"\n' "$(go env GOROOT)"
  echo 'CONFIG_SIGNED_PACKAGES=y'
  echo 'CONFIG_SIGNATURE_CHECK=y'
  echo 'CONFIG_USE_APK=y'
  echo '# CONFIG_BUILDBOT is not set'
  echo '# CONFIG_PACKAGE_kmod-tun is not set'
  echo 'CONFIG_CCACHE=y'
} >> .config
make defconfig
grep -Fxq 'CONFIG_TARGET_zte_zx279133_DEVICE_zte_f7005mv3=y' .config
grep -Fxq 'CONFIG_PACKAGE_zte-core=y' .config
grep -Fxq 'CONFIG_PACKAGE_ferro-web=y' .config
grep -Fxq 'CONFIG_PACKAGE_zmeshd=y' .config
grep -Fxq 'CONFIG_PACKAGE_zmeshd-ir=y' .config
grep -Fxq 'CONFIG_PACKAGE_zmesh-ctl=y' .config
grep -Fxq 'CONFIG_PACKAGE_prplmesh=y' .config
grep -Fxq 'CONFIG_PACKAGE_prplmesh-helper=y' .config
grep -Fxq 'CONFIG_PACKAGE_ddns-scripts=y' .config
grep -Fxq 'CONFIG_PACKAGE_miniupnpd-nftables=y' .config
grep -Fxq 'CONFIG_PACKAGE_zte-pon-runtime=y' .config
grep -Fxq 'CONFIG_PACKAGE_zte-pon-tools=y' .config
grep -Fxq 'CONFIG_PACKAGE_kmod-fs-ntfs3=y' .config
grep -Fxq 'CONFIG_PACKAGE_kmod-fs-exfat=y' .config
grep -Fxq 'CONFIG_PACKAGE_kmod-fs-vfat=y' .config
# LAN2-LAN4 are direct SMAC GE netdevs; without this module only the
# 2.5G LAN1 works (v4.6.1.2 regression). Fail the build, never ship it.
grep -Fxq 'CONFIG_PACKAGE_kmod-zte-direct-ge=y' .config
grep -Fxq 'CONFIG_PACKAGE_kmod-usb-storage=y' .config
! grep -Eq '^CONFIG_PACKAGE_(kmod-zte-zx279201|zte-miniolt|zte-fttrd|kmod-mt7996e|zte-wifi7-runtime|luci-app-zte-fttr|zte-meshd|zmesh-agent)=[ym]$' .config
# F7005MV3 slimming gate (v4.3.4 adaptation, on FerroOS v4.5 upstream): heavy/low-frequency suites must not be pulled back
# in as dependencies (they are store-on-demand). tcpdump is exempt: the
# prplmesh-helper Mesh dependency requires it.
! grep -Eq '^CONFIG_PACKAGE_(strongswan|strongswan-charon|strongswan-swanctl|strongswan-mod-[a-z0-9-]+|ferro-ipsec-gw|davfs2|cifsmount|ksmbd-server|wsdd2|avahi-dbus-daemon|dbus|smartmontools|smartmontools-drivedb|smartd|mdadm|parted|btrfs-progs|e2fsprogs|shadow|shadow-[a-z-]+|bash|coreutils|coreutils-stty|ttyd|zte-iptv-runtime|zte-iptv-msd|zte-iptv-omcproxy|iwinfo|libiwinfo)=[ym]$' .config
echo '::endgroup::'

echo '::group::Download sources'
make -j4 download
echo '::endgroup::'

echo '::group::Build firmware'
df -h .; free -h
jobs=$(nproc); if [ "$jobs" -gt 8 ]; then jobs=8; fi
make -j"$jobs" || make -j1 V=s
echo '::endgroup::'

echo '::group::Stage and verify artifacts'
cd "$BUILD_REPO_DIR"
bin=src/bin/targets/zte/zx279133
ls -l "$bin"
mkdir -p out-f7005mv3
cp "$bin"/*f7005mv3*squashfs-sysupgrade.bin out-f7005mv3/F7005MV3-FerroOS-sysupgrade.bin
cp "$bin"/*f7005mv3*initramfs*.itb out-f7005mv3/F7005MV3-FerroOS-initramfs.itb
cp "$bin"/*f7005mv3*.manifest out-f7005mv3/F7005MV3-FerroOS.manifest
src/staging_dir/host/bin/fwtool -i /tmp/fw.meta \
   out-f7005mv3/F7005MV3-FerroOS-sysupgrade.bin
cat /tmp/fw.meta
grep -Eq 'zte,(zxhn-)?f7005mv3' /tmp/fw.meta
# Rootfs gate: LAN2-LAN4 driver + USB storage must be in the manifest.
grep -q '^kmod-zte-direct-ge ' out-f7005mv3/F7005MV3-FerroOS.manifest
grep -q '^kmod-usb-storage ' out-f7005mv3/F7005MV3-FerroOS.manifest
# Version/asset gate: ASSET_VERSION must bump with every release or the
# browser keeps serving cached JS from the previous version (v4.6.1.3
# shipped new code but UI still showed 4.6.1.1 from cache).
grep -q '^ferro-web - 6.0.3.2' out-f7005mv3/F7005MV3-FerroOS.manifest
grep -rq '6.0.3.2' src/build_dir/target-*/root-*/www/ferro/index.html
! grep -rq 'v=4\.' src/build_dir/target-*/root-*/www/ferro/index.html
# F7005MV3 rootfs gates: direct-GE module file, net-guard, no local Wi-Fi
# daemon (hostapd must not be pulled back in by upstream changes).
ls src/build_dir/target-*/root-*/lib/modules/*/zx279133-ge.ko
ls src/build_dir/target-*/root-*/etc/init.d/f7005-net-guard
ls src/build_dir/target-*/root-*/etc/uci-defaults/95-f7005mv3-defaults
! grep -q '^hostapd' out-f7005mv3/F7005MV3-FerroOS.manifest
! grep -q '^wpad' out-f7005mv3/F7005MV3-FerroOS.manifest
# Permission gate: build-env pollution shipped setgid/770 rootfs dirs and
# bricked boot (.14-.17). Fail if any setgid entry or 770 dir in rootfs.
! find src/build_dir/target-*/root-* -perm -2000 | grep -q .
! find src/build_dir/target-*/root-* -type d -perm 770 | grep -q .
(cd out-f7005mv3 && sha256sum F7005MV3-FerroOS-* > SHA256SUMS.txt && cat SHA256SUMS.txt)
if grep -rqa 'PRIVATE KEY' out-f7005mv3; then echo 'private key leaked'; exit 1; fi
ls -l out-f7005mv3
echo '::endgroup::'

echo '::group::Save build cache for next run'
ccache -s || true
tar -cf /tmp/dl-cache.tar -C src/dl . && echo "dl cache: $(du -h /tmp/dl-cache.tar | cut -f1)"
tar --zstd -cf /tmp/ccache.tar.zst -C "$CCACHE_DIR" . && echo "ccache: $(du -h /tmp/ccache.tar.zst | cut -f1)"
if [ -n "${GH_TOKEN:-}" ]; then
  gh release create cache-v1 --repo "$GITHUB_REPOSITORY" --title 'Build cache (dl + ccache)' --notes 'Auto-updated by build.sh; not firmware.' 2>/dev/null || true
  tar --zstd -cf /tmp/staging-cache.tar.zst -C src/staging_dir host hostpkg toolchain-aarch64_cortex-a53_gcc-14.3.0_musl 2>/dev/null && echo "staging cache: $(du -h /tmp/staging-cache.tar.zst | cut -f1)"
  tar --zstd -cf /tmp/feeds-cache.tar.zst -C src/feeds . && echo "feeds cache: $(du -h /tmp/feeds-cache.tar.zst | cut -f1)"
  gh release upload cache-v1 /tmp/dl-cache.tar /tmp/ccache.tar.zst /tmp/staging-cache.tar.zst /tmp/feeds-cache.tar.zst --repo "$GITHUB_REPOSITORY" --clobber || echo 'cache upload failed (non-fatal)'
fi
echo '::endgroup::'

echo '::group::Publish release'
if [ -n "${GH_TOKEN:-}" ]; then
  tag="build-${GITHUB_RUN_NUMBER:-0}-${GITHUB_RUN_ATTEMPT:-1}"
  gh release create "$tag" out-f7005mv3/* \
    --repo "$GITHUB_REPOSITORY" \
    --title "F7005MV3 FerroOS build ${GITHUB_RUN_NUMBER:-0}" \
    --notes "ZTE F7005MV3 only, FerroOS v6.0.3.2 (upstream FerroOS v6.0.3 seq603, pure v6 clean-config, WoL in client detail + F7005MV3 adaptation, zte_acd multi-SSID sync default on), no local Wi-Fi, no FTTR, wired Mesh controller (zmeshd + prplMesh controller-only). Upstream v5.0 EasyMesh/OMCI control and zero-cache UI included; Mesh BSS band mapping retained. ZX279133 direct-GE driver-name WAN eligibility fixed (zx279133-ge), no DNAT flowtable bypass: hardware offload and port forwarding together. Slimmed preinstall, UPnP off by default, SSH LAN-only, hardware-offload health, public-IP guard. Upstream Heroicus/ZWRT-G100S-17N3 @ ${UPSTREAM_COMMIT} with F7005MV3 board support patch. Untested on hardware."
else
  echo "Local build done. Firmware in: $BUILD_REPO_DIR/out-f7005mv3"
  ls -l out-f7005mv3
fi
echo '::endgroup::'
