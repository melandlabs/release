#!/usr/bin/env bash
# Reclaim runner disk before the macOS desktop build.
#
# GitHub-hosted macOS runners are documented at 14 GB of free disk, and a cold
# `pnpm tauri:build` peaks well past that: the pnpm store plus a hoisted
# node_modules, the Rust target restored from cache, the GStreamer SDK, the
# webpack cache restored into .next/cache, and finally the file-tracing copy
# into .next/standalone. On 2026-10-12 ci-alloomi-macos-arm64 hit ENOSPC twice
# -- the second run so completely that the runner worker could not append to
# its own diagnostic log ("No space left on device: _diag/Worker_*.log").
#
# The image is the cheapest place to get that space back: the stock macOS
# runners preinstall a dozen Xcode copies and the iOS/watchOS simulator
# runtimes, none of which this job touches. Everything signing-related lives in
# the default Xcode under Contents/Developer/usr/bin (codesign, hdiutil, xcrun
# notarytool) and works without any simulator platform installed.
#
# Pruning is best-effort: a path that is already gone, or that the image no
# longer ships, is skipped. What is NOT best-effort is the free-space check at
# the end -- if pruning was not enough, fail here with a clear message instead
# of two hours into the build with an opaque ENOSPC.
#
# Usage: bash scripts/free-macos-build-disk.sh
#   MIN_FREE_GB  required free space on the workspace volume (default 30)
set -euo pipefail

# 30, not 20: a full desktop build consumes ~20 GB (Rust target tree, the
# re-downloaded pnpm store, the Next.js caches and the DMG scratch), so a
# box that passes a 20 GB guard with ~23 GB dies at the DMG step ~30 minutes
# later instead of failing here in seconds (2026-12-24 on the EC2 Mac
# runner). The guard must leave room for the build itself, not just for
# "not yet full".
MIN_FREE_GB="${MIN_FREE_GB:-30}"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "free-macos-build-disk: no-op on $(uname -s)"
  exit 0
fi

WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
RUNNER_DIR="${RUNNER_DIRECTORY:-$HOME/actions-runner}"
MOUNT="$(df -k "$WORKSPACE" | awk 'NR == 2 { print $1 }')"
free_gb() { df -k "$MOUNT" | awk 'NR == 2 { printf "%d", $4 / 1048576 }'; }

# Real path of the selected Xcode, so we never delete the one `xcode-select`
# points at -- on some image revisions /Applications/Xcode.app is a symlink
# into one of the versioned copies we are about to prune. Resolve the app
# root (not Contents/Developer) so it compares equal to the candidate.
default_xcode=""
if [ -d /Applications/Xcode.app ]; then
  default_xcode="$(cd /Applications/Xcode.app && pwd -P)"
fi

targets=()
add() {
  for candidate in "$@"; do
    # Unset globs stay literal and simply do not match anything below.
    [ -e "$candidate" ] || continue
    resolved="$(cd "$candidate" 2>/dev/null && pwd -P || echo "$candidate")"
    if [ -n "$default_xcode" ] && [ "$resolved" = "$default_xcode" ]; then
      echo "  keeping $(basename "$candidate") (selected Xcode)"
      continue
    fi
    targets+=("$candidate")
  done
}

# Rust build residue from past desktop builds. Each run restores the
# rust-cache (several GB) and then builds a fresh target/ next to it; the
# "Drop the app bundle" steps only remove bundle/, so the target trees
# accumulate on the runner volume and the disk creeps below the guard.
# The cache archives live on GitHub, not here, so deleting the local
# target trees costs one cache re-download on the next build.
while IFS= read -r t; do
  targets+=("$t")
done < <(find "$RUNNER_DIR" -maxdepth 8 -type d -name target \
          -path "*/src-tauri/target" 2>/dev/null)

# The whole ~/.local tree on the runner. Every desktop build re-creates the
# ~11 GB pnpm store under it (the full apps/web dependency tree), and it
# sits outside the checkout that `git clean` resets, so it survives every
# build until something deletes it; the next `pnpm install` re-downloads
# it. Prune the children, not the path itself: since the 2026-12-25 scratch
# migration ~/.local is a symlink into /Volumes/Data on the EC2 Mac runner,
# and replacing the symlink would push the next store back onto the leaked
# boot volume. `find -L` enumerates through that symlink; `rm -rf` on each
# child below never touches the link. On machines where ~/.local is still a
# plain directory this deletes exactly what the old store-path loop deleted
# plus the rest of the regrowth.
while IFS= read -r child; do
  targets+=("$child")
done < <(find -L "$HOME/.local" -mindepth 1 -maxdepth 1 2>/dev/null)

# Non-default Xcode copies. macos-15 selects 15.4 under /Applications/Xcode.app
# and ships 15.0 through 16.2 alongside it; macos-14 shipped a dozen including
# four 26.x releases. Nothing in this workflow sets DEVELOPER_DIR or calls
# xcodebuild, so only the selected copy has to survive.
add /Applications/Xcode_*.app

# iOS/watchOS/tvOS simulator runtimes and device types.
add /Library/Developer/CoreSimulator/Profiles/Runtimes/* \
    /Library/Developer/CoreSimulator/Profiles/DeviceTypes/* \
    "$HOME"/Library/Developer/CoreSimulator/Profiles/Runtimes/* \
    "$HOME"/Library/Developer/CoreSimulator/Profiles/DeviceTypes/*

# Android. Tauri's iOS/Android bundlers are not part of this build.
add "/Applications/Android Studio.app" \
    /usr/local/share/android-sdk \
    "$HOME"/Library/Android

# Download caches the toolchain steps refetch from the network anyway. Homebrew
# itself stays -- `brew install meson ninja pkgconf` runs after this. The npm
# cache stays too: pnpm/action-setup shells out to npm to install pnpm.
add "$HOME"/Library/Caches/Homebrew \
    "$HOME"/Library/Caches/CocoaPods \
    "$HOME"/.cocoapods

# The self-hosted EC2 Mac runner keeps its diagnostic logs under the runner
# directory: 19 GB on 2026-12-01, and the only thing on that machine that
# grows without a build to show for it. It is what pushed the volume to 88%
# and stopped the job at the MIN_FREE_GB guard below -- the EC2 Mac image
# ships no extra Xcodes and no simulator runtimes, so the prune list above
# had nothing to remove there. Keep the last day of logs for debugging and
# drop the rest.
RUNNER_DIAG="$HOME/actions-runner/_diag"
if [ -d "$RUNNER_DIAG" ]; then
  echo "free-macos-build-disk: pruning runner diagnostics older than a day in $RUNNER_DIAG"
  find "$RUNNER_DIAG" -type f -mtime +1 -delete
fi

before="$(free_gb)"
echo "free-macos-build-disk: $MOUNT has ${before} GB free, pruning ${#targets[@]} path(s)"

if [ "${#targets[@]}" -gt 0 ]; then
  printf 'free-macos-build-disk: %s\n' "${targets[@]}"
  # Parallel: each Xcode copy is a few hundred thousand files, and the runner
  # has the cores to spare while we wait.
  for target in "${targets[@]}"; do
    rm -rf "$target" &
  done
  wait || true
fi

sync
after="$(free_gb)"
echo "free-macos-build-disk: ${after} GB free (was ${before} GB)"
df -h "$MOUNT"

if [ "$after" -lt "$MIN_FREE_GB" ]; then
  cat >&2 <<EOF
ERROR: only ${after} GB free on ${MOUNT}, need at least ${MIN_FREE_GB} GB for the
       macOS build. The runner image changed or the prune list needs updating.
       Raise MIN_FREE_GB only if the build genuinely fits in less space.
EOF
  exit 1
fi