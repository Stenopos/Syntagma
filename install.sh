#!/bin/sh
#
# Stenopos installer. Downloads the Syntagma toolchain from GitHub (stenopos,
# tagma, the runtime and the standard library) and installs it. Which build,
# and its SHA-256, come from the channel's signed manifest (Stenopos/toolchains,
# design ADR-0066), checked with ssh-keygen against the pinned key that signs
# Stenopos's packages; a release is also checked against the pinned Stenopos
# release key with gpg.
#
#   curl -fsSL https://raw.githubusercontent.com/Stenopos/Syntagma/main/install.sh | sh
#   curl -fsSL .../install.sh | STENOPOS_CHANNEL=main sh     # the newest build of main
#
# Environment overrides:
#   STENOPOS_CHANNEL   release (default) or main
#   STENOPOS_VERSION   the build to install: a release tag, or a main build's
#                     version or commit, while its channel still keeps it
#                     (default: the channel's newest)
#   STENOPOS_TOOLCHAINS_URL  where the manifests are (a mirror or a copy)
#   STENOPOS_INSTALL   directory for the commands (default: /usr/local/bin, or
#                     ~/.local/bin if that is not writable); the runtime and std
#                     go in ../lib/stenopos beside it
#   STENOPOS_REQUIRE_SIGNATURE=1   fail instead of warning when ssh-keygen
#                     (8.1 or newer) or, for a release, gpg is missing
#
# POSIX sh, no bashisms — works under dash/ash/busybox.
set -eu

REPO="Stenopos/Syntagma"
VERSION="${STENOPOS_VERSION:-latest}"
CHANNEL="${STENOPOS_CHANNEL:-release}"
TOOLCHAINS_URL="${STENOPOS_TOOLCHAINS_URL:-https://raw.githubusercontent.com/Stenopos/toolchains/main}"
# The registry's `stenopos` publisher key (its keys/stenopos-ci.pub), which
# signs the channel manifests. Change it here when the registry's root
# approves a new one.
PUBLISHER_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDWXXdMfVV0HpM3lvqCWmAKI3ONWWFcmmn08Q8zE0uwu"
# Stenopos Release Signing primary key. Releases are signed by its CI subkey.
RELEASE_KEY_FPR="21CBC7C3F66DFAFDD0385515E5FBD28483951BCB"

err()  { printf 'error: %s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

# --- pick a downloader -----------------------------------------------------
if have curl; then
  dl() { curl -fsSL "$1" -o "$2"; }
  dl_stdout() { curl -fsSL "$1"; }
elif have wget; then
  dl() { wget -qO "$2" "$1"; }
  dl_stdout() { wget -qO - "$1"; }
else
  err "need curl or wget to download"
fi

# --- detect platform -------------------------------------------------------
os="$(uname -s)"
arch="$(uname -m)"
case "$os" in
  Linux) os="linux" ;;
  *) err "unsupported OS '$os' — only Linux binaries are published today. Build from source or open an issue for $os." ;;
esac
case "$arch" in
  x86_64|amd64)  arch="x86_64" ;;
  aarch64|arm64) arch="aarch64" ;;
  armv7*)        arch="armv7" ;;
  ppc64le|riscv64|s390x) ;;
  *) err "unsupported architecture '$arch'" ;;
esac
case "$CHANNEL" in
  release|main) ;;
  *) err "STENOPOS_CHANNEL must be release or main, not '$CHANNEL'" ;;
esac
asset="stenopos-${os}-${arch}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# --- the channel's signed manifest ------------------------------------------
# Prints "<version> <url> <file> <sha256>" for this machine's bundle of the
# build `want` names (a version, or a commit of 7 or more digits; "" for the
# channel's newest), from the manifest or its history; nothing if none.
pick() {
  awk -v want="$1" -v arch="$arch" '
    function done() {
      if (ver != "" && file != "" && (want == "" ? blk == 0 : (ver == want || (length(want) >= 7 && index(commit, want) == 1)))) {
        print ver, url, file, sha; found = 1; exit
      }
      ver = ""; url = ""; commit = ""; file = ""; sha = ""
    }
    function val() { v = $0; sub(/^[^=]*= *"/, "", v); sub(/".*$/, "", v); return v }
    BEGIN { blk = 0; tbl = "" }
    /^\[\[history\]\]/ { done(); blk++; tbl = ""; next }
    /^\[/ { tbl = $0; next }
    tbl == "" && /^version = / { ver = val() }
    tbl == "" && /^commit = /  { commit = val() }
    tbl == "" && /^url = /     { url = val() }
    (tbl == "[bundle." arch "]" || tbl == "[history.bundle." arch "]") && /^file = /   { file = val() }
    (tbl == "[bundle." arch "]" || tbl == "[history.bundle." arch "]") && /^sha256 = / { sha = val() }
    END { if (!found) done() }' "$2"
}
want=""
[ "$VERSION" = "latest" ] || want="${VERSION#v}"
manifest=0
if dl "${TOOLCHAINS_URL}/${CHANNEL}.toml" "${tmp}/channel.toml" 2>/dev/null \
   && dl "${TOOLCHAINS_URL}/${CHANNEL}.toml.sig" "${tmp}/channel.toml.sig" 2>/dev/null; then
  manifest=1
elif [ "$CHANNEL" = main ]; then
  err "could not download the main channel's manifest from ${TOOLCHAINS_URL}"
fi
if [ "$manifest" = 1 ]; then
  if have ssh-keygen && ssh-keygen -Y verify 2>&1 | grep -q namespace; then
    printf 'stenopos-ci %s\n' "$PUBLISHER_KEY" > "${tmp}/signers"
    ssh-keygen -Y verify -f "${tmp}/signers" -I stenopos-ci -n stenopos-toolchain \
        -s "${tmp}/channel.toml.sig" < "${tmp}/channel.toml" >/dev/null 2>&1 \
      || err "the ${CHANNEL} manifest is not signed by the Stenopos publisher key"
    info "The ${CHANNEL} manifest is signed by the Stenopos publisher key."
    signed=1
  elif [ "${STENOPOS_REQUIRE_SIGNATURE:-0}" = "1" ]; then
    err "ssh-keygen (OpenSSH 8.1 or newer) is required to check the ${CHANNEL} manifest (STENOPOS_REQUIRE_SIGNATURE=1)"
  else
    info "warning: ssh-keygen (OpenSSH 8.1 or newer) not found; the ${CHANNEL} manifest's signature was NOT checked."
    signed=0
  fi
  expires="$(sed -n 's/^expires = "\(.*\)"/\1/p' "${tmp}/channel.toml")"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  awk -v a="$now" -v b="$expires" 'BEGIN { exit !(a < b) }' \
    || err "the ${CHANNEL} manifest expired at ${expires}: a mirror that stopped updating, or one held back"
  got="$(pick "$want" "${tmp}/channel.toml")"
  [ -n "$got" ] || err "the ${CHANNEL} channel has no ${want:-current} build for ${arch}"
  set -- $got
  VERSION="$1"; base="${2%/}"; asset="$3"; asset_sha="$4"
  case "$asset" in */*|.*) err "the ${CHANNEL} manifest names a bad file: ${asset}" ;; esac
  [ "$CHANNEL" = release ] && VERSION="v${VERSION#v}"
else
  # No release manifest yet: the newest release from GitHub's list.
  asset_sha=""
  signed=0
  if [ "$VERSION" = "latest" ]; then
    info "Resolving the newest release..."
    # releases/latest skips pre-releases; the list is newest first and includes
    # them (main-builds, the rolling pre-release of main's builds, is not one).
    VERSION="$(dl_stdout "https://api.github.com/repos/${REPO}/releases?per_page=10" \
      | grep '"tag_name"' | cut -d'"' -f4 | grep -vx main-builds | head -1)"
    [ -n "$VERSION" ] || err "could not resolve the newest release tag"
  fi
  base="https://github.com/${REPO}/releases/download/${VERSION}"
fi
info "Installing Stenopos ${VERSION} (${os}-${arch})"

# --- download the toolchain (and, for a release, its checksums and signature) --
if [ "$CHANNEL" = release ]; then
  base="https://github.com/${REPO}/releases/download/${VERSION}"
  # Releases from rc.5 on ship one bundle (stenopos, tagma, runtime, std); older
  # releases only the stenopos binary.
  bundle="syntagma-${VERSION#v}-${os}-${arch}.tar.gz"
  dl "${base}/SHA256SUMS"     "${tmp}/SHA256SUMS"    || err "download failed: SHA256SUMS"
  [ -n "$asset_sha" ] || { grep -q " ${bundle}\$" "${tmp}/SHA256SUMS" && asset="$bundle"; } || true
  dl "${base}/SHA256SUMS.asc" "${tmp}/SHA256SUMS.asc" || err "download failed: SHA256SUMS.asc"
else
  bundle="$asset"
fi
dl "${base}/${asset}" "${tmp}/${asset}" || err "download failed: ${asset}"

# --- verify the signature against the pinned release key -------------------
if [ "$CHANNEL" = main ]; then
  :
elif have gpg; then
  info "Verifying release signature..."
  gh="${tmp}/gnupg"; mkdir -m 700 "$gh"
  gpg --batch --quiet --homedir "$gh" --import 2>/dev/null <<'KEY' || err "could not load the release key"
-----BEGIN PGP PUBLIC KEY BLOCK-----

mDMEat+E0xYJKwYBBAHaRw8BAQdAw2/MVOYQEL6NclXUZeoj0zHKGtBWCWEdZPZG
Cg5lMCG0MFN0ZW5vcG9zIFJlbGVhc2UgU2lnbmluZyA8Y2FkYW1oYXJwZXJAZ21h
aWwuY29tPoiZBBMWCgBBFiEEIcvHw/Zt+v3QOFUV5fvShIOVG8sFAmrfhNMCGwEF
CQWjmoAFCwkIBwICIgIGFQoJCAsCBBYCAwECHgcCF4AACgkQ5fvShIOVG8ukfgEA
3ucRMrTz+qdaZsISQnQbuNdQXh46hFyv54groSM1vhQBAP1+cxGcGJesBeFy1nz/
GOsdBmjYlYZX7YJj61Dc1n8MuDMEat+FkRYJKwYBBAHaRw8BAQdAhxVpGfAt0Aj3
HQrR2P7Ne/R8ZmlLHxttIpu70kWnQUyI9QQYFgoAJhYhBCHLx8P2bfr90DhVFeX7
0oSDlRvLBQJq34WRAhsCBQkDwmcAAIEJEOX70oSDlRvLdiAEGRYKAB0WIQRHquLx
kK/7gGeEnta6LogGkWXdwQUCat+FkQAKCRC6LogGkWXdwSLHAP9GO3vR0nVWX9dJ
8AU4doPmkPs+EAxnsXaGt9tVFKNTCwD/aQs5gPLqZFFYPc+FSgReBBYaxubEM+i+
nLnlq/ANsgSzCQEA3+sTbMzhZ4W7i35WVcxP5tFKwlFI1BcO2pT/TzmtXTYA/0dI
xWlcbx+mUfmIWs4xS+wbex4KzRwnytPhaVlIXh8CuDMEat+FsRYJKwYBBAHaRw8B
AQdACxFisV3IEw15GLw5kEU5XcNy5oweSYlx9EdUx/2lbMqI9QQYFgoAJhYhBCHL
x8P2bfr90DhVFeX70oSDlRvLBQJq34WxAhsCBQkDwmcAAIEJEOX70oSDlRvLdiAE
GRYKAB0WIQS+E7MkQHxXbs0FQkEcOQdihu0EZwUCat+FsQAKCRAcOQdihu0EZyTP
AP9WpP1bqgsLooSxNICgKXxOA0wEwL1/FwYuCVzSzLWSYQEAuvZGRNZaia/OZn+2
baQKze7UPZ/ezgFQdVl2UGEGfwiBvgEArviOg9k5wCVMRvoJyJ4ivAazZj4l7IN0
ANFpQCox660BANZAandy/0HweH1XF2IUDvuD7EQi8qka3dWCaspFpDEI
=Y+A9
-----END PGP PUBLIC KEY BLOCK-----
KEY
  gpg --batch --homedir "$gh" --status-fd 1 --verify "${tmp}/SHA256SUMS.asc" "${tmp}/SHA256SUMS" 2>/dev/null \
    | grep -q "^\[GNUPG:\] VALIDSIG .* ${RELEASE_KEY_FPR}\$" \
    || err "SHA256SUMS is not signed by the Stenopos release key ${RELEASE_KEY_FPR}"
  info "Signed by the Stenopos release key ${RELEASE_KEY_FPR}."
elif [ "${STENOPOS_REQUIRE_SIGNATURE:-0}" = "1" ]; then
  err "gpg is required to check the release signature (STENOPOS_REQUIRE_SIGNATURE=1)"
elif [ "$signed" = 1 ]; then
  info "note: gpg not found; the release key's signature was not checked (the signed manifest was)."
else
  info "warning: gpg not found; the release signature was NOT checked (SHA-256 only)."
fi

# --- verify checksum -------------------------------------------------------
info "Verifying SHA-256..."
sha_of() { if have sha256sum; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
if [ -n "$asset_sha" ]; then
  [ "$(sha_of "${tmp}/${asset}")" = "$asset_sha" ] \
    || err "${asset} does not match the SHA-256 its signed manifest gives"
fi
if [ "$CHANNEL" = release ]; then
  ( cd "$tmp" && grep " ${asset}\$" SHA256SUMS | { have sha256sum && sha256sum -c - || shasum -a 256 -c -; } ) \
    || err "checksum verification failed"
fi

# --- choose an install dir -------------------------------------------------
dest="${STENOPOS_INSTALL:-/usr/local/bin}"
if [ ! -w "$dest" ] 2>/dev/null && [ "$dest" = "/usr/local/bin" ]; then
  if have sudo; then
    SUDO="sudo"
  else
    dest="${HOME}/.local/bin"; SUDO=""
    mkdir -p "$dest"
    info "note: /usr/local/bin not writable; installing to $dest (ensure it is on your PATH)"
  fi
else
  SUDO=""
  mkdir -p "$dest" 2>/dev/null || true
fi

# --- install ---------------------------------------------------------------
if [ "$asset" = "$bundle" ]; then
  mkdir -p "${tmp}/x" && tar -xzf "${tmp}/${asset}" -C "${tmp}/x" || err "could not unpack ${asset}"
  top="$(find "${tmp}/x" -mindepth 1 -maxdepth 1 -type d | head -1)"
  [ -n "$top" ] || err "${asset} holds no toolchain directory"
  lib="$(dirname "$dest")/lib/stenopos"
  ${SUDO} mkdir -p "$lib" || err "could not create ${lib}"
  ${SUDO} rm -rf "${lib}/std" "${lib}/stenopos_runtime.c"
  ${SUDO} rm -f "${lib}"/stenopos_runtime.c*.o
  ${SUDO} cp -R "${top}/lib/stenopos/." "$lib/" || err "could not install to ${lib}"
  # What this build is (its version, X+main.<date>.<commit> for a build of
  # main), where tagma looks for it.
  ${SUDO} rm -f "${lib}/BUILD-INFO"
  if [ -f "${top}/BUILD-INFO" ]; then ${SUDO} cp "${top}/BUILD-INFO" "${lib}/BUILD-INFO"; fi
  for cmd in stenopos tagma; do
    ${SUDO} install -m 0755 "${top}/bin/${cmd}" "${dest}/${cmd}" \
      || err "could not install to ${dest} (try STENOPOS_INSTALL=\$HOME/.local/bin)"
  done
  # Build the runtime once now, while we can write ${lib}: every program links
  # it, and a compiler run by a user who can't write there would otherwise
  # build it into ~/.cache/stenopos (rc.7 and older stopped with "Permission
  # denied"). Needs a C compiler, as every build does; skipped quietly without.
  printf 'func main() -> void {\n}\n' > "${tmp}/warm.sten"
  rt_ok=1
  for mode in "" "--release"; do
    ${SUDO} "${dest}/stenopos" build "${tmp}/warm.sten" "${tmp}/warm" ${mode} >/dev/null 2>&1 || rt_ok=0
  done
  [ "$rt_ok" = 1 ] || info "note: the runtime wasn't built now (is a C compiler installed?); the first build does it"
  # Tab completion for both commands, where each shell looks under the
  # prefix (bash-completion, zsh's site-functions, fish's vendor
  # completions). Releases before `completions` existed skip this.
  share="$(dirname "$dest")/share"
  done_shells=""
  for sh in bash zsh fish; do
    ok=1
    for cmd in stenopos tagma; do
      case "$sh" in
        bash) to="${share}/bash-completion/completions/${cmd}" ;;
        zsh)  to="${share}/zsh/site-functions/_${cmd}" ;;
        fish) to="${share}/fish/vendor_completions.d/${cmd}.fish" ;;
      esac
      "${dest}/${cmd}" completions "$sh" > "${tmp}/completion" 2>/dev/null \
        && ${SUDO} mkdir -p "$(dirname "$to")" 2>/dev/null \
        && ${SUDO} install -m 0644 "${tmp}/completion" "$to" 2>/dev/null \
        || ok=0
    done
    [ "$ok" = 1 ] && done_shells="${done_shells} ${sh}"
  done
  info ""
  info "Syntagma ${VERSION} installed: ${dest}/tagma, ${dest}/stenopos (runtime and std in ${lib})"
  if [ -n "$done_shells" ]; then
    info "Tab completion for stenopos and tagma:${done_shells} (in ${share}; \`tagma completions\` shows how to load it by hand)"
  fi
else
  ${SUDO} install -m 0755 "${tmp}/${asset}" "${dest}/stenopos" \
    || err "could not install to ${dest} (try STENOPOS_INSTALL=\$HOME/.local/bin)"
  info ""
  info "Stenopos ${VERSION} installed to ${dest}/stenopos"
fi
if have stenopos && [ "$(command -v stenopos)" = "${dest}/stenopos" ]; then
  stenopos version 2>/dev/null | tail -1 >&2 || true
else
  info "Add ${dest} to your PATH, then run: tagma new hello && cd hello && tagma run"
fi
info ""
info "Stenopos needs 'llc' (LLVM 14 or newer) and 'cc' (a C compiler) at compile time."
info "  Debian/Ubuntu:  sudo apt-get install -y llvm clang"
info "  macOS (brew):   brew install llvm"
