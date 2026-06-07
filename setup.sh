#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Ivan Kovtun
#
# setup.sh — prepare a machine to run pcfcensus (read-only PCF/Tanzu inventory).
#
# What it does (idempotent, safe to re-run):
#   1. Detects OS / architecture.
#   2. Downloads PINNED versions of om, bosh, cf, and jq into ./bin (no root).
#   3. Verifies each download's SHA-256 against ./checksums.txt
#      (trust-on-first-use pin on first download; strict thereafter).
#   4. Installs the `pcfcensus` CLI onto PATH (user-local; sudo fallback).
#   5. Scaffolds .env from config.example.env if missing.
#   6. Prints a readiness summary.
#
# It NEVER contacts a foundation. It only fetches tooling and lays down config.
#
# Usage:
#   ./setup.sh                # detect, install missing tools + CLI, scaffold config
#   ./setup.sh --force        # re-download even if binaries already present
#   ./setup.sh --offline      # skip downloads; only check/report what's present
#   ./setup.sh --no-cli       # don't symlink the CLI onto PATH
#   ./setup.sh --user|--system  install scope for the CLI symlink
#   ./setup.sh -h | --help
#
set -euo pipefail

# --- Pinned versions --------------------------------------------------------
# Bump to upgrade. After bumping, the first run TOFU-pins the new checksums into
# checksums.txt (review against upstream + commit them).
OM_VERSION="7.11.0"          # github.com/pivotal-cf/om
BOSH_VERSION="7.5.5"         # github.com/cloudfoundry/bosh-cli
CF_VERSION="8.7.10"          # github.com/cloudfoundry/cli (v8)
JQ_VERSION="1.7.1"           # github.com/jqlang/jq

# --- Paths ------------------------------------------------------------------
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
BIN_DIR="${SCRIPT_DIR}/bin"
CHECKSUMS_FILE="${SCRIPT_DIR}/checksums.txt"
ENV_EXAMPLE="${SCRIPT_DIR}/config.example.env"
ENV_FILE="${SCRIPT_DIR}/.env"

# --- Flags ------------------------------------------------------------------
FORCE=0; OFFLINE=0; INSTALL_CLI=1; INSTALL_SCOPE=""

# --- Pretty output ----------------------------------------------------------
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_BOLD=$'\033[1m'; C_RST=$'\033[0m'
else C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BOLD=""; C_RST=""; fi
info() { printf '%s[*]%s %s\n' "$C_BLU" "$C_RST" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YEL" "$C_RST" "$*" >&2; }
err()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }
usage() { sed -n '4,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1 ;; --offline) OFFLINE=1 ;; --no-cli) INSTALL_CLI=0 ;;
    --system) INSTALL_SCOPE="system" ;; --user) INSTALL_SCOPE="user" ;;
    -h|--help) usage ;; *) die "Unknown argument: $1 (try --help)" ;;
  esac
  shift
done

# --- OS / arch detection ----------------------------------------------------
detect_platform() {
  local s m; s="$(uname -s)"; m="$(uname -m)"
  case "$s" in
    Linux)  OS="linux";  JQ_OS="linux";  CF_OS="linux" ;;
    Darwin) OS="darwin"; JQ_OS="macos";  CF_OS="macosx" ;;
    *) die "Unsupported OS: $s" ;;
  esac
  case "$m" in
    x86_64|amd64) ARCH="amd64"; JQ_ARCH="amd64"; CF_ARCH="x86-64" ;;
    aarch64|arm64) ARCH="arm64"; JQ_ARCH="arm64"; CF_ARCH="arm64" ;;
    *) die "Unsupported architecture: $m" ;;
  esac
  if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then PLATFORM_NOTE=" (WSL detected)"; else PLATFORM_NOTE=""; fi
  info "Platform: ${OS}/${ARCH}${PLATFORM_NOTE}"
}

have() { command -v "$1" >/dev/null 2>&1; }
fetch() { # fetch <url> <dest>
  local url="$1" dest="$2"
  if have curl; then curl -fsSL --retry 3 --retry-delay 2 -o "$dest" "$url"
  elif have wget; then wget -q -O "$dest" "$url"
  else die "Need curl or wget to download tools."; fi
}
sha256_of() { local f="$1"; if have sha256sum; then sha256sum "$f"|awk '{print $1}'; elif have shasum; then shasum -a 256 "$f"|awk '{print $1}'; else die "Need sha256sum or shasum."; fi; }
pinned_checksum() { awk -v a="$1" '/^[[:space:]]*#/{next}/^[[:space:]]*$/{next} $2==a{print $1;exit}' "$CHECKSUMS_FILE" 2>/dev/null || true; }

verify_or_pin() { # verify_or_pin <file> <asset-name>
  local file="$1" asset="$2" want got; got="$(sha256_of "$file")"; want="$(pinned_checksum "$asset")"
  if [ -n "$want" ]; then
    if [ "$want" = "$got" ]; then ok "Checksum verified: ${asset}"
    else err "Checksum MISMATCH for ${asset}"; err "  expected (pinned): ${want}"; err "  got      (download): ${got}"; rm -f "$file"; die "Refusing to install a binary that does not match the pin."; fi
  else
    warn "No pinned checksum for ${asset} — trust-on-first-use."
    warn "  Computed: ${got}  (appending to checksums.txt — REVIEW against upstream and commit it)"
    printf '%s  %s\n' "$got" "$asset" >> "$CHECKSUMS_FILE"
  fi
}

# Install a single raw-binary tool (om, bosh, jq).
_install_raw() { # _install_raw <name> <version-display> <asset> <url>
  local name="$1" verdisp="$2" asset="$3" url="$4" target="${BIN_DIR}/$1"
  if [ "$FORCE" -eq 0 ] && [ -x "$target" ]; then ok "${name} already present."; return 0; fi
  [ "$OFFLINE" -eq 1 ] && { warn "${name} missing and --offline set; skipping."; return 0; }
  local tmp; tmp="$(mktemp -d)"
  info "Downloading ${name} ${verdisp} (${asset}) ..."
  fetch "$url" "${tmp}/${asset}" || { rm -rf "$tmp"; die "Failed to download ${name} from ${url}"; }
  verify_or_pin "${tmp}/${asset}" "$asset"
  install -m 0755 "${tmp}/${asset}" "$target"; rm -rf "$tmp"
  ok "Installed ${name} -> ${target}"
}

install_om()   { _install_raw om   "$OM_VERSION"   "om-${OS}-${ARCH}-${OM_VERSION}" \
                   "https://github.com/pivotal-cf/om/releases/download/${OM_VERSION}/om-${OS}-${ARCH}-${OM_VERSION}"; }
install_bosh() { _install_raw bosh "$BOSH_VERSION" "bosh-cli-${BOSH_VERSION}-${OS}-${ARCH}" \
                   "https://github.com/cloudfoundry/bosh-cli/releases/download/v${BOSH_VERSION}/bosh-cli-${BOSH_VERSION}-${OS}-${ARCH}"; }
install_jq()   { _install_raw jq   "$JQ_VERSION"   "jq-${JQ_OS}-${JQ_ARCH}" \
                   "https://github.com/jqlang/jq/releases/download/jq-${JQ_VERSION}/jq-${JQ_OS}-${JQ_ARCH}"; }

# cf ships as a .tgz containing the `cf8` binary; extract and install as `cf`.
install_cf() {
  local target="${BIN_DIR}/cf"
  if [ "$FORCE" -eq 0 ] && [ -x "$target" ]; then ok "cf already present."; return 0; fi
  [ "$OFFLINE" -eq 1 ] && { warn "cf missing and --offline set; skipping."; return 0; }
  local asset="cf8-cli_${CF_VERSION}_${CF_OS}_${CF_ARCH}.tgz"
  local url="https://github.com/cloudfoundry/cli/releases/download/v${CF_VERSION}/${asset}"
  local tmp; tmp="$(mktemp -d)"
  info "Downloading cf ${CF_VERSION} (${asset}) ..."
  fetch "$url" "${tmp}/${asset}" || { rm -rf "$tmp"; die "Failed to download cf from ${url}"; }
  verify_or_pin "${tmp}/${asset}" "$asset"
  tar -xzf "${tmp}/${asset}" -C "$tmp" || { rm -rf "$tmp"; die "Failed to extract cf"; }
  local cfbin; cfbin="$(find "$tmp" -maxdepth 1 -type f -name 'cf*' ! -name '*.tgz' | head -1)"
  [ -n "$cfbin" ] || { rm -rf "$tmp"; die "cf binary not found in archive"; }
  install -m 0755 "$cfbin" "$target"; rm -rf "$tmp"
  ok "Installed cf -> ${target}"
}

# --- CLI install (symlink onto PATH) ----------------------------------------
_on_path() { case ":${PATH}:" in *":$1:"*) return 0;; *) return 1;; esac; }
_path_hint() {
  local dir="$1"; _on_path "$dir" && return 0
  warn "${dir} is not on your PATH. Add it, e.g.:"
  case "${SHELL##*/}" in
    zsh) warn "  echo 'export PATH=\"${dir}:\$PATH\"' >> ~/.zshrc && source ~/.zshrc" ;;
    *)   warn "  echo 'export PATH=\"${dir}:\$PATH\"' >> ~/.bashrc && source ~/.bashrc" ;;
  esac
}
_link_into() {
  local dir="$1" sudo="${2:-}" link="$1/pcfcensus" src="${SCRIPT_DIR}/pcfcensus"
  $sudo mkdir -p "$dir" 2>/dev/null || { warn "Cannot create ${dir}"; return 1; }
  if [ -e "$link" ] || [ -L "$link" ]; then
    if [ -L "$link" ] && [ "$(readlink "$link" 2>/dev/null)" = "$src" ]; then ok "CLI already linked: ${link}"; _path_hint "$dir"; return 0; fi
    if [ "$FORCE" -eq 0 ]; then warn "${link} exists and is not our symlink — leaving it (use --force)."; return 1; fi
    $sudo rm -f "$link" || { warn "Cannot replace ${link}"; return 1; }
  fi
  $sudo ln -s "$src" "$link" 2>/dev/null || { warn "Cannot symlink ${link}"; return 1; }
  ok "Installed CLI: ${link} -> ${src}"; _path_hint "$dir"
}
install_man() {
  local src="${SCRIPT_DIR}/man/pcfcensus.1" dest="${HOME}/.local/share/man/man1"
  [ -f "$src" ] || return 0
  mkdir -p "$dest" 2>/dev/null || return 0
  cp "$src" "${dest}/pcfcensus.1" 2>/dev/null && ok "Installed man page -> ${dest}/pcfcensus.1 (man pcfcensus)"
  return 0
}
install_cli() {
  [ "$INSTALL_CLI" -eq 1 ] || { info "Skipping CLI install (--no-cli)."; return 0; }
  chmod +x "${SCRIPT_DIR}/pcfcensus" 2>/dev/null || true
  install_man
  local user_dir="${HOME}/.local/bin" sys_dir="/usr/local/bin"
  case "$INSTALL_SCOPE" in
    user)   _link_into "$user_dir" ;;
    system) if [ "$(id -u)" -eq 0 ]; then _link_into "$sys_dir"
            elif have sudo; then info "Installing system-wide (sudo) ..."; _link_into "$sys_dir" sudo
            else warn "System install needs root/sudo; falling back to ${user_dir}."; _link_into "$user_dir"; fi ;;
    *)      _link_into "$user_dir" || warn "User-local CLI install did not complete." ;;
  esac
}

scaffold_config() {
  [ -f "$ENV_EXAMPLE" ] || die "Missing ${ENV_EXAMPLE} (repo incomplete?)"
  if [ -f "$ENV_FILE" ]; then ok ".env already exists — leaving it untouched."
  else cp "$ENV_EXAMPLE" "$ENV_FILE"; chmod 600 "$ENV_FILE"; ok "Created .env (mode 600)."
       warn "Edit .env: set OM_TARGET / BOSH_ENVIRONMENT / CF_API and usernames. Do NOT store passwords there."; fi
}

readiness() {
  echo; printf '%s============== pcfcensus readiness ==============%s\n' "$C_BOLD" "$C_RST"
  local ready=1 t
  for t in om bosh cf jq; do
    if [ -x "${BIN_DIR}/${t}" ]; then printf '  %s[ok]%s %-5s present\n' "$C_GRN" "$C_RST" "$t"
    else printf '  %s[--]%s %-5s missing\n' "$C_RED" "$C_RST" "$t"; [ "$t" = jq ] && ready=0; fi
  done
  if [ -f "$ENV_FILE" ]; then printf '  %s[ok]%s .env  present\n' "$C_GRN" "$C_RST"; else printf '  %s[--]%s .env  missing\n' "$C_RED" "$C_RST"; fi
  if have pcfcensus; then printf '  %s[ok]%s cli   %s\n' "$C_GRN" "$C_RST" "$(command -v pcfcensus)"; else printf '  %s[!!]%s cli   not on PATH (see notes above)\n' "$C_YEL" "$C_RST"; fi
  printf '%s=================================================%s\n' "$C_BOLD" "$C_RST"; echo
  if [ "$ready" -eq 1 ]; then
    ok "Ready. Next steps:"
    echo "    1) pcfcensus demo                    (full pipeline on bundled sample data)"
    echo "    2) pcfcensus configure               (create a profile, aws-cli style)"
    echo "    3) pcfcensus --profile <name> doctor (readiness)  then  --dry-run"
    echo "  Shell completion:  pcfcensus completion bash >> ~/.bashrc   (or zsh|fish)"
  else warn "Not fully ready — jq is required. Re-run ./setup.sh (online)."; fi
}

main() {
  info "pcfcensus setup starting"
  mkdir -p "$BIN_DIR"
  detect_platform
  install_om; install_bosh; install_cf; install_jq
  install_cli
  scaffold_config
  readiness
}
main
