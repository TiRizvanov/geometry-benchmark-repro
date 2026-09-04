# Result provenance for benchmark output directories (PROV-01, PROV-03).
#
# Every publication-candidate result set carries a manifest naming the command
# that produced it, the commit it ran from, and a checksum per output file, so a
# figure or a manuscript number can be traced back to the run that produced it
# and a stale or hand-edited CSV is detectable.

RUN_STATUS_VALUES <- c("smoke", "pilot", "invalidated", "publication_candidate")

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
  writeLines(lines, path)
  cat("Manifest:", path, "(status:", status, ")\n")
  invisible(path)
}
