#!/usr/bin/env Rscript
# Rebuild CRAN rMosaic 0.1.3 plus the exact checked-in row conversion and
# connection reuse fixes (0.1.3.9003). The same sources are now CRAN rMosaic
# 0.2.0, so a new run set can install that release instead; this recipe
# reproduces the build the promoted runs recorded.
# Run from the benchmark repository; never modify source checkouts/renv caches.
root <- normalizePath(getwd())
patch_file <- file.path(root, "patches/rmosaic-row-conversion.patch")
con_patch <- file.path(root, "patches/rmosaic-con-reuse.patch")
stopifnot(file.exists(patch_file), file.exists(con_patch))
lib <- file.path(root, ".benchmark-library")
dir.create(lib, showWarnings = FALSE)
work <- tempfile("rmosaic_patch_", tmpdir = Sys.getenv("BENCHMARK_PATCH_WORK_DIR", tempdir()))
dir.create(work)
archive <- file.path(work, "rMosaic_0.1.3.tar.gz")
urls <- c("https://cran.r-project.org/src/contrib/rMosaic_0.1.3.tar.gz",
          "https://cran.r-project.org/src/contrib/Archive/rMosaic/rMosaic_0.1.3.tar.gz")
for (url in urls) {
  ok <- tryCatch(utils::download.file(url, archive, mode = "wb") == 0L,
                 error = function(e) FALSE)
  if (ok) break
}
stopifnot(ok, unname(tools::md5sum(archive)) == "c153789f7c8caf22bd7337d95afde6e5")
utils::untar(archive, exdir = work)
source <- file.path(work, "rMosaic")
binding <- file.path(source, "inst/htmlwidgets/mosaic.js")
stopifnot(unname(tools::md5sum(binding)) == "f764950ea85e601951ddb10f57e90706")
setwd(source)
code <- system2("patch", c("--batch", "--forward", "-F", "0", "-p1", "-i", shQuote(patch_file)))
stopifnot(code == 0L)
code <- system2("patch", c("--batch", "--forward", "-F", "0", "-p1", "-i", shQuote(con_patch)))
stopifnot(code == 0L)
description <- read.dcf("DESCRIPTION")
description[1, "Version"] <- "0.1.3.9003"
# The transport fix builds the widget data dependency with htmltools.
if (!grepl("htmltools", description[1, "Imports"])) {
  description[1, "Imports"] <- paste0(description[1, "Imports"], ",\n    htmltools (>= 0.5.0)")
}
# The new testthat suite needs the dependency the checkout declares.
if (!"Suggests" %in% colnames(description)) description <- cbind(description, Suggests = "")
if (!grepl("testthat", description[1, "Suggests"])) {
  description[1, "Suggests"] <- paste(c(description[1, "Suggests"], "testthat (>= 3.0.0)")[nzchar(c(description[1, "Suggests"], "testthat (>= 3.0.0)"))], collapse = ", ")
}
description[1, "Repository"] <- "Local-patched-CRAN"
description <- cbind(description, BenchmarkRowsPatch = unname(tools::md5sum(patch_file)))
description <- cbind(description, BenchmarkConPatch = unname(tools::md5sum(con_patch)))
write.dcf(description, "DESCRIPTION")
# Released checksums no longer describe this explicitly patched source.
unlink("MD5")
setwd(root)
code <- system2(file.path(R.home("bin"), "R"),
                c("CMD", "INSTALL", "--no-multiarch", "-l", shQuote(lib), shQuote(source)))
stopifnot(code == 0L)
installed <- read.dcf(file.path(lib, "rMosaic/DESCRIPTION"))
stopifnot(installed[1, "Version"] == "0.1.3.9003",
          installed[1, "Repository"] == "Local-patched-CRAN",
          installed[1, "BenchmarkRowsPatch"] == unname(tools::md5sum(patch_file)),
          installed[1, "BenchmarkConPatch"] == unname(tools::md5sum(con_patch)),
          unname(tools::md5sum(file.path(lib, "rMosaic/htmlwidgets/mosaic.js"))) ==
            unname(tools::md5sum(binding)))
cat("Installed explicit local build at", lib, "\n")
cat("Patched source:", source, "\n")
if (!identical(Sys.getenv("BENCHMARK_PATCH_KEEP_SOURCE"), "true")) unlink(work, recursive = TRUE)
