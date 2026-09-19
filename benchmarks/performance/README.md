# Design-preserving performance follow-up

These scripts produce **development comparisons**, not replacements for the publication startup/geometry datasets. Compare a frozen pre-change source/library with the candidate under the same R and dependency versions. Preserve failed runs and use new output paths.

## Source-level row/serializer comparisons

    Rscript --vanilla benchmarks/performance/compare_rdeckgl_source.R BASELINE_RDECKGL CURRENT_RDECKGL 50000 5 NEW_OUTPUT_DIRECTORY
    Rscript --vanilla benchmarks/performance/compare_rmosaic_source.R BASELINE_RMOSAIC CURRENT_RMOSAIC 50000 5 NEW_OUTPUT.csv timing

The baseline expressions are extracted from the actual source, not reimplemented for a favorable comparison. Output/wire equality is checked outside timing. Variant order alternates; R GC runs before observations. rDeckgl writes separate elapsed and Rprofmem allocation passes. rMosaic accepts `allocation` instead of `timing` for a separate allocation run. Recorded R allocations are not peak process RAM. Row conversion is only part of a query/export workflow.

## Actual installed rDeckgl widget export

Install the two source versions into separate libraries, outside an unrelated renv project. Do not replace the publication `.benchmark-library/`.

    python3 benchmarks/performance/test_compare_widget_export.py
    python3 benchmarks/verify/run_guarded.py --out NEW_GUARD_DIRECTORY --seconds 900 --memory-gib 6 -- python3 benchmarks/performance/compare_widget_export.py --baseline-library BASELINE_LIBRARY --candidate-library CANDIDATE_LIBRARY --out NEW_OUTPUT_DIRECTORY --sizes 100000,1000000 --replicates 5

Each observation starts a fresh R process and performs the same 1,000-row warmup. Construction and `saveWidget(selfcontained=FALSE)` are timed separately. Process/package loading, warmup and validation are excluded. The saved HTML JSON is parsed and checked against every input coordinate; each paired data payload must match. The controller records all observations immediately and rejects incomplete or mismatched pairs. Browser startup is not included in these export measurements.

The macOS guard is a sampled physical-footprint/deadline monitor, not a hard OS memory quota. Preserve its command log and guard record as well as raw observations.

## Real dbVisuals interaction comparisons

The viewer repository contains `scripts/benchmark-interactions.cjs` and its protocol regression tests. Export the real dimension-reduction example separately with baseline and candidate installed libraries. Then run from that repository:

    node --test scripts/test-selection-scheduler.mjs scripts/test-interaction-protocol.cjs
    node scripts/benchmark-interactions.cjs BASELINE_EXPORT_DIRECTORY CANDIDATE_EXPORT_DIRECTORY NEW_OUTPUT.json 5

This compares repeated selection, clear and viewport updates in fresh browser contexts, with one warmup sequence. Both versions use the same real cells and software WebGL configuration. Completion requires `onAfterRender` with the expected row counts (and viewport for a view change), rather than arbitrary sleeps or canvas existence. Raw JSONL survives failed runs. This is not native-GPU throughput, a competitor ranking, or proof that every interaction becomes faster. The delayed-query scheduler regressions demonstrate correctness/coalescing, not measured performance.

Keep the paper's frozen source/runtime identity distinct from these development versions. After changing benchmark scripts, rerun their protocol tests and do not mix pre-change observations into a new complete comparison.
