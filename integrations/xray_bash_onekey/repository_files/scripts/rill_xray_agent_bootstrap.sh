#!/usr/bin/env bash
set -euo pipefail
TMP=$(mktemp -d /tmp/rill-xray-agent.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
EXPECTED_SHA256=${RILL_XRAY_AGENT_BUNDLE_SHA256:-}
BUNDLE=${RILL_XRAY_AGENT_BUNDLE_FILE:-}
if [[ -z "$BUNDLE" && -n "${RILL_XRAY_AGENT_BUNDLE_URL:-}" ]]; then
    BUNDLE="$TMP/bundle.tar.gz"
    curl -fsSL --connect-timeout 10 --max-time 120 --retry 2 \
      "$RILL_XRAY_AGENT_BUNDLE_URL" -o "$BUNDLE"
fi
[[ -n "$BUNDLE" && -f "$BUNDLE" ]] || { echo 'Rill bundle 未明确指定（需要 RILL_XRAY_AGENT_BUNDLE_FILE 或 RILL_XRAY_AGENT_BUNDLE_URL）' >&2; exit 64; }
[[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo 'Rill bundle SHA-256 未明确指定' >&2; exit 64; }
actual=$(sha256sum "$BUNDLE" | awk '{print $1}')
[[ "$actual" == "$EXPECTED_SHA256" ]] || { echo 'Rill 安装包 SHA-256 校验不匹配' >&2; exit 65; }

# ---------------------------------------------------------------------------
# Independent native bootstrap trust anchor.
#
# RILL_XRAY_AGENT_HELPER_FILE is the already-downloaded static helper for this
# host; RILL_XRAY_AGENT_HELPER_SHA256 MUST come from an external trusted pin
# (immutable release checksum/manifest or downstream-reviewed pin), never from
# the bundle being verified. The helper then verifies the outer bundle digest,
# decompresses and validates every member before invoking system tar.
#
# For compatibility with an already verified local helper, callers may set
# RILL_XRAY_AGENT_INSTALL_HELPER directly to an executable whose identity they
# independently established. There is deliberately no Python fallback.
HELPER=${RILL_XRAY_AGENT_INSTALL_HELPER:-${RILL_XRAY_AGENT_HELPER_FILE:-}}
if [[ -z "$HELPER" ]]; then
    echo '缺少独立可信 native bootstrap helper（RILL_XRAY_AGENT_HELPER_FILE + RILL_XRAY_AGENT_HELPER_SHA256）' >&2
    exit 64
fi
if [[ -n "${RILL_XRAY_AGENT_HELPER_SHA256:-}" ]]; then
    [[ "$RILL_XRAY_AGENT_HELPER_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo 'helper SHA-256 无效' >&2; exit 64; }
    helper_sha=$(sha256sum "$HELPER" | awk '{print $1}')
    [[ "$helper_sha" == "$RILL_XRAY_AGENT_HELPER_SHA256" ]] || { echo 'native bootstrap helper SHA-256 不匹配' >&2; exit 65; }
elif [[ -z "${RILL_XRAY_AGENT_INSTALL_HELPER:-}" ]]; then
    echo 'RILL_XRAY_AGENT_HELPER_SHA256 必须由外部可信 pin 提供' >&2
    exit 64
fi
# The helper must be a real regular file owned by the invoking root (or by the
# unprivileged caller), never a symlink: a symlink could be repointed between
# the digest check and exec.
[[ -f "$HELPER" && ! -L "$HELPER" ]] || { echo 'native bootstrap helper 必须是普通文件（拒绝符号链接）' >&2; exit 65; }
helper_owner=$(stat -c %u "$HELPER" 2>/dev/null || stat -f %u "$HELPER" 2>/dev/null || echo '')
if [[ "$(id -u)" == "0" && "$helper_owner" != "0" ]]; then
    echo 'native bootstrap helper 必须由 root 拥有' >&2
    exit 65
fi
[[ -x "$HELPER" ]] || { echo 'native bootstrap helper 不可执行' >&2; exit 65; }
# Re-check the digest of the exact path we are about to execute (the checks
# above already established an external trusted pin for its bytes).
if [[ -n "${RILL_XRAY_AGENT_HELPER_SHA256:-}" ]]; then
    [[ "$(sha256sum "$HELPER" | awk '{print $1}')" == "$RILL_XRAY_AGENT_HELPER_SHA256" ]] || {
        echo 'native bootstrap helper SHA-256 在执行前复核失败' >&2
        exit 65
    }
fi

mkdir "$TMP/tree"
"$HELPER" bundle --file "$BUNDLE" --sha256 "$EXPECTED_SHA256" --extract "$TMP/tree"
bash "$TMP/tree/scripts/rill_xray_agent_install.sh" "$@"
