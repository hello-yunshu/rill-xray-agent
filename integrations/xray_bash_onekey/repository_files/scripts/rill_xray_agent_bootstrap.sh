#!/usr/bin/env bash
# Interpreter-free bootstrap: verify the canonical bundle, prove every member is
# an expected regular file, then run the shipped installer. No Python is
# required (the previous implementation used an embedded Python tar validator).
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

fail() { echo "Rill bundle 内容校验失败: $1" >&2; exit 65; }

# Every member must be a regular file: a symlink, hardlink, device, FIFO or
# directory entry is rejected before a single byte is extracted.
types=$(tar -tvzf "$BUNDLE" | awk '{print substr($1,1,1)}' | sort -u)
[[ "$types" == "-" ]] || fail "包含非普通文件成员（类型: ${types//$'\n'/ }）"

mapfile -t MEMBERS < <(tar -tzf "$BUNDLE")
(( ${#MEMBERS[@]} > 0 )) || fail 'bundle 为空'
# Duplicates (tar permits them; extraction would silently overwrite).
dups=$(printf '%s\n' "${MEMBERS[@]}" | sort | uniq -d)
[[ -z "$dups" ]] || fail "重复成员 ${dups%%$'\n'*}"

TRIPLES='x86_64-linux-musl aarch64-linux-musl arm-linux-musleabihf'
ENTRYPOINTS='rill-xray-agent rill-xray-agent-runtime rill-xray-agent-agent rill-xray-agent-apply rill-xray-agent-observe rill-xray-agent-auto-evaluate rill-xray-agent-root-policy rill-xray-agent-verify rill-xray-agent-inspect'
case_triple() { [[ " $TRIPLES " == *" $1 "* ]]; }
case_entry() { [[ " $ENTRYPOINTS " == *" $1 "* ]]; }

for name in "${MEMBERS[@]}"; do
    [[ "$name" != /* ]] || fail "绝对路径成员 $name"
    case "/$name/" in
        */../*|*/./*|*//*) fail "不安全路径成员 $name" ;;
    esac
    top=${name%%/*}
    case "$top" in
        rill_payload|scripts|systemd) continue ;;
        assets) ;;
        *) fail "未知顶层成员 $name" ;;
    esac
    rest=${name#assets/zig/}
    triple=${rest%%/*}
    case_triple "$triple" || fail "未知原生载荷架构 $name"
    tail=${rest#*/}
    case "$tail" in
        manifest.json|SHA256SUMS) continue ;;
        bin/*)
            entry=${tail#bin/}
            case_entry "$entry" || fail "非白名单原生入口 $name"
            ;;
        *) fail "未知原生载荷成员 $name" ;;
    esac
done

have() { local want=$1 m; for m in "${MEMBERS[@]}"; do [[ "$m" == "$want" ]] && return 0; done; return 1; }
have scripts/rill_xray_agent_install.sh || fail '缺少安装器脚本'
have scripts/rill_xray_agent_verify.sh || fail '缺少校验脚本'
have scripts/rill_xray_agent_manager.sh || fail '缺少管理脚本'
for triple in $TRIPLES; do
    have "assets/zig/$triple/manifest.json" || fail "缺少 $triple 原生载荷 manifest"
done

mkdir "$TMP/tree"
tar -xzf "$BUNDLE" -C "$TMP/tree" --no-same-owner --no-same-permissions
bash "$TMP/tree/scripts/rill_xray_agent_install.sh" "$@"
