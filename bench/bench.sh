#!/usr/bin/env bash
# Benchmarks the base and PR Bazel binaries (see README.md) on one runner.
#
# Usage: bench.sh BINDIR WORKSPACE OUTDIR SHARD ROUNDS
#   BINDIR     contains base/bazel and pr/bazel
#   WORKSPACE  the workload checkout (protobuf)
#   OUTDIR     receives results.tsv, logs, profiles and gRPC logs
#   SHARD      index of this job, used to rotate the binary order
#   ROUNDS     rounds to run; a round builds once with each binary
#
# Needs BAZEL_REMOTE (path to a bazel-remote binary). Each build gets a fresh
# server, output base, local repo contents cache and an empty bazel-remote
# behind endpoint.py, which terminates TLS. The endpoint starts hanging right
# after the first remote repo contents cache lookup has been answered, so every
# later lookup and upload runs into --remote_timeout.
set -u

BINDIR=$1 WS=$2 OUT=$3 SHARD=$4 ROUNDS=$5
HERE=$(cd "$(dirname "$0")" && pwd)
ARMS=(base pr)
TARGETS=(//:protobuf //java/core:core //java/util:util)
ROOT=${BENCH_ROOT:-$HOME/b}
REMOTE_TIMEOUT=${REMOTE_TIMEOUT:-10s}
REMOTE_RETRIES=${REMOTE_RETRIES:-2}
mkdir -p "$OUT/logs" "$OUT/profiles" "$OUT/grpc" "$OUT/endpoint" "$ROOT"
RES=$OUT/results.tsv
[[ -f "$RES" ]] || printf 'shard\tround\tarm\trc\twall_s\telapsed_s\tfetched\tfetch_s\tlookup_failed\tupload_failed\tunreachable_notes\tstalled\n' > "$RES"

COMMON=(
  --color=no --curses=no --noshow_progress
  --repository_cache="$ROOT/repo"
  --java_runtime_version=remotejdk_21 --tool_java_runtime_version=remotejdk_21
  # At v37.0 the protoc version check expects "37.0-dev" and fails against the protoc it builds.
  --@com_google_protobuf//bazel/flags:allow_nonstandard_protoc=true
)

# bz ARM OUTPUT_BASE [STARTUP_OPTION...] -- COMMAND...
bz() {
  local arm=$1 ob=$2; shift 2
  local startup=()
  while [[ $1 != -- ]]; do startup+=("$1"); shift; done
  shift
  "$BINDIR/$arm/bazel" --nohome_rc --nosystem_rc --output_user_root="$ROOT/u" \
    --output_base="$ob" "${startup[@]}" "$@"
}

rmtree() {
  chmod -R u+w "$@" 2> /dev/null
  rm -rf "$@"
}

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
port_open() { python3 -c 'import socket,sys; socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1)' "$1" 2> /dev/null; }

# A self-signed certificate for 127.0.0.1, passed to Bazel with --tls_certificate.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=127.0.0.1 \
  -addext subjectAltName=IP:127.0.0.1 -keyout "$ROOT/key.pem" -out "$ROOT/cert.pem" 2> /dev/null

# run ROUND ARM: one measured `build --nobuild`.
run() {
  local r=$1 arm=$2 ob=$ROOT/ob rcc=$ROOT/rcc cas=$ROOT/cas
  local id="${SHARD}_${r}_${arm}"
  local log="$OUT/logs/$id.log" prof="$OUT/profiles/$id.json.gz" grpc="$OUT/grpc/$id.log"
  local brlog="$OUT/endpoint/$id.bazel-remote.log" eplog="$OUT/endpoint/$id.endpoint.log"
  rmtree "$ob" "$rcc" "$cas"
  local up port pids=() i
  up=$(free_port)
  "$BAZEL_REMOTE" --dir "$cas" --max_size 5 --storage_mode uncompressed \
    --grpc_address "127.0.0.1:$up" --http_address "127.0.0.1:$(free_port)" > "$brlog" 2>&1 &
  pids+=($!)
  for i in $(seq 100); do port_open "$up" && break; sleep 0.1; done
  port=$(free_port)
  python3 -I "$HERE/endpoint.py" --port "$port" --upstream "127.0.0.1:$up" \
    --cert "$ROOT/cert.pem" --key "$ROOT/key.pem" 2> "$eplog" &
  local endpoint=$!
  pids+=($endpoint)
  for i in $(seq 100); do grep -q listening "$eplog" && break; sleep 0.1; done
  # Hang once bazel-remote has answered the first action cache lookup, which is
  # the remote repo contents cache lookup of the first repo that is fetched.
  ( until grep -qs 'GRPC AC GET' "$brlog"; do sleep 0.1; done; kill -USR1 "$endpoint" ) &
  pids+=($!)

  local startup=(--experimental_remote_repo_contents_cache)
  local t0=$EPOCHREALTIME
  (cd "$WS" && bz "$arm" "$ob" "${startup[@]}" -- build --nobuild "${COMMON[@]}" \
    --remote_cache="grpcs://127.0.0.1:$port" --tls_certificate="$ROOT/cert.pem" \
    --remote_timeout="$REMOTE_TIMEOUT" --remote_retries="$REMOTE_RETRIES" \
    --repo_contents_cache="$rcc" --profile="$prof" --remote_grpc_log="$grpc" \
    "${TARGETS[@]}") > "$log" 2>&1
  local rc=$? t1=$EPOCHREALTIME
  (cd "$WS" && bz "$arm" "$ob" "${startup[@]}" -- shutdown) > /dev/null 2>&1
  kill "${pids[@]}" 2> /dev/null
  wait 2> /dev/null

  local wall elapsed prof_cols lookups uploads notes stalled
  wall=$(python3 -c "print(f'{$t1 - $t0:.2f}')")
  elapsed=$(grep -a -o 'Elapsed time: [0-9.]*' "$log" | tail -1 | grep -o '[0-9.]*$')
  prof_cols=$(python3 -I "$HERE/profsum.py" "$prof" 2> /dev/null || printf '\t')
  lookups=$(grep -a -c '^WARNING: Remote repo contents cache lookup failed' "$log")
  uploads=$(grep -a -c '^WARNING: Failed to upload repo contents' "$log")
  notes=$(grep -a -c 'not using the remote repo contents cache for the' "$log")
  stalled=$(grep -c 'now hanging' "$eplog")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$SHARD" "$r" "$arm" "$rc" "$wall" \
    "${elapsed:-}" "$prof_cols" "$lookups" "$uploads" "$notes" "$stalled" >> "$RES"
  echo "$(date +%T) shard=$SHARD round=$r $arm rc=$rc wall=${wall}s | $prof_cols | lookup_failed=$lookups upload_failed=$uploads notes=$notes stalled=$stalled"
  rmtree "$ob" "$rcc" "$cas"
  LAST_LOG=$log
  sleep 5
  return "$rc"
}

# Downloads every external repository into the repository cache, with retries
# because parallel jobs get rate-limited, so measured builds never download.
prefetch() {
  local ob=$ROOT/obfetch i
  for i in 1 2 3 4 5 6; do
    if (cd "$WS" && bz base "$ob" -- build --nobuild "${COMMON[@]}" \
        --repo_contents_cache="$ROOT/rccfetch" "${TARGETS[@]}") > "$OUT/logs/prefetch_$i.log" 2>&1; then
      (cd "$WS" && bz base "$ob" -- shutdown) > /dev/null 2>&1
      rmtree "$ob" "$ROOT/rccfetch"
      return 0
    fi
    grep -a '^ERROR' "$OUT/logs/prefetch_$i.log" | head -3
    sleep $((i * 60))
  done
  return 1
}
prefetch || { echo "prefetch failed"; exit 1; }
[[ -n "${BENCH_PREFETCH_ONLY:-}" ]] && exit 0

for r in $(seq "$ROUNDS"); do
  # Alternate which binary goes first by shard and round.
  off=$(( (SHARD + r) % 2 ))
  for i in 0 1; do
    run "$r" "${ARMS[$(( (i + off) % 2 ))]}" || true
  done
done
