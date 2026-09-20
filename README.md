# Visualization Benchmark Reproducibility

Reproducible benchmark scripts for the manuscript:
**"dbVisuals: hardware-accelerated and interactive visualizations for spatial omics in R"**

## Current package measurements

Follow [PACKAGE_BENCHMARKS.md](PACKAGE_BENCHMARKS.md) for the current setup,
patch recipe, commands, validation and interpretation. The manuscript measures
the R packages, not Canvas/WASM application performance. It uses explicitly
labelled CRAN-plus-patch rMosaic 0.1.3.9001 and rDeckgl 0.1.0.9006 builds and
a source-identified dbVisuals 0.1.0.9001, including JSON-export, row-conversion
and DuckDB-streamed Arrow file transport with binary deck.gl binding. Point
measurements use fresh R processes per size/replicate block for every eligible
backend, with child provenance and external resource guards; the memory matrix
samples peak physical footprint per workflow in fresh processes. This is
independent startup, not a claim of long-running-session memory stability. Do
not combine these results with earlier candidates or historical 5M timings.

The sections below document archived experiments, not the current manuscript
workflow. Do not substitute their old CSVs or timings for the new candidates.

The rendering packages are released on CRAN:
[rDeckgl](https://cran.r-project.org/package=rDeckgl) 0.2.0 and
[rMosaic](https://cran.r-project.org/package=rMosaic) 0.2.0 carry the sources
measured here as the pre-release builds 0.1.0.9008 and 0.1.3.9003.

## Repository Structure

```
benchmarks/
  point_backends/          # ggplot2 vs plotly vs rDeckgl vs rMosaic
    benchmark_visual_backends.R
    plot_benchmark_results.R
    outputs/               # Pre-computed results

  geometry_approaches/     # Polygon pipeline: query-direct vs ST_AsWKB vs WKB-hex vs GeoJSON
    benchmark_geometry_approaches.R
    plot_geometry_benchmark_results.R
    outputs/

  geometry_geoarrow/       # GeoArrow pipeline: ADBC vs Polygon2D vs WKB vs Parquet vs Arrow
    benchmark_geometry_4paths.R
    benchmark_geometry_4paths_breakdown.R
    plot_geometry_4paths_results.R
    plot_geometry_4paths_breakdown_results.R
    measure_first_frame_playwright.mjs
    outputs_100k/          # Full run up to 100k polygons
    outputs_smoke/         # Quick smoke tests

  interactivity_fps/       # Widget init time + browser FPS comparison
    benchmark_interactivity.R
    measure_fps_playwright.mjs
    plot_interactivity_results.R

scripts/                   # Legacy location (kept for backward compat)
outputs/                   # Legacy outputs
renv.lock                  # Pinned package versions
```

## Setup

1. Open an R session in this repository root.
2. Restore package versions:

```r
install.packages("renv")
renv::restore()
```

The current `renv.lock` prepares the CRAN base for the patch recipe above.
Archived runtime versions belong to their own manifests/commits. Installing
unpatched CRAN packages is a different experiment and does not reproduce the
current manuscript:

```r
install.packages(c("rDeckgl", "rMosaic"))
```

## Benchmarks

### 1. Point Backend Comparison

Compares widget initialization time and payload size across ggplot2, plotly, rDeckgl, and rMosaic for point cloud rendering (1K--250K points).

```bash
Rscript benchmarks/point_backends/benchmark_visual_backends.R \
  --replicates=30 --bootstrap=2000 \
  --n=1000,5000,10000,50000,100000,250000 \
  --out=benchmarks/point_backends/outputs

Rscript benchmarks/point_backends/plot_benchmark_results.R \
  --in=benchmarks/point_backends/outputs
```

### 1b. Archived startup-time figure benchmark

This archived export workflow extends to 5M points for `ggplot2` and `rDeckgl`.
It is not the current Figure 1C source. Current measurements explicitly sum
construction, dependency-directory export and browser completion phases.

Backend upper limits, set because the SVG and browser-local paths become
impractical beyond them: `plotly_svg` and Mosaic SVG 50K, Mosaic Raster 500K,
`plotly_webgl` 1M, `ggplot2` and `rDeckgl` 5M.

```bash
npm install playwright
npx playwright install chromium

Rscript benchmarks/point_backends/benchmark_figures.R \
  --replicates=5 --timeout=120 --browser-timeout=120000 \
  --out=benchmarks/point_backends/outputs_figures
```

The published `outputs_figures/figures_raw.csv` has five replicates up to
100,000 points and seven above it, because the large conditions were re-run.

### 2. Geometry Approach Comparison

Compares four polygon rendering strategies: deck.gl query-direct, deck.gl ST_AsWKB, Mosaic WKB-hex, and Mosaic GeoJSON legacy.

```bash
Rscript benchmarks/geometry_approaches/benchmark_geometry_approaches.R \
  --replicates=30 --bootstrap=2000 \
  --n=500,2000,5000,10000 \
  --out=benchmarks/geometry_approaches/outputs

Rscript benchmarks/geometry_approaches/plot_geometry_benchmark_results.R \
  --in=benchmarks/geometry_approaches/outputs
```

### 3. GeoArrow Pipeline Breakdown

Extended benchmark comparing seven geometry transfer strategies -- three GeoArrow paths, two query-based paths and two file-based paths -- with phase-level breakdown (query/export, transport, decode, render setup). This is the run reported in the manuscript.

```bash
Rscript benchmarks/geometry_geoarrow/benchmark_geometry_4paths_breakdown.R \
  --replicates=20 --bootstrap=2000 \
  --n=500,2000,5000,10000,20000,30000,50000,100000 \
  --out=benchmarks/geometry_geoarrow/outputs \
  --browser-first-frame=false

Rscript benchmarks/geometry_geoarrow/plot_geometry_4paths_breakdown_results.R \
  --in=benchmarks/geometry_geoarrow/outputs
```

### 4. Interactivity & FPS Benchmark

Measures widget initialization time for interactive backends and optionally measures browser-side FPS during pan/zoom via Playwright.

```bash
# Without FPS measurement (R-only)
Rscript benchmarks/interactivity_fps/benchmark_interactivity.R \
  --replicates=10 \
  --n=1000,5000,10000,50000,100000,250000 \
  --out=benchmarks/interactivity_fps/outputs

# With FPS measurement (requires Node.js + Playwright)
npm install playwright
npx playwright install chromium

Rscript benchmarks/interactivity_fps/benchmark_interactivity.R \
  --replicates=10 --fps=true \
  --n=1000,5000,10000,50000,100000,250000 \
  --out=benchmarks/interactivity_fps/outputs

Rscript benchmarks/interactivity_fps/plot_interactivity_results.R \
  --in=benchmarks/interactivity_fps/outputs
```

## Key Results

At 100,000 polygons (32 vertices, 20 replicates):

| Approach | Total (ms) | Decode (ms) |
|---|---|---|
| GeoArrow WKB direct (ADBC) | 252 +/- 19 | 0 |
| GeoArrow Polygon2D | 310 +/- 40 | 0 |
| GeoArrow WKB | 330 +/- 36 | 0 |
| DuckDB `ST_AsWKB` | 568 +/- 37 | 0 |
| Custom decoder | 737 +/- 61 | 526 |
| GeoParquet file | 768 +/- 54 | 431 |
| Arrow file + GeoArrow | 1,132 +/- 67 | 394 |

At 250,000 points:

| Backend | Init (ms) | Payload | Interactive? |
|---|---|---|---|
| ggplot2 | 72 | 211 MB | No |
| plotly | 109 | 35.5 MB | Limited |
| rDeckgl | 96 | **1.7 KB** | Full (GPU) |
| rMosaic | 3,383 | 29.8 MB | Full (linked views) |

Source: `benchmarks/point_backends/outputs/benchmark_summary_ci95.csv`
(30 replicates per condition).

## Which outputs back the manuscript

| Manuscript claim | File |
|---|---|
| Figure 1C startup-time curves, all point-rendering times | `benchmarks/point_backends/outputs_figures/figures_raw.csv` |
| Figure 1D serialized object sizes | `benchmarks/point_backends/outputs_extended/benchmark_summary_ci95.csv` |
| Polygon geometry paragraph (100,000 polygons) | `benchmarks/geometry_geoarrow/outputs_100k/geometry4_breakdown_summary_ci95.csv` |

The same CSVs are mirrored into the manuscript repository under
`paper/outputs/benchmarks/` and `paper/outputs/geometry4_breakdown_100k/`, where
`paper/scripts/report_paper_numbers.R` re-derives every quantitative claim in
the text from them.

`benchmarks/geometry_geoarrow/outputs_smoke/` and `outputs_100k_smoke/` are
quick smoke runs kept for debugging and are **not** the published numbers.

## Notes

- CI shown in plots is 95% CI around the mean.
- The FPS harness under `benchmarks/point_backends/outputs_fps/` is experimental:
  several conditions have a single replicate, and it was superseded by the
  forced-redraw harness. No FPS number is reported in the manuscript.
- `rDeckgl` is pinned in `renv.lock` as a GitHub dependency at a fixed commit SHA.
- The ADBC GeoArrow path requires `adbcdrivermanager` and `nanoarrow` packages plus DuckDB >= 1.5.
- The GeoParquet path loads `parquet-wasm` from `https://unpkg.com` at run time, so
  that arm needs network access and can fail transiently. In the 2026-09 run this cost
  16 of 1,120 replicates at n = 5,000 and 10,000; no replicate at 100,000 was affected.
- The `renv`-pinned `rDeckgl` build is not interchangeable with the CRAN one despite
  sharing the version string 0.1.0: the pinned build has no `data_transport`/`data_dir`
  arguments, and its GeoArrow export falls back to Arrow IPC because DuckDB here has no
  `arrows` COPY function. Under that fallback a ScatterplotLayer binds 2 rows out of
  100,000, so the point benchmarks use the JSON transport, which hydrates the queried
  rows into the widget.
- Render completion is decided by the number of marks the widget actually drew, not by
  counting non-white canvas pixels. An empty WebGL canvas reads back as transparent
  black and satisfied the old pixel rule maximally; see `BENCHMARK_BUG_VERIFICATION.md`.
