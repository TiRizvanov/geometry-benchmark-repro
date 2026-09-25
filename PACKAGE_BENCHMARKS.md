# Current R-package benchmark workflow

The current recipe measures independent package startup, peak process memory
and polygon geometry with external deadline and physical-footprint guards. A
command or a completed guard wrapper is not a validated result: the child must
exit successfully and the result gate must accept the full planned grid. Keep
incomplete attempts separate.

These experiments measure R package workflows, not RStudio, the SQLRooms Canvas
application, steady-state interaction FPS, or intrinsic format superiority.
Setup installs rDeckgl 0.2.0 and rMosaic 0.2.0 from CRAN
(`benchmarks/setup_cran_packages.R`, pinned by tarball checksum). The patch
recipes `setup_rdeckgl_patch.R` and `setup_rmosaic_patch.R` build the same
sources as the pre-release 0.1.0.9008 and 0.1.3.9003 and are kept because run
sets before 2026-09-20 measured them. What the releases add:

- rDeckgl 0.2.0: multi-batch polygons, column-based JSON export of plain SQL
  rows, and the Arrow transport that exports `format = "arrow"` query nodes straight from DuckDB
  (`COPY ... (FORMAT ARROWS)` when the nanoarrow extension loads, otherwise
  Arrow record-batch streaming, otherwise `COPY ... (FORMAT PARQUET)`) and
  binds those tables to standard deck.gl layers as binary attributes. Rows for
  eligible nodes avoid R data-frame/per-row hydration; Arrow handles and buffers
  can still pass through R. The node records `__export_method`.
- rMosaic 0.2.0: faster row conversion, and `mosaic(con = )` queries an existing
  DuckDB connection in place; SQL-string data elements; the same export ladder
  for WASM file transport.
- dbVisuals 0.1.0.9003 (viewer bundle 0.2.10) is not on CRAN; it is installed
  from the local source checkout by `benchmarks/setup_dbvisuals_source.R`,
  which records the SHA-256 of every source file in
  `.benchmark-library/dbVisuals-source-identity.json`. `mosaic_gl(data_transport
  = "file", data_dir = )` streams `mgl_data(type = "duckdb", format = "arrow")`
  sources with the same ladder and the viewer binds `ScatterplotLayer` panels
  as binary attributes with linked selection as an alpha mask.

Run manifests record package versions and available runtime/source identities;
the CRAN installer separately verifies archive checksums. The publication runs
use duckdb 1.5.1 (the renv lockfile). Earlier candidates (0.1.0.9003 through
0.1.0.9005 run sets) use different runtime/methodology and must not be pooled
with the current recipe.

## Sleep on battery

macOS performs maintenance sleep on battery power even under `caffeinate`: the
`-s` assertion is honoured only on AC. A sleep inside a measurement window adds
minutes of wall time that the process did not spend working. Every harness now
reads `benchmarks/lib/clock_pair.py` before and after each measurement; the
wall clock advances across a sleep and the monotonic clock does not, so the
difference bounds the sleep. A measurement with a gap above 5 s is redone up to
three times, and the run records `sleep_seconds` and `slept_retries`. The
memory matrix does the same per observation, keeping each slept attempt beside
the run as `<run>_slept<k>`. Run the matrix on AC power anyway: the retries
cost wall time and a stage that keeps sleeping will keep retrying.

## Setup

The repository-local npm manifest and lockfile pin Playwright 1.52.0, the version
recorded in the publication runs. Do not rely on an ancestor directory's
`node_modules`; `npm ci` below installs the browser harness locally.

Run from this repository root:

```sh
Rscript -e 'renv::restore(prompt = FALSE)'
npm ci
npx playwright install chromium
python3 tools/fetch_browser_assets.py
Rscript benchmarks/setup_cran_packages.R
export DBVISUALS_SOURCE=/absolute/path/to/dbVisuals2/r-package
Rscript benchmarks/setup_dbvisuals_source.R
Rscript benchmarks/verify/test_manifest.R
python3 benchmarks/verify/test_browser_assets.py
python3 benchmarks/verify/test_mosaic_identity.py
Rscript benchmarks/verify/build_endpoint_fixtures.R /tmp/dbviz-fixtures
node benchmarks/verify/test_render_endpoints.mjs /tmp/dbviz-fixtures
```

The current installer verifies the CRAN 0.2.0 tarball checksums and installs into
`.benchmark-library/`, without modifying the renv cache or another checkout.
The lockfile supplies the remaining R dependencies; the explicit installer selects
the measured releases. Historical patch installers remain only for earlier runs.
Do not relabel a run or silently change packages during it.

Use dbVisuals source revision `623041f2f652cd9162570b14f02c8b59ab6beb79` to
reproduce the 20 September run set. Its `mosaic_gl()` widget is the measured
`dbvisuals` series, not SQLRooms Canvas. Set `DBVISUALS_SOURCE` to that checkout's
`r-package` directory. The repository remains private pending author approval.

Use Linux-native R, Node and Chromium for WSL2 correctness checks. Optional
`PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH` overrides the pinned default browser;
the Chromium 149 local checks are not publication timings (Chromium 136).
The full guarded timing/memory matrix remains macOS-specific.

Asset setup verifies pinned hashes, including the GeoArrow 0.3.0 worker and
license; corrupted cached bytes fail without changing `browser_assets.lock`.
Preserve historical source/evidence bytes and manifests. `.gitattributes`
prevents conversion in fresh checkouts but does not repair existing CRLF changes.

## Measurements

Use fresh output directories when rerunning; retain previous observations.
Run these sequentially, without concurrent builds or other benchmark jobs.
`benchmarks/run_release_matrix.sh <tag>` runs every stage below in order under
`caffeinate`, skipping stages whose guard record already exists:

```sh
caffeinate -dims ./benchmarks/run_release_matrix.sh outputs_package_local_recheck_YYYYMMDD
```

The stages, each wrapped in the external guard (macOS only; it samples the
owned process group's physical footprint and is not an OS-enforced quota):

- `memory`: `benchmarks/memory/run_memory_matrix.py` prepares one DuckDB file
  per point count, then runs every workflow in a fresh R process under
  `memory_monitor.py`, which samples the R process and the browser (node plus
  Chromium descendants) every 0.25 s and stops the run at 11 GiB or 600 s.
  Guard-stopped runs are kept as failed observations of a limit.
- `points_1m`, `points_5m`: `benchmark_figures.R` with fresh R processes per
  size/replicate block. Backends now include `rdeckgl_arrow` and `dbvisuals`,
  which read the block's table from a DuckDB file through a read-only
  connection and export Arrow files beside the widget; every widget is loaded
  over a local HTTP server (`measure_render_v2.mjs --serve`), the origin model
  of RStudio's Viewer. The raw CSV records `export_method` per observation.
- `geometry`: the seven rDeckgl polygon pathways (`benchmark_package_geometry.R`).
- `geometry_static`: `benchmark_static_geometry.R`, a ggplot2 `geom_polygon`
  PNG baseline over byte-identical polygons.
- `payload`: R serialization sizes (`benchmark_package_payload.R`).
- `points_large` (optional, run separately with `LARGE_CAPS=` naming only the
  workflows that completed under the memory guard at those sizes).

Keep the default R GC policy for every run (`unset R_GC_MEM_GROW`); the driver
also disables renv's lock watchdog, a second R process no workflow owns.

Validate each directory before using its numbers:

```sh
python3 benchmarks/verify/check_package_run.py PATH_TO_OUTPUT_DIRECTORY
```

The gate checks expected conditions and replicates, successful completion,
observed row counts, nonnegative timings, stage sums and output checksums.
Manifests also record the command, start/end time, hardware, R/Node/browser
versions, package identity and benchmark source checksums. Code must not
change during or between the publication runs. Git dirty state is disclosed;
source checksums identify the uncommitted implementation actually exercised.

## Interpretation

- Point startup uses a fresh R process per size/replicate block for every
  eligible backend. Seeds, build warmup and rotated within-block method order
  are retained. Parent output includes all observations and child manifests;
  the gate rejects incomplete blocks, reused worker PIDs or changed runtimes.
  Process launch and package loading are outside the stage sum.
- Shared-process 5M diagnostics, including `R_GC_MEM_GROW=0`, showed excessive
  allocator-history growth. They remain archived. Independent-startup results
  do not establish long-running-session memory stability or steady-state speed.
- Point startup is a stage sum: R construction + HTML/dependency export +
  browser navigation to the backend-specific endpoint. Static plotting sums
  construction and `ggsave()`. Browser process launch is outside the timer.
- Geometry paths share a prepared DBI connection. Query/export, transport,
  construction, HTML export and a semantic browser endpoint are separate.
  The legacy `GeoParquet` method name denotes a Parquet file with WKB here;
  its pinned decoder is served locally by the browser harness. Decoder loading
  remains in browser timing; internet latency does not.
  An earlier candidate contained one no-frame observation. Subsequent bounded
  checks showed that the routine local-loader 404 messages also occur in
  successful renders; those messages alone do not diagnose failure. A delayed
  CDN request can reproduce the signature, but the historical cause remains
  unproven. The failed run is retained and does not supply final averages.
- Use all measured replicates, medians and IQRs. Report dispersion/order
  effects; do not delete slow observations or select only favorable runs.
- R serialization size is not RAM or complete browser payload size. The
  native rMosaic object excludes its database and query service. The measured
  range stops at one million points; do not extrapolate memory limits.
- Endpoint checks cover live data, loaded/drawn layers and visibility with
  negative fixtures. They are not pixel-perfect validation of every datum.

## Archived evidence

`outputs_package_pc1` is the rejected unpatched geometry run. Polygon2D
failed from 5,000 polygons upward because the binding used only the first
Arrow batch while reporting all table rows. Keep those failures; they are not
usable render-time observations and are not part of the final estimates.
Historical `*_4paths*`, self-contained export and FPS scripts/results retain
their old meanings; the manuscript does not combine them with these runs.

The paper mirrors the validated output directories under
`outputs/package_benchmarks/{geometry,geometry_static,points,points_5m,payload,memory}`
(plus `points_large` when present). Copy all files listed in each manifest plus
the manifest itself, preserving their bytes. Then follow the paper README to
generate the numeric macros, figure and PDF.
