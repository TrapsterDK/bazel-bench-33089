# Benchmark for bazelbuild/bazel#33089

[bazelbuild/bazel#33089](https://github.com/bazelbuild/bazel/pull/33089) stops using the remote
repo contents cache for the rest of a command once a lookup or upload fails with `UNAVAILABLE`,
`DEADLINE_EXCEEDED` or an open circuit breaker. Without it, every later repo fetch waits for its
lookup and its upload to time out. This repository measures how long a build waits when the remote
cache stops answering mid-build, on GitHub-hosted `ubuntu-22.04` runners (4 cores).

## Binaries

Both are built from source by the `build` job, cached by SHA and passed to the benchmark jobs as
artifacts.

| | commit | contents |
|---|---|---|
| base | `076e5a2f9a` | bazelbuild/bazel master at the merge base of #33089 |
| pr | `b046ef55cf` | the head of #33089 |

## Workload

protobuf v37.0: `bazel build --nobuild //:protobuf //java/core:core //java/util:util`, so the
measured time is loading, analysis and repo fetching. The repository cache is filled beforehand,
so nothing is downloaded from the network.

Each build starts a fresh server with a fresh output base, an empty local repo contents cache and an
empty [bazel-remote](https://github.com/buchgr/bazel-remote) 2.6.4. Bazel reaches bazel-remote
through `bench/endpoint.py` (`grpcs://`, with `--experimental_remote_repo_contents_cache`). As soon
as bazel-remote has answered the first action cache lookup, which is the remote repo contents cache
lookup of the first repo fetched, the endpoint stops forwarding: open connections stay open and
answer HTTP/2 PINGs, and new connections never complete the TLS handshake. Later calls fail with
`DEADLINE_EXCEEDED`. The builds use `--remote_timeout=10s --remote_retries=2` (the defaults are 60s
and 5), so a call waits up to about 30 s.

A round builds once with each binary; which binary goes first alternates by job and round.

Recorded per build (`results.tsv`): exit code, wall time, Bazel's elapsed time, the repos with a
"Fetching repository" profile event and their summed fetch time, and how many lookup and upload
failure warnings Bazel printed. The `summarize` job reports the median of each binary, the median of
the per-pair differences (pr - base) and how many pairs the PR won. Raw logs, profiles, gRPC logs
and endpoint logs are uploaded as artifacts.

## Running

```
gh workflow run bench.yml -R TrapsterDK/bazel-bench-33089 -f shards=10 -f rounds=1
```

`bench/bench.sh` also runs locally: `BAZEL_REMOTE=/path/to/bazel-remote bench.sh BINDIR WORKSPACE
OUTDIR SHARD ROUNDS`, with `BINDIR/{base,pr}/bazel`.
