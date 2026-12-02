#!/usr/bin/env bash
set -euo pipefail
cd kernel_workspace/kernel_platform

normalize() {
  case "$1" in
    "Auto Detect") echo auto ;;
    "Enable") echo enable ;;
    "Disable") echo disable ;;
    *) echo invalid ;;
  esac
}

S="$(normalize "$SUKISU")"
F="$(normalize "$SUSFS")"
K="$(normalize "$KPM")"
B="$(normalize "$BBR")"
B3="$(normalize "$BBRV3")"
N="$(normalize "$NETSYNC")"

[[ "$S" != invalid && "$F" != invalid && "$K" != invalid && "$B" != invalid && "$B3" != invalid && "$N" != invalid ]] || exit 1

CONFIG_ROOT="${KERNEL_ROOT}"
OUT="${CONFIG_ROOT}/out"
FRAGMENT_FILE="${CONFIG_ROOT}/arch/arm64/configs/oneplus_features_defconfig"
FRAGMENT_LABEL="//common:oneplus_features_defconfig"

# Kleaf/GKI verifies the base gki_defconfig with savedefconfig. Keep the
# base defconfig in canonical savedefconfig form; feature changes belong in
# the Kleaf fragment below.
GKI_DEFCONFIG="${CONFIG_ROOT}/arch/arm64/configs/gki_defconfig"
if [[ -f "$GKI_DEFCONFIG" ]] && grep -qx 'CONFIG_KALLSYMS_ALL=y' "$GKI_DEFCONFIG"; then
  echo "[+] Normalizing redundant CONFIG_KALLSYMS_ALL=y in gki_defconfig"
  sed -i '/^CONFIG_KALLSYMS_ALL=y$/d' "$GKI_DEFCONFIG"
fi

mkdir -p "$(dirname "$FRAGMENT_FILE")"
: > "$FRAGMENT_FILE"

add_cfg() {
  local key="$1" value="$2"
  case "$value" in
    y) printf 'CONFIG_%s=y\n' "${key#CONFIG_}" >> "$FRAGMENT_FILE" ;;
    m) printf 'CONFIG_%s=m\n' "${key#CONFIG_}" >> "$FRAGMENT_FILE" ;;
    n) printf '# CONFIG_%s is not set\n' "${key#CONFIG_}" >> "$FRAGMENT_FILE" ;;
  esac
}

has_symbol() {
  local symbol="$1"
  grep -RqsE "^[[:space:]]*(config|menuconfig)[[:space:]]+${symbol#CONFIG_}([[:space:]]|$)" \
    "$CONFIG_ROOT" --include='Kconfig*' 2>/dev/null
}
# SukiSU/SUSFS source integration must happen before feature detection.
if [[ "$S" == enable ]]; then
  echo "[+] Setting up SukiSU..."
  # Use the repository explicitly documented by SukiSU Nova's official
  # installation guide. The GitHub repository is not a current mirror of the
  # kernel integration source and can report an older KSU_VERSION.
  SUKISU_REPO_URL="https://git.zako.shirkneko.top:20004/shirkneko/SukiSU"
  SUKISU_SETUP_URL="${SUKISU_REPO_URL}/raw/branch/main/kernel/setup.sh"

  # Never fall back to the GitHub mirror: its main branch is behind the
  # official source and produces an obsolete KSU_VERSION (30007).
  # Retry the official Forgejo server using HTTP/1.1, which is more reliable
  # with this server than Git's default HTTP/2 transport on Actions runners.
  if [[ -d KernelSU && ! -d KernelSU/.git ]]; then
    rm -rf KernelSU
  fi
  if [[ ! -d KernelSU/.git ]]; then
    echo "[+] Cloning SukiSU-Nova from its official Git server (no stale mirror fallback)..."
    clone_ok=false
    for attempt in 1 2 3 4 5; do
      rm -rf KernelSU
      echo "[+] Official SukiSU clone attempt ${attempt}/5..."
      if git -c http.version=HTTP/1.1 \
          -c http.lowSpeedLimit=1000 \
          -c http.lowSpeedTime=60 \
          clone --no-tags --filter=blob:none "$SUKISU_REPO_URL" KernelSU; then
        clone_ok=true
        break
      fi
      rm -rf KernelSU
      if [[ "$attempt" -lt 5 ]]; then
        sleep $((attempt * 5))
      fi
    done
    if [[ "$clone_ok" != true ]]; then
      echo "ERROR: Could not clone the official SukiSU-Nova repository after 5 attempts." >&2
      echo "ERROR: Refusing to build from the stale GitHub mirror or report an obsolete version." >&2
      exit 1
    fi
  fi

  SUKISU_ACTIVE_REPO_URL="$(git -C KernelSU remote get-url origin)"
  if [[ "$SUKISU_ACTIVE_REPO_URL" != "$SUKISU_REPO_URL" ]]; then
    echo "ERROR: KernelSU origin is not the official SukiSU-Nova repository: $SUKISU_ACTIVE_REPO_URL" >&2
    exit 1
  fi

  # Run the official integration script. Since KernelSU already exists,
  # setup.sh reuses the clone and performs its normal branch/link setup.
  curl --fail --location --retry 3 --retry-delay 2 --silent --show-error \
    "$SUKISU_SETUP_URL" | bash -s builtin

  if [[ ! -d KernelSU/.git ]] || [[ ! -d KernelSU/kernel ]]; then
    echo "ERROR: SukiSU-Nova setup did not produce KernelSU/kernel; refusing to continue." >&2
    exit 1
  fi

  # Fetch the complete official main and builtin branches. builtin is the
  # manual-hook integration branch; main supplies the version-count history.
  if [[ "$(git -C KernelSU rev-parse --is-shallow-repository)" == "true" ]]; then
    git -C KernelSU fetch --no-tags --unshallow "$SUKISU_ACTIVE_REPO_URL" \
      +refs/heads/main:refs/remotes/origin/main \
      +refs/heads/builtin:refs/remotes/origin/builtin
  else
    git -C KernelSU fetch --no-tags --force "$SUKISU_ACTIVE_REPO_URL" \
      +refs/heads/main:refs/remotes/origin/main \
      +refs/heads/builtin:refs/remotes/origin/builtin
  fi

  git -C KernelSU branch -f main origin/main
  git -C KernelSU checkout -B builtin origin/builtin

  # The version definition is not guaranteed to live in kernel/Makefile.
  # Recent KernelSU trees commonly keep it in kernel/Kbuild, so locate the
  # actual assignment instead of assuming a particular filename.
  python3 - KernelSU/kernel <<'PY_PATCH_KSU_VERSION'
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
if not root.is_dir():
    raise SystemExit(f"ERROR: SukiSU kernel source directory not found: {root}")

files = sorted(
    p for p in root.rglob('*')
    if p.is_file() and p.name in {'Kbuild', 'Makefile'}
)
assignment = re.compile(r'(?m)^([ \t]*)KSU_VERSION[ \t]*:?=[ \t]*(.*)$')
found = []
for path in files:
    try:
        text = path.read_text(errors='replace')
    except OSError:
        continue
    for match in assignment.finditer(text):
        found.append((path, text, match))

if not found:
    diagnostic = []
    for path in files:
        try:
            for n, line in enumerate(path.read_text(errors='replace').splitlines(), 1):
                if 'KSU_VERSION' in line or 'DKSU_VERSION' in line:
                    diagnostic.append(f"{path}:{n}: {line}")
        except OSError:
            pass
    raise SystemExit(
        "ERROR: No KSU_VERSION assignment was found in SukiSU's Kbuild/Makefile files.\n"
        + ("\n".join(diagnostic) if diagnostic else "No KSU_VERSION references found either.")
    )

# Prefer Kbuild over Makefile: kernel build metadata is normally defined there.
found.sort(key=lambda item: (0 if item[0].name == 'Kbuild' else 1, str(item[0])))
path, content, match = found[0]
rhs = match.group(2)

# Preserve the upstream numeric base/offset where they are defined. The
# official source may use either VERSION_BASE/VERSION_OFFSET or inline them.
all_text = "\n".join(
    p.read_text(errors='replace') for p in files
)
base_match = re.search(r'(?m)^\s*VERSION_BASE\s*:?=\s*(\d+)', all_text)
offset_match = re.search(r'(?m)^\s*VERSION_OFFSET\s*:?=\s*(\d+)', all_text)
if base_match and offset_match:
    base, offset, op = base_match.group(1), offset_match.group(1), '-'
else:
    expr = re.search(r'expr\s+(\d+)\s*\+.*?([+-])\s*(\d+)', rhs)
    if expr:
        base, op, offset = expr.groups()
    else:
        expr = re.search(r'expr\s+(\d+)\s*\+', rhs)
        if expr:
            base, op, offset = expr.group(1), '+', '0'
        else:
            raise SystemExit(
                f"ERROR: Found KSU_VERSION in {path}, but cannot safely identify its upstream base/offset: {rhs}"
            )

# main is fetched at full depth earlier in this script. $(src) points at
# KernelSU/kernel, so its parent is the repository root.
count_expr = '$(shell git -C $(src)/.. rev-list --count main 2>/dev/null)'
new_rhs = f'$(shell expr {base} + {count_expr} {op} {offset})'
replacement = match.group(1) + 'KSU_VERSION := ' + new_rhs
content = content[:match.start()] + replacement + content[match.end():]
path.write_text(content)
print(f"[+] Patched {path} KSU_VERSION resolver to use the fetched full main-branch history.")
print(f"[+] Dynamic version formula: {base} + main-branch commit count {op} {offset}")
PY_PATCH_KSU_VERSION

  KSU_COMMIT_COUNT="$(git -C KernelSU rev-list --count main)"
  echo "[+] SukiSU-Nova source remote: $SUKISU_ACTIVE_REPO_URL"
  echo "[+] SukiSU-Nova source commit: $(git -C KernelSU rev-parse --short HEAD) (builtin)"
  echo "[+] SukiSU-Nova main branch commit count: $KSU_COMMIT_COUNT"
  echo "[+] KSU_VERSION will be calculated by the actual Kbuild/Makefile assignment."

fi

# SukiSU-Ultra's builtin tree contains the KernelSU-side SUSFS integration,
# but the kernel-side SUSFS implementation must still be copied and patched
# into the GKI kernel source. Without this, kernel_includes.h includes
# <linux/susfs.h> while the header and implementation do not exist.
if [[ "$S" == enable && "$F" != disable ]]; then
  SUSFS_BRANCH="${SUSFS_BRANCH:-}"
  if [[ -z "$SUSFS_BRANCH" ]]; then
    case "${KERNEL_VERSION:-}" in
      5.10*) SUSFS_BRANCH="gki-android12-5.10" ;;
      5.15*) SUSFS_BRANCH="gki-android13-5.15" ;;
      6.1*)  SUSFS_BRANCH="gki-android14-6.1" ;;
      6.6*)  SUSFS_BRANCH="gki-android15-6.6" ;;
      6.12*) SUSFS_BRANCH="gki-android16-6.12" ;;
      *)
        echo "ERROR: No automatic SUSFS branch mapping for kernel ${KERNEL_VERSION:-unknown}. Set SUSFS_BRANCH explicitly or disable SukiSU/SUSFS." >&2
        exit 1
        ;;
    esac
  fi

  SUSFS_TMP="${RUNNER_TEMP:-/tmp}/susfs4ksu-${SUSFS_BRANCH}"
  rm -rf "$SUSFS_TMP"
  mkdir -p "$SUSFS_TMP"
  SUSFS_ARCHIVE="${RUNNER_TEMP:-/tmp}/susfs4ksu-${SUSFS_BRANCH}.tar.gz"
  SUSFS_ARCHIVE_URL="https://gitlab.com/simonpunk/susfs4ksu/-/archive/${SUSFS_BRANCH}/susfs4ksu-${SUSFS_BRANCH}.tar.gz"

  echo "[+] Downloading SUSFS kernel patches from branch ${SUSFS_BRANCH}..."
  curl --fail --location --retry 3 --retry-delay 2 --silent --show-error \
    "$SUSFS_ARCHIVE_URL" -o "$SUSFS_ARCHIVE"
  tar -xzf "$SUSFS_ARCHIVE" --strip-components=1 -C "$SUSFS_TMP"

  SUSFS_PATCH="$SUSFS_TMP/kernel_patches/50_add_susfs_in_gki-android14-6.1.patch"
  if [[ "${KERNEL_VERSION:-}" == 5.10* ]]; then
    SUSFS_PATCH="$SUSFS_TMP/kernel_patches/50_add_susfs_in_kernel-5.10.patch"
  elif [[ "${KERNEL_VERSION:-}" == 5.15* ]]; then
    SUSFS_PATCH="$SUSFS_TMP/kernel_patches/50_add_susfs_in_kernel-5.15.patch"
  elif [[ "${KERNEL_VERSION:-}" == 6.6* ]]; then
    SUSFS_PATCH="$SUSFS_TMP/kernel_patches/50_add_susfs_in_kernel-6.6.patch"
  elif [[ "${KERNEL_VERSION:-}" == 6.12* ]]; then
    SUSFS_PATCH="$SUSFS_TMP/kernel_patches/50_add_susfs_in_kernel-6.12.patch"
  fi

  if [[ ! -f "$SUSFS_TMP/kernel_patches/fs/susfs.c" || ! -f "$SUSFS_TMP/kernel_patches/include/linux/susfs.h" || ! -f "$SUSFS_PATCH" ]]; then
    echo "ERROR: SUSFS branch ${SUSFS_BRANCH} does not contain the expected kernel source files/patch for ${KERNEL_VERSION:-unknown}." >&2
    find "$SUSFS_TMP/kernel_patches" -maxdepth 3 -type f 2>/dev/null | sort | head -80 >&2 || true
    exit 1
  fi

  install -D -m 0644 "$SUSFS_TMP/kernel_patches/fs/susfs.c" "$CONFIG_ROOT/fs/susfs.c"
  mkdir -p "$CONFIG_ROOT/include/linux"
  find "$SUSFS_TMP/kernel_patches/include/linux" -maxdepth 1 -type f -name 'susfs*.h' -exec install -m 0644 {} "$CONFIG_ROOT/include/linux/" \;

  echo "[+] Applying SUSFS kernel patch ${SUSFS_PATCH##*/}..."
  if ! patch --dry-run --batch -p1 -d "$CONFIG_ROOT" < "$SUSFS_PATCH" >/dev/null; then
    echo "ERROR: SUSFS kernel patch does not apply cleanly to ${CONFIG_ROOT}. The kernel source may already contain conflicting SUSFS changes or use a different GKI base." >&2
    exit 1
  fi
  patch --batch -p1 -d "$CONFIG_ROOT" < "$SUSFS_PATCH"

  if [[ ! -s "$CONFIG_ROOT/include/linux/susfs.h" || ! -s "$CONFIG_ROOT/fs/susfs.c" ]]; then
    echo "ERROR: SUSFS integration did not produce the required header and implementation." >&2
    exit 1
  fi
  echo "[+] SUSFS kernel-side integration completed (${SUSFS_BRANCH})."
elif [[ "$S" == enable && "$F" == disable ]] && grep -RqsE '^[[:space:]]*#[[:space:]]*include[[:space:]]*[<"]linux/susfs\.h[>"]' KernelSU; then
  echo "ERROR: This SukiSU source unconditionally includes linux/susfs.h. SUSFS cannot be disabled without changing the SukiSU source; choose SUSFS=Auto Detect or Enable." >&2
  exit 1
fi

# SukiSU source integration can add Kconfig files after setup.
if [[ "$S" == enable ]]; then
  has_symbol CONFIG_KSU || {
    echo "SukiSU setup completed but CONFIG_KSU was not found." >&2
    exit 1
  }
  add_cfg CONFIG_KSU y
fi

if [[ "$F" == enable || "$F" == auto ]]; then
  if has_symbol CONFIG_KSU_SUSFS; then
    add_cfg CONFIG_KSU_SUSFS y
  elif [[ "$F" == enable ]]; then
    echo "SUSFS was explicitly enabled but CONFIG_KSU_SUSFS is unavailable." >&2
    exit 1
  fi
fi

# KPM is optional. Explicit Disable is represented only when the symbol exists.
if has_symbol CONFIG_KPM; then
  case "$K" in
    enable) add_cfg CONFIG_KPM y; echo "KPM=enabled" >> "$GITHUB_ENV" ;;
    disable) add_cfg CONFIG_KPM n; echo "KPM=disabled" >> "$GITHUB_ENV" ;;
    auto) add_cfg CONFIG_KPM y; echo "KPM=enabled" >> "$GITHUB_ENV" ;;
  esac
else
  if [[ "$K" == enable ]]; then
    echo "KPM was explicitly enabled but CONFIG_KPM is unavailable." >&2
    exit 1
  fi
  echo "KPM=disabled" >> "$GITHUB_ENV"
fi

# Native BBR only. Detect symbols from Kconfig declarations, not arbitrary
# source-code references: a text match in net/*.c does not make a Kconfig
# symbol available to Kleaf and can create a fragment that Kconfig drops.
if has_symbol CONFIG_TCP_CONG_BBR; then
  case "$B" in
    enable|auto)
      # TCP_CONG_BBR is gated by TCP_CONG_ADVANCED in common Linux
      # Kconfig trees. Without enabling that prerequisite, olddefconfig
      # silently drops BBR and Kleaf later reports an empty actual value.
      if has_symbol CONFIG_TCP_CONG_ADVANCED; then
        add_cfg CONFIG_TCP_CONG_ADVANCED y
      fi
      add_cfg CONFIG_TCP_CONG_BBR y
      if has_symbol CONFIG_DEFAULT_BBR; then
        add_cfg CONFIG_DEFAULT_BBR y
      fi
      echo "BBR=enabled" >> "$GITHUB_ENV" ;;
    disable)
      add_cfg CONFIG_TCP_CONG_BBR n
      if has_symbol CONFIG_DEFAULT_BBR; then
        add_cfg CONFIG_DEFAULT_BBR n
      fi
      echo "BBR=disabled" >> "$GITHUB_ENV" ;;
  esac
elif [[ "$B" == enable ]]; then
  echo "BBR was explicitly enabled but CONFIG_TCP_CONG_BBR is not declared in this kernel's Kconfig." >&2
  exit 1
else
  echo "[i] Native BBR Kconfig symbol not found; skipping."
  echo "BBR=disabled" >> "$GITHUB_ENV"
fi

# BBRv3 is NEVER backported generically. Only use a native symbol already
# present in this kernel tree. Auto Detect safely skips unsupported BBRv3.
BBR3_SYMBOL=""
for candidate in TCP_CONG_BBR3 TCP_CONG_BBR_V3 TCP_CONG_BBRV3; do
  if has_symbol "CONFIG_${candidate}"; then
    BBR3_SYMBOL="$candidate"
    break
  fi
done

if [[ -n "$BBR3_SYMBOL" ]]; then
  case "$B3" in
    enable|auto)
      add_cfg "CONFIG_${BBR3_SYMBOL}" y
      echo "BBRv3=enabled" >> "$GITHUB_ENV"
      ;;
    disable)
      add_cfg "CONFIG_${BBR3_SYMBOL}" n
      echo "BBRv3=disabled" >> "$GITHUB_ENV"
      ;;
  esac
else
  case "$B3" in
    enable)
      echo "ERROR: BBRv3 was explicitly enabled, but this kernel tree has no native BBRv3 Kconfig." >&2
      echo "       No generic or unverified BBRv3 backport will be applied." >&2
      echo "       Select BBRv3=Auto Detect or BBRv3=Disable." >&2
      exit 1
      ;;
    auto|disable)
      echo "[i] BBRv3: native support not found; skipping." 
      echo "BBRv3=disabled" >> "$GITHUB_ENV"
      ;;
  esac
fi

# NetSync option maps to the kernel's NTSYNC Kconfig when present.
if grep -RqsE '^[[:space:]]*config[[:space:]]+NTSYNC([[:space:]]|$)' \
    "$CONFIG_ROOT" 2>/dev/null; then
  case "$N" in
    enable|auto) add_cfg CONFIG_NTSYNC y; echo "NETSYNC=enabled" >> "$GITHUB_ENV" ;;
    disable) add_cfg CONFIG_NTSYNC n; echo "NETSYNC=disabled" >> "$GITHUB_ENV" ;;
  esac
elif [[ "$N" == enable ]]; then
  echo "NetSync/NTSYNC was explicitly enabled but CONFIG_NTSYNC is unavailable." >&2
  exit 1
else
  echo "NETSYNC=disabled" >> "$GITHUB_ENV"
fi

case "$OPTIMIZATION" in
  O2) echo 'KCFLAGS=-O2' >> "$GITHUB_ENV" ;;
  O3) echo 'KCFLAGS=-O3' >> "$GITHUB_ENV" ;;
  Oz) echo 'KCFLAGS=-Oz' >> "$GITHUB_ENV" ;;
  "Auto Detect") echo 'KCFLAGS=' >> "$GITHUB_ENV" ;;
  *) echo "Invalid compiler optimization." >&2; exit 1 ;;
esac

# Kleaf's --defconfig_fragment label needs a target with this exact name.
# exports_files() on a nested path does not create //common:oneplus_features_defconfig.
BUILD_FILE="$CONFIG_ROOT/BUILD.bazel"
if [[ ! -f "$BUILD_FILE" ]]; then
  echo "ERROR: common/BUILD.bazel was not found at $BUILD_FILE" >&2
  exit 1
fi

if ! grep -Eq 'name[[:space:]]*=[[:space:]]*["'\"']oneplus_features_defconfig["'\"']' "$BUILD_FILE"; then
  cat >> "$BUILD_FILE" <<'EOF'

# Generated by the OnePlus Universal Kernel workflow.
filegroup(
    name = "oneplus_features_defconfig",
    srcs = ["arch/arm64/configs/oneplus_features_defconfig"],
)
EOF
fi

if ! grep -Eq 'name[[:space:]]*=[[:space:]]*["'\"']oneplus_features_defconfig["'\"']' "$BUILD_FILE"; then
  echo "ERROR: failed to declare //common:oneplus_features_defconfig in common/BUILD.bazel" >&2
  exit 1
fi

# Kleaf requires every built module copied into the distribution to be listed
# in the kernel_aarch64 rule's module_outs attribute. These TCP congestion
# control modules are built by this kernel but are missing from OnePlus' list.
python3 - "$BUILD_FILE" <<'PYMODULEOUTS'
import re
import sys
from pathlib import Path

build_file = Path(sys.argv[1])
text = build_file.read_text()
required = [
    "net/ipv4/tcp_bic.ko",
    "net/ipv4/tcp_westwood.ko",
    "net/ipv4/tcp_htcp.ko",
]

matches = list(re.finditer(r"\bmodule_outs\s*=\s*\[", text))
if len(matches) != 1:
    raise SystemExit(
        f"ERROR: expected exactly one module_outs list in {build_file}, "
        f"found {len(matches)}; refusing an ambiguous edit."
    )

insert_at = matches[0].end()
list_tail = text[insert_at:]
missing = [name for name in required if f'"{name}"' not in list_tail.split("]", 1)[0]]
if missing:
    additions = "".join(f'\n        "{name}",' for name in missing)
    text = text[:insert_at] + additions + text[insert_at:]
    build_file.write_text(text)
    print("[+] Added missing TCP modules to common/BUILD.bazel module_outs:")
    for name in missing:
        print(f"    {name}")
else:
    print("[+] TCP modules already exist in common/BUILD.bazel module_outs.")
PYMODULEOUTS

printf '%s\n' "[+] Generated Kleaf feature fragment:" "$FRAGMENT_FILE"
cat "$FRAGMENT_FILE"
echo "FEATURE_FRAGMENT_LABEL=$FRAGMENT_LABEL" >> "$GITHUB_ENV"

# Bazel recursively evaluates common/** and must not encounter self-referential
# links. Fail early with a useful message if one remains.
if [[ -L "KernelSU/kernel/kernel" ]]; then
  echo "ERROR: SukiSU left a recursive KernelSU/kernel/kernel symlink: $(readlink KernelSU/kernel/kernel)" >&2
  rm -f "KernelSU/kernel/kernel"
fi

# Do not use grep -q here: it may exit as soon as it finds a match,
# closing the pipe while readlink is still writing and producing harmless
# but noisy 'write error: Broken pipe' messages. Let grep consume all input.
if find . -type l -print0 | xargs -0 -r -n1 readlink | grep -E '(^|/)KernelSU/kernel/?$' >/dev/null; then
  echo "[+] KernelSU symlink audit completed."
fi
