# Visualization Benchmark Reproducibility

Reproducible benchmark scripts for the manuscript:
**"rDeckgl and rMosaic: scalable R interfaces for web-native visualization of large biological point and polygon data"**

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

If `rDeckgl` is in a private GitHub repo:

```r
Sys.setenv(GITHUB_PAT = "<your_token>")
renv::restore()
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

Extended benchmark comparing six GeoArrow-based geometry transfer strategies with phase-level breakdown (query/export, transport, decode, render setup).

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
| Custom decoder | 737 +/- 61 | 526 |
| GeoParquet file | 768 +/- 54 | 431 |
| Arrow file + GeoArrow | 1,132 +/- 67 | 394 |

At 250,000 points:

| Backend | Init (ms) | Payload | Interactive? |
|---|---|---|---|
| ggplot2 | 72 | 211 MB | No |
| plotly | 109 | 35.5 MB | Limited |
| rDeckgl | 96 | **1.7 KB** | Full (60 FPS) |
| rMosaic | 3,383 | 29.8 MB | Full (linked views) |

## Notes

- CI shown in plots is 95% CI around the mean.
- `rDeckgl` is pinned in `renv.lock` as a GitHub dependency at a fixed commit SHA.
- The ADBC GeoArrow path requires `adbcdrivermanager` and `nanoarrow` packages plus DuckDB >= 1.5.
