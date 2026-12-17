"""Prints the repository fetch totals of a Bazel JSON profile.

Output (tab-separated): fetched fetch_s
  fetched  repos with a "Fetching repository" event
  fetch_s  the summed duration of the longest such event per repo
"""

import gzip
import json
import sys


def main(path):
    with gzip.open(path, "rt", encoding="utf-8") as f:
        data = json.load(f)
    events = data["traceEvents"] if isinstance(data, dict) else data
    per_repo = {}
    for e in events:
        if e.get("ph") == "X" and e.get("cat") == "Fetching repository":
            name = e.get("name", "")
            per_repo[name] = max(per_repo.get(name, 0), e.get("dur", 0))
    print(f"{len(per_repo)}\t{sum(per_repo.values()) / 1e6:.2f}")


if __name__ == "__main__":
    main(sys.argv[1])
