#!/usr/bin/env bash
#
# lib/upgrade.sh — self-update from the official GitHub Releases.
#
# The upgrade source is FIXED (not user-overridable) so a compromised config
# can't redirect the updater. The release tarball is downloaded, its checksum is
# verified against the release's checksums.txt, and the new tree is staged then
# swapped into place.
#
# Sourced by pcfcensus; requires lib/common.sh.

# Fixed upstream. Change requires a code edit + review.
UPGRADE_REPO="ivasik-k7/pcfcensus"
UPGRADE_API="https://api.github.com/repos/${UPGRADE_REPO}/releases/latest"

_gh_latest_tag() {
  local json
  if command -v curl >/dev/null 2>&1; then json="$(curl -fsSL "$UPGRADE_API" 2>/dev/null || true)"
  elif command -v wget >/dev/null 2>&1; then json="$(wget -qO- "$UPGRADE_API" 2>/dev/null || true)"
  else die "Need curl or wget to check for upgrades."; fi
  [ -n "$json" ] || return 1
  printf '%s' "$json" | "$JQ_BIN" -r '.tag_name // empty'
}

cmd_upgrade() {
  local check_only=0 a
  for a in "$@"; do case "$a" in --check) check_only=1 ;; esac; done

  info "Current version: ${PCFCENSUS_VERSION}"
  info "Checking ${UPGRADE_REPO} for the latest release ..."
  local tag; tag="$(_gh_latest_tag)" || die "$EX_CONN" "Could not reach GitHub Releases."
  [ -n "$tag" ] || die "$EX_CONN" "No release found at ${UPGRADE_REPO}."
  local latest="${tag#v}"
  info "Latest release: ${latest}"

  if [ "$latest" = "$PCFCENSUS_VERSION" ]; then ok "Already up to date."; return 0; fi
  if [ "$check_only" -eq 1 ]; then ok "Update available: ${PCFCENSUS_VERSION} -> ${latest} (run 'pcfcensus upgrade')."; return 0; fi

  local base="https://github.com/${UPGRADE_REPO}/releases/download/${tag}"
  local tarball="pcfcensus-${latest}.tar.gz" tmp; tmp="$(mktemp -d)"; register_tmp "$tmp"
  info "Downloading ${tarball} ..."
  _fetch "${base}/${tarball}" "${tmp}/${tarball}" || die "$EX_CONN" "Download failed."
  _fetch "${base}/checksums.txt" "${tmp}/checksums.txt" || die "$EX_CONN" "Could not fetch checksums.txt."

  local want got
  want="$(awk -v a="$tarball" '$2==a{print $1;exit}' "${tmp}/checksums.txt")"
  got="$(sha256_of_file "${tmp}/${tarball}")"
  [ -n "$want" ] || die "No checksum for ${tarball} in the release — refusing to install."
  [ "$want" = "$got" ] || die "Checksum mismatch for ${tarball} — refusing to install."
  ok "Checksum verified."

  tar -xzf "${tmp}/${tarball}" -C "$tmp" || die "Failed to extract release."
  local srcroot; srcroot="$(find "$tmp" -maxdepth 2 -name pcfcensus -type f | head -1)"
  [ -n "$srcroot" ] && srcroot="$(dirname "$srcroot")" || die "Release layout not understood."

  # Preserve the user's bin/ (vendored CLIs) and output/.
  info "Installing ${latest} into ${ROOT_DIR} ..."
  ( cd "$srcroot" && tar -cf - . ) | ( cd "$ROOT_DIR" && tar -xf - --exclude='./bin' --exclude='./output' --exclude='./.env' )
  ok "Upgraded to ${latest}. Verify:  pcfcensus version"
}

_fetch() { if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 2 -o "$2" "$1"; elif command -v wget >/dev/null 2>&1; then wget -qO "$2" "$1"; else return 1; fi; }
