#!/usr/bin/env Rscript
# Rebuild the CRAN base plus the checked-in polygon, JSON export and Arrow
# transport fixes (0.1.0.9008). The same sources are now CRAN rDeckgl 0.2.0, so
# a new run set can install that release instead; this recipe reproduces the
# build the promoted runs recorded.
# Does not modify the renv cache or the user's source checkout.
root <- normalizePath(getwd())
patch_file <- file.path(root,"patches/rdeckgl-polygon-batches.patch")
export_patch <- file.path(root,"patches/rdeckgl-json-export.patch")
transport_patch <- file.path(root,"patches/rdeckgl-arrow-transport.patch")
lib <- file.path(root,".benchmark-library")
dir.create(lib,showWarnings=FALSE)
work <- tempfile("rdeckgl_patch_", tmpdir = Sys.getenv("BENCHMARK_PATCH_WORK_DIR", tempdir()))
dir.create(work)
archive <- file.path(work,"rDeckgl_0.1.0.tar.gz")
urls <- c("https://cran.r-project.org/src/contrib/rDeckgl_0.1.0.tar.gz",
          "https://cran.r-project.org/src/contrib/Archive/rDeckgl/rDeckgl_0.1.0.tar.gz")
for (url in urls) {
  ok <- tryCatch(utils::download.file(url, archive, mode = "wb") == 0L,
                 error = function(e) FALSE)
  if (ok) break
}
stopifnot(ok, unname(tools::md5sum(archive)) == "58b05ec6f5f244f51d7a0ede9f532255")
utils::untar(archive,exdir=work)
source <- file.path(work,"rDeckgl")
binding <- file.path(source,"inst/htmlwidgets/deckgl.js")
stopifnot(unname(tools::md5sum(binding))=="3e34acbebebc48c544f37215e3853ad1")
setwd(source)
code <- system2("patch",c("--batch","--forward","-F","0","-p1","-i",shQuote(patch_file)))
stopifnot(code==0L)
code <- system2("patch",c("--batch","--forward","-F","0","-p1","-i",shQuote(export_patch)))
stopifnot(code==0L)
code <- system2("patch",c("--batch","--forward","-F","0","-p1","-i",shQuote(transport_patch)))
stopifnot(code==0L)
description <- read.dcf("DESCRIPTION")
description[1,"Version"] <- "0.1.0.9008"
# The transport fix builds the widget data dependency with htmltools.
if (!grepl("htmltools", description[1, "Imports"])) {
  description[1, "Imports"] <- paste0(description[1, "Imports"], ",\n    htmltools (>= 0.5.0)")
}
description[1,"Repository"] <- "Local-patched-CRAN"
description <- cbind(description,BenchmarkPatch=unname(tools::md5sum(patch_file)))
description <- cbind(description,BenchmarkExportPatch=unname(tools::md5sum(export_patch)))
description <- cbind(description,BenchmarkTransportPatch=unname(tools::md5sum(transport_patch)))
write.dcf(description,"DESCRIPTION")
# CRAN's checksum file describes the unmodified tarball, not this local build.
unlink("MD5")
setwd(root)
code <- system2(file.path(R.home("bin"),"R"),c("CMD","INSTALL","--no-multiarch","-l",shQuote(lib),shQuote(source)))
stopifnot(code==0L)
installed <- read.dcf(file.path(lib, "rDeckgl/DESCRIPTION"))
stopifnot(installed[1, "Version"] == "0.1.0.9008",
          installed[1, "Repository"] == "Local-patched-CRAN",
          installed[1, "BenchmarkPatch"] == unname(tools::md5sum(patch_file)),
          installed[1, "BenchmarkExportPatch"] == unname(tools::md5sum(export_patch)),
          installed[1, "BenchmarkTransportPatch"] == unname(tools::md5sum(transport_patch)),
          unname(tools::md5sum(file.path(lib, "rDeckgl/htmlwidgets/deckgl.js"))) ==
            unname(tools::md5sum(binding)))
cat("Installed explicit local test build at",lib,"\n")
cat("Patched binding MD5:",unname(tools::md5sum(file.path(lib,"rDeckgl/htmlwidgets/deckgl.js"))),"\n")
cat("Patched source:", source, "\n")
if (!identical(Sys.getenv("BENCHMARK_PATCH_KEEP_SOURCE"), "true")) unlink(work,recursive=TRUE)
