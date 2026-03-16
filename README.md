# Geometry Benchmark Reproducibility

This repository contains reproducible scripts for the geometry benchmark comparisons used in the preprint figures.

## Contents

- `scripts/benchmark_geometry_4paths_breakdown.R`: end-to-end + phase breakdown benchmark (query/export, transport, decode, render setup, optional browser first frame).
- `scripts/plot_geometry_4paths_breakdown_results.R`: plotting for the breakdown outputs.
- `scripts/benchmark_geometry_4paths.R`: compact end-to-end benchmark.
- `scripts/plot_geometry_4paths_results.R`: plotting for the compact benchmark outputs.
- `scripts/measure_first_frame_playwright.mjs`: optional browser-side first-frame timing helper.
- `renv.lock`: package versions used.

## Setup

1. Open an R session in this repository root.
2. Install `renv` if needed:

```r
install.packages("renv")
```

3. Restore package versions:

```r
renv::restore()
```

If `rDeckgl` is in a private GitHub repo, set a token first:

```r
Sys.setenv(GITHUB_PAT = "<your_token>")
renv::restore()
```

## Reproduce Main Breakdown Figures

Run benchmark:

```bash
Rscript scripts/benchmark_geometry_4paths_breakdown.R \
  --out=outputs/geometry4_breakdown \
  --replicates=20 \
  --bootstrap=2000 \
  --n=500,2000,5000,10000,20000,30000,50000 \
  --browser-first-frame=false
```

Generate figures:

```bash
Rscript scripts/plot_geometry_4paths_breakdown_results.R \
  --in=outputs/geometry4_breakdown \
  --out=outputs/geometry4_breakdown
```

Main outputs:

- `outputs/geometry4_breakdown/geometry4_breakdown_total_ci95.png`
- `outputs/geometry4_breakdown/geometry4_breakdown_stacked_ms.png`
- `outputs/geometry4_breakdown/geometry4_breakdown_phase_ci95_facet.png`
- `outputs/geometry4_breakdown/geometry4_breakdown_memory_peak_ci95.png`
- `outputs/geometry4_breakdown/geometry4_breakdown_summary_ci95.csv`

## Optional Browser First-Frame Timing

If you want browser first-frame timing, enable:

```bash
--browser-first-frame=true
```

Requirements:

- Node.js
- Playwright browser installed:

```bash
npx playwright install chromium
```

## Notes

- CI shown in plots is 95% CI around the mean (not median).
- `rDeckgl` is pinned in `renv.lock` as a GitHub dependency (`TiRizvanov/rDeckgl`) at a fixed commit SHA for reproducibility.
