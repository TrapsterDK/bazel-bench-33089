"""Summarizes results.tsv files written by bench.sh as Markdown.

Usage: summarize.py RESULTS_TSV...

Per metric: the median of each arm, the median of the per-pair differences
(pr - base, for the two builds of one job and round) and in how many pairs the
PR arm was lower. Pairing cancels the runner-to-runner variance that the
unpaired medians include.
"""

import csv
import statistics
import sys
from collections import defaultdict

METRICS = [
    ("wall_s", "wall time (s)"),
    ("elapsed_s", "Bazel elapsed (s)"),
    ("fetch_s", "summed repo fetch time (s)"),
    ("lookup_failed", "failed lookups"),
    ("upload_failed", "failed uploads"),
    ("unreachable_notes", "unreachable notes"),
]


def main(paths):
    rows = []
    for p in paths:
        with open(p, newline="", encoding="utf-8") as f:
            rows += [r for r in csv.DictReader(f, delimiter="\t") if r["round"] != "0"]
    failed = [r for r in rows if r["rc"] != "0"]
    rows = [r for r in rows if r["rc"] == "0"]
    pairs = defaultdict(dict)
    for r in rows:
        pairs[(r["shard"], r["round"])][r["arm"]] = r
    pairs = [p for p in pairs.values() if "base" in p and "pr" in p]
    out = [
        f"{len(pairs)} pairs (one base and one PR build in the same job and round).\n",
        "| metric | base median | PR median | median of PR - base | PR lower |",
        "|---|---|---|---|---|",
    ]
    for key, label in METRICS:
        base = [float(p["base"][key]) for p in pairs if p["base"][key] and p["pr"][key]]
        pr = [float(p["pr"][key]) for p in pairs if p["base"][key] and p["pr"][key]]
        if not base:
            continue
        diffs = [b - a for a, b in zip(base, pr)]
        mb, mp, md = statistics.median(base), statistics.median(pr), statistics.median(diffs)
        wins = sum(d < 0 for d in diffs)
        rel = f" ({md / mb:+.1%})" if mb else ""
        out.append(
            f"| {label} | {mb:.2f} | {mp:.2f} | {md:+.2f}{rel} | {wins}/{len(diffs)} |"
        )
    out.append("")
    out.append("Per pair (base / PR):\n")
    out.append("| job | round | " + " | ".join(label for _, label in METRICS) + " |")
    out.append("|---|---|" + "---|" * len(METRICS))
    for p in sorted(pairs, key=lambda p: (int(p["base"]["shard"]), int(p["base"]["round"]))):
        cells = [f"{p['base'][k] or '-'} / {p['pr'][k] or '-'}" for k, _ in METRICS]
        out.append(f"| {p['base']['shard']} | {p['base']['round']} | " + " | ".join(cells) + " |")
    out.append("")
    stalled = sum(r["stalled"] == "1" for r in rows)
    out.append(f"Builds where the endpoint started hanging: {stalled}/{len(rows)}")
    fetched = sorted({r["fetched"] for r in rows})
    out.append("Repos with a fetch event per build: " + ", ".join(fetched))
    if failed:
        out.append("")
        out.append("Failed builds (excluded): " + ", ".join(
            f"{r['shard']}/{r['round']}/{r['arm']} rc={r['rc']}" for r in failed))
    print("\n".join(out))


if __name__ == "__main__":
    main(sys.argv[1:])
