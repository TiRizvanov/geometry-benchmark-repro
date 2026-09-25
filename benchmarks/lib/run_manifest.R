# Result provenance for benchmark output directories (PROV-01, PROV-03).
#
# Every publication-candidate result set carries a manifest naming the command
# that produced it, the commit it ran from, and a checksum per output file, so a
# figure or a manuscript number can be traced back to the run that produced it
# and a stale or hand-edited CSV is detectable.

RUN_STATUS_VALUES <- c("smoke", "pilot", "invalidated", "publication_candidate")
if (dir.exists(".benchmark-library/rDeckgl")) {
  .libPaths(c(normalizePath(".benchmark-library"), .libPaths()))
}
RUN_STARTED_UTC <- format(Sys.time(), tz = "UTC", "%Y-%m-%dT%H:%M:%SZ")
RUN_GC_MEM_GROW <- Sys.getenv("R_GC_MEM_GROW", unset = "default")
RUN_SOURCE_PATHS <- list.files("benchmarks", pattern = "\\.(R|mjs|py)$", recursive = TRUE, full.names = TRUE)
RUN_SOURCE_PATHS <- RUN_SOURCE_PATHS[!grepl("/outputs[^/]*/", RUN_SOURCE_PATHS)]
# Vendored browser assets the harness serves itself (the GeoArrow tessellation
# worker) are part of what was measured, so they are checksummed with the
# scripts. Only benchmarks/lib/vendor is included: the .js under
# benchmarks/verify are captured widget exports, not harness inputs.
RUN_VENDOR_PATHS <- c(list.files("benchmarks/lib/vendor", full.names = TRUE),
                      "benchmarks/lib/browser_assets.lock")
RUN_VENDOR_PATHS <- RUN_VENDOR_PATHS[file.exists(RUN_VENDOR_PATHS)]
# browser_assets.mjs is already covered by RUN_SOURCE_PATHS; a duplicate entry
# makes the isolated-replicate identity comparison fail on an equal tree.
RUN_SOURCE_SUMS <- tools::md5sum(unique(c(RUN_SOURCE_PATHS, RUN_VENDOR_PATHS, "renv.lock",
                                          list.files("patches", full.names = TRUE))))

json_escape <- function(x) {
  x <- gsub("\\\\", "\\\\\\\\", x)
  x <- gsub('"', '\\\\"', x)
  gsub("[\r\n\t]", " ", x)
}

git_commit <- function() {
  sha <- tryCatch(
    suppressWarnings(system2("git", c("rev-parse", "HEAD"), stdout = TRUE, stderr = FALSE)),
    error = function(e) NA_character_
  )
  if (length(sha) != 1L || !nzchar(sha)) NA_character_ else sha
}

git_is_dirty <- function() {
  out <- tryCatch(
    suppressWarnings(system2("git", c("status", "--porcelain"), stdout = TRUE, stderr = FALSE)),
    error = function(e) NA_character_
  )
  length(out) > 0L && any(nzchar(out))
}

#' Write manifest.json describing a finished benchmark run.
#'
#' @param out_dir directory holding the run's output files
#' @param status one of RUN_STATUS_VALUES; anything but publication_candidate is
#'   rejected downstream by the paper's reporting script
#' @param script path of the benchmark script that produced the run
#' @param extra named list of run-specific fields (replicates, sizes, flags)
write_run_manifest <- function(out_dir, status, script, extra = list()) {
  status <- match.arg(status, RUN_STATUS_VALUES)
  files <- sort(setdiff(list.files(out_dir), "manifest.json"))
  sums <- if (length(files)) {
    unname(tools::md5sum(file.path(out_dir, files)))
  } else {
    character(0)
  }

  file_json <- if (length(files)) {
    paste0(
      "    {\"name\": \"", json_escape(files), "\", \"md5\": \"", sums,
      "\", \"bytes\": ", file.info(file.path(out_dir, files))$size, "}",
      collapse = ",\n"
    )
  } else ""

  extra_json <- if (length(extra)) {
    paste0(
      "  \"", names(extra), "\": \"", json_escape(vapply(extra, paste, character(1), collapse = ",")), "\"",
      collapse = ",\n"
    )
  } else ""

  lines <- c(
    "{",
    paste0("  \"status\": \"", status, "\","),
    paste0("  \"script\": \"", json_escape(script), "\","),
    paste0("  \"command\": \"", json_escape(paste(commandArgs(trailingOnly = FALSE), collapse = " ")), "\","),
    paste0("  \"git_commit\": \"", json_escape(git_commit() %||% "unknown"), "\","),
    paste0("  \"git_dirty\": ", tolower(as.character(git_is_dirty())), ","),
    paste0("  \"created_utc\": \"", format(Sys.time(), tz = "UTC", "%Y-%m-%dT%H:%M:%SZ"), "\","),
    paste0("  \"r_version\": \"", json_escape(R.version.string), "\","),
    if (nzchar(extra_json)) paste0(extra_json, ",") else NULL,
    "  \"files\": [",
    file_json,
    "  ]",
    "}"
  )
  path <- file.path(out_dir, "manifest.json")
  manifest <- jsonlite::fromJSON(paste(lines, collapse = "\n"), simplifyVector = FALSE)
  manifest$started_utc <- RUN_STARTED_UTC
  manifest$r_gc_mem_grow <- RUN_GC_MEM_GROW
  manifest$source_files <- as.list(RUN_SOURCE_SUMS)
  current <- tools::md5sum(names(RUN_SOURCE_SUMS))
  if (!identical(unname(current), unname(RUN_SOURCE_SUMS))) stop("Benchmark sources changed during the run")
  manifest$hardware <- as.list(Sys.info()[c("sysname", "release", "machine")])
  if (Sys.info()[["sysname"]] == "Darwin") {
    manifest$hardware$cpu <- system2("sysctl", c("-n", "machdep.cpu.brand_string"), stdout = TRUE)
    manifest$hardware$memory_bytes <- system2("sysctl", c("-n", "hw.memsize"), stdout = TRUE)
  }
  manifest$node_version <- system2("node", "--version", stdout = TRUE)
  manifest$playwright_version <- system2("node", c("-p", shQuote("require('playwright/package.json').version")), stdout = TRUE)
  manifest$browser_version <- system2("node", c("-e", shQuote("require('playwright').chromium.launch({headless:true,executablePath:process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH||undefined}).then(async b=>{console.log(b.version());await b.close()})")), stdout = TRUE)
  packages <- intersect(c("rDeckgl", "rMosaic", "dbVisuals", "htmlwidgets", "duckdb", "arrow", "nanoarrow", "adbcdrivermanager", "ggplot2", "plotly"), rownames(installed.packages()))
  manifest$packages <- setNames(lapply(packages, function(p) {
    d <- packageDescription(p)
    info <- as.list(d[intersect(c("Version", "Repository", "RemoteSha", "BenchmarkPatch", "BenchmarkExportPatch", "BenchmarkRowsPatch", "BenchmarkTransportPatch", "BenchmarkConPatch"), names(d))])
    if (p == "rDeckgl") info$binding_md5 <- unname(tools::md5sum(system.file("htmlwidgets/deckgl.js", package = p)))
    if (p == "dbVisuals") {
      info$bundle_md5 <- unname(tools::md5sum(system.file("htmlwidgets/lib/mosaic_gl/mosaic_gl-bundle.js", package = p)))
      identity_file <- file.path(dirname(find.package(p)), "dbVisuals-source-identity.json")
      if (file.exists(identity_file)) info$source_identity_md5 <- unname(tools::md5sum(identity_file))
    }
    info
  }), packages)
  jsonlite::write_json(manifest, path, auto_unbox = TRUE, pretty = TRUE, na = "null")
  cat("Manifest:", path, "(status:", status, ")\n")
  invisible(path)
}
