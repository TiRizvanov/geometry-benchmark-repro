#!/usr/bin/env Rscript
source("benchmarks/lib/run_manifest.R")
`%||%` <- function(a, b) if (is.null(a)) b else a
out <- tempfile("manifest_test_"); dir.create(out)
on.exit(unlink(out, recursive = TRUE))
writeLines("observed test data", file.path(out, "raw.csv"))
write_run_manifest(out, "smoke", "benchmarks/verify/test_manifest.R")
m <- jsonlite::fromJSON(file.path(out, "manifest.json"))
stopifnot(!is.null(m$packages), nzchar(m$started_utc), nzchar(m$node_version),
          !is.null(m$hardware), !is.null(m$source_files),
          length(m$browser_version) == 1L, nzchar(m$browser_version))
stopifnot(length(m$source_files) > 0, length(m$packages$rDeckgl$binding_md5) == 1L,
          nzchar(m$packages$rDeckgl$binding_md5),
          m$r_gc_mem_grow == Sys.getenv("R_GC_MEM_GROW", unset = "default"))
# Browser identity, rMosaic JS hashes, the driver script and ragg are part of
# the manifest since the 2026-10 harness changes.
stopifnot(length(m$browser_renderer) == 1L, nzchar(m$browser_renderer),
          !is.null(m$browser_extra_args),
          nzchar(m$packages$rMosaic$binding_md5), nzchar(m$packages$rMosaic$bundle_md5),
          "benchmarks/run_release_matrix.sh" %in% names(m$source_files),
          "benchmarks/lib/browser_launch.mjs" %in% names(m$source_files),
          nzchar(m$packages$ragg$Version))
for (package in c("rDeckgl", "rMosaic")) {
  identity <- m$packages[[package]]
  stopifnot(!is.null(identity))
  if (identical(identity$Repository, "CRAN")) {
    stopifnot(identical(identity$Version, "0.2.0"),
              !any(startsWith(names(identity), "Benchmark")))
  } else {
    stopifnot(identical(identity$Repository, "Local-patched-CRAN"))
    if (package == "rDeckgl") {
      stopifnot(length(identity$BenchmarkPatch) == 1L, nzchar(identity$BenchmarkPatch),
                identical(identity$BenchmarkExportPatch,
                          m$source_files[["patches/rdeckgl-json-export.patch"]]))
    } else {
      stopifnot(identical(identity$Version, "0.1.3.9003"),
                identical(identity$BenchmarkRowsPatch,
                          m$source_files[["patches/rmosaic-row-conversion.patch"]]))
    }
  }
}
cat("PASS runtime and source provenance\n")
