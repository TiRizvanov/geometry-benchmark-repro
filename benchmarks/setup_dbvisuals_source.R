#!/usr/bin/env Rscript
# Install the dbVisuals R package from the local source checkout into the
# private benchmark library and record the exact source identity. dbVisuals
# is not on CRAN, so unlike the rDeckgl/rMosaic recipes there is no tarball to
# patch: the installed namespace is identified by the SHA-256 of every file
# under r-package/R and r-package/inst/htmlwidgets plus DESCRIPTION and
# NAMESPACE (the export list decides which functions the benchmark can call).
root <- normalizePath(getwd())
source_dir <- Sys.getenv("DBVISUALS_SOURCE",
  unset = file.path(dirname(root), "dbVisuals/dbVisuals2/r-package"))
source_dir <- normalizePath(source_dir, mustWork = TRUE)
lib <- file.path(root, ".benchmark-library")
dir.create(lib, showWarnings = FALSE)
code <- system2(file.path(R.home("bin"), "R"),
  c("CMD", "INSTALL", "--no-multiarch", "--no-docs", "-l", shQuote(lib), shQuote(source_dir)))
stopifnot(code == 0L)
installed <- read.dcf(file.path(lib, "dbVisuals/DESCRIPTION"))
files <- c(file.path(source_dir, "DESCRIPTION"), file.path(source_dir, "NAMESPACE"),
  list.files(file.path(source_dir, "R"), full.names = TRUE),
  list.files(file.path(source_dir, "inst/htmlwidgets"), recursive = TRUE, full.names = TRUE))
files <- files[!file.info(files)$isdir]
identity <- list(package = "dbVisuals", version = unname(installed[1, "Version"]),
  source_dir = source_dir, installed_utc = format(Sys.time(), tz = "UTC", "%Y-%m-%dT%H:%M:%SZ"),
  source_sha256 = as.list(setNames(vapply(files, function(f) digest::digest(file = f, algo = "sha256"),
    character(1)), substring(files, nchar(source_dir) + 2L))))
jsonlite::write_json(identity, file.path(lib, "dbVisuals-source-identity.json"), auto_unbox = TRUE, pretty = TRUE)
bundle <- file.path(lib, "dbVisuals/htmlwidgets/lib/mosaic_gl/mosaic_gl-bundle.js")
stopifnot(file.exists(bundle),
  unname(tools::md5sum(bundle)) == unname(tools::md5sum(file.path(source_dir, "inst/htmlwidgets/lib/mosaic_gl/mosaic_gl-bundle.js"))))
cat("Installed dbVisuals", identity$version, "from", source_dir, "into", lib, "\n")
