#!/bin/zsh
# Unattended overnight benchmark run: quiet the machine, prove the measurement
# works without a network, then run every stage in order.
#
# Usage:
#   tools/overnight_run.sh <tag>              # quit apps, keep other CPU work
#   tools/overnight_run.sh <tag> --kill-hogs  # also kill non-system CPU hogs
#
# Stages run strictly one after another inside run_release_matrix.sh, each in
# its own process under a guard, so they cannot overlap or affect each other.
# Every observation records the load average at its start; a run made on a busy
# machine is retained but never promoted, which is why this waits for quiet.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH=/usr/sbin:/sbin:/usr/local/bin:$PATH
export RENV_WATCHDOG_ENABLED=FALSE

tag=${1:?usage: tools/overnight_run.sh <tag> [--kill-hogs]}
kill_hogs=${2:-}
log="outputs/${tag}_overnight.log"
mkdir -p outputs
say() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" | tee -a "$log"; }
load_now() { sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}'; }

say "=== overnight run $tag ==="

# 1. Power. On battery macOS caps clock speeds and sleeps despite caffeinate,
#    which is why this refuses to start unplugged.
if ! pmset -g batt | head -1 | grep -q "AC Power"; then
  say "ABORT: on battery power. Plug in and rerun."
  exit 1
fi
say "power: AC"

# 2. Quiet the machine. GUI apps are asked to quit so nothing is lost.
for app in "Google Chrome" "Telegram" "Slack" "Safari" "Spotify" "Docker Desktop"; do
  if pgrep -xq "$app" 2>/dev/null || pgrep -fq "/$app.app/" 2>/dev/null; then
    say "quitting $app"
    osascript -e "tell application \"$app\" to quit" 2>/dev/null || true
  fi
done
sleep 10

# 3. Anything still burning CPU is reported, and killed only when asked. A
#    long-running computation is not something to destroy without being told.
hogs=$(ps -axo pid,pcpu,comm | awk 'NR>1 && $2 > 40 {print}' \
  | grep -vE "run_release_matrix|benchmark_|measure_|memory_monitor|Rscript|/R$|overnight_run|caffeinate|WindowServer|kernel_task" || true)
if [[ -n "$hogs" ]]; then
  say "still busy:"; echo "$hogs" | tee -a "$log"
  if [[ "$kill_hogs" == "--kill-hogs" ]]; then
    echo "$hogs" | awk '{print $1}' | while read -r pid; do
      say "killing pid $pid"; kill -TERM "$pid" 2>/dev/null || true
    done
    sleep 10
  else
    say "not killing them (pass --kill-hogs to kill); waiting for the load to fall instead"
  fi
fi

# 4. Wait for a sustained quiet period, up to two hours.
deadline=$(( $(date +%s) + 7200 )); quiet=0
while (( $(date +%s) < deadline )); do
  current=$(load_now)
  if (( $(echo "$current < 3.0" | bc -l) )); then quiet=$(( quiet + 1 )); else quiet=0; fi
  (( quiet >= 5 )) && break
  sleep 60
done
if (( quiet < 5 )); then
  say "ABORT: the machine never went quiet (load $(load_now)); nothing was measured."
  exit 1
fi
say "machine quiet (load $(load_now))"

# 5. Preflight: one tiny run of every stage type the matrix contains, with the
#    browser cut off from the network, so a missing local asset or R package
#    fails here in two minutes instead of hours into the run.
say "preflight: checking the measurement needs no network"
pre_dirs=(benchmarks/geometry_geoarrow/${tag}_preflight benchmarks/geometry_geoarrow/${tag}_preflight_static
          benchmarks/point_backends/${tag}_preflight benchmarks/point_backends/${tag}_preflight_shards
          benchmarks/point_backends/${tag}_preflight_payload benchmarks/memory/${tag}_preflight
          benchmarks/memory/${tag}_preflight_db benchmarks/memory/${tag}_preflight_runs)
rm -rf $pre_dirs
# A harness can exit 0 while individual observations fail, so the observations
# themselves are checked, not just the exit code.
rows_ok() {
  python3 - "$1" <<'PY' >> "$log" 2>&1
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
bad = [r for r in rows if r['ok'].strip().upper() != 'TRUE']
print(f"preflight {sys.argv[1]}: {len(rows)} observations, {len(bad)} failed")
for r in bad[:3]:
    print("  ", r.get('approach') or r.get('method'), (r.get('error') or '')[:160])
sys.exit(1 if bad or not rows else 0)
PY
}
preflight() {
  local name=$1 csv=$2; shift 2
  if ! BENCHMARK_OFFLINE=1 "$@" >> "$log" 2>&1; then
    say "ABORT: the $name stage failed in the preflight; the cause is at the end of $log"
    exit 1
  fi
  if ! rows_ok "$csv"; then
    say "ABORT: $name observations failed in the preflight; see the end of $log"
    exit 1
  fi
}
preflight geometry benchmarks/geometry_geoarrow/${tag}_preflight/geometry_raw.csv \
  Rscript benchmarks/geometry_geoarrow/benchmark_package_geometry.R \
  --n=500 --replicates=3 --status=smoke --out=benchmarks/geometry_geoarrow/${tag}_preflight
preflight geometry_static benchmarks/geometry_geoarrow/${tag}_preflight_static/geometry_static_raw.csv \
  Rscript benchmarks/geometry_geoarrow/benchmark_static_geometry.R \
  --n=500 --replicates=2 --status=smoke --out=benchmarks/geometry_geoarrow/${tag}_preflight_static
preflight point benchmarks/point_backends/${tag}_preflight/figures_raw.csv \
  Rscript benchmarks/point_backends/benchmark_figures.R \
  --n=1000 --replicates=2 --selfcontained=false --isolate-replicates=true \
  --status=smoke --out=benchmarks/point_backends/${tag}_preflight
preflight payload benchmarks/point_backends/${tag}_preflight_payload/payload_raw.csv \
  Rscript benchmarks/point_backends/benchmark_package_payload.R \
  --n=1000 --replicates=1 --status=smoke --out=benchmarks/point_backends/${tag}_preflight_payload
preflight memory benchmarks/memory/${tag}_preflight/memory_raw.csv \
  python3 benchmarks/memory/run_memory_matrix.py --out benchmarks/memory/${tag}_preflight \
  --db-dir benchmarks/memory/${tag}_preflight_db --sizes 10000 --replicates 1 --memory-gib 11 \
  --seconds 300 --browser true --interval 0.05 --status smoke
rm -rf $pre_dirs
say "preflight passed: every asset the browser needs is local"

# 6. The run itself. caffeinate keeps the machine awake; the stages are serial.
say "starting the full matrix"
caffeinate -dimsu ./benchmarks/run_release_matrix.sh "$tag" >> "$log" 2>&1
say "=== finished ==="
grep -E "\] (end|FAILED|SLEPT|all requested)" "outputs/package_${tag#outputs_package_}/driver.log" | tail -20 | tee -a "$log"
