#!/usr/bin/env bash
# One session of the dataset on GitHub Actions (.github/workflows/dataset.yml):
# a fresh kind cluster, recorded for up to six hours, with or without faults.
# Run it through `make dataset-session`, after `make up`.
#
#   MODE         faults | baseline (no faults, trains the anomaly detector)
#   SESSION, OF  which part of the plan this is, e.g. 3 of 27
#   RUN          the run's id, the same in every session
#   END          unix time at which everything here has to be over
#   OUT          what may be public: the recording and the labels' hash
#   SEALED       what may not: labels and the runner's log, outside the repository
#   DATASET_KEY  the plan's seed comes from it, and it encrypts SEALED into OUT
#   CHAOS_ARGS   optional, a smaller plan (the pull request's smoke test)
#
# Nothing printed here says which fault runs when: the log is public.
set -euo pipefail

cd "$(dirname "$0")/.."

SETTLE="${SETTLE:-300}"   # after `make up`, before recording
WARMUP="${WARMUP:-3900}"  # recording before the first fault: an incident needs an hour of history
TAIL="${TAIL:-1500}"      # recording after the last: 15 minutes of aftermath, and time to write the chunks
SLACK="${SLACK:-900}"     # a fault that takes long to undo and recover from
: "${MODE:?}" "${SESSION:?}" "${OF:?}" "${RUN:?}" "${END:?}" "${OUT:?}" "${SEALED:?}"
: "${CONTEXT:?run it through make dataset-session}" "${KUBECTL:?}" "${AIOPS_PY:?}" "${CHAOS_PY:?}"
[[ -n "${DATASET_KEY:-}" ]] || { echo "DATASET_KEY is not set: see make dataset-key" >&2; exit 1; }
case "$MODE" in
  faults) name=$(printf 's%02d' "$SESSION") ;;
  baseline) name=$(printf 'b%02d' "$SESSION") ;;
  *) echo "MODE must be faults or baseline, not '$MODE'" >&2; exit 1 ;;
esac
export PYTHONUNBUFFERED=1

sleep_until() {
  local left=$(($1 - $(date +%s)))
  if ((left > 0)); then sleep "$left"; fi
}

mkdir -p "$OUT" "$SEALED"
sleep "$SETTLE"
PYTHONPATH=aiops "$AIOPS_PY" -m recorder record --context "$CONTEXT" --kubectl "$KUBECTL" \
  --out "$OUT/$name" >"$OUT/recorder.log" 2>&1 &
recorder=$!
trap 'kill "$recorder" 2>/dev/null || true' EXIT
echo "recording $name of $RUN"

failed=0
if [[ $MODE == faults ]]; then
  sleep "$WARMUP"
  echo "faults may start now"
  # shellcheck disable=SC2086 # CHAOS_ARGS is a list of arguments
  PYTHONPATH=chaos/runner "$CHAOS_PY" -m chaos_runner --context "$CONTEXT" --kubectl "$KUBECTL" \
    --kind "${KIND_BIN:-kind}" --kind-cluster "${CLUSTER:-incidentlens}" --base-tag "${TAG:-dev}" \
    session --run "$RUN" --session "$SESSION" --of "$OF" \
    --until "$(date -u -d "@$((END - TAIL - SLACK))" +%Y-%m-%dT%H:%M:%SZ)" \
    --labels-dir "$SEALED" --seal-out "$OUT/seal.json" ${CHAOS_ARGS:-} >"$SEALED/runner.log" 2>&1 || failed=1
  # Encrypted first, so that even a session that failed can be looked into.
  tar -C "$SEALED" -cz . | openssl enc -aes-256-cbc -pbkdf2 -salt -pass env:DATASET_KEY -out "$OUT/sealed.tar.gz.enc"
  if ((failed)); then
    echo "chaos-runner failed; its log is in sealed.tar.gz.enc" >&2
    exit 1
  fi
  echo "no more faults; recording the aftermath"
  sleep "$TAIL"
else
  sleep_until "$END"
fi

if ! kill -0 "$recorder" 2>/dev/null; then
  echo "the recorder stopped early:" >&2
  tail -20 "$OUT/recorder.log" >&2
  exit 1
fi
kill "$recorder"
wait "$recorder" 2>/dev/null || true
find "$OUT/$name" -name '*.tmp' -delete
PYTHONPATH=aiops "$AIOPS_PY" -m recorder info "$OUT/$name"
