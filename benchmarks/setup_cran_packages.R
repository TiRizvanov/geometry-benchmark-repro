#!/usr/bin/env Rscript
# Install the released rDeckgl and rMosaic into the benchmark library, pinned by
# tarball checksum. These releases carry the sources the patch recipes used to
# build as 0.1.0.9008 and 0.1.3.9003, so a run set made with them measures the
# same code and records a plain CRAN identity.
# Does not modify the renv cache or the user's source checkouts.
root <- normalizePath(getwd())
lib <- file.path(root, ".benchmark-library")
dir.create(lib, showWarnings = FALSE)
releases <- list(
  rDeckgl = list(version = "0.2.0",
                 sha256 = "5cd64456f09a6b07e66cd969d5e9394dda7cbfa22d46c8de83d41357dc26c1da"),
  rMosaic = list(version = "0.2.0",
                 sha256 = "6318fed73bc3dbf6df89f37658e3befc3f1bbb501f621dcb024159e938fe7a42"))
work <- tempfile("cran_packages_", tmpdir = Sys.getenv("BENCHMARK_PATCH_WORK_DIR", tempdir()))
dir.create(work)
for (package in names(releases)) {
  release <- releases[[package]]
  archive <- file.path(work, sprintf("%s_%s.tar.gz", package, release$version))
  urls <- c(sprintf("https://cloud.r-project.org/src/contrib/%s_%s.tar.gz", package, release$version),
            sprintf("https://cran.r-project.org/src/contrib/Archive/%s/%s_%s.tar.gz",
                    package, package, release$version))
  ok <- FALSE
  for (url in urls) {
    ok <- tryCatch(utils::download.file(url, archive, mode = "wb") == 0L,
                   error = function(e) FALSE)
    if (ok) break
  }
  stopifnot(ok, unname(tools::sha256sum(archive)) == release$sha256)
  code <- system2(file.path(R.home("bin"), "R"),
                  c("CMD", "INSTALL", "--no-multiarch", "-l", shQuote(lib), shQuote(archive)))
  stopifnot(code == 0L)
  installed <- read.dcf(file.path(lib, package, "DESCRIPTION"))
  stopifnot(installed[1, "Version"] == release$version,
            installed[1, "Repository"] == "CRAN",
            # A patched build would still carry its patch identity here.
            !any(c("BenchmarkPatch", "BenchmarkRowsPatch") %in% colnames(installed)))
  cat("Installed CRAN", package, release$version, "at", lib, "\n")
}
