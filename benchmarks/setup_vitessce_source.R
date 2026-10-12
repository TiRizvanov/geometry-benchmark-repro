#!/usr/bin/env Rscript
# Install vitessceR, the R htmlwidget of Vitessce, into the private benchmark
# library at a pinned commit and record its identity. vitessceR is not on CRAN
# or Bioconductor, so the source comes from GitHub; GitHub archive bytes are not
# guaranteed stable, so the pin is the content: the SHA-256 of every file under
# R/ and inst/htmlwidgets/ plus DESCRIPTION and NAMESPACE, combined into one
# digest (lines "<sha256> <path>", sorted by path, newline-terminated).
#
# vitessceR imports packages that renv.lock does not carry (plumber, future,
# S4Vectors, DelayedArray, ...). They are installed into the same private
# library at the current CRAN/Bioconductor versions, which the identity file
# records. The widget loads Vitessce's JavaScript from a CDN at runtime
# (version below); the timing probe serves pinned copies of those files
# (benchmarks/lib/browser_assets.lock, browser_redirects.lock).
root <- normalizePath(getwd())
lib <- file.path(root, ".benchmark-library")
dir.create(lib, showWarnings = FALSE)
.libPaths(c(lib, .libPaths()))
options(repos = c(CRAN = "https://cloud.r-project.org"))
commit <- "0096880c1b7b7afb42a26277e34508b4cce815bd"
content_sha256 <- "5ac249cd5ceae212375082e22002042fb08a3b936a90ae97dbc36c5646ed97e5"

work <- tempfile("vitessceR_")
dir.create(work)
archive <- file.path(work, "vitessceR.tar.gz")
stopifnot(utils::download.file(
  sprintf("https://codeload.github.com/vitessce/vitessceR/tar.gz/%s", commit),
  archive, mode = "wb") == 0L)
utils::untar(archive, exdir = work)
source_dir <- file.path(work, paste0("vitessceR-", commit))

files <- c("DESCRIPTION", "NAMESPACE",
  list.files(source_dir, recursive = TRUE, all.files = TRUE)[grepl("^(R|inst/htmlwidgets)/",
    list.files(source_dir, recursive = TRUE, all.files = TRUE))])
files <- sort(unique(files), method = "radix")
sums <- vapply(file.path(source_dir, files), function(f) digest::digest(file = f, algo = "sha256"), character(1))
listing <- tempfile(fileext = ".txt")
writeBin(charToRaw(paste0(paste(sums, files), "\n", collapse = "")), listing)
actual <- digest::digest(file = listing, algo = "sha256")
if (!identical(actual, content_sha256))
  stop("vitessceR source content changed: expected ", content_sha256, ", got ", actual)

desc <- read.dcf(file.path(source_dir, "DESCRIPTION"))
imports <- trimws(sub("\\(.*", "", strsplit(desc[1, "Imports"], ",")[[1]]))
base_pkgs <- rownames(installed.packages(priority = "base"))
needed <- setdiff(imports[nzchar(imports)], base_pkgs)
missing <- needed[!vapply(needed, requireNamespace, logical(1), quietly = TRUE)]
bioc <- intersect(missing, c("S4Vectors", "DelayedArray"))
cran <- setdiff(missing, bioc)
if (length(cran)) install.packages(cran, lib = lib)
if (length(bioc)) {
  if (!requireNamespace("BiocManager", quietly = TRUE)) install.packages("BiocManager", lib = lib)
  BiocManager::install(bioc, lib = lib, update = FALSE, ask = FALSE)
}
still <- needed[!vapply(needed, requireNamespace, logical(1), quietly = TRUE)]
if (length(still)) stop("vitessceR imports not installable: ", paste(still, collapse = ", "))

code <- system2(file.path(R.home("bin"), "R"),
  c("CMD", "INSTALL", "--no-multiarch", "--no-docs", "-l", shQuote(lib), shQuote(source_dir)))
stopifnot(code == 0L)
widget_js <- readLines(file.path(source_dir, "inst/htmlwidgets/vitessceR.js"), warn = FALSE)
js_version <- regmatches(widget_js, regexpr('x\\.js_package_version : "[0-9.]+"', widget_js))
js_version <- sub('.*"([0-9.]+)"', "\\1", js_version)
identity <- list(
  package = "vitessceR", version = unname(desc[1, "Version"]),
  source = sprintf("github.com/vitessce/vitessceR@%s", commit),
  content_sha256 = actual, vitessce_js_default = js_version,
  imports = as.list(setNames(vapply(needed, function(p) as.character(utils::packageVersion(p)), character(1)), needed)),
  installed_utc = format(Sys.time(), tz = "UTC", "%Y-%m-%dT%H:%M:%SZ"))
jsonlite::write_json(identity, file.path(lib, "vitessceR-source-identity.json"), auto_unbox = TRUE, pretty = TRUE)
cat("Installed vitessceR", identity$version, "at", commit, "(Vitessce JS", js_version, ") into", lib, "\n")
