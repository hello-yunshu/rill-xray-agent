# Roadmap

1. **0.1.0 Stable Baseline** (`v0.1.0`, released and frozen).
2. **0.9.0-rc.1** (feature freeze) → **0.9.0** stable (`v0.9.0`, released).
3. **1.0.0 convergence** (native Zig, Python retired): all code, artifacts,
   qualification and CI complete on `main`; canonical identity bundle
   `d8d09d26…`, digest `82692609…`; cross-repo Xray pin drift-free.
4. **1.0.0 stable tag**: READY FOR OWNER CONFIRMATION — EXTERNAL P0 (orphan
   prompt blob `00_总执行提示词.md` @ `52d7632`) is WAIVED / ACCEPTED_RISK by
   owner decision (2026-12-20) and is no longer a release blocker. No
   mandatory gate remains; the tag has not been created yet. Non-blocking
   deferred items: 12-hour soak on the current exact runtime (BLOCKED / NOT
   RUN), real-host bare-metal/VM qualification (BLOCKED / NOT RUN), ARM real
   hardware (NOT RUN).
5. **Real-host (non-Docker) qualification**: BLOCKED / NOT RUN (Docker-only
   policy) — known limitation, not a Stable blocker under current policy.
6. **0.2 Operational Intelligence**: not needed for 1.0; superseded by the
   1.0 release line. Safe Timeline / Doctor v1 / structured feedback are all
   shipped in 1.0.
