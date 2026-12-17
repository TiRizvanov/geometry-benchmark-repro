#!/bin/zsh
# Serial publication-candidate run set for the paper (task 678). Every run is
# wrapped in the external deadline/footprint guard; nothing else should run on
# the machine while this script is active. Usage:
#   caffeinate -dims ./benchmarks/run_release_matrix.sh <tag> [stage ...]
# Stages (default: all in this order): memory points_1m points_5m points_large
# geometry geometry_static payload linked_selection. A stage whose output directory already
# exists is skipped, so the script can be resumed after an interruption.
# Browser launches honour BENCHMARK_OFFLINE=1 and BENCHMARK_CHROMIUM_ARGS (see
# benchmarks/lib/browser_launch.mjs); both are recorded in every manifest and a
# publication candidate must record no extra Chromium switches.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH=/usr/sbin:/sbin:$PATH
unset R_GC_MEM_GROW
# renv's lock watchdog is a second R process that no workflow owns.
export RENV_WATCHDOG_ENABLED=FALSE
tag=${1:?tag, e.g. outputs_package_release_9006_20260915}
shift
stages=("$@")
if (( ${#stages} == 0 )); then stages=(memory points_1m points_5m points_large geometry geometry_static payload linked_selection); fi
# Timing caps follow the memory matrix: a workflow is timed at a size only if
# it completed that size (and every smaller one) under the guard in every
# replicate. Method names map from the memory harness to the timing backends.
caps_from_memory() {
  python3 - "$1" <<'PY'
import csv, sys, collections
rows = list(csv.DictReader(open(sys.argv[1])))
names = {'ggplot2': 'ggplot2', 'plotly_webgl': 'plotly_webgl', 'rdeckgl_json': 'rdeckgl',
         'rdeckgl_arrow_file': 'rdeckgl_arrow', 'dbvisuals_arrow_file': 'dbvisuals'}
ok = collections.defaultdict(lambda: collections.defaultdict(list))
for r in rows:
    ok[r['method']][int(float(r['n_points']))].append(r['ok'].strip().lower() == 'true')
caps = []
for method, backend in names.items():
    cap = 0
    for n in sorted(ok[method]):
        if ok[method][n] and all(ok[method][n]): cap = n
        else: break
    assert cap > 0, f'{method} completed no size in the memory matrix'
    caps.append(f'{backend}:{cap}')
print(','.join(caps))
PY
}
# vitessceR is not in the memory matrix: its cap is a declared experimental
# choice. Vitessce parses its CSV input as one JavaScript string, which V8 caps
# near 512 MB (about 10 million rows of this table), so the default is 5M; a
# one-replicate pilot may justify VITESSCE_CAP=10000000.
memory_caps() { echo "$(caps_from_memory "benchmarks/memory/$tag/memory_raw.csv"),vitessce:${VITESSCE_CAP:-5000000}"; }
guard=outputs/package_${tag#outputs_package_}
mkdir -p "$guard"
log="$guard/driver.log"
say() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" | tee -a "$log"; }
guarded() {
  local name=$1 seconds=$2; shift 2
  if [[ -e "$guard/$name/guard.json" ]]; then say "skip $name (guard record exists)"; return; fi
  say "start $name"
  python3 benchmarks/verify/run_guarded.py --out "$guard/$name" --seconds "$seconds" --memory-gib 12 -- "$@" >> "$log" 2>&1 || say "FAILED $name (see $guard/$name)"
  if python3 -c "import json,sys; sys.exit(0 if json.load(open('$guard/$name/guard.json')).get('sleep_seconds',0) > 30 else 1)"; then
    say "SLEPT during $name: the machine slept inside the measurement window; rerun this stage"
  fi
  say "end $name"
}
for stage in "${stages[@]}"; do
  case $stage in
    memory)
      if [[ -e "benchmarks/memory/$tag/manifest.json" ]]; then say "skip memory"; continue; fi
      say "start memory"
      python3 benchmarks/memory/run_memory_matrix.py --out "benchmarks/memory/$tag" \
        --db-dir "benchmarks/memory/${tag}_db" --sizes 1000000,2000000,5000000,10000000,20000000 \
        --replicates 3 --memory-gib 11 --seconds 600 --browser true --interval 0.05 \
        --status publication_candidate >> "$log" 2>&1 || say "FAILED memory"
      say "end memory" ;;
    points_1m)
      # plotly SVG runs the whole 1K-1M range here rather than stopping at its
      # 50K default, so the paper shows how SVG scales; a pilot took 13 s at 1M,
      # well inside the 120 s per-measurement deadline. 75K, 150K and 350K sit
      # between the former grid points so the static/Arrow crossovers are located
      # rather than bracketed.
      guarded 1m 5400 Rscript benchmarks/point_backends/benchmark_figures.R \
        --n=1000,5000,10000,50000,75000,100000,150000,250000,350000,500000,1000000 --replicates=5 --selfcontained=false \
        --isolate-replicates=true --caps="$(memory_caps),plotly_svg:1000000" --status=publication_candidate \
        --out="benchmarks/point_backends/${tag}_1m" ;;
    points_5m)
      guarded 5m 7200 Rscript benchmarks/point_backends/benchmark_figures.R \
        --n=2000000,5000000 --figure=gpu --replicates=5 --selfcontained=false --isolate-replicates=true \
        --timeout=1200 --browser-timeout=600000 --caps="$(memory_caps)" --status=publication_candidate \
        --out="benchmarks/point_backends/${tag}_5m" ;;
    points_large)
      # Caps come from the memory matrix (memory_caps); LARGE_CAPS overrides them.
      guarded large 10800 Rscript benchmarks/point_backends/benchmark_figures.R \
        --n=10000000,20000000 --figure=gpu --replicates=5 --selfcontained=false --isolate-replicates=true \
        --timeout=1800 --browser-timeout=600000 --caps="${LARGE_CAPS:-$(memory_caps)}" \
        --status=publication_candidate --out="benchmarks/point_backends/${tag}_large" ;;
    geometry)
      guarded geometry 7200 Rscript benchmarks/geometry_geoarrow/benchmark_package_geometry.R \
        --replicates=20 --status=publication_candidate --out="benchmarks/geometry_geoarrow/$tag" ;;
    geometry_static)
      guarded geometry_static 3600 Rscript benchmarks/geometry_geoarrow/benchmark_static_geometry.R \
        --replicates=5 --status=publication_candidate --out="benchmarks/geometry_geoarrow/${tag}_static" ;;
    payload)
      guarded payload 3600 Rscript benchmarks/point_backends/benchmark_package_payload.R \
        --status=publication_candidate --out="benchmarks/point_backends/${tag}_payload" ;;
    linked_selection)
      # Brush-to-linked-view latency for dbVisuals, rMosaic (R and WASM DuckDB)
      # and a Shiny + ggplot2 baseline; caps are the driver's defaults
      # (the baseline redraws every point per brush and stops at 5M).
      # LINKED_CAPS (e.g. dbvisuals:5000000) lowers a workflow's planned upper
      # bound; the manifest records the caps the run used.
      guarded linked_selection 14400 Rscript benchmarks/linked_selection/benchmark_linked_selection.R \
        --n=100000,1000000,5000000,20000000 --replicates=3 --brushes=8 ${LINKED_CAPS:+--caps=$LINKED_CAPS} \
        --status=publication_candidate --out="benchmarks/linked_selection/$tag" ;;
    *) say "unknown stage $stage"; exit 2 ;;
  esac
done
say "all requested stages finished"
