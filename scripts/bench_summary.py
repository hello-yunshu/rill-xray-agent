#!/usr/bin/env python3
"""Regenerate the RX-FINAL load tables from the raw JSON reports.

The JSON files under ``docs/bench/rx-final-2026-12-15/`` are the only source of
truth for the published numbers; this script derives every cell from them and
refuses to guess. ``--check`` fails when the report's generated block no longer
matches the JSON (so a hand-edited number cannot survive CI), ``--write``
regenerates the block in place.

Run: python3 scripts/bench_summary.py            # print the block
     python3 scripts/bench_summary.py --write    # rewrite the doc block
     python3 scripts/bench_summary.py --check    # verify the doc block
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BENCH = ROOT / "docs" / "bench" / "rx-final-2026-12-15"
REPORT = ROOT / "docs" / "zig-rx-convergence-report.md"
BEGIN = "<!-- bench:begin -->"
END = "<!-- bench:end -->"

# Scenario label -> (label in JSON, human description). The JSON is authoritative
# for every number; this table only supplies ordering and wording.
SCENARIOS = [
    ("sequential-100k", "顺序混合（6 方法 + mutation + 128 KiB 大请求交替）"),
    ("concurrent-8", "并发混合（8 客户端）"),
    ("concurrent-16", "并发混合（16 客户端）"),
    ("concurrent-32", "并发混合（32 客户端）"),
    ("soak-60m", "连续 60 分钟混合负载（8 客户端）"),
]


def load(label: str) -> dict:
    path = BENCH / f"{label}.json"
    if not path.is_file():
        raise SystemExit(f"missing raw report: {path}")
    return json.loads(path.read_text())


def validate(label: str, d: dict) -> list[str]:
    """Cross-check the derived fields against the raw samples."""
    problems: list[str] = []
    samples = d.get("samples") or []
    if len(samples) < 2:
        problems.append(f"{label}: fewer than two samples")
    if d.get("rss_growth_kb") != d.get("rss_end_kb", 0) - d.get("rss_start_kb", 0):
        problems.append(f"{label}: rss_growth != end - start")
    if samples:
        last = samples[-1]
        if d.get("fds_end") != last[4]:
            problems.append(f"{label}: fds_end {d.get('fds_end')} != last sample {last[4]}")
        if d.get("threads_end") != last[3]:
            problems.append(f"{label}: threads_end {d.get('threads_end')} != last sample {last[3]}")
        if d.get("rss_hwm_kb") != max(s[2] for s in samples):
            problems.append(f"{label}: rss_hwm != max sample VmHWM")
        # The last sample is taken at most one sampling interval before the
        # run ends, so the total duration must cover it without a large gap.
        gap = d.get("duration_seconds", 0) - last[5]
        if gap < 0 or gap > d.get("sample_interval_seconds", 0) + 5:
            problems.append(f"{label}: duration {d.get('duration_seconds')} vs last sample {last[5]}")
    if d.get("failures") != 0:
        problems.append(f"{label}: unexpected failures {d.get('failures')}")
    if d.get("completed") is not True:
        problems.append(f"{label}: completed is not true")
    if d.get("daemon_alive_at_end") is not True:
        problems.append(f"{label}: daemon not alive at end")
    if d.get("requested_duration_seconds") and d.get("duration_seconds", 0) < d["requested_duration_seconds"]:
        problems.append(f"{label}: duration shorter than requested")
    return problems


def table(rows: list[tuple[str, dict]]) -> str:
    head = (
        "| 场景 | 客户端并发 | Runtime worker（线程-1） | 线程 | 请求数 | 失败 | 时长 | 吞吐 | "
        "p50 / p95 / p99 (ms) | RSS 起点→终点 | VmHWM | 最后采样 FD | `completed` |\n"
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n"
    )
    lines = []
    for desc, d in rows:
        threads = d["threads_end"]
        lines.append(
            f"| {desc} | {d['concurrency']} | {threads - 1} | {threads} | {d['attempted_requests']:,} | "
            f"{d['failures']} | {d['duration_seconds']:,.1f} s | {d['rate_per_sec']:,.1f}/s | "
            f"{d['latency_ms_p50']:.1f} / {d['latency_ms_p95']:.1f} / {d['latency_ms_p99']:.1f} | "
            f"{d['rss_start_kb']:,}→{d['rss_end_kb']:,} kB | {d['rss_hwm_kb']:,} kB | {d['fds_end']} | "
            f"{'true' if d['completed'] else 'false'} |"
        )
    return head + "\n".join(lines) + "\n"


def block() -> str:
    rows = []
    problems: list[str] = []
    shas = set()
    for label, desc in SCENARIOS:
        d = load(label)
        rows.append((desc, d))
        shas.add(d["binary_sha256"])
        problems.extend(validate(label, d))
    if len(shas) != 1:
        problems.append(f"reports come from different binaries: {sorted(shas)}")
    if problems:
        raise SystemExit("raw report validation failed:\n  " + "\n  ".join(problems))
    total = sum(d["attempted_requests"] for desc, d in rows if "并发" in desc)
    body = [
        BEGIN,
        "",
        f"同一二进制 `{next(iter(shas))[:12]}…`（= 提交内 x86_64 资产 runtime）。",
        "所有数字由 `scripts/bench_summary.py` 从原始 JSON 生成；`--check` 在 CI 校验本表与 JSON 一致。",
        "",
        table(rows),
        "",
        "口径说明：",
        "* **客户端并发** = 压测进程的并发连接数（JSON `concurrency`）。",
        "* **Runtime worker** = `/proc/<pid>/status` 的 `Threads` 采样减 1（主线程）；",
        "  本轮压测按 `max(16, 并发×2)` 启动 daemon，所以 32 客户端场景是 64 个 worker、65 线程。",
        "* **生产默认** 是 `--max-concurrency 32`（unit 未显式指定时），与本轮压测参数不同，不能混用。",
        "* **线程 / FD / RSS** 都是最后一次 `/proc` 采样值，`VmHWM` 是全程峰值内存。",
        "* 8/16/32 并发三场合计 "
        f"{total:,} 次请求（≥20,000 门槛）。",
        "",
        "大小请求交替与 RSS 斜率（同样来自原始 JSON）：",
        "",
        "| 场景 | 大请求数 | 大请求 p95 (ms) | 小请求 p95 (ms) | 采样点数 | 预热斜率 (kB/req) | 稳态斜率 (kB/req) |",
        "| --- | --- | --- | --- | --- | --- | --- |",
    ]
    for desc, d in rows:
        body.append(
            f"| {desc} | {d['big_requests']} | {d['big_latency_ms_p95']:.1f} | "
            f"{d['small_latency_ms_p95']:.1f} | {len(d['samples'])} | "
            f"{d['rss_slope_warmup_kb_per_req']:.2f} | {d['rss_slope_steady_kb_per_req']:.2f} |"
        )
    body += [
        "",
        END,
    ]
    return "\n".join(body) + "\n"


def replace_block(text: str, new: str) -> str:
    start = text.index(BEGIN)
    end = text.index(END) + len(END)
    return text[:start] + new.strip() + "\n" + text[end:]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--write", action="store_true")
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()
    new = block()
    if args.write:
        text = REPORT.read_text()
        REPORT.write_text(replace_block(text, new))
        print(f"rewrote the bench block in {REPORT.relative_to(ROOT)}")
        return 0
    if args.check:
        text = REPORT.read_text()
        if BEGIN not in text or END not in text:
            raise SystemExit("report has no bench block markers")
        current = text[text.index(BEGIN):text.index(END) + len(END)]
        if current.strip() != new.strip():
            raise SystemExit("bench block drift:\n--- report ---\n" + current + "\n--- json ---\n" + new)
        print("bench block matches the raw JSON reports")
        return 0
    print(new)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
