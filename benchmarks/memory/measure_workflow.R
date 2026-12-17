#!/usr/bin/env Rscript
# One visualization workflow in a fresh R process, from a DuckDB file to a
# rendered artefact. The external monitor (memory_monitor.py) samples this
# process group's physical footprint; the phase timings and self-reported
# memory written here are complementary, not the primary measurement.
#
# Methods (all read the same points table through DBI):
#   ggplot2             dbGetQuery -> ggplot -> ggsave PNG
#   plotly_webgl        dbGetQuery -> plot_ly scattergl -> plotly_build -> saveWidget
#   rdeckgl_json        rDeckgl query node hydrated as JSON rows -> saveWidget
#   rdeckgl_arrow_file  rDeckgl query node, format arrow, file transport -> saveWidget
#   dbvisuals_arrow_file dbVisuals mosaic_gl query node, file transport -> saveWidget
#   rmosaic_native      rMosaic raster spec on the existing connection -> saveWidget
#   rmosaic_native_copy rMosaic raster spec with the table copied through R
# Optional --browser=true then loads the export in headless Chromium through
# a local HTTP server and waits for the completion endpoint; Playwright starts
# the browser in its own session, and the monitor reaches it through the
# parent-pid tree of this process.
#
# Scene parameters are the timing harness's (benchmark_figures.R): a 1280x720
# canvas for every backend (ggplot2 PNG at 150 dpi, deck.gl panel), 4 px point
# diameter, one constant colour, alpha ~0.7, and ggplot2 rasterised with ragg.
if (dir.exists(".benchmark-library/rDeckgl")) .libPaths(c(normalizePath(".benchmark-library"), .libPaths()))
suppressPackageStartupMessages({library(DBI); library(duckdb)})
args <- commandArgs(TRUE)
arg <- function(name, default) {
  hit <- args[startsWith(args, paste0("--", name, "="))]
  if (length(hit)) sub(paste0("^--", name, "="), "", hit[[1]]) else default
}
db <- arg("db", ""); method <- arg("method", ""); out <- arg("out", "")
n <- as.numeric(arg("n", "0")); use_browser <- identical(tolower(arg("browser", "false")), "true")
browser_timeout <- as.integer(arg("browser-timeout", "600000"))
memory_limit <- arg("duckdb-memory-limit", "")
stopifnot(file.exists(db), nzchar(method), nzchar(out), n > 0)
# Shared scene: 1280x720 px at 150 dpi, point diameter 4 px (ggplot2 `size` in
# mm, calibrated by rendering one point with ragg: see PACKAGE_BENCHMARKS.md).
canvas_px <- c(width = 1280, height = 720)
ggplot_dpi <- 150
ggplot_point_size <- 0.9
ggplot_device <- "ragg::agg_png"
stopifnot(requireNamespace("ragg", quietly = TRUE))
dir.create(out, recursive = TRUE, showWarnings = FALSE)
# Rscript encodes spaces in --file paths as ~+~ on this platform.
script <- normalizePath(gsub("~+~", " ", sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[[1]]), fixed = TRUE))
repo <- normalizePath(file.path(dirname(script), "..", ".."))
footprint <- function() {
  # phys_footprint of this process via /usr/bin/footprint is slow; ps RSS is a
  # cheap self-report that the external monitor supersedes (NA where ps is
  # unavailable, e.g. in a restricted sandbox).
  v <- tryCatch(suppressWarnings(system2("ps", c("-o", "rss=", "-p", Sys.getpid()), stdout = TRUE, stderr = FALSE)),
                error = function(e) character(0))
  v <- suppressWarnings(as.numeric(v))
  if (length(v) != 1L || is.na(v)) NA_real_ else v * 1024
}
clock <- function() unname(proc.time()[["elapsed"]] * 1000)
`%||%` <- function(a, b) if (is.null(a)) b else a
load_avg_1m <- function() {
  v <- tryCatch(system2("/usr/sbin/sysctl", c("-n", "vm.loadavg"), stdout = TRUE), error = function(e) "")
  as.numeric(strsplit(trimws(gsub("[{}]", "", paste(v, collapse = " "))), "\\s+")[[1]][1])
}
result <- list(method = method, n_points = n, db_bytes = file.size(db), r_pid = Sys.getpid(),
               rss_start_bytes = footprint(), duckdb_memory_limit = memory_limit, ok = FALSE,
               load_avg_1m = load_avg_1m(), ggplot_device = ggplot_device,
               ragg_version = as.character(utils::packageVersion("ragg")),
               canvas_px = paste(canvas_px, collapse = "x"), point_diameter_px_target = 4)
con <- dbConnect(duckdb(), dbdir = db, read_only = TRUE)
if (nzchar(memory_limit)) dbExecute(con, sprintf("SET memory_limit='%s'", memory_limit))
stopifnot(dbGetQuery(con, "SELECT COUNT(*) AS n FROM points")$n == n)
html <- file.path(out, "widget.html")
# Relative Arrow/Parquet URLs resolve against the HTML, so the data files live
# beside it (the dependency directory is widget_files/).
data_dir <- out
deck_spec <- function(format = NULL) {
  node <- list(type = "duckdb", query = "SELECT x, y FROM points")
  if (!is.null(format)) node$format <- format
  list(initialViewState = list(target = list(0, 0, 0), zoom = 6),
       views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
       layers = list(list("@@type" = "ScatterplotLayer", id = "points", data = node,
         getPosition = "@@=[x, y, 0]", getRadius = 2, radiusUnits = "pixels",
         getFillColor = list(75, 139, 190, 180), pickable = FALSE)))
}
raster_spec <- list(params = list(pixel = 2),
  plot = list(list(mark = "raster", data = list(from = "points"), x = "x", y = "y", fill = "density",
                   pixelSize = "$pixel"), list(select = "panZoom", x = "$xs", y = "$ys")),
  width = 800, height = 600, colorScale = "sqrt", colorScheme = "viridis")
mosaic_gl_spec <- function() dbVisuals::mgl_spec(
  data = list(points = dbVisuals::mgl_data(type = "duckdb", query = "SELECT x, y FROM points", format = "arrow")),
  hconcat = list(dbVisuals::mgl_deckgl(id = "main", width = canvas_px[["width"]], height = canvas_px[["height"]], tools = character(0),
    initialViewState = list(target = list(0, 0, 0), zoom = 6),
    layers = list(list("@@type" = "ScatterplotLayer", id = "points", data = "points",
      getPosition = "@@=[x, y]", getRadius = 2, radiusUnits = "pixels",
      getFillColor = c(75L, 139L, 190L, 180L), pickable = FALSE)))))
timed <- function(expr) {t <- clock(); value <- expr; list(value = value, ms = clock() - t)}
build <- switch(method,
  # Same two columns and one constant colour as the timing harness (REVIEW-02).
  ggplot2 = function() {
    df <- dbGetQuery(con, "SELECT x, y FROM points")
    p <- ggplot2::ggplot(df, ggplot2::aes(x, y)) +
      ggplot2::geom_point(colour = "#4B8BBE", size = ggplot_point_size, alpha = 0.7, stroke = 0) + ggplot2::theme_void()
    list(type = "ggplot", obj = p, rows = nrow(df))
  },
  plotly_webgl = function() {
    df <- dbGetQuery(con, "SELECT x, y FROM points")
    p <- plotly::plot_ly(data = df, x = ~x, y = ~y, type = "scattergl", mode = "markers",
                         showlegend = FALSE, marker = list(size = 4, opacity = 0.7, color = "#4B8BBE"))
    list(type = "widget", obj = plotly::plotly_build(p), rows = nrow(df))
  },
  rdeckgl_json = function() list(type = "widget", obj = rDeckgl::deckgl(spec = deck_spec(), con = con), rows = n),
  rdeckgl_arrow_file = function() list(type = "widget", rows = n,
    obj = rDeckgl::deckgl(spec = deck_spec("arrow"), con = con, data_transport = "file", data_dir = data_dir)),
  dbvisuals_arrow_file = function() list(type = "widget", rows = n,
    obj = dbVisuals::mosaic_gl(mosaic_gl_spec(), con = con, data_transport = "file", data_dir = data_dir)),
  # Building the widget only writes a specification and a query channel; the
  # raster aggregation itself runs later, when the page asks for it. Measuring
  # the specification alone would not be comparable with workflows that fetch or
  # export every row, so the query the raster mark issues is executed here on the
  # same connection, which is what the Shiny channel would do.
  rmosaic_native = function() {
    widget <- rMosaic::mosaic(spec = raster_spec, con = con, backend = "r")
    bins <- dbGetQuery(con, sprintf(
      "SELECT FLOOR((x - xr.xmin) / NULLIF(xr.xmax - xr.xmin, 0) * %1$d) AS bin_x,
              FLOOR((y - xr.ymin) / NULLIF(xr.ymax - xr.ymin, 0) * %2$d) AS bin_y,
              COUNT(*) AS density
       FROM points,
            (SELECT MIN(x) AS xmin, MAX(x) AS xmax, MIN(y) AS ymin, MAX(y) AS ymax FROM points) AS xr
       GROUP BY bin_x, bin_y",
      as.integer(800 / 2), as.integer(600 / 2)))
    list(type = "widget", obj = widget, rows = n, raster_bins = nrow(bins))
  },
  rmosaic_native_copy = function() {
    df <- dbGetQuery(con, "SELECT x, y FROM points")
    list(type = "widget", rows = nrow(df), obj = rMosaic::mosaic(spec = raster_spec, data = list(points = df), backend = "r"))
  },
  stop("unknown method: ", method))
outcome <- tryCatch({
  built <- timed(build())
  result$build_ms <- built$ms
  result$rows <- built$value$rows
  # Recorded so the run states that the aggregation actually ran.
  if (!is.null(built$value$raster_bins)) result$raster_bins <- built$value$raster_bins
  if (built$value$type == "widget") {
    x <- built$value$obj$x
    method_used <- tryCatch(x$spec$layers[[1]]$data$`__export_method`, error = function(e) NULL)
    if (is.null(method_used)) method_used <- tryCatch(x$dataEnv[[1]]$exportMethod, error = function(e) NULL)
    result$export_method <- if (is.null(method_used)) NA_character_ else as.character(method_used)
  }
  result$rss_after_build_bytes <- footprint()
  if (built$value$type == "ggplot") {
    png <- file.path(out, "plot.png")
    saved <- timed(suppressMessages(ggplot2::ggsave(png, plot = built$value$obj, device = ragg::agg_png,
      width = canvas_px[["width"]] / ggplot_dpi, height = canvas_px[["height"]] / ggplot_dpi, units = "in", dpi = ggplot_dpi)))
    result$ragg_loaded <- isNamespaceLoaded("ragg")
    result$save_ms <- saved$ms; result$artifact_bytes <- file.size(png); result$artifact <- "png"
  } else {
    saved <- timed(htmlwidgets::saveWidget(built$value$obj, html, selfcontained = FALSE))
    result$save_ms <- saved$ms; result$artifact <- "html"
    result$artifact_bytes <- file.size(html)
    data_files <- list.files(data_dir, pattern = "\\.(arrows|parquet)$", full.names = TRUE)
    result$data_files <- length(data_files)
    result$data_file_bytes <- sum(file.size(data_files))
  }
  result$rss_after_save_bytes <- footprint()
  # DuckDB runs inside this process and keeps every table block it has scanned
  # in its buffer pool, so a workflow that reads all rows holds about the file's
  # size whether it fetches, exports or aggregates them. Recorded, outside the
  # timed phases, so that share of the footprint is measured rather than inferred.
  result$duckdb_base_table_bytes <- dbGetQuery(con,
    "SELECT COALESCE(SUM(memory_usage_bytes), 0) AS b FROM duckdb_memory() WHERE tag = 'BASE_TABLE'")$b
  result$total_ms <- result$build_ms + result$save_ms
  # The native rMosaic widget renders through its Shiny query channel, which a
  # static export does not have, so its browser phase is not measured here.
  if (use_browser && built$value$type != "ggplot" && !startsWith(method, "rmosaic_native")) {
    probe <- file.path(repo, "benchmarks/point_backends/measure_render_v2.mjs")
    rendered <- system2("node", c(shQuote(probe), shQuote(html), browser_timeout, as.integer(n), "--serve"),
                        stdout = TRUE, stderr = file.path(out, "browser.err"))
    browser <- jsonlite::fromJSON(tail(rendered, 1L))
    result$browser <- browser
    result$webgl_renderer <- browser$webgl_renderer %||% NA_character_
    result$load_mode <- browser$load_mode %||% NA_character_
    result$render_ms <- browser$render_ms
    if (!isTRUE(browser$success)) stop("browser completion failed: ", paste(browser$error, browser$method))
    result$total_ms <- result$total_ms + result$render_ms
  }
  result$ok <- TRUE
  NULL
}, error = function(e) conditionMessage(e))
if (!is.null(outcome)) result$error <- outcome
result$rss_end_bytes <- footprint()
result$gc_max_bytes <- sum(gc()[, "max used"] * c(56, 8))
jsonlite::write_json(result, file.path(out, "result.json"), auto_unbox = TRUE, pretty = TRUE, digits = NA, null = "null")
cat(sprintf("%s n=%s ok=%s build=%.0fms save=%.0fms render=%s rss_end=%.0fMB\n", method, format(n, big.mark = ","),
            result$ok, result$build_ms %||% NA, result$save_ms %||% NA, result$render_ms %||% "-", result$rss_end_bytes / 1e6))
dbDisconnect(con, shutdown = TRUE)
quit(status = if (isTRUE(result$ok)) 0L else 1L)
