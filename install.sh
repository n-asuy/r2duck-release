#!/usr/bin/env bash
# r2duck installer.
#
#   curl -fsSL https://raw.githubusercontent.com/n-asuy/r2duck-release/main/install.sh | bash
#
# Downloads the prebuilt headless binaries (`r2duck` CLI + `r2duckd` daemon)
# from github.com/n-asuy/r2duck-release and installs them onto PATH. The binaries
# are GUI-free: the CLI is built without the `ui` subcommand so it runs on
# servers with no graphics libraries.
#
# This file is the source of truth in the private repo and is mirrored to the
# public release repo (where the curl one-liner fetches it from). Edit here.

set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
RELEASE_REPO="${R2DUCK_RELEASE_REPO:-n-asuy/r2duck-release}"
BINS=(r2duck r2duckd)
VERSION_BIN="r2duckd"   # the binary whose --version we compare against
PROJECT_LABEL="r2duck"

# ---------------------------------------------------------------------------
# Output helpers (disable colour when not a TTY)
# ---------------------------------------------------------------------------
if [ -t 1 ] || [ -t 2 ]; then
  BOLD='\033[1m'
  GREEN='\033[0;32m'
  YELLOW='\033[0;33m'
  RED='\033[0;31m'
  CYAN='\033[0;36m'
  RESET='\033[0m'
else
  BOLD='' GREEN='' YELLOW='' RED='' CYAN='' RESET=''
fi

info()  { printf "${BOLD}${CYAN}==> %s${RESET}\n" "$*"; }
ok()    { printf "${BOLD}${GREEN}✓ %s${RESET}\n" "$*"; }
warn()  { printf "${BOLD}${YELLOW}⚠ %s${RESET}\n" "$*" >&2; }
fail()  { printf "${BOLD}${RED}✗ %s${RESET}\n" "$*" >&2; exit 1; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------
detect_platform() {
  case "$(uname -s)" in
    Darwin) OS="darwin" ;;
    Linux)  OS="linux" ;;
    MINGW*|MSYS*|CYGWIN*)
      fail "Windows is not supported by this installer. Use WSL, or the desktop build." ;;
    *) fail "Unsupported operating system: $(uname -s)." ;;
  esac

  case "$(uname -m)" in
    x86_64|amd64) ARCH="amd64" ;;
    arm64|aarch64) ARCH="arm64" ;;
    *) fail "Unsupported architecture: $(uname -m)." ;;
  esac
}

require_tools() {
  for tool in curl tar; do
    command_exists "$tool" || fail "$tool is required but not installed."
  done
  if command_exists sha256sum; then
    SHA256_CMD="sha256sum"
  elif command_exists shasum; then
    SHA256_CMD="shasum -a 256"
  else
    fail "Neither sha256sum nor shasum is available — cannot verify download."
  fi
}

# ---------------------------------------------------------------------------
# Version discovery
# ---------------------------------------------------------------------------
latest_tag() {
  # `releases/latest` 302s to the canonical tag URL. Following the Location
  # header avoids api.github.com and its unauthenticated rate limit.
  curl -sI "https://github.com/${RELEASE_REPO}/releases/latest" \
    | awk -F': ' 'tolower($1)=="location"{print $2}' \
    | sed 's|.*/tag/||' \
    | tr -d '\r\n'
}

resolve_tag() {
  if [ -n "${R2DUCK_VERSION:-}" ]; then
    TAG="$R2DUCK_VERSION"
    case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
  else
    TAG="$(latest_tag)"
  fi
  if [ -z "$TAG" ]; then
    fail "Could not resolve latest release tag from github.com/${RELEASE_REPO}.
If the public release mirror has not been set up yet, ask the maintainer."
  fi
  VERSION="${TAG#v}"
}

# ---------------------------------------------------------------------------
# Already-installed check
# ---------------------------------------------------------------------------
maybe_skip_if_current() {
  # `return 0`, not a bare `return`: the bare form would propagate
  # command_exists's exit 1 and, under `set -e`, abort the whole installer
  # whenever the binary is not yet present (i.e. every fresh install).
  command_exists "$VERSION_BIN" || return 0
  # `r2duckd --version` prints e.g. "r2duckd 0.1.0". Strip the name + any 'v'.
  current_ver="$("$VERSION_BIN" --version 2>/dev/null | awk '{print $2}' || true)"
  current_ver="${current_ver#v}"
  if [ -n "$current_ver" ] && [ "$current_ver" = "$VERSION" ]; then
    ok "${PROJECT_LABEL} ${TAG} is already installed at $(command -v "$VERSION_BIN")"
    exit 0
  fi
  if [ -n "$current_ver" ]; then
    info "Upgrading $current_ver → $VERSION"
  fi
}

# ---------------------------------------------------------------------------
# Download + checksum
# ---------------------------------------------------------------------------
download_archive() {
  ARCHIVE="r2duck-${VERSION}-${OS}-${ARCH}.tar.gz"
  URL_BASE="https://github.com/${RELEASE_REPO}/releases/download/${TAG}"

  TMPDIR="$(mktemp -d)"
  trap 'rm -rf "$TMPDIR"' EXIT

  info "Downloading ${ARCHIVE}"
  if ! curl -fsSL "${URL_BASE}/${ARCHIVE}" -o "${TMPDIR}/${ARCHIVE}"; then
    fail "Failed to download ${URL_BASE}/${ARCHIVE}.
This usually means the binary for your platform (${OS}/${ARCH}) was not
published for tag ${TAG}, or your network blocks github.com."
  fi

  info "Verifying checksum"
  if ! curl -fsSL "${URL_BASE}/checksums.txt" -o "${TMPDIR}/checksums.txt"; then
    fail "Failed to download checksums.txt — refusing to install unverified binary."
  fi
  expected="$(grep " ${ARCHIVE}\$" "${TMPDIR}/checksums.txt" | awk '{print $1}')"
  if [ -z "$expected" ]; then
    fail "No checksum entry for ${ARCHIVE} in checksums.txt."
  fi
  actual="$(cd "$TMPDIR" && $SHA256_CMD "$ARCHIVE" | awk '{print $1}')"
  if [ "$expected" != "$actual" ]; then
    fail "Checksum mismatch for ${ARCHIVE}.
  expected: $expected
  got:      $actual"
  fi
}

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------
extract_binaries() {
  tar -xzf "${TMPDIR}/${ARCHIVE}" -C "$TMPDIR" "${BINS[@]}"
  for bin in "${BINS[@]}"; do
    chmod +x "${TMPDIR}/${bin}"
  done
}

place_binaries() {
  # Resolve a single target directory for all binaries, trying in order:
  #   1. $R2DUCK_BIN_DIR if set.
  #   2. /usr/local/bin if writable directly.
  #   3. /usr/local/bin via sudo, if sudo is available and on a tty.
  #   4. $HOME/.local/bin (and patch shell rc files).
  local candidate
  if [ -n "${R2DUCK_BIN_DIR:-}" ]; then
    candidate="$R2DUCK_BIN_DIR"
    mkdir -p "$candidate"
    install_all_to "$candidate" || fail "Cannot install to $candidate."
    return
  fi

  candidate="/usr/local/bin"
  if [ -w "$candidate" ]; then
    install_all_to "$candidate"
    return
  fi

  if command_exists sudo && [ -t 0 ]; then
    info "Installing to ${candidate} (requires sudo)"
    if sudo_install_all_to "$candidate"; then
      BIN_DIR="$candidate"
      return
    fi
    warn "sudo install to ${candidate} failed — falling back to \$HOME/.local/bin"
  fi

  candidate="$HOME/.local/bin"
  mkdir -p "$candidate"
  install_all_to "$candidate"
  ensure_path_for "$candidate"
}

install_all_to() {
  local dir="$1"
  for bin in "${BINS[@]}"; do
    install -m 0755 "${TMPDIR}/${bin}" "${dir}/${bin}"
  done
  BIN_DIR="$dir"
}

sudo_install_all_to() {
  local dir="$1"
  for bin in "${BINS[@]}"; do
    sudo install -m 0755 "${TMPDIR}/${bin}" "${dir}/${bin}" || return 1
  done
}

ensure_path_for() {
  local dir="$1"
  case ":$PATH:" in
    *":$dir:"*) return ;;
  esac
  local line="export PATH=\"$dir:\$PATH\""
  local patched=0
  for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    if [ -f "$rc" ] && ! grep -qF "$dir" "$rc"; then
      printf '\n# Added by %s installer\n%s\n' "$PROJECT_LABEL" "$line" >> "$rc"
      patched=1
    fi
  done
  if [ "$patched" = 1 ]; then
    warn "Added ${dir} to PATH in ~/.bashrc / ~/.zshrc. Restart your shell or run:"
    printf "    %s\n" "$line" >&2
  fi
}

# ---------------------------------------------------------------------------
# Runtime advisories
# ---------------------------------------------------------------------------
advise_ffmpeg() {
  # Video proxy/thumbnail generation shells out to ffmpeg/ffprobe. Images and
  # PDFs work without it; warn rather than fail so image-only setups install
  # cleanly.
  command_exists ffmpeg && command_exists ffprobe && return
  warn "ffmpeg/ffprobe not found on PATH. Image and PDF assets work without it,
   but video proxy and thumbnail generation needs ffmpeg. Install it with your
   package manager (e.g. 'apt-get install ffmpeg' or 'brew install ffmpeg')."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  printf "\n"
  printf "${BOLD}  %s — Installer${RESET}\n" "$PROJECT_LABEL"
  printf "\n"

  detect_platform
  require_tools
  resolve_tag
  maybe_skip_if_current
  download_archive
  extract_binaries
  place_binaries
  advise_ffmpeg

  printf "\n"
  ok "${PROJECT_LABEL} ${TAG} installed to ${BIN_DIR} (r2duck, r2duckd)"
  printf "\n"
  printf "  ${BOLD}Next:${RESET}\n"
  printf "     ${CYAN}r2duck init${RESET}                 # create .r2duck/ here\n"
  printf "     ${CYAN}r2duck store add r2 main …${RESET}  # declare your R2 bucket\n"
  printf "     ${CYAN}r2duckd start${RESET}               # watch + sync assets\n"
  printf "\n"
}

main "$@"
