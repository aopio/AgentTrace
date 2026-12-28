#!/bin/sh
# Offline tests for scripts/install.sh.
#
# Usage: ./scripts/test_install.sh
#
# No network access is required: dry-run tests run with curl/wget stubbed out,
# and install tests use a local file:// mirror of mock release assets.

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALLER="${SCRIPT_DIR}/install.sh"
REPO_URL="https://github.com/aopio/AgentTrace"

PASS=0
FAIL=0
SKIP=0

WORK_DIR="$(mktemp -d 2>/dev/null || mktemp -d -t agent-trace-test)"
cleanup() {
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

OUT="${WORK_DIR}/out.txt"

pass() {
    PASS=$((PASS + 1))
    printf 'ok   - %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    printf 'FAIL - %s\n' "$1"
    if [ -f "${OUT}" ]; then
        sed 's/^/       | /' "${OUT}"
    fi
}

skip() {
    SKIP=$((SKIP + 1))
    printf 'skip - %s\n' "$1"
}

# Stub curl/wget so any accidental network access in dry-run tests fails loudly.
STUB_DIR="${WORK_DIR}/stub-bin"
mkdir -p "${STUB_DIR}"
for tool in curl wget; do
    cat >"${STUB_DIR}/${tool}" <<'EOF'
#!/bin/sh
echo "network access attempted during offline test: $0 $*" >&2
exit 99
EOF
    chmod +x "${STUB_DIR}/${tool}"
done

# run_offline [VAR=value ...] -- [installer args...]
# Runs the installer with network tools stubbed; output captured in $OUT.
run_offline() {
    _envs=""
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do
        _envs="${_envs} $1"
        shift
    done
    [ $# -gt 0 ] && shift
    # shellcheck disable=SC2086 # intentional word splitting of VAR=value pairs
    env -u AGENT_TRACE_VERSION -u AGENT_TRACE_INSTALL_DIR -u AGENT_TRACE_DOWNLOAD_BASE_URL \
        PATH="${STUB_DIR}:${PATH}" ${_envs} sh "${INSTALLER}" "$@" >"${OUT}" 2>&1
}

# run_real [VAR=value ...] -- [installer args...]  (real PATH, used with file:// mirror)
run_real() {
    _envs=""
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do
        _envs="${_envs} $1"
        shift
    done
    [ $# -gt 0 ] && shift
    # shellcheck disable=SC2086 # intentional word splitting of VAR=value pairs
    env -u AGENT_TRACE_VERSION -u AGENT_TRACE_INSTALL_DIR \
        ${_envs} sh "${INSTALLER}" "$@" >"${OUT}" 2>&1
}

out_has() {
    grep -F -- "$1" "${OUT}" >/dev/null 2>&1
}

sha256_hex() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

echo "# Testing ${INSTALLER}"

# --- 1. Syntax --------------------------------------------------------------
if sh -n "${INSTALLER}" >"${OUT}" 2>&1; then
    pass "sh -n install.sh"
else
    fail "sh -n install.sh"
fi

# --- 2. Help ----------------------------------------------------------------
for flag in --help -h; do
    if run_offline -- "${flag}" && out_has "USAGE:" && out_has "AGENT_TRACE_VERSION" &&
        out_has "AGENT_TRACE_INSTALL_DIR" && out_has "--dry-run"; then
        pass "${flag} exits 0 and prints usage + env vars"
    else
        fail "${flag} exits 0 and prints usage + env vars"
    fi
done

if run_offline -- --bogus-flag; then
    fail "unknown flag exits non-zero"
else
    pass "unknown flag exits non-zero"
fi

# --- 3. Dry-run version resolution -----------------------------------------
expected_url="${REPO_URL}/releases/download/v0.1.0/agent-trace-v0.1.0-x86_64-unknown-linux-gnu.tar.gz"
for ver in 0.1.0 v0.1.0; do
    name="--dry-run --version ${ver} resolves v0.1.0 URLs"
    if run_offline AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
        HOME="${WORK_DIR}/home" -- --dry-run --version "${ver}" &&
        out_has "archive_url:   ${expected_url}" &&
        out_has "checksum_url:  ${expected_url}.sha256" &&
        out_has "install_dir:   ${WORK_DIR}/home/.local/bin" &&
        ! out_has "{version}" && ! out_has "vv0" && ! out_has "XxAndrewOxX"; then
        pass "${name}"
    else
        fail "${name}"
    fi
done

if run_offline AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
    AGENT_TRACE_VERSION=v0.1.0 -- --dry-run && out_has "archive_url:   ${expected_url}"; then
    pass "AGENT_TRACE_VERSION env var is honored"
else
    fail "AGENT_TRACE_VERSION env var is honored"
fi

if run_offline AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
    AGENT_TRACE_VERSION=9.9.9 -- --dry-run --version=0.1.0 &&
    out_has "archive_url:   ${expected_url}"; then
    pass "--version flag overrides AGENT_TRACE_VERSION"
else
    fail "--version flag overrides AGENT_TRACE_VERSION"
fi

if run_offline AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
    AGENT_TRACE_INSTALL_DIR=/opt/env-dir -- --dry-run --version 0.1.0 --install-dir /tmp/flag-dir &&
    out_has "install_dir:   /tmp/flag-dir"; then
    pass "--install-dir overrides AGENT_TRACE_INSTALL_DIR"
else
    fail "--install-dir overrides AGENT_TRACE_INSTALL_DIR"
fi

if run_offline AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
    AGENT_TRACE_INSTALL_DIR=/opt/env-dir -- --dry-run --version 0.1.0 &&
    out_has "install_dir:   /opt/env-dir"; then
    pass "AGENT_TRACE_INSTALL_DIR env var is honored"
else
    fail "AGENT_TRACE_INSTALL_DIR env var is honored"
fi

if run_offline AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
    -- --dry-run --version 'not-a-version'; then
    fail "invalid version is rejected"
elif out_has "invalid version"; then
    pass "invalid version is rejected"
else
    fail "invalid version is rejected"
fi

# --- 4. Platform mapping ----------------------------------------------------
# Format: OS ARCH EXPECTED_TARGET
while read -r os arch want; do
    [ -n "${os}" ] || continue
    name="platform ${os}/${arch} -> ${want}"
    if run_offline AGENT_TRACE_TEST_OS="${os}" AGENT_TRACE_TEST_ARCH="${arch}" \
        -- --dry-run --version 0.1.0 &&
        out_has "target:        ${want}" &&
        out_has "/v0.1.0/agent-trace-v0.1.0-${want}.tar.gz"; then
        pass "${name}"
    else
        fail "${name}"
    fi
done <<'EOF'
Linux x86_64 x86_64-unknown-linux-gnu
Linux amd64 x86_64-unknown-linux-gnu
Darwin x86_64 x86_64-apple-darwin
Darwin arm64 aarch64-apple-darwin
Darwin aarch64 aarch64-apple-darwin
EOF

# Platforms without a CI-built binary must fail cleanly with a cargo fallback.
# Linux aarch64 is detected but not currently built by .github/workflows/release.yml.
while read -r os arch; do
    [ -n "${os}" ] || continue
    name="unsupported platform ${os}/${arch} exits non-zero with fallback hint"
    if run_offline AGENT_TRACE_TEST_OS="${os}" AGENT_TRACE_TEST_ARCH="${arch}" \
        -- --dry-run --version 0.1.0; then
        fail "${name}"
    elif out_has "${os} ${arch}" && out_has "cargo install --path . --locked" &&
        ! out_has "archive_url:"; then
        pass "${name}"
    else
        fail "${name}"
    fi
done <<'EOF'
Linux aarch64
Linux riscv64
FreeBSD x86_64
MINGW64_NT-10.0 x86_64
EOF

# --- 5. Checksum verification (offline file:// mirror) ----------------------
if ! command -v curl >/dev/null 2>&1; then
    skip "checksum/install tests (curl not installed; needed for file:// mirror)"
elif ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
    skip "checksum/install tests (no sha256sum or shasum)"
else
    target="x86_64-unknown-linux-gnu"
    asset="agent-trace-v0.1.0-${target}.tar.gz"
    payload="${WORK_DIR}/payload"
    mkdir -p "${payload}"
    cat >"${payload}/agent-trace" <<'EOF'
#!/bin/sh
echo "agent-trace 0.1.0 (mock)"
EOF
    chmod 644 "${payload}/agent-trace" # installer must set the exec bit itself
    echo "mock readme" >"${payload}/README.md"

    make_mirror() {
        # make_mirror <dir> <checksum-mode: pair|bare|tampered>
        _rel="$1/v0.1.0"
        mkdir -p "${_rel}"
        (cd "${payload}" && tar -czf "${_rel}/${asset}" agent-trace README.md)
        _hash="$(sha256_hex "${_rel}/${asset}")"
        case "$2" in
            pair) printf '%s  %s\n' "${_hash}" "${asset}" >"${_rel}/${asset}.sha256" ;;
            bare) printf '%s\n' "${_hash}" >"${_rel}/${asset}.sha256" ;;
            tampered)
                printf '%s  %s\n' \
                    "0000000000000000000000000000000000000000000000000000000000000000" \
                    "${asset}" >"${_rel}/${asset}.sha256"
                ;;
        esac
    }

    for mode in pair bare; do
        mirror="${WORK_DIR}/mirror-${mode}"
        dest="${WORK_DIR}/install-${mode}/nested/bin"
        make_mirror "${mirror}" "${mode}"
        name="valid checksum (${mode} format) installs executable binary"
        if run_real AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
            AGENT_TRACE_DOWNLOAD_BASE_URL="file://${mirror}" \
            -- --version v0.1.0 --install-dir "${dest}" &&
            out_has "checksum verified" &&
            [ -x "${dest}/agent-trace" ] &&
            "${dest}/agent-trace" | grep -F "agent-trace 0.1.0 (mock)" >/dev/null; then
            pass "${name}"
        else
            fail "${name}"
        fi
    done

    # shellcheck disable=SC2016 # literal $PATH is expected in the hint
    if out_has 'export PATH="'"${WORK_DIR}/install-bare/nested/bin"':$PATH"'; then
        pass "prints export PATH hint when install dir is not on PATH"
    else
        fail "prints export PATH hint when install dir is not on PATH"
    fi

    dest="${WORK_DIR}/install-onpath"
    if run_real PATH="${dest}:${PATH}" AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
        AGENT_TRACE_DOWNLOAD_BASE_URL="file://${WORK_DIR}/mirror-pair" \
        -- --version 0.1.0 --install-dir "${dest}" && ! out_has "export PATH="; then
        pass "no PATH hint when install dir is already on PATH"
    else
        fail "no PATH hint when install dir is already on PATH"
    fi

    mirror="${WORK_DIR}/mirror-tampered"
    dest="${WORK_DIR}/install-tampered"
    make_mirror "${mirror}" tampered
    name="tampered checksum fails and installs nothing"
    if run_real AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
        AGENT_TRACE_DOWNLOAD_BASE_URL="file://${mirror}" \
        -- --version 0.1.0 --install-dir "${dest}"; then
        fail "${name}"
    elif out_has "checksum mismatch" && [ ! -e "${dest}/agent-trace" ]; then
        pass "${name}"
    else
        fail "${name}"
    fi

    name="missing release asset fails cleanly"
    if run_real AGENT_TRACE_TEST_OS=Linux AGENT_TRACE_TEST_ARCH=x86_64 \
        AGENT_TRACE_DOWNLOAD_BASE_URL="file://${WORK_DIR}/mirror-pair" \
        -- --version 9.9.9 --install-dir "${WORK_DIR}/install-missing"; then
        fail "${name}"
    elif out_has "failed to download" && [ ! -e "${WORK_DIR}/install-missing/agent-trace" ]; then
        pass "${name}"
    else
        fail "${name}"
    fi
fi

# --- Summary ----------------------------------------------------------------
echo
printf '# passed: %d, failed: %d, skipped: %d\n' "${PASS}" "${FAIL}" "${SKIP}"
[ "${FAIL}" -eq 0 ]
