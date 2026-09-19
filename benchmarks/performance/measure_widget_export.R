#!/usr/bin/env Rscript
# One real installed-package construction/export observation. Invoked by Python.
args <- commandArgs(TRUE)
stopifnot(length(args) == 3L)
.libPaths(c(normalizePath(args[[1]]), .libPaths()))
n <- as.integer(args[[2]])
out <- normalizePath(args[[3]])
stopifnot(is.finite(n), n > 0L)
suppressPackageStartupMessages(library(rDeckgl))

build_widget <- function(df) {
  spec <- list(
    initialViewState = list(target = list(mean(df$x), mean(df$y), 0), zoom = 0),
    views = list(list(`@@type` = "OrthographicView", controller = TRUE, flipY = FALSE)),
    layers = list(list(`@@type` = "ScatterplotLayer", id = "points",
      data = list(type = "duckdb", query = "SELECT x, y FROM points"),
      getPosition = "@@=[x, y, 0]", getRadius = 2, radiusUnits = "pixels",
      getFillColor = list(75, 139, 190, 180), pickable = FALSE)))
  rDeckgl::deckgl(spec, data = list(points = df))
}

set.seed(2026)
warm <- build_widget(data.frame(x = rnorm(1000), y = rnorm(1000)))
htmlwidgets::saveWidget(warm, file.path(out, "warmup.html"), selfcontained = FALSE,
                       libdir = file.path(out, "lib"))
rm(warm)
gc()
set.seed(2026)
df <- data.frame(x = rnorm(n), y = rnorm(n))
t <- proc.time()[["elapsed"]]
widget <- build_widget(df)
construction <- proc.time()[["elapsed"]] - t
t <- proc.time()[["elapsed"]]
html <- file.path(out, "widget.html")
htmlwidgets::saveWidget(widget, html, selfcontained = FALSE, libdir = file.path(out, "lib"))
export <- proc.time()[["elapsed"]] - t

# Validate the bytes actually written, not merely widget input row counts.
text <- paste(readLines(html, warn = FALSE), collapse = "\n")
marker <- regexpr('<script type="application/json" data-for="[^"]+">', text)
stopifnot(marker[[1]] > 0L)
start <- marker[[1]] + attr(marker, "match.length")
# substring() defaults to last=1e6, truncating otherwise valid large exports.
rest <- substr(text, start, nchar(text))
end <- regexpr("</script>", rest, fixed = TRUE)[[1]]
stopifnot(end > 0L)
payload <- jsonlite::fromJSON(substr(rest, 1L, end - 1L), simplifyVector = FALSE)
rows <- payload$x$spec$layers[[1]]$data
stopifnot(length(rows) == n)
x <- vapply(rows, function(row) row$x, numeric(1))
y <- vapply(rows, function(row) row$y, numeric(1))
stopifnot(isTRUE(all.equal(x, df$x, tolerance = 1e-14)),
          isTRUE(all.equal(y, df$y, tolerance = 1e-14)))
canonical <- file.path(out, "canonical-data.json")
writeLines(jsonlite::toJSON(list(x = x, y = y), digits = 16), canonical, useBytes = TRUE)
result <- list(package_version = as.character(packageVersion("rDeckgl")),
  package_path = find.package("rDeckgl"), r_version = R.version.string,
  construction_s = construction, export_s = export, stage_sum_s = construction + export,
  html_bytes = unname(file.info(html)$size), observed_rows = length(rows),
  payload_md5 = unname(tools::md5sum(canonical)),
  browser_timed = FALSE, selfcontained = FALSE)
jsonlite::write_json(result, file.path(out, "result.json"), auto_unbox = TRUE, pretty = TRUE)
unlink(canonical)
writeLines(capture.output(sessionInfo()), file.path(out, "session-info.txt"))
cat("Verified exported rows:", length(rows), "\n")
