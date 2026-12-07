#!/usr/bin/env bash
# Brings a dataset recorded on GitHub Actions to this machine: downloads every
# session, decrypts the labels, checks them against their hashes, and merges them
# into one run with one recording. Run it through `make dataset-fetch GH_RUN=<id>`.
#
#   GH_RUN         the workflow run's id
#   ALLOW_MISSING  1 to go on although sessions are missing
set -euo pipefail

cd "$(dirname "$0")/.."

: "${GH_RUN:?usage: make dataset-fetch GH_RUN=<workflow run id>}" "${AIOPS_PY:?}" "${CHAOS_PY:?}"
home="$HOME/.incidentlens"
run="run-$GH_RUN"
DATASET_KEY="${DATASET_KEY:-$(cat "$home/dataset.key")}"
export DATASET_KEY

labels="$home/labels/$run"
faults="$home/recordings/$run"
baseline="$home/recordings/$run-baseline"
for d in "$labels" "$faults" "$baseline"; do
  if [[ -e $d ]]; then
    echo "$d exists: this run was fetched before. Move it away to fetch it again." >&2
    exit 1
  fi
done

# Put in place only at the end, so a fetch that fails leaves nothing half done.
work="$home/fetch-$run"
rm -rf "$work"
mkdir -p "$work/in" "$work/labels" "$work/faults" "$work/baseline"
gh run download "$GH_RUN" --dir "$work/in" --pattern 'session-*'
for dir in "$work"/in/session-*; do
  name=${dir##*/session-}
  case "$name" in
    s*)
      # A failed session has no complete recording: it counts as missing.
      [[ -f $dir/complete ]] || { echo "$name did not complete" >&2; continue; }
      mkdir "$work/sealed"
      openssl enc -d -aes-256-cbc -pbkdf2 -pass env:DATASET_KEY -in "$dir/sealed.tar.gz.enc" | tar -xz -C "$work/sealed"
      mv "$work/sealed/$name" "$work/labels/$name"
      mv "$work/sealed/runner.log" "$work/labels/$name/"
      rm -rf "$work/sealed"
      cp "$dir/seal.json" "$work/labels/$name/"
      mv "$dir/$name" "$work/faults/$name"
      ;;
    b*)
      [[ -f $dir/complete ]] || { echo "$name did not complete" >&2; continue; }
      mv "$dir/$name" "$work/baseline/$name"
      ;;
  esac
done

PYTHONPATH=chaos/runner "$CHAOS_PY" -m chaos_runner merge --run "$run" --dir "$work/labels" \
  --labels-dir "$work/merged" --seal-out "$work/seal.json" ${ALLOW_MISSING:+--allow-missing}
PYTHONPATH=aiops "$AIOPS_PY" -m recorder join "$work/faults"
PYTHONPATH=aiops "$AIOPS_PY" -m recorder join "$work/baseline"

mkdir -p "$home/labels" "$home/recordings" eval/seals
mv "$work/merged/$run" "$labels"
mv "$work/labels" "$labels/sessions"
mv "$work/faults" "$faults"
mv "$work/baseline" "$baseline"
cp "$work/seal.json" "eval/seals/$run.json"
rm -rf "$work"
cat <<EOF
fetched $run. Commit eval/seals/$run.json, then:
  make detector-train RECORDING=$run-baseline
  make dataset-freeze RUN=$run RECORDING=$run MODEL=$run-baseline
EOF
