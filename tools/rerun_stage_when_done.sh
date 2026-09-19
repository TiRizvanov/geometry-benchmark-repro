#!/bin/zsh
# Wait for the running matrix to finish, then redo one stage that was spoiled.
#
# A stage whose guard reports `slept` measured part of its window while the
# machine was asleep, so it is discarded and remeasured rather than averaged in.
# The driver skips any stage whose guard record exists, so the record and the
# stage's outputs are moved aside first; they are kept as evidence of what
# happened, never deleted.
#
# Usage: tools/rerun_stage_when_done.sh <tag> <stage>
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH=/usr/sbin:/sbin:/usr/local/bin:$PATH
export RENV_WATCHDOG_ENABLED=FALSE

tag=${1:?usage: tools/rerun_stage_when_done.sh <tag> <stage>}
stage=${2:?stage, e.g. points_1m}
guard_dir=outputs/package_${tag#outputs_package_}
log="outputs/${tag}_rerun_${stage}.log"
say() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" | tee -a "$log"; }

# The guard directory is named after the stage's short name.
case $stage in
  points_1m) short=1m; outputs=(benchmarks/point_backends/${tag}_1m benchmarks/point_backends/${tag}_1m_shards) ;;
  points_5m) short=5m; outputs=(benchmarks/point_backends/${tag}_5m benchmarks/point_backends/${tag}_5m_shards) ;;
  points_large) short=large; outputs=(benchmarks/point_backends/${tag}_large benchmarks/point_backends/${tag}_large_shards) ;;
  geometry) short=geometry; outputs=(benchmarks/geometry_geoarrow/${tag}) ;;
  geometry_static) short=geometry_static; outputs=(benchmarks/geometry_geoarrow/${tag}_static) ;;
  payload) short=payload; outputs=(benchmarks/point_backends/${tag}_payload) ;;
  *) say "unknown stage $stage"; exit 2 ;;
esac

say "waiting for the current matrix to finish before touching $stage"
while pgrep -f run_release_matrix.sh > /dev/null; do sleep 60; done
say "matrix finished"

if ! pmset -g batt | head -1 | grep -q "AC Power"; then
  say "ABORT: on battery. The previous attempt was spoiled by sleep; plug in and rerun."
  exit 1
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
if [[ -d "$guard_dir/$short" ]]; then
  mv "$guard_dir/$short" "$guard_dir/${short}_slept_$stamp"
  say "kept the spoiled guard record as ${short}_slept_$stamp"
fi
for out in "${outputs[@]}"; do
  [[ -e "$out" ]] && mv "$out" "${out}_slept_$stamp" && say "kept $(basename "$out") as $(basename "${out}_slept_$stamp")"
done

say "remeasuring $stage"
caffeinate -dimsu ./benchmarks/run_release_matrix.sh "$tag" "$stage" >> "$log" 2>&1
say "done"
grep -E "\] (start|end|FAILED|SLEPT) $short" "$guard_dir/driver.log" | tail -5 | tee -a "$log"
