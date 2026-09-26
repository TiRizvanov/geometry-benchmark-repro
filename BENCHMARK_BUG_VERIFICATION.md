# Independent verification of the measurement-validity audit

Historical verification of `463a290` and the package versions listed below.
For the current release evidence and unresolved boundaries, start with the
[25 September status](VALIDITY_AUDIT.md#current-status--25-september-2026).

Companion to `VALIDITY_AUDIT.md`. That document lists 22 findings against the
benchmarks at `463a290`. This one records what happened when they were checked
independently on a second machine, which of them reproduce, and what turned up
that the audit did not list.

Nothing here decides the deferred questions (app versus packages, which
benchmarks belong in the manuscript, comparative fairness). No benchmark code
and no result file is changed on this branch; the two scripts added under
`benchmarks/verify/` only observe.

## Environment

macOS 15.6 (arm64), R 4.5.1, rDeckgl 0.1.0, rMosaic 0.1.3, plotly 4.12.0,
htmlwidgets 1.6.4, Node 22.19.0, Playwright Chromium headless. The audited
harness itself was not re-run; the widgets under test are rebuilt from the
layer specification in `benchmarks/point_backends/benchmark_figures.R:166-179`.

## Method

Two observation scripts, both committed here:

- `benchmarks/verify/verify_point_binding.R` builds the point widget with the
  layer binding the benchmarks use (`data = "points"`) and with the binding
  `rDeckgl` resolves (`data = list(type = "duckdb", query = ...)`), and reports
  build time, `saveWidget()` time, serialized spec bytes and HTML bytes.
- `benchmarks/verify/verify_render_endpoint.mjs` loads one saved widget and
  times three competing completion endpoints on the same page load: the current
  pixel rule, the same rule with alpha respected, and the live deck.gl layer
  reaching the expected instance count.

Reproduce with:

```sh
Rscript benchmarks/verify/verify_point_binding.R --out=/tmp/verify --n=1000,100000
node benchmarks/verify/verify_render_endpoint.mjs /tmp/verify/bare_string_100000.html 100000
node benchmarks/verify/verify_render_endpoint.mjs /tmp/verify/duckdb_query_100000.html 100000
```

## Status of the 22 audit findings

| ID | Audit severity | This check | Note |
| --- | --- | --- | --- |
| POINT-01 | Critical | Reproduced by execution | Live layer holds 0 rows; deck.gl fetches the string as a URL |
| POINT-02 | Critical | Reproduced, and stronger than stated | The rule is satisfied maximally by an empty canvas — see NEW-02 |
| POINT-03 | High | Reproduced by execution | `saveWidget()` cost 197-7,770 ms in the runs below and is not in `total_ms` |
| POINT-04 | High | Confirmed by inspection | `measure_render_v2.mjs:83,88` accept one `<image>` or six `<circle>` elements |
| POINT-05 | Medium | Confirmed, and observed | First measured build 1,614 ms, same build warm 120 ms; order fixed at `benchmark_figures.R:249` |
| POINT-06 | Medium | Confirmed by inspection | Skipped rows are written but dropped again by `filter(ok)` at `benchmark_figures.R:338` |
| POINT-07 | Medium | Confirmed by inspection | `benchmark_figures.R:340-345` summarises with means only |
| SIZE-01 | High | Confirmed by inspection | `benchmark_visual_backends.R:76-77` |
| SIZE-02 | Critical | Reproduced by execution | Constant 767-byte spec at every n — see NEW-03 for what the corrected number is |
| SIZE-03 | High | Confirmed by inspection | Manuscript fits to 5M and quotes an intersection at 21M points |
| SIZE-04 | Documentation | Confirmed by inspection | Now load-bearing: the corrected size claim depends on the transport (NEW-03) |
| POLY-01 | Critical | Reproduced from saved output | `benchmark_geometry_4paths_breakdown.R:1146` |
| POLY-02 | Critical | Reproduced from saved output | All 1,120 rows of `outputs_100k` carry `browser_first_frame_ok = FALSE` |
| POLY-03 | Critical | Confirmed by inspection | `:644` fetches `q_direct`, `:648-650` hands the same query to `deckgl()`, which re-runs it |
| POLY-04 | High | Confirmed by inspection | `:646` decodes WKB in R; the widget consumes the GeoArrow node built at `:166` |
| POLY-05 | High | Confirmed by inspection | Phases are separate `measure_ms()` calls summed at `:1146` |
| POLY-06 | Critical | Reproduced by execution | A deck with 0 rows and a 404 for its data reports `ok`, 176 ms, `canvas-first-raf` |
| POLY-07 | High | Reproduced from saved output | `payload_rows` equals `n_polygons` in every row; assigned from the source count at `:971` |
| PROV-01 | High | Confirmed by inspection | No manifest ties `outputs_100k` to a command or commit |
| PROV-02 | Medium | Not checked | Needs a fresh instrumented run |
| PROV-03 | Medium | Confirmed by inspection | Status is inferable only from directory names |
| PROV-04 | Medium | Not checked | Needs a fresh instrumented run |

## Findings not in the audit

### NEW-01: the unresolvable binding is in five scripts, not one

- **Severity:** Critical
- **Location:** `benchmarks/point_backends/benchmark_figures.R:170`,
  `benchmark_visual_backends.R:119`, `benchmark_e2e.R:117`,
  `benchmark_fps.R:114`, `benchmarks/interactivity_fps/benchmark_interactivity.R:105`
- POINT-01 names the first and SIZE-02 the second. The same bare table-name
  binding appears in all five, so every rDeckgl point number this repository
  produces — startup time, serialized size, frame rate and interactivity — is
  measured against a layer with no data. The frame-rate results in particular
  are the frame rate of an empty scene, which is why they are stable.
- **Acceptance test:** grep for a layer `data` value that is a bare string; there
  should be none.

### NEW-02: the pixel rule is satisfied maximally by an empty canvas

- **Severity:** Critical
- **Location:** `benchmarks/point_backends/measure_render_v2.mjs:68-74`
- The detector counts a sampled pixel when its R, G or B is below 240 and never
  reads alpha. An empty WebGL canvas reads back as transparent black — every
  channel 0 — so every sampled pixel counts. Measured on a deck with 0 rows:
  `nonWhite = 10000` of 10,000 samples, `opaque = 0`. On a correctly bound deck
  with 100,000 rows: `nonWhite = 10000`, `opaque = 36`.
- The metric is therefore saturated for any transparent canvas and carries no
  information about content. This is worse than "a small number of pixels can
  satisfy the detector": the empty case is indistinguishable from the full one,
  and it applies to plotly WebGL as well as deck.gl.
- Consequence beyond POINT-01: correcting the data binding alone would not
  restore a meaningful curve, because the endpoint would still fire on canvas
  presence. Both have to be fixed together.
- **Acceptance test:** require `alpha > 0` pixels, or the expected row count.
  The two agree closely once the data are bound (see the table below).

### NEW-03: the corrected size claim does not survive the transport that was benchmarked

- **Severity:** High
- **Location:** `benchmark_visual_backends.R:119` plus `rDeckgl::deckgl()`
  `data_transport`, which defaults to `inline` when no `data_dir` is given
- Serialized spec bytes, same widget, four configurations:

  | binding | transport | n = 1,000 | n = 100,000 |
  | --- | --- | --- | --- |
  | `data = "points"` (benchmarked) | n/a | 767 B | 767 B |
  | `type = "duckdb"`, JSON | inline (default) | 78,753 B | 7,800,753 B |
  | `type = "duckdb"`, JSON | `file` + `data_dir` | not measured | 7,800,753 B, sidecar 0 B |
  | `type = "duckdb"`, GeoArrow | `file` + `data_dir` | not measured | 913 B, sidecar 1,625,384 B |

- The constant sub-2 kB result is an artifact of the unresolved binding. With a
  binding rDeckgl resolves, the JSON path inlines the rows and grows linearly at
  roughly 78 bytes per point, and `data_transport = "file"` does not externalize
  a JSON-format node at all — the sidecar directory stays empty.
- The claim is recoverable, but only under `format = "geoarrow"` with a
  `data_dir`, which is not what any point benchmark ran, and the 1.6 MB sidecar
  then has to be reported alongside the 913-byte spec (this is SIZE-04 becoming
  load-bearing rather than documentary).
- **Acceptance test:** state the transport next to every size number, and report
  embedded bytes and externalized bytes separately.

### NEW-04: `total_plus_first_frame_ms` silently degrades to `total_ms`

- **Severity:** High
- **Location:** `benchmark_geometry_4paths_breakdown.R:1147`
- `total_ms + dplyr::coalesce(browser_first_frame_ms, 0)`. When the browser
  measurement is missing — the default — the field named for including the first
  frame equals the field that excludes it. In `outputs_100k` the two columns are
  identical in all 1,120 rows, maximum absolute difference 0.
- POLY-02 says the browser endpoint is absent. This adds that the output does
  not read as absent: it reads as measured and equal to zero.
- **Acceptance test:** `NA`, not 0, when a named phase was not observed.

### NEW-05: ggplot2's raster resolution changes in the middle of the sweep

- **Severity:** High
- **Location:** `benchmark_figures.R:202`, `dpi = ifelse(n > 500000, 72, 150)`
- The ggplot2 arm renders at 150 dpi up to 500,000 points and 72 dpi above it,
  about 4.3x fewer pixels. In `outputs/benchmarks/figures_raw.csv` the PNG
  payload drops from 1,157,361 B at 500,000 points to 331,534 B at 1,000,000.
- The discontinuity sits exactly at the crossover the manuscript cites, so the
  comparison at 1M and 5M points is against a smaller image than the comparison
  below it.
- **Acceptance test:** one fixed dpi across the sweep, or a separate curve per
  resolution.

### NEW-06: `ok` and `error` disagree in every geometry row

- **Severity:** Medium
- **Location:** `benchmark_geometry_4paths_breakdown.R:972`
- `ok = !inherits(one_render, "error")` records only that the R-side constructor
  did not throw. All 1,120 rows of `outputs_100k` are `ok = TRUE` while carrying
  `error = "Browser timing disabled"`, and `filter(ok)` at `:1154` admits them
  all to the published summary.
- **Acceptance test:** a row with a non-empty `error` must not be `ok`.

### NEW-07: the memory tracker is a stub that still emits columns

- **Severity:** Medium
- **Location:** `benchmark_geometry_4paths_breakdown.R:85-89`
- `current_heap_mb()` returns `NA_real_` with a comment explaining that `gc()`
  was avoided. Five raw columns and six summary columns are still written.
  `mem_peak_delta_mb` is `NA` in all 1,120 rows, so `mean_mem_peak_delta_mb` and
  its confidence interval are empty columns that look populated.
- **Acceptance test:** implement the probe or drop the columns.

### NEW-08: `payload_bytes` mixes units across methods

- **Severity:** Medium
- **Location:** `benchmark_figures.R:205` versus `:212`
- For ggplot2 the column holds PNG bytes; for every browser backend it holds
  self-contained HTML bytes. They share one column in `figures_raw.csv`.
- **Acceptance test:** name the artifact each byte count describes.

### NEW-09: browser failures lose their reason

- **Severity:** Medium
- **Location:** `benchmark_figures.R:214-224`
- The Playwright call redirects stderr to `/dev/null` and every failure path
  collapses to the literal string `render_failed`, so a crashed browser, a
  timeout and a missing script are indistinguishable afterwards. This is the
  mechanism behind PROV-04 on the point side.
- **Acceptance test:** retain the child process's stderr and the detector's own
  error field in the raw row.

## Measured evidence

### Point layer binding and cost

`Rscript benchmarks/verify/verify_point_binding.R --out=/tmp/verify --n=1000,100000`

| variant | n | build | `saveWidget()` | serialized spec | HTML | layer data still a literal |
| --- | --- | --- | --- | --- | --- | --- |
| `bare_string` | 1,000 | 1,614 ms | 447 ms | 767 B | 10,476,244 B | yes |
| `duckdb_query` | 1,000 | 141 ms | 234 ms | 78,753 B | 10,524,569 B | no |
| `bare_string` | 100,000 | 120 ms | 197 ms | 767 B | 10,476,244 B | yes |
| `duckdb_query` | 100,000 | 612 ms | 7,770 ms | 7,800,753 B | 15,308,346 B | no |

The bare-string HTML is byte-identical at both sizes. `figures_raw.csv` records
a mean payload of 10,476,242 to 10,476,247 bytes for rDeckgl at every point
count from 1,000 to 5,000,000 — the size of a widget that carries no data.

### Completion endpoints on the same page load

`node benchmarks/verify/verify_render_endpoint.mjs <html> <expected_rows>`

| widget | current rule | alpha-aware | expected rows | live rows | console errors |
| --- | --- | --- | --- | --- | --- |
| `bare_string` 1,000 | 353 ms | never | never | 0 | 2 |
| `bare_string` 100,000 | 288 ms | never | never | 0 | 2 |
| `duckdb_query` 1,000 | 277 ms | 277 ms | 277 ms | 1,000 | 0 |
| `duckdb_query` 100,000 | 408 ms | 408 ms | 408 ms | 100,000 | 0 |

The two console errors on the bare-string pages are deck.gl trying to fetch the
string as a URL:

```
Fetch API cannot load file:///.../points. URL scheme "file" is not supported.
deck: loading data of ScatterplotLayer({id: 'points'}): Failed to fetch
```

Served over HTTP the same page returns 404 and
`measure_first_frame_playwright.mjs` reports `ok = true`,
`first_frame_ms = 176`, `detection = "canvas-first-raf"` — its console-error
guard at `:196` does not match either message.

### Saved geometry output

`outputs_100k/geometry4_breakdown_raw.csv`, 1,120 rows: every row
`ok = TRUE`, `browser_first_frame_ok = FALSE`,
`error = "Browser timing disabled"`, `total_plus_first_frame_ms == total_ms`,
`payload_rows == n_polygons`, `mem_peak_delta_mb = NA`.

## What this changes in the manuscript

Line numbers are `application_note_draft.tex` at paper commit `0b34798`.

- `:71` — "browser backends included widget construction, HTML serialization and
  Playwright-based detection" is false; `saveWidget()` is outside `total_ms`.
  This holds whichever benchmark target is chosen (POINT-03).
- `:73` — the rDeckgl point curve (1.12 s to 1.34 s, "nearly flat") is an empty
  layer. Its flatness is the fingerprint: render 989-1,001 ms and payload
  constant to within five bytes across a 5,000x range.
- `:73` — "kept the serialized visualization object constant at under 2 kB" is
  the same artifact, and needs NEW-03 resolved before it can be restated.
- `:73` — the 16 GiB intersections at 21M, 121M and 152M points are
  extrapolations from a sweep that stops at 5M (SIZE-03).
- `:76` — the geometry timings contain no browser rendering (POLY-02), and
  approaches 1 and 2 execute their query twice (POLY-03).
- `:65` — the Figure 1D caption makes the same size claim as `:73`.

## Suggested order of correction

1. Bind the layer through `list(type = "duckdb", query = ...)` in all five
   scripts (NEW-01, POINT-01, SIZE-02).
2. Replace the pixel rule with an alpha-aware check plus the expected row count,
   and require a deliberately broken query to fail the replicate (NEW-02,
   POINT-02, POLY-06, POLY-07).
3. Record `build_ms`, `save_ms` and `render_ms` separately and define `total_ms`
   from the named phases (POINT-03).
4. Enable the browser first frame for publication runs and make
   `total_plus_first_frame_ms` `NA` when it was not observed (POLY-02, NEW-04).
5. Fix ggplot2's dpi across the sweep (NEW-05).
6. Decide the transport behind the size claim and report embedded and
   externalized bytes separately (NEW-03, SIZE-01, SIZE-04).
7. Implement or remove the memory columns (NEW-07), retain browser stderr
   (NEW-09), and split `payload_bytes` by artifact (NEW-08).

Items 2 and 4 carry over unchanged if the benchmark target becomes the WASM app
rather than the packages; items 1, 3, 5 and 6 do not.
