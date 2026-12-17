# Visualization benchmark reproducibility

These benchmarks measure **R-generated visualization workflows**, not SQLRooms
Canvas. The `dbvisuals` series is `dbVisuals::mosaic_gl()`, a separate R widget.

The `outputs_package_release_9010_20260920` run family uses CRAN rDeckgl/rMosaic
0.2.0 and dbVisuals 0.1.0.9003 (viewer 0.2.10). See
[PACKAGE_BENCHMARKS.md](PACKAGE_BENCHMARKS.md) for exact sources, setup commands,
measurement boundaries and output validation.

## Reproduction rules

- Fetch pinned browser assets before running; the downloader verifies hashes
  and restores the historical GeoArrow worker without rewriting evidence.
- Use fresh output directories and preserve historical results/manifests
  byte-for-byte. Do not pool run sets or substitute current source hashes.
- The guarded timing/memory matrix is macOS-specific. WSL2 browser correctness
  checks do not reproduce the publication timings.
- Serialized R object size is not RAM. Startup, memory and geometry results
  do not establish Canvas speed, sustained interaction latency or capacity.

## Repository map

| Directory | Role |
| --- | --- |
| `benchmarks/point_backends/` | Point startup and serialized payloads |
| `benchmarks/geometry_geoarrow/` | Polygon pathways and static baseline |
| `benchmarks/memory/` | Process-footprint measurements |
| `benchmarks/verify/` | Output, package identity and completion checks |
| `benchmarks/lib/`, `tools/` | Provenance, pinned assets and run setup |
| `patches/` | Historical pre-release package patches |

[VALIDITY_AUDIT.md](VALIDITY_AUDIT.md) separates current limitations from the
original audit. [BENCHMARK_BUG_VERIFICATION.md](BENCHMARK_BUG_VERIFICATION.md)
records historical investigations. Older `*_4paths*`, `geometry_approaches`,
`interactivity_fps`, `outputs_figures`, `outputs_extended` and `scripts/`
experiments retain their old meanings; they are not the current result set.
