#!/usr/bin/env bash
set -euo pipefail

cd "${GITHUB_WORKSPACE:?GITHUB_WORKSPACE is not set}"

: "${ARTIFACT_NAME:?ARTIFACT_NAME is not set}"
: "${DEVICE_NAME:?DEVICE_NAME is not set}"
: "${DEVICE_ID:?DEVICE_ID is not set}"
: "${CPU:?CPU is not set}"
: "${MANIFEST_BRANCH:?MANIFEST_BRANCH is not set}"
: "${MANIFEST:?MANIFEST is not set}"
: "${KERNEL_VERSION:?KERNEL_VERSION is not set}"

PLATFORM_DIR="$GITHUB_WORKSPACE/kernel_workspace/kernel_platform"
OUT_ROOT="$GITHUB_WORKSPACE/out"
OUT_DIR="$OUT_ROOT/$ARTIFACT_NAME"
STAGE_DIR="$(mktemp -d "${RUNNER_TEMP:-/tmp}/oneplus-kernel-package.XXXXXX")"
cleanup() { rm -rf "$STAGE_DIR"; }
trap cleanup EXIT

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
AK3_STAGE="$STAGE_DIR/ak3"
mkdir -p "$AK3_STAGE"

# The dist target is authoritative. Do not silently select an arbitrary stale
# Image from a previous output directory.
IMAGE_SOURCE="$PLATFORM_DIR/out/dist/Image"
if [[ ! -s "$IMAGE_SOURCE" ]]; then
  echo "ERROR: expected the current Bazel dist image at $IMAGE_SOURCE" >&2
  echo "Available candidate images:" >&2
  find "$PLATFORM_DIR/out" -type f \( -name Image -o -name 'Image.gz*' -o -name Image.lz4 \) -size +0c -print 2>/dev/null | head -n 30 >&2 || true
  exit 1
fi

STAGED_IMAGE="$STAGE_DIR/Image"
cp "$IMAGE_SOURCE" "$STAGED_IMAGE"
[[ $(stat -c%s "$STAGED_IMAGE") -gt 1048576 ]] || {
  echo "ERROR: kernel Image is unexpectedly small; refusing to package it" >&2
  exit 1
}
# ARM64 Image header magic is the little-endian word 0x644d5241 at offset 0x38.
IMAGE_MAGIC="$(od -An -tx1 -j56 -N4 "$STAGED_IMAGE" | tr -d ' \n')"
[[ "$IMAGE_MAGIC" == "41524d64" ]] || {
  echo "ERROR: $IMAGE_SOURCE does not have the expected arm64 Image header (magic=$IMAGE_MAGIC)" >&2
  exit 1
}

# Get the upstream AnyKernel3 installer, but replace its example-device script.
git clone --depth=1 https://github.com/osm0sis/AnyKernel3.git "$AK3_STAGE"
rm -rf "$AK3_STAGE/.git"
[[ -f "$AK3_STAGE/anykernel.sh" && -f "$AK3_STAGE/META-INF/com/google/android/update-binary" && -f "$AK3_STAGE/tools/ak3-core.sh" ]] || {
  echo "ERROR: upstream AnyKernel3 checkout is incomplete" >&2
  exit 1
}
# Surface magiskboot's actual repack error in recovery UI instead of only
# AnyKernel3's generic abort.
python3 - "$AK3_STAGE/tools/ak3-core.sh" <<'PY_AK3_REPACK_DIAGNOSTICS'
from pathlib import Path
import sys
p = Path(sys.argv[1])
s = p.read_text()
old = "    magiskboot repack $nocompflag $BOOTIMG $AKHOME/boot-new.img;"
new = """    magiskboot repack $nocompflag $BOOTIMG $AKHOME/boot-new.img > $AKHOME/magiskboot-repack.log 2>&1;
    repack_status=$?;
    if [ "$repack_status" != 0 ]; then
      ui_print "magiskboot repack exit=$repack_status";
      while IFS= read -r repack_line; do ui_print "$repack_line"; done < $AKHOME/magiskboot-repack.log;
    fi;
    [ "$repack_status" = 0 ];"""
if s.count(old) != 1:
    raise SystemExit(f"ERROR: expected one AnyKernel3 repack command, found {s.count(old)}")
p.write_text(s.replace(old, new))
PY_AK3_REPACK_DIAGNOSTICS

cat > "$AK3_STAGE/anykernel.sh" <<'AK3'
### OnePlus 13R / pineapple - SukiSU kernel installer
properties() { '
kernel.string=OnePlus 13R SukiSU Kernel
do.devicecheck=1
do.modules=0
do.systemless=1
do.cleanup=1
do.cleanuponabort=0
device.name1=pineapple
device.name2=CPH2691
device.name3=CPH2647
device.name4=CPH2645
device.name5=OnePlus13R
device.name6=OP13R
device.name7=CPH2691IN
'; }

# OnePlus 13R is an A/B device. AnyKernel3 resolves the active slot suffix.
BLOCK=boot;
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

. tools/ak3-core.sh;

# OnePlus 13R launched with Android 14: its generic ramdisk lives in
# init_boot, while boot contains the GKI kernel only. Do not ask AnyKernel3
# to unpack/repack a ramdisk from boot; split_boot + flash_boot preserve the
# boot image format and replace only the kernel component.
split_boot;
flash_boot;
AK3
# Remove accidental leading whitespace from property keys (AnyKernel reads exact key names).
sed -i 's/^ do\./do./; s/^ device\./device./' "$AK3_STAGE/anykernel.sh"

# Extend AnyKernel3 identity checks across recovery, product/vendor/ODM properties
# and fingerprint fields; print detected values without disabling safety checks.
python3 - "$AK3_STAGE/META-INF/com/google/android/update-binary" <<'PY_AK3_DEVICECHECK'
from pathlib import Path
import re
import sys
path = Path(sys.argv[1])
text = path.read_text()
pattern = re.compile(r"do_devicecheck\(\) \{.*?\n\}", re.S)
match = pattern.search(text)
if not match:
    raise SystemExit("ERROR: AnyKernel3 do_devicecheck() function not found; refusing unsafe patch")
replacement = '''do_devicecheck() {
[ "$(file_getprop anykernel.sh do.devicecheck)" == 1 ] || return 1;
local match testname value prop normalized_value normalized_name identity_props aliases;
ui_print "Checking OnePlus 13R identity...";
identity_props="ro.product.device ro.build.product ro.product.vendor.device ro.vendor.product.device ro.product.odm.device ro.odm.product.device ro.product.system.device ro.system.product.device ro.product.product.device ro.boot.product.device ro.product.model ro.vendor.product.model ro.product.name ro.vendor.product.name ro.product.marketname ro.vendor.oplus.market.name ro.oplus.market.name";
aliases="pineapple CPH2691 CPH2691IN CPH2647 CPH2645 OnePlus13R OP13R";
for prop in $identity_props; do
  value=$(getprop "$prop" 2>/dev/null);
  [ -n "$value" ] || continue;
  normalized_value=$(echo "$value" | $BB tr '[:upper:]' '[:lower:]' | $BB tr -d '[:space:]_-');
  ui_print "$prop=$value";
  for testname in $aliases; do
    normalized_name=$(echo "$testname" | $BB tr '[:upper:]' '[:lower:]' | $BB tr -d '[:space:]_-');
    if [ "$normalized_value" = "$normalized_name" ]; then
      ui_print "Matched supported identity: $value";
      match=1;
      break 2;
    fi;
  done;
done;
# Recovery/build fingerprints often carry the device/product token in slash fields.
if [ ! "$match" ]; then
  for prop in ro.build.fingerprint ro.vendor.build.fingerprint ro.odm.build.fingerprint ro.bootimage.build.fingerprint; do
    value=$(getprop "$prop" 2>/dev/null);
    [ -n "$value" ] || continue;
    ui_print "$prop=$value";
    normalized_value=$(echo "$value" | $BB tr '[:upper:]' '[:lower:]' | $BB tr -d '[:space:]_-');
    for testname in $aliases; do
      normalized_name=$(echo "$testname" | $BB tr '[:upper:]' '[:lower:]' | $BB tr -d '[:space:]_-');
      case "$normalized_value" in
        *"$normalized_name"*) match=1; ui_print "Matched fingerprint identity: $testname"; break 2;;
      esac;
    done;
  done;
fi;
if [ ! "$match" ]; then
  abort " " "Unsupported device. Aborting...";
fi;
}'''
text = text[:match.start()] + replacement + text[match.end():]
path.write_text(text)
PY_AK3_DEVICECHECK

# Fetch the maintained Android NDK BusyBox and require an AArch64 static binary.
# AnyKernel3's bundled BusyBox is legacy 32-bit ARM and fails on 64-bit-only recovery.
BB_REPO="$STAGE_DIR/busybox-ndk"
git clone --depth=1 https://github.com/Magisk-Modules-Repo/busybox-ndk.git "$BB_REPO"
BB_SOURCE=""
for candidate in "$BB_REPO/busybox-arm64-selinux" "$BB_REPO/busybox-arm64"; do
  if [[ -s "$candidate" ]]; then BB_SOURCE="$candidate"; break; fi
done
if [[ -z "$BB_SOURCE" ]]; then
  BB_SOURCE="$(find "$BB_REPO" -maxdepth 2 -type f -iname '*arm64*' -print -quit)"
fi
[[ -n "$BB_SOURCE" && -s "$BB_SOURCE" ]] || {
  echo "ERROR: could not locate an ARM64 BusyBox binary in busybox-ndk" >&2
  exit 1
}
readelf -h "$BB_SOURCE" | grep -q 'Machine:.*AArch64' || {
  echo "ERROR: selected BusyBox is not an AArch64 executable: $BB_SOURCE" >&2
  exit 1
}
if readelf -l "$BB_SOURCE" | grep -q 'INTERP'; then
  echo "ERROR: selected BusyBox is dynamically linked; a static recovery binary is required" >&2
  exit 1
fi
install -m 0755 "$BB_SOURCE" "$AK3_STAGE/tools/busybox"

# Keep the upstream helper tools executable in the actual flashable ZIP.
find "$AK3_STAGE/tools" -maxdepth 1 -type f -exec chmod 0755 {} +
chmod 0755 "$AK3_STAGE/META-INF/com/google/android/update-binary"
install -m 0644 "$STAGED_IMAGE" "$AK3_STAGE/Image"

cat > "$AK3_STAGE/build-info.txt" <<BUILDINFO
Device: ${DEVICE_NAME}
Device ID: ${DEVICE_ID}
CPU: ${CPU}
Manifest branch: ${MANIFEST_BRANCH}
Manifest: ${MANIFEST}
Kernel: ${KERNEL_VERSION}
SukiSU: ${SUKISU:-unknown}
SUSFS: ${SUSFS:-unknown}
KPM: ${KPM:-unknown}
BBR: ${BBR:-unknown}
BBRv3: ${BBRV3:-unknown}
NetSync/NTSYNC: ${NETSYNC:-unknown}
Optimization: ${OPTIMIZATION:-unknown}
CCache: ${CCACHE_MODE:-unknown}
Commit: ${GITHUB_SHA:-unknown}
Source image: ${IMAGE_SOURCE}
BusyBox: $(basename "$BB_SOURCE") (AArch64 static)
BUILDINFO

# Fail closed if the stock AnyKernel example, missing Image, or wrong tools
# accidentally make it into the installer.
if grep -Eq 'maguro|toro|toroplus|tuna|omap_hsmmc|device.name[0-9]+=OnePlus 13R' "$AK3_STAGE/anykernel.sh"; then
  echo "ERROR: stock AnyKernel example-device configuration remains" >&2
  exit 1
fi
[[ -s "$AK3_STAGE/Image" ]] || { echo "ERROR: flashable Image is missing" >&2; exit 1; }
readelf -h "$AK3_STAGE/tools/busybox" | grep -q 'Machine:.*AArch64'

# Produce a real flashable ZIP in CI, preserving Unix executable bits.
FLASHABLE_ZIP="$OUT_DIR/${ARTIFACT_NAME}.zip"
(
  cd "$AK3_STAGE"
  find . -mindepth 1 -maxdepth 1 ! -name .git ! -name README.md ! -name '*placeholder' -print0 | xargs -0 zip -X -r9 "$FLASHABLE_ZIP"
)
unzip -t "$FLASHABLE_ZIP" >/dev/null
python3 - "$FLASHABLE_ZIP" <<'PYZIPCHECK'
import stat
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    required = (
        "Image",
        "anykernel.sh",
        "META-INF/com/google/android/update-binary",
        "tools/busybox",
        "tools/ak3-core.sh",
    )
    names = set(archive.namelist())
    missing = [name for name in required if name not in names]
    if missing:
        raise SystemExit(f"ERROR: flashable ZIP is missing required entries: {missing}")
    for name in ("META-INF/com/google/android/update-binary", "tools/busybox"):
        mode = (archive.getinfo(name).external_attr >> 16) & 0o777
        if not mode & stat.S_IXUSR:
            raise SystemExit(f"ERROR: executable bit was not preserved for {name}: {oct(mode)}")
PYZIPCHECK

cp "$AK3_STAGE/build-info.txt" "$OUT_DIR/build-info.txt"
sha256sum "$FLASHABLE_ZIP" > "$OUT_DIR/SHA256SUMS"
echo "[+] Flashable ZIP: $FLASHABLE_ZIP"
echo "[+] Kernel Image: $(stat -c%s "$STAGED_IMAGE") bytes; ARM64 Image header verified"
echo "[+] BusyBox: $BB_SOURCE (static AArch64)"
echo "[+] AnyKernel3 device check: pineapple (OnePlus 13R); target: active boot slot"
