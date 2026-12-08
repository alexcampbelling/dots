#!/usr/bin/env bash
# Build and install the locally patched OpenCircle binary.
#
# OpenCircle's Wayland capture path gets one whole-desktop image from the
# Screenshot portal, but the compositor places its overlay as a one-monitor
# window. The patch in this directory crops that image to the monitor under the
# pointer (Hyprland, via `hyprctl`) so multi-monitor desktops capture the screen
# the mouse is actually on.
#
# The upstream build is pinned: change OPEN_CIRCLE_COMMIT and the patch together.
# Rebuild after pulling dotfile changes with:
#   OPENCIRCLE_FORCE=1 bash packages/opencircle/install.sh

set -Eeuo pipefail

readonly REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly OPEN_CIRCLE_REPO="https://github.com/AmerAlreyahi/OpenCircle"
readonly OPEN_CIRCLE_COMMIT="8a92961c5ca574c1c29129db3a9629bffe52e448"
readonly PATCH_FILE="$REPO_ROOT/packages/opencircle/wayland-monitor-crop.patch"
readonly DESKTOP_TEMPLATE="$REPO_ROOT/packages/opencircle/com.opencircle.app.desktop"
readonly AUTOSTART_TEMPLATE="$REPO_ROOT/packages/opencircle/com.opencircle.app.autostart.desktop"
readonly BIN_DIR="$HOME/.local/bin"
readonly DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/opencircle-build"
readonly MARKER_FILE="$DATA_DIR/build-id"

work_dir=""

cleanup() {
  if [[ -n "$work_dir" && -d "$work_dir" ]]; then
    rm -rf "$work_dir"
  fi
}

trap cleanup EXIT

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '\n==> %s\n' "$*"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

seed_desktop_entries() {
  local apps_dir="$HOME/.local/share/applications"
  local autostart_dir="${XDG_CONFIG_HOME:-$HOME/.config}/autostart"

  mkdir -p "$apps_dir" "$autostart_dir"
  if [[ ! -e "$apps_dir/com.opencircle.app.desktop" ]]; then
    install -m 644 "$DESKTOP_TEMPLATE" "$apps_dir/com.opencircle.app.desktop"
    printf '    Seeded the application-menu entry: %s\n' "$apps_dir/com.opencircle.app.desktop"
  fi
  if [[ ! -e "$autostart_dir/com.opencircle.app.desktop" ]]; then
    install -m 644 "$AUTOSTART_TEMPLATE" "$autostart_dir/com.opencircle.app.desktop"
    printf '    Seeded the login autostart entry: %s\n' "$autostart_dir/com.opencircle.app.desktop"
  fi
  command -v update-desktop-database >/dev/null 2>&1 \
    && update-desktop-database "$apps_dir" >/dev/null 2>&1 || true
}

main() {
  [[ -r "$PATCH_FILE" ]] || die "Patch not found: $PATCH_FILE"
  [[ -r "$DESKTOP_TEMPLATE" ]] || die "Desktop template not found: $DESKTOP_TEMPLATE"
  [[ -r "$AUTOSTART_TEMPLATE" ]] || die "Autostart template not found: $AUTOSTART_TEMPLATE"

  require_command install

  local build_id
  build_id="$OPEN_CIRCLE_COMMIT:$(sha256sum "$PATCH_FILE" | cut -d' ' -f1)"

  if [[ "${OPENCIRCLE_FORCE:-0}" != "1" \
    && -x "$BIN_DIR/opencircle" \
    && -r "$MARKER_FILE" \
    && "$(<"$MARKER_FILE")" == "$build_id" \
    && "$BIN_DIR/opencircle" -ot "$MARKER_FILE" ]]; then
    log "OpenCircle is already the patched build ($OPEN_CIRCLE_COMMIT)"
    seed_desktop_entries
    return 0
  fi

  require_command git
  if ! command -v cargo >/dev/null 2>&1; then
    printf 'OpenCircle: skipping the build because cargo/Rust is not installed.\n'
    printf '    Add --profile code (it includes rustup) or install rustup, then rerun.\n'
    return 0
  fi

  work_dir="$(mktemp -d)"

  log "Fetching OpenCircle $OPEN_CIRCLE_COMMIT"
  git clone --quiet --filter=blob:none --no-checkout "$OPEN_CIRCLE_REPO" "$work_dir/src"
  git -C "$work_dir/src" -c advice.detachedHead=false checkout --quiet "$OPEN_CIRCLE_COMMIT"

  log "Applying the Wayland monitor-crop patch"
  git -C "$work_dir/src" apply "$PATCH_FILE"

  log "Building OpenCircle (release); this takes a few minutes"
  cargo build --quiet --release --locked --manifest-path "$work_dir/src/Cargo.toml"
  [[ -x "$work_dir/src/target/release/opencircle" ]] || die "OpenCircle build did not produce a binary"

  mkdir -p "$BIN_DIR" "$DATA_DIR"
  if [[ -e "$BIN_DIR/opencircle" && ! -e "$BIN_DIR/opencircle.appimage.bak" && ! -r "$MARKER_FILE" ]]; then
    cp -p "$BIN_DIR/opencircle" "$BIN_DIR/opencircle.appimage.bak"
    printf '    Backed up the previous binary: %s\n' "$BIN_DIR/opencircle.appimage.bak"
  fi

  install -m 755 "$work_dir/src/target/release/opencircle" "$BIN_DIR/opencircle"
  printf '%s\n' "$build_id" > "$MARKER_FILE"
  touch "$MARKER_FILE"
  seed_desktop_entries

  log "Installed the patched OpenCircle"
  printf '    Binary: %s\n' "$BIN_DIR/opencircle"
  printf '    Upstream: %s @ %s\n' "$OPEN_CIRCLE_REPO" "$OPEN_CIRCLE_COMMIT"
  printf '    Auto-update is off in the stowed config, so upstream cannot replace this build.\n'
  printf '    Rebuild: OPENCIRCLE_FORCE=1 bash packages/opencircle/install.sh\n'
}

main "$@"
