# Benchmark Measurement-Validity Audit

## Harness changes after the pre-rerun audit — 9 October 2026

The read-only audit of run set `outputs_package_release_9010_20260920`
(paper repository, `audit_report.md`) listed harness weaknesses B1-B6 and a
provenance item A13. The harness now addresses them; every item below takes
effect in the next full seven-stage run set and does not alter any archived
result.

| Item | Finding | Change (file) | Status |
|---|---|---|---|
| B1 | ggplot2 baseline rasterised with the default device; ragg not installed, device not recorded | ragg (with systemfonts, textshaping) in `renv.lock`; `device = ragg::agg_png` in `benchmark_figures.R`, `memory/measure_workflow.R`, `benchmark_static_geometry.R`; `ggplot_device`, `ragg` version in every manifest | addressed in next run set |
| B2 | geometry stage drew a sub-pixel scene (zoom 0, target 0,0) | view fitted to the polygon grid in `benchmark_package_geometry.R`; view parameters per row and in the manifest; probe reports `central_opaque_pixels`. Transport unchanged (base64-inlined; `html_bytes` recorded and stated) | addressed in next run set |
| B3 | memory peaks of fast workflows were sampled lower bounds (realised period 0.09-0.15 s) | `memory_monitor.py`: `rusage_info_v4.ri_lifetime_max_phys_footprint` per process per pass (`r_peak_hwm_bytes`, `browser_hwm_sum_bytes`), final read of the exited R process before reaping, enumeration restricted to the pgid/ppid tree, `realised_interval_s` recorded | addressed in next run set |
| B4 | Mosaic timing rows measured through inline JSON transport | unchanged by decision: rows stay as the historical default transport and the text states that `saveWidget()` JSON serialisation dominates the raster number | not changed (documented) |
| B5 | scene parameters differed (dot 1.8 vs 4 px; 1200x900 / 1280x720 / 800x600 canvases) | `benchmark_figures.R`, `measure_workflow.R`: 1280x720 for every backend, 4 px marks, ggplot2 dot measured on a ragg capture device and written to the manifest (`point_diameter_px`) | addressed in next run set |
| B6 | DuckDB `memory_limit` only in the memory stage | `SET memory_limit='2GB'` on the timing-stage connection, recorded as `duckdb_memory_limit` | addressed in next run set |
| A13 | WebGL renderer never recorded | `lib/browser_launch.mjs` shared launch; `webgl_renderer` per browser observation, `browser_renderer` once per manifest (all stages incl. memory) | addressed in next run set |
| C | hash gaps: rMosaic JS, dbVisuals NAMESPACE, driver script; stage aborted on a failed observation; timing guard saw no browser | `run_manifest.R` hashes rMosaic `mosaic.js` + bundle and includes `run_release_matrix.sh`; `setup_dbvisuals_source.R` hashes NAMESPACE (identity md5 5017c848 -> 02809380, installed package unchanged, verified against tag 623041f2); isolated point loop records failed conditions and continues; `run_guarded.py` enumerates the ppid tree | addressed in next run set |
| A14 | crossovers bracketed, not located | sizes 75K, 150K, 350K added to the 1M stage | addressed in next run set |

`check_package_run.py` enforces the new fields for runs whose checksum set
contains `benchmarks/lib/browser_launch.mjs` and rejects a publication candidate
measured with extra Chromium switches (`BENCHMARK_CHROMIUM_ARGS`).

## Current status — 25 September 2026

The audit below concerns historical revision `463a290`, not 22 unresolved
defects in today's harness. This review starts at `59456e5`; the current run
family is `outputs_package_release_9010_20260920`. See
[the pinned reproduction recipe](PACKAGE_BENCHMARKS.md).

Supported point bindings, widget-save timing, medians/quartiles, warmup,
rotated order and provenance gates are already in the baseline. This cleanup
restores a pinned geometry worker, rejects corrupt cached assets and permits
an explicit browser path; historical results and hashes are unchanged.
Twelve deck.gl completion fixtures passed in WSL2/Chromium 149, not a timing
replication of the publication's Mac environment.

Remaining limits:

- **Mosaic raster completion:** nonzero image alpha, not verified aggregate
  contents or row counts. A correct-data oracle and wrong-data negative test
  remain necessary before relying on a new raster run.
- **Mosaic startup:** the measured path materializes R rows with default WASM
  transport, not the alternative SQL/Arrow-file path.
- **Native rMosaic memory:** setup plus a separate aggregation query, excluding
  browser rendering and a complete Shiny interaction.
- **Metrics:** serialized bytes are not RAM; independent process peaks are not
  a simultaneous total, and observed sizes do not establish capacity.
- **Scope:** these are R-workflow baselines, not Canvas performance. Individual
  chart-recreation checks do not transfer their timings to the app.
- **Reproduction:** rerun repaired geometry on the publication setup before
  freezing results; the guarded memory matrix is Mac-specific.

No new benchmark family or manuscript change is selected here.

---

## Purpose and scope

This document audits whether the benchmark implementations committed at
`463a290`:

1. execute the workload they say they execute;
2. verify that the expected data reached the renderer;
3. start and stop timing at the named boundaries;
4. avoid omitted or duplicated work; and
5. preserve enough raw evidence and metadata to reproduce a result.

This audit does **not** decide:

- which benchmarks belong in the manuscript;
- whether comparisons between implementations are fair or symmetric;
- whether dbVisuals2, rDeckgl, or rMosaic should be the primary artifact; or
- how the manuscript should interpret or present the results.

Those questions are deliberately deferred. This branch initially changes no
benchmark code or result files.

## Status definitions

- **Confirmed:** demonstrated directly by the committed code or saved output.
- **Needs reproduction:** credible concern that requires an independent run.
- **Corrected, unverified:** a correction exists, but its acceptance test and
  final runs are incomplete.
- **Verified:** the acceptance test passes in the supported environments.

## Severity definitions

- **Critical:** a benchmark can report success for the wrong workload, or a
  reported number does not measure its named endpoint.
- **High:** the implementation can materially distort or mislabel a result.
- **Medium:** uncertainty, failure handling, or repeatability is weakened.
- **Documentation:** the implementation may be usable, but its label or
  provenance is insufficient.

## Benchmark inventory

| Family | Entry point | Main generated values |
| --- | --- | --- |
| Point rendering | `benchmarks/point_backends/benchmark_figures.R` | build, browser-render and combined timing; HTML/PNG bytes |
| Serialized R objects | `benchmarks/point_backends/benchmark_visual_backends.R` | build time and `serialize()` bytes |
| Polygon transfer | `benchmarks/geometry_geoarrow/benchmark_geometry_4paths_breakdown.R` | query/export, transport, decode, widget construction and optional first-frame timing |

## Findings summary

| ID | Severity | Status | Summary |
| --- | --- | --- | --- |
| POINT-01 | Critical | Confirmed | The rDeckgl point layer uses a literal table-name string that the current hydration path does not resolve. |
| POINT-02 | Critical | Confirmed | Canvas-pixel detection does not prove that the expected point rows were rendered. |
| POINT-03 | High | Confirmed | `saveWidget()` serialization time is excluded from `total_ms`. |
| POINT-04 | High | Confirmed | rMosaic completion checks are visual rather than semantic. |
| POINT-05 | Medium | Confirmed | Measured runs have no discarded warmup and use a fixed method order. |
| POINT-06 | Medium | Confirmed | Repeated failures cause remaining conditions for a method and size to be skipped. |
| POINT-07 | Medium | Confirmed | Small samples are summarized with means without a robust summary of skew or startup outliers. |
| SIZE-01 | High | Confirmed | R `serialize()` bytes are not runtime RAM, browser memory, or transfer bytes. |
| SIZE-02 | Critical | Confirmed | The constant rDeckgl object-size result uses the same unresolved point binding. |
| SIZE-03 | High | Confirmed | Far-range memory-reference intersections are extrapolations, not measured limits. |
| SIZE-04 | Documentation | Confirmed | Data externalized behind database/query handles must be identified separately from embedded data. |
| POLY-01 | Critical | Confirmed | `total_ms` excludes browser first-frame time. |
| POLY-02 | Critical | Confirmed | Browser first-frame measurement is disabled by default and absent from the publication output. |
| POLY-03 | Critical | Confirmed | Query-backed paths separately fetch/decode data and then invoke rDeckgl hydration for the query again. |
| POLY-04 | High | Confirmed | Some reported decode phases are not the decode operation used by the browser render. |
| POLY-05 | High | Confirmed | Totals combine separately executed phase probes rather than one traced object moving through one pipeline. |
| POLY-06 | Critical | Confirmed | First-frame success requires only canvas creation, not expected polygon features. |
| POLY-07 | High | Confirmed | `payload_rows` records the expected source count rather than an observed browser-layer count. |
| PROV-01 | High | Confirmed | Numeric consistency checks do not prove that copied CSVs came from the committed harness. |
| PROV-02 | Medium | Needs reproduction | A complete command, commit and runtime manifest is not yet attached to every result set. |
| PROV-03 | Medium | Confirmed | Smoke, pilot and publication-candidate outputs require explicit, machine-readable status labels. |
| PROV-04 | Medium | Needs reproduction | Excluded and failed replicates need complete retention and reasons in raw outputs. |

## Detailed findings

### POINT-01: rDeckgl point data are not semantically bound

- **Severity:** Critical
- **Status:** Confirmed
- **Location:** `benchmarks/point_backends/benchmark_figures.R`, rDeckgl
  backend definition.
- **Intended behavior:** register `n` points and render those rows through
  rDeckgl.
- **Observed behavior:** the layer uses `data = "points"`. The rDeckgl
  hydration path used by the benchmark resolves a data node with a DuckDB
  query, not a literal table-name string; the literal remains in the layer.
- **Evidence:** the point table is passed to `rDeckgl::deckgl()`, but the layer
  specification does not contain a supported reference to it. The saved timing
  is nearly flat while the input increases from 1,000 to 5,000,000 rows.
- **Potential consequence:** a run can be recorded as successful without the
  expected table reaching the live layer.
- **Acceptance test:** inspect the live deck.gl layer; require exactly `n`
  rows, at least one finite position accessor result, and no page or console
  error. Deliberately breaking the query must make the replicate fail.

### POINT-02: painted-canvas detection is not semantic completion

- **Severity:** Critical
- **Status:** Confirmed
- **Location:** `benchmarks/point_backends/measure_render_v2.mjs`, canvas
  detection.
- **Intended behavior:** stop when the expected visualization is visible.
- **Observed behavior:** a canvas with more than a small number of non-white
  sampled pixels can satisfy the detector.
- **Potential consequence:** an initialized renderer, background or unrelated
  marks can satisfy the endpoint even when the expected rows are absent.
- **Acceptance test:** require the expected live data rows and valid accessors
  in addition to a non-zero canvas and stable animation frames.

### POINT-03: HTML serialization is outside the reported total

- **Severity:** High
- **Status:** Confirmed
- **Location:** `benchmarks/point_backends/benchmark_figures.R`,
  `measure_browser()` and the `total` calculation.
- **Intended behavior:** report construction, HTML serialization and browser
  rendering when those phases are described as end to end.
- **Observed behavior:** `htmlwidgets::saveWidget()` completes before the
  browser timer is read, but its elapsed time is neither retained nor added to
  `total_ms`.
- **Potential consequence:** methods with large serialization costs are
  reported without that cost.
- **Acceptance test:** record `build_ms`, `save_ms` and `render_ms` separately;
  define `total_ms` from the explicitly named phases and verify it arithmetically.

### POINT-04: rMosaic completion is visual rather than semantic

- **Severity:** High
- **Status:** Confirmed
- **Location:** `benchmarks/point_backends/measure_render_v2.mjs`, Mosaic SVG
  and raster checks.
- **Observed behavior:** an SVG image or more than five circles is treated as
  completion. The expected table size or selected row set is not inspected.
- **Potential consequence:** partial, stale or unrelated marks can pass.
- **Acceptance test:** identify a stable live Mosaic state or coordinator
  interface and verify the expected source/result rows. A mismatched fixture
  must fail.

### POINT-05: no discarded warmup and fixed method order

- **Severity:** Medium
- **Status:** Confirmed
- **Observed behavior:** measured repetitions begin immediately, and active
  methods run in the same order.
- **Potential consequence:** initialization, filesystem cache, JIT and method
  order can be confounded with measured differences.
- **Acceptance test:** discard declared warmups, randomize or counterbalance
  method order deterministically, and record the actual order in raw output.

### POINT-06: failure-triggered skipping creates incomplete conditions

- **Severity:** Medium
- **Status:** Confirmed
- **Observed behavior:** after repeated failures, the method is skipped for
  the remaining repetitions at that point count.
- **Potential consequence:** summaries can contain differing replicate counts,
  while later failure behavior is not observed.
- **Acceptance test:** retain one raw row for every planned condition, with a
  status and reason; summaries must report planned, successful, failed and
  skipped counts.

### POINT-07: summaries do not expose skew or startup outliers

- **Severity:** Medium
- **Status:** Confirmed
- **Observed behavior:** the principal summary uses means with small replicate
  counts.
- **Potential consequence:** a few initialization or browser outliers can
  materially change the reported center.
- **Acceptance test:** retain raw values and report at least a robust center
  and dispersion, such as median and IQR, alongside any mean-based interval.

### SIZE-01: serialized object bytes have a narrow meaning

- **Severity:** High
- **Status:** Confirmed
- **Location:** `benchmarks/point_backends/benchmark_visual_backends.R`,
  `serialize_size_bytes()`.
- **Observed behavior:** the metric is `length(serialize(object, NULL))`.
- **Potential consequence:** downstream text can misinterpret it as resident
  RAM, peak process memory, browser heap or transferred bytes.
- **Acceptance test:** label the field and every downstream use as serialized
  R object bytes. Measure other resources independently if they are named.

### SIZE-02: rDeckgl size uses the unresolved point binding

- **Severity:** Critical
- **Status:** Confirmed
- **Observed behavior:** the rDeckgl object-size builder uses the same literal
  `data = "points"` layer value as POINT-01.
- **Potential consequence:** constant size may describe a specification that
  does not resolve to the intended data.
- **Acceptance test:** first satisfy POINT-01, then confirm both the compact
  object and a live layer containing exactly `n` rows.

### SIZE-03: far-range intersections are extrapolations

- **Severity:** High
- **Status:** Confirmed
- **Observed behavior:** downstream memory-reference intersections are derived
  from fitted growth outside the measured range.
- **Potential consequence:** an estimated intersection can be mistaken for a
  tested capacity or failure threshold.
- **Acceptance test:** preserve the fitted range and uncertainty, label all
  extrapolated values, and never describe them as observed limits.

### SIZE-04: storage location is part of the metric definition

- **Severity:** Documentation
- **Status:** Confirmed
- **Observed behavior:** some objects embed data while others retain a database
  or query handle.
- **Potential consequence:** serialized object bytes alone do not identify
  where the corresponding data reside.
- **Acceptance test:** record whether data are embedded, held in an R/native
  database, held in browser/WASM memory, or resolved through a query.

### POLY-01: `total_ms` excludes browser first-frame time

- **Severity:** Critical
- **Status:** Confirmed
- **Location:** `benchmarks/geometry_geoarrow/benchmark_geometry_4paths_breakdown.R`,
  final `mutate()`.
- **Observed behavior:** `total_ms` adds query/export, transport, decode and
  widget-construction `render_ms`; browser time is added only to the separate
  `total_plus_first_frame_ms` field.
- **Potential consequence:** `total_ms` cannot be interpreted as time to a
  visible browser result.
- **Acceptance test:** define and document both boundaries precisely and use
  only the matching field for each named endpoint.

### POLY-02: publication output has no browser first-frame measurement

- **Severity:** Critical
- **Status:** Confirmed
- **Observed behavior:** `--browser-first-frame` defaults to false, and the
  saved 100,000-polygon summary has `NA` browser first-frame values.
- **Potential consequence:** no browser-visible endpoint can be derived from
  that output.
- **Acceptance test:** publication-candidate runs must record a successful or
  failed browser completion observation for every planned replicate when a
  browser endpoint is claimed.

### POLY-03: query-backed paths can account for the query twice

- **Severity:** Critical
- **Status:** Confirmed
- **Observed behavior:** the script calls `fetch_with_phases()` and separately
  decodes its result, then calls `rDeckgl::deckgl()` with the same query-backed
  specification. rDeckgl hydrates that query during construction.
- **Potential consequence:** the summed total can include two executions of
  data acquisition or conversion.
- **Acceptance test:** instrument query execution counts and require the
  declared pipeline to execute each phase exactly once, unless repetitions are
  explicitly named and reported separately.

### POLY-04: some decode probes are disconnected from browser rendering

- **Severity:** High
- **Status:** Confirmed
- **Observed behavior:** several paths decode a fetched or file-based value in
  R for phase timing, while the widget subsequently consumes a separately
  hydrated or encoded value and decodes again in JavaScript.
- **Potential consequence:** a field named `decode_ms` may not measure the
  decode operation on the path that produced the browser result.
- **Acceptance test:** trace one payload identifier through export, transport,
  decode and render; record the runtime in which each phase occurs.

### POLY-05: phase totals combine separate probes

- **Severity:** High
- **Status:** Confirmed
- **Observed behavior:** export/fetch, R-side decode, widget construction and
  optional browser load are invoked as separate timed operations rather than a
  single instrumented transaction.
- **Potential consequence:** the sum can omit overlap, add unused work, or
  include repeated work.
- **Acceptance test:** either measure one end-to-end transaction or label the
  values as independent component probes and do not sum them as one execution.

### POLY-06: canvas creation does not prove polygon completion

- **Severity:** Critical
- **Status:** Confirmed
- **Location:** `benchmarks/geometry_geoarrow/measure_first_frame_playwright.mjs`.
- **Observed behavior:** the first non-zero canvas is marked on an animation
  frame. No live layer or feature count is inspected.
- **Potential consequence:** an empty deck.gl initialization can pass.
- **Acceptance test:** require the expected live polygon-feature count,
  geometry/accessor validity, a non-zero canvas and stable frames. An invalid
  geometry fixture must fail.

### POLY-07: `payload_rows` is expected, not observed

- **Severity:** High
- **Status:** Confirmed
- **Observed behavior:** rows store the source count as `payload_rows`; that
  value is not read from the browser layer.
- **Potential consequence:** the output can appear to record successful row
  delivery without having observed it.
- **Acceptance test:** separate `source_rows`, `payload_rows` and
  `rendered_rows`, and state how each value was observed.

### PROV-01: numeric consistency is not generation provenance

- **Severity:** High
- **Status:** Confirmed
- **Observed behavior:** downstream paper checks can confirm that prose values
  match copied CSVs, but that does not establish which command, code commit or
  environment generated those CSVs.
- **Potential consequence:** internally consistent numbers can still be
  detached from the committed harness.
- **Acceptance test:** attach a manifest to every publication-candidate result
  set and verify its source CSV checksum before figure or prose generation.

### PROV-02: complete runtime manifests require verification

- **Severity:** Medium
- **Status:** Needs reproduction
- **Acceptance test:** every result set records the repository commit, package
  commits/versions, exact command, OS, hardware, R, Node, browser, Playwright,
  warmups, repetitions, dataset seed/size, start time and finish time.

### PROV-03: output purpose needs a machine-readable label

- **Severity:** Medium
- **Status:** Confirmed
- **Observed behavior:** the repository contains smoke, exploratory and larger
  result directories whose publication status is inferred from names and prose.
- **Potential consequence:** a pilot output can be consumed as publication
  evidence accidentally.
- **Acceptance test:** add an explicit status such as `smoke`, `pilot`,
  `invalidated` or `publication_candidate` to the manifest and reject
  non-candidate inputs during paper generation.

### PROV-04: failures and exclusions require complete raw retention

- **Severity:** Medium
- **Status:** Needs reproduction
- **Potential consequence:** dropping a failure before raw-output creation can
  make reliability and effective sample size impossible to audit.
- **Acceptance test:** emit a raw row for every planned replicate and retain
  status, failure phase, error, timeout and exclusion reason.

## Cross-environment verification matrix

| Check | Windows | macOS | Required evidence |
| --- | --- | --- | --- |
| Exact rDeckgl point rows | Pending | Pending | Raw live-layer detector output |
| Broken rDeckgl query fails | Pending | Pending | Failed replicate and reason |
| Serialization phase retained | Pending | Pending | Raw phase columns and arithmetic check |
| rMosaic semantic rows | Pending | Pending | Stable live plot/coordinator state |
| Exact polygon features | Pending | Pending | Raw live-layer detector output |
| No duplicate polygon query | Pending | Pending | Instrumented query count |
| Complete result manifest | Pending | Pending | Manifest plus CSV checksums |

## Resolution process

1. Reproduce or independently confirm the finding.
2. Add the smallest acceptance or regression test that fails before correction.
3. Implement one focused correction.
4. Retain before-and-after evidence.
5. Verify on the applicable environments.
6. Update this document's status without changing the deferred scope decisions.

Corrections should use separate commits referencing the finding ID, for example:

`fix(point): require exact renderer rows [POINT-02]`

## Deferred questions

- Selection of primary manuscript benchmarks.
- App-versus-package benchmark scope.
- Comparative fairness and matched workload boundaries.
- Manuscript wording, figures and interpretation.
