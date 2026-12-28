#!/bin/sh
# Agent Trace installer.
#
# Downloads a prebuilt `agent-trace` binary from GitHub Releases, verifies its
# SHA-256 checksum, and installs it into a user-writable directory (no sudo).
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/aopio/AgentTrace/main/scripts/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/aopio/AgentTrace/main/scripts/install.sh | sh -s -- --version 0.1.0
#   ./scripts/install.sh --dry-run
#
# Release asset naming (produced by scripts/package_release.py in CI):
#   agent-trace-v<version>-<target>.tar.gz
#   agent-trace-v<version>-<target>.tar.gz.sha256   ("<hash>  <filename>")

set -eu

REPO="aopio/AgentTrace"
BINARY_NAME="agent-trace"
GITHUB_URL="https://github.com/${REPO}"
GITHUB_API_LATEST="https://api.github.com/repos/${REPO}/releases/latest"

# Globals populated by parse_args / main.
VERSION=""
INSTALL_DIR=""
DRY_RUN=0
TMP_DIR=""

say() {
    printf 'agent-trace-install: %s\n' "$*"
}

err() {
    printf 'agent-trace-install: error: %s\n' "$*" >&2
}

die() {
    err "$@"
    exit 1
}

usage() {
    cat <<EOF
Agent Trace installer

Downloads a prebuilt ${BINARY_NAME} binary from ${GITHUB_URL}/releases,
verifies its SHA-256 checksum, and installs it without sudo.

USAGE:
    install.sh [OPTIONS]
    curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | sh -s -- [OPTIONS]

OPTIONS:
    --version <vX.Y.Z|X.Y.Z>   Install a specific release (default: latest release)
    --install-dir <path>       Install directory (default: \$HOME/.local/bin)
    --dry-run                  Print the resolved version, target, URLs and install
                               directory without downloading or writing files
    -h, --help                 Print this help and exit

ENVIRONMENT:
    AGENT_TRACE_VERSION        Same as --version (the flag takes precedence)
    AGENT_TRACE_INSTALL_DIR    Same as --install-dir (the flag takes precedence)
    AGENT_TRACE_DOWNLOAD_BASE_URL
                               Override the release download base URL (for mirrors
                               and offline testing). Assets are fetched from
                               <base>/v<version>/<asset>.
                               Default: ${GITHUB_URL}/releases/download

SUPPORTED PLATFORMS:
    Linux  x86_64              x86_64-unknown-linux-gnu
    macOS  x86_64              x86_64-apple-darwin
    macOS  arm64 (Apple)       aarch64-apple-darwin

Other platforms can build from source:
    cargo install --path . --locked
EOF
}

cleanup() {
    if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then
        rm -rf "${TMP_DIR}"
    fi
}

has_cmd() {
    command -v "$1" >/dev/null 2>&1
}

# normalize_version <raw>: strip a leading "v" and validate the result.
normalize_version() {
    _raw="$1"
    _ver="${_raw#v}"
    case "${_ver}" in
        "" | *[!0-9A-Za-z.+-]*)
            die "invalid version '${_raw}' (expected vX.Y.Z or X.Y.Z)"
            ;;
        [0-9]*.[0-9]*.[0-9]*) ;;
        *)
            die "invalid version '${_raw}' (expected vX.Y.Z or X.Y.Z)"
            ;;
    esac
    printf '%s\n' "${_ver}"
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -h | --help)
                usage
                exit 0
                ;;
            --dry-run)
                DRY_RUN=1
                ;;
            --version)
                [ $# -ge 2 ] || die "--version requires a value"
                VERSION="$2"
                shift
                ;;
            --version=*)
                VERSION="${1#--version=}"
                ;;
            --install-dir)
                [ $# -ge 2 ] || die "--install-dir requires a value"
                INSTALL_DIR="$2"
                shift
                ;;
            --install-dir=*)
                INSTALL_DIR="${1#--install-dir=}"
                ;;
            *)
                err "unknown argument: $1"
                usage >&2
                exit 2
                ;;
        esac
        shift
    done
}

# detect_target: print the Rust target triple for this machine, matching the
# CI release matrix in .github/workflows/release.yml. AGENT_TRACE_TEST_OS and
# AGENT_TRACE_TEST_ARCH override uname output (used by scripts/test_install.sh).
detect_target() {
    _os="${AGENT_TRACE_TEST_OS:-$(uname -s)}"
    _arch="${AGENT_TRACE_TEST_ARCH:-$(uname -m)}"

    case "${_arch}" in
        x86_64 | amd64) _arch_norm="x86_64" ;;
        aarch64 | arm64) _arch_norm="aarch64" ;;
        *) _arch_norm="" ;;
    esac

    _target=""
    case "${_os}" in
        Linux)
            case "${_arch_norm}" in
                x86_64) _target="x86_64-unknown-linux-gnu" ;;
                # aarch64-unknown-linux-gnu is not built by CI yet.
            esac
            ;;
        Darwin)
            case "${_arch_norm}" in
                x86_64) _target="x86_64-apple-darwin" ;;
                aarch64) _target="aarch64-apple-darwin" ;;
            esac
            ;;
    esac

    if [ -z "${_target}" ]; then
        err "no prebuilt ${BINARY_NAME} binary for this platform: ${_os} ${_arch}"
        err "prebuilt targets: x86_64-unknown-linux-gnu, x86_64-apple-darwin, aarch64-apple-darwin"
        err "build from source instead (from a clone of ${GITHUB_URL}):"
        err "    cargo install --path . --locked"
        exit 1
    fi
    printf '%s\n' "${_target}"
}

# download <url> <dest>
download() {
    if has_cmd curl; then
        curl --proto '=https,file' --tlsv1.2 -fsSL --retry 3 -o "$2" "$1"
    elif has_cmd wget; then
        wget -q -O "$2" "$1"
    else
        die "neither curl nor wget is installed; cannot download $1"
    fi
}

# fetch_stdout <url>
fetch_stdout() {
    if has_cmd curl; then
        curl --proto '=https' --tlsv1.2 -fsSL --retry 3 \
            -H 'Accept: application/vnd.github+json' "$1"
    elif has_cmd wget; then
        wget -q -O - --header='Accept: application/vnd.github+json' "$1"
    else
        die "neither curl nor wget is installed; cannot query $1"
    fi
}

resolve_latest_version() {
    _json="$(fetch_stdout "${GITHUB_API_LATEST}" 2>/dev/null)" || _json=""
    _tag="$(printf '%s\n' "${_json}" |
        sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
        head -n 1)"

    if [ -z "${_tag}" ] && has_cmd curl; then
        # Fall back to the /releases/latest redirect (avoids API rate limits).
        _effective="$(curl --proto '=https' --tlsv1.2 -fsSL -o /dev/null \
            -w '%{url_effective}' "${GITHUB_URL}/releases/latest" 2>/dev/null)" || _effective=""
        case "${_effective}" in
            */releases/tag/*) _tag="${_effective##*/releases/tag/}" ;;
        esac
    fi

    if [ -z "${_tag}" ]; then
        err "could not determine the latest release of ${REPO}"
        err "pass an explicit version, e.g. --version 0.1.0 (or set AGENT_TRACE_VERSION)"
        exit 1
    fi
    printf '%s\n' "${_tag}"
}

# sha256_of <file>: print the lowercase hex SHA-256 of a file.
sha256_of() {
    if has_cmd sha256sum; then
        sha256sum "$1" | awk '{print $1}'
    elif has_cmd shasum; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        return 127
    fi
}

# verify_checksum <archive> <checksum-file>
# Accepts both a bare hash and "<hash>  <filename>" formats.
verify_checksum() {
    _archive="$1"
    _sumfile="$2"

    if ! has_cmd sha256sum && ! has_cmd shasum; then
        die "neither sha256sum nor shasum is installed; cannot verify download"
    fi

    _expected="$(awk 'NF { print $1; exit }' "${_sumfile}" | tr 'A-F' 'a-f')"
    case "${_expected}" in
        "" | *[!0-9a-f]*)
            die "checksum file $(basename "${_sumfile}") is malformed"
            ;;
    esac
    [ "${#_expected}" -eq 64 ] || die "checksum file $(basename "${_sumfile}") is malformed"

    _actual="$(sha256_of "${_archive}")" || die "failed to compute SHA-256 of ${_archive}"
    _actual="$(printf '%s' "${_actual}" | tr 'A-F' 'a-f')"

    if [ "${_expected}" != "${_actual}" ]; then
        err "checksum mismatch for $(basename "${_archive}")"
        err "  expected: ${_expected}"
        err "  actual:   ${_actual}"
        exit 1
    fi
}

path_contains() {
    case ":${PATH:-}:" in
        *":$1:"*) return 0 ;;
        *) return 1 ;;
    esac
}

main() {
    parse_args "$@"

    if [ -z "${VERSION}" ]; then
        VERSION="${AGENT_TRACE_VERSION:-}"
    fi
    if [ -z "${INSTALL_DIR}" ]; then
        if [ -n "${AGENT_TRACE_INSTALL_DIR:-}" ]; then
            INSTALL_DIR="${AGENT_TRACE_INSTALL_DIR}"
        else
            [ -n "${HOME:-}" ] || die "HOME is not set; pass --install-dir <path>"
            INSTALL_DIR="${HOME}/.local/bin"
        fi
    fi

    target="$(detect_target)"

    if [ -z "${VERSION}" ]; then
        VERSION="$(resolve_latest_version)"
    fi
    version="$(normalize_version "${VERSION}")"
    tag="v${version}"

    base_url="${AGENT_TRACE_DOWNLOAD_BASE_URL:-${GITHUB_URL}/releases/download}"
    base_url="${base_url%/}"
    asset="${BINARY_NAME}-${tag}-${target}.tar.gz"
    archive_url="${base_url}/${tag}/${asset}"
    checksum_url="${archive_url}.sha256"

    if [ "${DRY_RUN}" -eq 1 ]; then
        say "dry run (nothing will be downloaded or written)"
        printf 'repo:          %s\n' "${REPO}"
        printf 'version:       %s\n' "${tag}"
        printf 'target:        %s\n' "${target}"
        printf 'archive_url:   %s\n' "${archive_url}"
        printf 'checksum_url:  %s\n' "${checksum_url}"
        printf 'install_dir:   %s\n' "${INSTALL_DIR}"
        printf 'install_path:  %s\n' "${INSTALL_DIR}/${BINARY_NAME}"
        return 0
    fi

    has_cmd tar || die "tar is required but not installed"

    TMP_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t agent-trace-install)"
    trap cleanup EXIT
    trap 'cleanup; exit 130' INT
    trap 'cleanup; exit 143' TERM

    say "installing ${BINARY_NAME} ${tag} (${target})"
    say "downloading ${archive_url}"
    download "${archive_url}" "${TMP_DIR}/${asset}" ||
        die "failed to download ${archive_url}"
    download "${checksum_url}" "${TMP_DIR}/${asset}.sha256" ||
        die "failed to download ${checksum_url}"

    verify_checksum "${TMP_DIR}/${asset}" "${TMP_DIR}/${asset}.sha256"
    say "checksum verified"

    mkdir -p "${TMP_DIR}/extract"
    tar -xzf "${TMP_DIR}/${asset}" -C "${TMP_DIR}/extract" ||
        die "failed to extract ${asset}"

    extracted="${TMP_DIR}/extract/${BINARY_NAME}"
    if [ ! -f "${extracted}" ]; then
        extracted="$(find "${TMP_DIR}/extract" -type f -name "${BINARY_NAME}" | head -n 1)"
    fi
    if [ -z "${extracted}" ] || [ ! -f "${extracted}" ]; then
        die "archive ${asset} does not contain a ${BINARY_NAME} binary"
    fi

    mkdir -p "${INSTALL_DIR}" || die "could not create install directory ${INSTALL_DIR}"
    [ -w "${INSTALL_DIR}" ] ||
        die "install directory ${INSTALL_DIR} is not writable; choose another with --install-dir"

    dest="${INSTALL_DIR}/${BINARY_NAME}"
    staged="${INSTALL_DIR}/.${BINARY_NAME}.tmp.$$"
    cp "${extracted}" "${staged}" || die "failed to copy binary into ${INSTALL_DIR}"
    chmod 755 "${staged}"
    mv -f "${staged}" "${dest}" || {
        rm -f "${staged}"
        die "failed to install ${dest}"
    }

    say "installed ${dest}"

    if ! path_contains "${INSTALL_DIR}"; then
        say "${INSTALL_DIR} is not on your PATH. Add it by running:"
        # shellcheck disable=SC2016 # literal $PATH is intended in the hint
        printf '\n    export PATH="%s:$PATH"\n\n' "${INSTALL_DIR}"
        say "(add that line to your shell profile, e.g. ~/.profile, ~/.bashrc or ~/.zshrc)"
    fi

    say "run '${BINARY_NAME} --help' to get started"
}

# Wrapping everything in main protects against partially downloaded scripts
# when piped from curl.
main "$@"
