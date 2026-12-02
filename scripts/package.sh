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
OUT_DIR="$GITHUB_WORKSPACE/out/$ARTIFACT_NAME"
mkdir -p "$GITHUB_WORKSPACE/out"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

STAGE_DIR="$(mktemp -d "${RUNNER_TEMP:-/tmp}/oneplus-kernel-package.XXXXXX")"
cleanup() { rm -rf "$STAGE_DIR"; }
trap cleanup EXIT
STAGED_IMAGE="$STAGE_DIR/Image"

# Prefer the uncompressed arm64 kernel image from the Bazel dist directory.
# If only a compressed image is available, decode it before installing it as
# AnyKernel3's Image payload (renaming a compressed stream is not sufficient).
IMAGE_SOURCE=""
for candidate in \
  "$PLATFORM_DIR/out/dist/Image" \
  "$PLATFORM_DIR/out/arch/arm64/boot/Image"; do
  if [[ -s "$candidate" ]]; then
    IMAGE_SOURCE="$candidate"
    break
  fi
done

if [[ -z "$IMAGE_SOURCE" ]]; then
  IMAGE_SOURCE="$(find "$PLATFORM_DIR/out" -type f -name Image -size +0c -print -quit 2>/dev/null || true)"
fi
if [[ -z "$IMAGE_SOURCE" ]]; then
  for pattern in Image.gz Image.gz-dtb Image.lz4; do
    IMAGE_SOURCE="$(find "$PLATFORM_DIR/out" -type f -name "$pattern" -size +0c -print -quit 2>/dev/null || true)"
    [[ -z "$IMAGE_SOURCE" ]] || break
  done
fi

if [[ -z "$IMAGE_SOURCE" || ! -s "$IMAGE_SOURCE" ]]; then
  echo "ERROR: no non-empty kernel Image/Image.gz/Image.lz4 found under $PLATFORM_DIR/out" >&2
  exit 1
fi

case "$IMAGE_SOURCE" in
  *.gz|*.gz-dtb)
    gzip -t "$IMAGE_SOURCE" || {
      echo "ERROR: selected gzip kernel image is corrupt: $IMAGE_SOURCE" >&2
      exit 1
    }
    gzip -dc "$IMAGE_SOURCE" > "$STAGED_IMAGE"
    ;;
  *.lz4)
    command -v lz4 >/dev/null 2>&1 || {
      echo "ERROR: $IMAGE_SOURCE is LZ4-compressed but the lz4 utility is unavailable" >&2
      exit 1
    }
    lz4 -dc "$IMAGE_SOURCE" > "$STAGED_IMAGE"
    ;;
  *)
    cp "$IMAGE_SOURCE" "$STAGED_IMAGE"
    ;;
esac

[[ -s "$STAGED_IMAGE" ]] || { echo "ERROR: staged kernel Image is empty" >&2; exit 1; }
MAGIC="$(od -An -tx1 -N4 "$STAGED_IMAGE" | tr -d ' \n')"
if [[ "$MAGIC" == "1f8b" || "$MAGIC" == "04224d18" ]]; then
  echo "ERROR: staged Image is still compressed (magic=$MAGIC)" >&2
  exit 1
fi

# Fetch the installer tree into a temporary directory, then flatten its
# contents into the artifact root. The final downloaded ZIP must have
# anykernel.sh, META-INF/, and Image at its top level, not under AnyKernel3/.
AK3_STAGE="$STAGE_DIR/AnyKernel3"
git clone --depth=1 https://github.com/osm0sis/AnyKernel3.git "$AK3_STAGE"
rm -rf "$AK3_STAGE/.git"

if [[ ! -f "$AK3_STAGE/anykernel.sh" || ! -d "$AK3_STAGE/META-INF" ]]; then
  echo "ERROR: downloaded AnyKernel3 tree is incomplete (missing anykernel.sh or META-INF)" >&2
  exit 1
fi

cp -a "$AK3_STAGE/." "$OUT_DIR/"
# Copy the built image AFTER the installer tree so a template Image file can
# never overwrite the actual kernel output.
cp "$STAGED_IMAGE" "$OUT_DIR/Image"

cat > "$OUT_DIR/build-info.txt" <<BUILDINFO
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
BUILDINFO

# Verify the exact top-level flashable payload before artifact upload.
[[ -f "$OUT_DIR/anykernel.sh" ]] || { echo "ERROR: anykernel.sh is not at artifact root" >&2; exit 1; }
[[ -d "$OUT_DIR/META-INF" ]] || { echo "ERROR: META-INF is not at artifact root" >&2; exit 1; }
[[ -s "$OUT_DIR/Image" ]] || { echo "ERROR: root Image payload is missing" >&2; exit 1; }
if [[ -e "$OUT_DIR/AnyKernel3" ]]; then
  echo "ERROR: nested AnyKernel3 directory detected; refusing to upload malformed package" >&2
  exit 1
fi

# Confirm the installer metadata exists at the expected recovery path.
if [[ ! -f "$OUT_DIR/META-INF/com/google/android/update-binary" ]]; then
  echo "ERROR: AnyKernel3 update-binary missing from META-INF/com/google/android" >&2
  exit 1
fi

echo "[+] Flashable AnyKernel3 payload staged at: $OUT_DIR"
echo "[+] Kernel source image: $IMAGE_SOURCE"
echo "[+] Staged uncompressed Image size: $(stat -c%s "$OUT_DIR/Image") bytes"
find "$OUT_DIR" -mindepth 1 -maxdepth 2 -printf '%P\n' | sort
