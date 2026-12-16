#!/usr/bin/env bash
set -euo pipefail
SOURCE=$(cd -- "$(dirname -- "$0")" && pwd)
DESTDIR=${DESTDIR:-}
root() { printf '%s%s' "$DESTDIR" "$1"; }
[[ ${EUID:-$(id -u)} -eq 0 || -n "$DESTDIR" ]] || { echo '需要 root 权限' >&2; exit 77; }

UPGRADE=0
# Native-only release. The verified Zig implementation is the ONLY production
# implementation; the former Python payload is no longer shipped. `--impl zig`
# stays accepted as an idempotent no-op for existing automation, while
# `--impl python` / RILL_AGENT_IMPL=python are rejected with migration guidance
# instead of silently selecting another implementation.
IMPL=${RILL_AGENT_IMPL:-zig}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --upgrade) UPGRADE=1 ;;
        --impl) IMPL=${2:?--impl 需要 zig}; shift ;;
        --impl=*) IMPL=${1#*=} ;;
        -h|--help)
            echo '用法: rill_xray_agent_install.sh [--upgrade] [--impl zig]'
            echo '说明：正式版仅提供原生 Zig 实现；--impl python 已废弃。'
            exit 0 ;;
        *) echo "用法: $0 [--upgrade] [--impl zig]" >&2; exit 64 ;;
    esac
    shift
done
if [[ "$IMPL" == python ]]; then
    cat >&2 <<'EOF'
错误：Python 实现已从正式发布中移除，不能通过 --impl python / RILL_AGENT_IMPL=python 启用。
迁移：请直接运行本安装器（默认 --impl zig）。若要回到上一版本，请使用上一版本安装包并按 卸载→安装 回退；
      宿主配置、运行状态与事务数据位于 /etc/rill-xray-agent 与 /var/lib/rill-xray-agent-*，升级不会删除。
EOF
    exit 64
fi
if [[ "$IMPL" != zig ]]; then
    echo "未知实现: $IMPL（正式版仅支持 zig）" >&2
    exit 64
fi

# An upgrade is only valid for a real deployment. Residual config/state is
# deliberately insufficient: standalone uninstall may retain those paths.
if ((UPGRADE)); then
    if [[ ! -x "$(root /opt/rill-xray-agent/bin/rill-xray-agent)" ]]; then
        echo '拒绝升级：未检测到已安装的 Rill 执行组件' >&2
        exit 65
    fi
fi

SAVED_MODE=""
if ((UPGRADE)); then
    # Read the operator preference from the durable config before replacing
    # any payload. The old manager is not a compatibility boundary: it may be
    # missing, too old, or otherwise broken while the config remains valid.
    config_file="$(root /etc/rill-xray-agent/config.json)"
    if [[ ! -r "$config_file" ]]; then
        echo '拒绝升级：Rill config.json 不存在或不可读' >&2
        exit 65
    fi
    # No interpreter at this point: config.json is a flat operator document
    # produced by the manager/CLI with a top-level "mode" string. Read it with
    # shell and validate against the closed enum; anything else aborts.
    SAVED_MODE=$(sed -n 's/.*"mode"[[:space:]]*:[[:space:]]*"\([a-z-]*\)".*/\1/p' "$config_file" | head -n 1)
    case "$SAVED_MODE" in
        normal|observe-only|safe-disabled) ;;
        *) echo '拒绝升级：config.json 无效或工作模式非法' >&2; exit 65 ;;
    esac
fi

install -d -m 0750 \
  "$(root /etc/rill-xray-agent)" \
  "$(root /etc/rill-xray-agent/scripts)" \
  "$(root /var/lib/rill-xray-agent-runtime)" \
  "$(root /var/lib/rill-xray-agent-root/transactions)" \
  "$(root /var/lib/rill-xray-agent-xray/status)" \
  "$(root /var/lib/rill-xray-agent-xray/history)" \
  "$(root /run/rill-xray-agent)" \
  "$(root /opt/rill-xray-agent)" \
  "$(root /etc/systemd/system)" \
  "$(root /var/spool/rill-xray-agent-apply)"

exec 9>"$(root /run/rill-xray-agent/install.lock)"
flock -n 9 || { echo 'Rill 安装/升级事务正在运行' >&2; exit 75; }
TXN_ROOT="$(root /var/lib/rill-xray-agent-root/transactions)"
TXN_DIR=$(mktemp -d "$TXN_ROOT/.upgrade-XXXXXX")
trap 'rm -rf -- "$TXN_DIR"' EXIT
STAGE_DIR="$TXN_DIR/candidate"
BACKUP_DIR="$TXN_DIR/backup"
mkdir -p "$STAGE_DIR/opt/rill-xray-agent" "$STAGE_DIR/etc/rill-xray-agent/scripts" "$STAGE_DIR/etc/systemd/system" "$STAGE_DIR/var/spool/rill-xray-agent-apply"
cp -a "$SOURCE/../rill_payload/." "$STAGE_DIR/opt/rill-xray-agent/"
for file in rill_xray_agent_manager.sh rill_xray_agent_install.sh rill_xray_agent_verify.sh rill_xray_agent_uninstall.sh rill_xray_agent_bootstrap.sh; do
    [[ -f "$SOURCE/$file" ]] && install -m 0755 "$SOURCE/$file" "$STAGE_DIR/etc/rill-xray-agent/scripts/$file"
done
for unit in "$SOURCE"/../systemd/*; do
    [[ -f "$unit" ]] && install -m 0644 "$unit" "$STAGE_DIR/etc/systemd/system/$(basename "$unit")"
done

# ---------------------------------------------------------------- native impl
# Resolve, verify and stage the native Zig entrypoints. Everything below is
# fail-closed: a wrong target, a wrong toolchain, a bad digest, a wrong ELF
# class/machine, a missing binary or an unexpected build commit aborts the
# install (exit 66) instead of quietly installing something else.
native_triple() {
    case "$(uname -m)" in
        x86_64|amd64) echo x86_64-linux-musl ;;
        aarch64|arm64) echo aarch64-linux-musl ;;
        armv7l|armv7|armv8l) echo arm-linux-musleabihf ;;
        *) echo '' ;;
    esac
}

stage_native() {
    local triple=$1 dest=$2
    local root=''
    # The canonical bundle layout (assets/zig/<triple> next to scripts/) comes
    # first; the in-repo checkout layout is the second candidate. There is no
    # external-payload escape hatch: a real distribution must carry its own
    # native payload.
    if [[ -d "$SOURCE/../assets/zig/$triple" ]]; then
        root="$SOURCE/../assets/zig/$triple"
    elif [[ -d "$SOURCE/../../assets/zig/$triple" ]]; then
        root="$SOURCE/../../assets/zig/$triple"
    fi
    if [[ -z "$root" ]]; then
        echo "错误：分发包中缺少 $triple 的 Zig 原生载荷" >&2
        exit 66
    fi
    # Strict manifest/ELF validation + staging. The validator is shipped in
    # the bundle, so build-time validation and install-time validation are the
    # same code and the same rules (allowlist, uniqueness, sizes, digests,
    # ELF class/endianness/machine, ARM hard-float, static linkage).
    local expect_args=()
    if [[ -n "${RILL_AGENT_EXPECT_BUILD_COMMIT:-}" ]]; then
        expect_args=(--expect-commit "$RILL_AGENT_EXPECT_BUILD_COMMIT")
    fi
    # The validator travels INSIDE the same signed canonical bundle, so the
    # rules used by the build and by the installer are one implementation and
    # no interpreter is involved.
    "$root/bin/rill-xray-agent-verify" native-payload \
        --root "$root" --triple "$triple" \
        --dest "$dest" \
        --record "$STAGE_DIR/etc/rill-xray-agent/implementation.json" \
        "${expect_args[@]}" || exit 66
}

# Production Runtime limits are owned by the shipped unit file. The drop-in
# that selects an implementation may only replace the executable path, so the
# arguments are copied from the unit instead of being duplicated (a switch can
# never silently drop --max-completed / ledger / replay-protection limits).
unit_exec_args() {
    local path=$1 line value=''
    while IFS= read -r line || [[ -n "$line" ]]; do
        line=${line%$'\r'}
        [[ "$line" == ExecStart=* ]] || continue
        line=${line#ExecStart=}
        line=${line#"${line%%[![:space:]]*}"}
        [[ -n "$line" ]] && value=$line
    done < "$path"
    [[ -n "$value" ]] || { echo "$path: 缺少 ExecStart" >&2; return 1; }
    if [[ "$value" == *' '* ]]; then printf '%s\n' "${value#* }"; else printf '\n'; fi
}

for required_args in \
    '--max-completed 4096' \
    '--ledger-max-entries 65536' \
    '--ledger-max-bytes 67108864' \
    '--replay-protection-seconds 21600'; do
    if [[ " $(unit_exec_args "$STAGE_DIR/etc/systemd/system/rill-xray-agent-runtime.service") " != *" $required_args "* ]]; then
        echo "错误：生产 Runtime 参数缺失：$required_args" >&2
        exit 67
    fi
done
RUNTIME_ARGS=$(unit_exec_args "$STAGE_DIR/etc/systemd/system/rill-xray-agent-runtime.service")
AGENT_ARGS=$(unit_exec_args "$STAGE_DIR/etc/systemd/system/rill-xray-agent-agent.service")
AUTO_ARGS=$(unit_exec_args "$STAGE_DIR/etc/systemd/system/rill-xray-agent-auto-evaluate.service")

NATIVE_TRIPLE=$(native_triple)
if [[ -z "$NATIVE_TRIPLE" ]]; then
    echo '错误：当前架构不在原生 Zig 支持契约内（x86_64 / aarch64 / armv7）' >&2
    exit 66
fi
# Binaries are staged directly under the canonical ExecStart path: the shipped
# units already point at /opt/rill-xray-agent/bin/<entrypoint>, so there is no
# implementation drop-in (and no second implementation) to select.
stage_native "$NATIVE_TRIPLE" "$STAGE_DIR/opt/rill-xray-agent/bin"
[[ -f "$STAGE_DIR/etc/rill-xray-agent/config.json" ]] || install -m 0640 "$STAGE_DIR/opt/rill-xray-agent/config/default.json" "$STAGE_DIR/etc/rill-xray-agent/config.json"
# No interpreter (and no compiled artifact) is shipped: every payload member
# must be a regular file or directory, shell is syntax-checked, and CRLF is
# normalised before it reaches the target host.
while IFS= read -r -d '' path; do
    if [[ -L "$path" ]]; then echo "unsupported payload file type: $path" >&2; exit 1; fi
    if [[ ! -d "$path" && ! -f "$path" ]]; then echo "unsupported payload file type: $path" >&2; exit 1; fi
done < <(find "$STAGE_DIR" -mindepth 1 -print0)
while IFS= read -r -d '' path; do
    sed -i 's/\r$//' "$path"
    bash -n "$path"
done < <(find "$STAGE_DIR" -type f -name '*.sh' -print0)
DESTDIR="$STAGE_DIR" bash "$STAGE_DIR/etc/rill-xray-agent/scripts/rill_xray_agent_verify.sh"
MANAGED_PATHS=(/opt/rill-xray-agent/PROVENANCE /opt/rill-xray-agent/bin /opt/rill-xray-agent/config /opt/rill-xray-agent/share /opt/rill-xray-agent/systemd /etc/rill-xray-agent/scripts/rill_xray_agent_manager.sh /etc/rill-xray-agent/scripts/rill_xray_agent_install.sh /etc/rill-xray-agent/scripts/rill_xray_agent_verify.sh /etc/rill-xray-agent/scripts/rill_xray_agent_uninstall.sh /etc/rill-xray-agent/scripts/rill_xray_agent_bootstrap.sh /etc/rill-xray-agent/implementation.json)
for unit in "$SOURCE"/../systemd/*; do [[ -f "$unit" ]] && MANAGED_PATHS+=("/etc/systemd/system/$(basename "$unit")"); done

restore_upgrade() {
    local path saved unit enabled active mode="$SAVED_MODE"
    [[ -n "$mode" || ! -r "$TXN_DIR/saved-mode" ]] || mode=$(< "$TXN_DIR/saved-mode")
    for path in "${MANAGED_PATHS[@]}"; do
        saved="$BACKUP_DIR$path"
        if [[ -d "$(root "$path")" && ! -L "$(root "$path")" ]]; then
            rm -rf -- "$(root "$path")"
        else
            rm -f -- "$(root "$path")"
        fi
        if [[ -e "$saved" || -L "$saved" ]]; then
            install -d -m 0755 "$(dirname "$(root "$path")")"
            cp -a -- "$saved" "$(root "$path")"
        fi
    done
    [[ -z "$DESTDIR" ]] || return 0
    systemctl daemon-reload || return 1
    while read -r unit enabled active; do
        [[ -n "$unit" ]] || continue
        if [[ "$enabled" == enabled ]]; then systemctl enable "$unit" || return 1; elif [[ "$enabled" == disabled ]]; then systemctl disable "$unit" || return 1; fi
        if [[ "$active" == active ]]; then systemctl restart "$unit" || return 1; else systemctl stop "$unit" || return 1; fi
    done < "$BACKUP_DIR/unit-state"
    # shellcheck disable=SC1090
    source "$(root /etc/rill-xray-agent/scripts/rill_xray_agent_manager.sh)"
    rxa_apply_auto_revoke || return 1
    rxa_apply_mode "$mode" || return 1
}

for previous in "$TXN_ROOT"/.upgrade-*; do
    [[ -d "$previous" && "$previous" != "$TXN_DIR" ]] || continue
    if [[ -f "$previous/committed" ]]; then rm -rf -- "$previous"
    elif [[ -f "$previous/prepared" ]]; then TXN_DIR="$previous"; BACKUP_DIR="$previous/backup"; restore_upgrade || { echo "升级恢复失败，材料保留于 $previous" >&2; exit 1; }; rm -rf -- "$previous"; fi
done
if ((UPGRADE)); then
    mkdir -p "$BACKUP_DIR"
    for path in "${MANAGED_PATHS[@]}"; do
        live="$(root "$path")"; [[ ! -L "$live" ]] || { echo "拒绝升级符号链接: $path" >&2; exit 65; }
        if [[ -e "$live" ]]; then mkdir -p "$BACKUP_DIR$(dirname "$path")"; cp -a -- "$live" "$BACKUP_DIR$path"; fi
    done
    if [[ -z "$DESTDIR" ]]; then
        printf '%s\n' "$SAVED_MODE" > "$TXN_DIR/saved-mode"; : > "$BACKUP_DIR/unit-state"
        for unit in rill-xray-agent-runtime.service rill-xray-agent-agent.service rill-xray-agent-xray-observe.path rill-xray-agent-xray-observe.timer rill-xray-agent-apply.path rill-xray-agent-auto-evaluate.path; do
            enabled=disabled; active=inactive
            if systemctl is-enabled --quiet "$unit"; then enabled=enabled; fi
            if systemctl is-active --quiet "$unit"; then active=active; fi
            printf '%s %s %s\n' "$unit" "$enabled" "$active" >> "$BACKUP_DIR/unit-state"
        done
    fi
    sync; : > "$TXN_DIR/prepared"; COMMITTED=0
    rollback_on_error() {
        local rc=$?; trap - ERR EXIT INT TERM
        if ((rc == 0 && COMMITTED)); then rm -rf -- "$TXN_DIR"; return 0; fi
        if restore_upgrade; then rm -rf -- "$TXN_DIR"; else echo "恢复失败，恢复材料保留于 $TXN_DIR" >&2; fi
        exit "$rc"
    }
    trap rollback_on_error ERR EXIT INT TERM
fi

if ((UPGRADE)); then
    # Only remove directories explicitly owned by the canonical payload. User
    # config, runtime state, audit/timeline data and transaction state live
    # outside this list and must survive an upgrade.
    for owned in PROVENANCE bin config share systemd; do
        rm -rf -- "$(root "/opt/rill-xray-agent/${owned}")"
    done
fi

for file in rill_xray_agent_manager.sh rill_xray_agent_install.sh rill_xray_agent_verify.sh rill_xray_agent_uninstall.sh rill_xray_agent_bootstrap.sh; do
    [[ -f "$STAGE_DIR/etc/rill-xray-agent/scripts/$file" ]] && install -m 0755 "$STAGE_DIR/etc/rill-xray-agent/scripts/$file" "$(root /etc/rill-xray-agent/scripts/$file)"
done
cp -a "$STAGE_DIR/opt/rill-xray-agent/." "$(root /opt/rill-xray-agent/)"
find "$(root /opt/rill-xray-agent/bin)" -type f -exec chmod 0755 {} +
# Remove interpreter bytecode left by any pre-native installation. The native
# payload has no compiled cache; stale artifacts must not survive an upgrade.
find "$(root /opt/rill-xray-agent)" -depth -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || true
rm -rf -- "$(root /opt/rill-xray-agent/python)" 2>/dev/null || true
for unit in "$SOURCE"/../systemd/*; do
    install -m 0644 "$STAGE_DIR/etc/systemd/system/$(basename "$unit")" "$(root "/etc/systemd/system/$(basename "$unit")")"
done
# Remove the legacy implementation drop-in from a pre-native deployment (only
# our own file; operator-authored overrides in the same .service.d stay).
for unit in rill-xray-agent-runtime.service rill-xray-agent-agent.service rill-xray-agent-auto-evaluate.service; do
    dropin_dir="$(root "/etc/systemd/system/$unit.d")"
    rm -f "$dropin_dir/10-implementation.conf"
    rmdir "$dropin_dir" 2>/dev/null || true
done
install -m 0644 "$STAGE_DIR/etc/rill-xray-agent/implementation.json" "$(root /etc/rill-xray-agent/implementation.json)"
[[ -f "$(root /etc/rill-xray-agent/config.json)" ]] || install -m 0640 "$SOURCE/../rill_payload/config/default.json" "$(root /etc/rill-xray-agent/config.json)"

if [[ -n "$DESTDIR" ]]; then
    if ((UPGRADE)); then
        sync
        : > "$TXN_DIR/committed"
        COMMITTED=1
        trap - ERR EXIT INT TERM
        rm -rf -- "$TXN_DIR"
    fi
    echo "Rill Xray AI 运维助手已暂存安装到 $DESTDIR"
    exit 0
fi
getent group rill-xray-agent >/dev/null || groupadd --system rill-xray-agent
id rill-xray-agent >/dev/null 2>&1 || useradd --system --gid rill-xray-agent --home-dir /var/lib/rill-xray-agent-runtime --shell /usr/sbin/nologin rill-xray-agent
chown -R rill-xray-agent:rill-xray-agent /var/lib/rill-xray-agent-runtime /run/rill-xray-agent
chown -R root:rill-xray-agent /var/lib/rill-xray-agent-root
chmod 2750 /var/lib/rill-xray-agent-root
chmod 0750 /var/lib/rill-xray-agent-root/transactions
# Root-owned generation (§P0-7): a fresh install starts at generation 0. The
# file is 0640 root:rill-xray-agent so the unprivileged Runtime can read
# committed generations; only the root oneshot executor writes it.
if [[ ! -f "$(root /var/lib/rill-xray-agent-root/generation)" ]]; then
    printf '0\n' > "$(root /var/lib/rill-xray-agent-root/generation)"
    chown root:rill-xray-agent "$(root /var/lib/rill-xray-agent-root/generation)"
    chmod 0640 "$(root /var/lib/rill-xray-agent-root/generation)"
fi
# DAC contract: the observation tree is root-writable / rill-xray-agent
# readable-and-traversable / NOT writable by the Runtime user. The setgid
# directory bit keeps every newly created member file in group
# rill-xray-agent; the root observer (User=root Group=rill-xray-agent
# UMask=0027) then writes 0640 root:rill-xray-agent, which the unprivileged
# Runtime can read but never modify.
for d in /var/lib/rill-xray-agent-xray \
         /var/lib/rill-xray-agent-xray/status \
         /var/lib/rill-xray-agent-xray/history; do
    chown root:rill-xray-agent "$d"
    chmod 2750 "$d"
done
# Apply chain (Route Assist / Bounded Auto), wired but LOCKED: the
# unprivileged Runtime may stage an ApplyRequest into the setgid spool; the
# root oneshot executor re-reads the CURRENT release manifest and never
# trusts the staged request. The manifest is locked (supported=true /
# released=false), so no route mutation is applied until a future release
# gate flips the manifest.
chown root:rill-xray-agent /var/spool/rill-xray-agent-apply
chmod 2770 /var/spool/rill-xray-agent-apply
chown root:rill-xray-agent /opt/rill-xray-agent/share/release-capabilities.json
chmod 0640 /opt/rill-xray-agent/share/release-capabilities.json
systemctl daemon-reload
rxa_report_runtime_startup_failure() {
    systemctl --no-pager --full status rill-xray-agent-runtime.service >&2 || true
    journalctl --no-pager -u rill-xray-agent-runtime.service -n 80 >&2 || true
}
if ((UPGRADE)); then
    # Restart only units that were already active. The new manager below owns
    # the final mode transition; this prevents safe-disabled from being
    # silently re-enabled by an upgrade.
    for unit in rill-xray-agent-runtime.service rill-xray-agent-agent.service \
                rill-xray-agent-xray-observe.path rill-xray-agent-xray-observe.timer \
                rill-xray-agent-apply.path rill-xray-agent-auto-evaluate.path; do
        if systemctl is-active --quiet "$unit"; then
            systemctl restart "$unit"
        fi
    done
else
    systemctl enable --now rill-xray-agent-runtime.service
    systemctl enable --now rill-xray-agent-apply.path
    systemctl enable --now rill-xray-agent-auto-evaluate.path
fi
# Test-only post-commit failure injection (never set by a production path):
# files have been replaced and units restarted at this point, so the EXIT/ERR
# trap must really roll the previous implementation, service and state back.
if ((UPGRADE)) && [[ ${RILL_AGENT_TEST_FAIL_AFTER_RESTART:-0} == 1 ]]; then
    echo '注入升级提交后失败（测试专用）' >&2
    exit 70
fi
# shellcheck disable=SC1090
source "$(root /etc/rill-xray-agent/scripts/rill_xray_agent_manager.sh)"
if ((UPGRADE)); then
    # An upgrade is a security boundary. Always revoke the root-authoritative
    # temporary auto-execution authorization, even when the saved mode already
    # matches and rxa_apply_mode would otherwise return early.
    if ! rxa_apply_auto_revoke; then
        echo 'Rill 升级失败：无法撤销 root 自动执行授权' >&2
        exit 1
    fi
    # A PID1 restart returns before the new Runtime has finished binding its
    # socket. Wait for the real listener before entering the mode transaction;
    # otherwise the first Runtime WAL request can fail transiently on slower
    # Ubuntu hosts and the rollback path can keep the host in a false mismatch.
    socket_ready=0
    for _ in $(seq 1 30); do
        if rxa_socket_connectable /run/rill-xray-agent/runtime.sock; then
            socket_ready=1
            break
        fi
        sleep 0.5
    done
    if (( ! socket_ready )); then
        echo 'Rill 升级失败：Runtime socket 未就绪' >&2
        rxa_report_runtime_startup_failure
        exit 1
    fi
    # systemd restart is asynchronous on PID1 hosts. Give the new Runtime and
    # observer a bounded settling window before declaring the preserved mode
    # unrecoverable; each retry still runs the full four-party transaction and
    # therefore cannot turn a persistent mismatch into a success.
    restored=0
    for _ in 1 2 3 4 5; do
        if rxa_apply_mode "$SAVED_MODE"; then
            restored=1
            break
        fi
        sleep 1
    done
    if (( ! restored )); then
        echo "Rill 升级失败：无法恢复工作模式 ${SAVED_MODE}" >&2
        exit 1
    fi
else
    # Enabling the Runtime unit is asynchronous: systemctl can return before
    # the process has bound its Unix socket. The fresh-install mode transaction
    # immediately sends a Runtime WAL request, so wait for a real connect()
    # before attempting it (the upgrade path has the same startup boundary).
    socket_ready=0
    for _ in $(seq 1 30); do
        if rxa_socket_connectable /run/rill-xray-agent/runtime.sock; then
            socket_ready=1
            break
        fi
        sleep 0.5
    done
    if (( ! socket_ready )); then
        echo 'Rill 安装失败：Runtime socket 未就绪' >&2
        rxa_report_runtime_startup_failure
        exit 1
    fi

    # A listening socket may become available just before initialization is
    # complete. Retry the full transactional mode change for a short bounded
    # window; each failed attempt rolls back its partial changes.
    target_mode=$(rxa_get mode)
    mode_applied=0
    for _ in 1 2 3 4 5; do
        if rxa_apply_mode "$target_mode"; then
            mode_applied=1
            break
        fi
        sleep 1
    done
    if (( ! mode_applied )); then
        echo "Rill 安装失败：无法应用工作模式 ${target_mode}" >&2
        exit 1
    fi
fi
# Mode-aware verification is authoritative for both paths. A fresh install
# additionally requires its complete active unit set below. PID1 may still be
# settling a path/timer transition immediately after the mode transaction, so
# use the same bounded convergence window as the upgrade restore.
verified=0
for _ in $(seq 1 10); do
    if rxa_mode_state_matches_target "$(rxa_get mode)"; then
        verified=1
        break
    fi
    sleep 0.5
done
if (( ! verified )); then
    echo 'Rill Xray AI 运维助手安装校验失败：实际状态与目标工作模式不一致' >&2
    exit 1
fi
if (( ! UPGRADE )); then
    for unit in rill-xray-agent-runtime.service rill-xray-agent-agent.service rill-xray-agent-xray-observe.path rill-xray-agent-xray-observe.timer rill-xray-agent-apply.path rill-xray-agent-auto-evaluate.path; do
        systemctl is-enabled --quiet "$unit" || { echo "服务未启用: $unit" >&2; exit 1; }
        systemctl is-active --quiet "$unit" || { echo "服务未运行: $unit" >&2; exit 1; }
    done
fi
if [[ "$(rxa_get routeAssistEnabled)" != false ]] || [[ "$(rxa_get boundedAutoAllowed)" != false ]]; then
    echo 'Rill 安装失败：安全默认值被异常覆盖' >&2
    exit 1
fi
if ((UPGRADE)); then
    sync
    : > "$TXN_DIR/committed"
    COMMITTED=1
    trap - ERR EXIT INT TERM
    rm -rf -- "$TXN_DIR"
fi
# Best-effort RillML prebuilt runtime install (§30/§61): the prebuilt native
# runtime is an enhancement, never a single point of failure for the core
# service. We resolve the signed stable index and activate a matching prebuilt;
# ANY failure (network down, index/signature/checksum/probe error, unsupported
# platform) leaves RillML Native unavailable while the core Agent keeps running
# natively; there is no Python fallback in the payload. A RillML failure never
# changes the install exit code, and the core install result above is already
# final.
if (( ! UPGRADE )) && [[ -x "$RILL_XRAY_AGENT_CLI" ]]; then
    if rxa_rillml install --probe lightweight >/dev/null 2>&1; then
        echo 'RillML 预编译运行时安装完成；RillML Native 已启用'
    else
        echo 'RillML 预编译运行时暂不可用；核心 Agent 继续原生运行（无 Python 回退）'
    fi
else
    echo 'RillML 预编译运行时跳过（CLI 不可用）'
fi
if ((UPGRADE)); then
    echo "Rill Xray AI 运维助手升级完成；工作模式保持 ${SAVED_MODE}；RillML 未变更"
else
    echo 'Rill Xray AI 运维助手安装完成；AI 观察模式已启用；路由辅助保持关闭'
fi
