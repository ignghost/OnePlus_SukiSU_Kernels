#!/usr/bin/env bash
set -euo pipefail

rm -rf kernel_workspace
mkdir -p kernel_workspace

# GitHub-hosted runners may provide a non-writable /usr/bin/repo.
export PATH="$HOME/bin:$PATH"
mkdir -p "$HOME/bin"
if [[ ! -x "$HOME/bin/repo" ]]; then
  curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "$HOME/bin/repo"
  chmod +x "$HOME/bin/repo"
fi

cd kernel_workspace

# The bootstrap launcher may be older than the implementation fetched by
# `repo init`. The upgrade notice is emitted during that first init, before
# the new implementation exists, so capture the bootstrap output, promote the
# downloaded implementation, and run init again with the upgraded launcher.
repo_init_log="$(mktemp)"
if ! repo init \
  -u https://github.com/OnePlusOSS/kernel_manifest.git \
  -b "refs/heads/${MANIFEST_BRANCH}" \
  -m "${MANIFEST}" \
  --depth=1 >"$repo_init_log" 2>&1; then
  cat "$repo_init_log" >&2
  rm -f "$repo_init_log"
  exit 1
fi

if [[ ! -f "$PWD/.repo/repo/repo" ]]; then
  echo "ERROR: repo init did not provide .repo/repo/repo; cannot update launcher." >&2
  cat "$repo_init_log" >&2
  rm -f "$repo_init_log"
  exit 1
fi

install -m 0755 "$PWD/.repo/repo/repo" "$HOME/bin/repo"
rm -f "$repo_init_log"

# Re-run init using the promoted launcher. This is normally a quick no-op and
# ensures the manifest is initialized by the current repo implementation.
repo init \
  -u https://github.com/OnePlusOSS/kernel_manifest.git \
  -b "refs/heads/${MANIFEST_BRANCH}" \
  -m "${MANIFEST}" \
  --depth=1

repo sync -c -j"$(nproc)" --no-tags --force-sync

test -d kernel_platform || {
  echo "ERROR: kernel_platform was not produced by the manifest." >&2
  exit 1
}

cd kernel_platform

# Remove the exact recursive link that can be left by a previous/incomplete
# SukiSU setup. Never remove a real KernelSU/kernel directory.
if [[ -L "KernelSU/kernel/kernel" ]]; then
  target="$(readlink "KernelSU/kernel/kernel" || true)"
  case "$target" in
    ""|kernel|../kernel|*"/KernelSU/kernel")
      echo "[+] Removing stale recursive KernelSU/kernel/kernel -> $target"
      rm -f "KernelSU/kernel/kernel"
      ;;
  esac
fi

# GKI protected exports can block SUSFS/KSU modules on Android 14+.
find common msm-kernel -type f \
  -name 'abi_gki_protected_exports_*' \
  -delete 2>/dev/null || true
