#!/usr/bin/env Rscript
source("benchmarks/lib/run_manifest.R")
`%||%` <- function(a, b) if (is.null(a)) b else a
out <- tempfile("manifest_test_"); dir.create(out)
on.exit(unlink(out, recursive = TRUE))
writeLines("observed test data", file.path(out, "raw.csv"))
write_run_manifest(out, "smoke", "benchmarks/verify/test_manifest.R")
m <- jsonlite::fromJSON(file.path(out, "manifest.json"))
stopifnot(!is.null(m$packages), nzchar(m$started_utc), nzchar(m$node_version),
          !is.null(m$hardware), !is.null(m$source_files), !is.null(m$browser_version))
stopifnot(m$packages$rDeckgl$Repository == "Local-patched-CRAN", length(m$source_files) > 0,
          nzchar(m$packages$rDeckgl$BenchmarkPatch), nzchar(m$packages$rDeckgl$binding_md5))
stopifnot(m$r_gc_mem_grow == Sys.getenv("R_GC_MEM_GROW", unset = "default"),
          m$packages$rDeckgl$BenchmarkExportPatch == m$source_files[["patches/rdeckgl-json-export.patch"]])
cat("PASS runtime and source provenance\n")
stopifnot(m$packages$rMosaic$Repository == "Local-patched-CRAN",
          identical(m$packages$rMosaic$Version, "0.1.3.9003"),
          nzchar(m$packages$rMosaic$BenchmarkRowsPatch),
          identical(m$packages$rMosaic$BenchmarkRowsPatch,
                    m$source_files[["patches/rmosaic-row-conversion.patch"]]))
cat("PASS upgraded rMosaic patch provenance\n")
