#!/usr/bin/env Rscript
#
# Benchmark for paper figures: SVG comparison + GPU comparison
# =============================================================
#
# Measures REAL end-to-end time from R to actual data points visible.
#   - ggplot2: ggsave() time (R-side rasterization, no browser)
#   - All others: R build + HTML save + Playwright screenshot-stability
#
# Backends and their max n_points:
#   SVG figure:   ggplot2 (500K), plotly_svg (50K), Mosaic SVG (50K), Mosaic Raster (500K)
#   GPU figure:   ggplot2 (5M),   plotly_webgl (1M), rDeckgl (5M)
#
# Usage:
#   Rscript benchmarks/point_backends/benchmark_figures.R \
#     --replicates=2 --timeout=120 --browser-timeout=120000 \
#     --out=benchmarks/point_backends/outputs_figures

suppressPackageStartupMessages({
  library(dplyr)
  library(ggplot2)
})

required_pkgs <- c("readr", "tibble", "scales", "htmlwidgets", "jsonlite", "ragg")
missing <- required_pkgs[!vapply(required_pkgs, requireNamespace, logical(1), quietly = TRUE)]
if (length(missing) > 0L) stop("Missing: ", paste(missing, collapse = ", "))

# The shared helpers live in benchmarks/lib. Walk up from the script rather than
# assuming a fixed depth, because the legacy scripts/ copies sit one level higher.
find_lib_dir <- function(start) {
  d <- start
  for (i in seq_len(4L)) {
    for (cand in c(file.path(d, "lib"), file.path(d, "benchmarks", "lib"))) {
      if (file.exists(file.path(cand, "run_manifest.R"))) return(cand)
    }
    d <- dirname(d)
  }
  stop("cannot locate benchmarks/lib from ", start, call. = FALSE)
}
lib_dir <- find_lib_dir(dirname(normalizePath(sub("^--file=", "",
  grep("^--file=", commandArgs(trailingOnly = FALSE), value = TRUE)[[1]]))))
source(file.path(lib_dir, "run_manifest.R"))

args <- commandArgs(trailingOnly = TRUE)
pa <- function(flag, default) {
  key <- paste0("--", flag, "=")
  hit <- args[startsWith(args, key)]
  if (length(hit) == 0L) return(default)
  sub(key, "", hit[[1]], fixed = TRUE)
}

replicates     <- as.integer(pa("replicates", "5"))
timeout_sec    <- as.numeric(pa("timeout", "120"))
browser_timeout <- as.numeric(pa("browser-timeout", "120000"))
out_dir        <- pa("out", "benchmarks/point_backends/outputs_figures")
figure_filter  <- pa("figure", "")
run_status     <- pa("status", "pilot")
html_selfcontained <- identical(tolower(pa("selfcontained", "true")), "true")
isolate_replicates <- identical(tolower(pa("isolate-replicates", "false")), "true")
# Per-backend upper bounds are experimental choices recorded in the manifest;
# --caps=method:n,... overrides the defaults below for a run.
cap_override <- pa("caps", "")
replicate_id <- pa("replicate-id", "")
replicate_ids <- if (nzchar(replicate_id)) as.integer(replicate_id) else seq_len(replicates)
stopifnot(replicates >= 1L, all(replicate_ids %in% seq_len(replicates)),
          !(isolate_replicates && nzchar(replicate_id)))
# One resolution for the whole sweep. It used to drop to 72 dpi above 500K points,
# about 4.3x fewer pixels, exactly at the crossover the manuscript cites (NEW-05).
ggplot_dpi     <- as.numeric(pa("dpi", "150"))
# One visible scene for every backend: the Playwright viewport is 1280x720
# (measure_render_v2.mjs), so the ggplot2 PNG is rasterised to the same pixel
# count (1280/150 x 720/150 in at 150 dpi) and the dbVisuals and Mosaic panels
# are sized to it; rDeckgl fills the viewport through browser.fill. Marks are
# 4 px in diameter everywhere: deck.gl getRadius 2 px, plotly marker size 4,
# Mosaic r = 2, and ggplot2 `size` (mm) calibrated so the drawn dot spans 4 px
# at 150 dpi (measured below with ragg::agg_capture and written to the manifest).
canvas_px <- c(width = 1280L, height = 720L)
ggplot_point_size <- 0.9
# ggplot2 rasterises through ragg (the documented fast raster device for large
# point layers); the earlier runs used whatever grDevices::png() resolved to.
ggplot_device <- "ragg::agg_png"
# DuckDB on the R side runs under the same memory_limit as the memory stage.
duckdb_memory_limit <- pa("duckdb-memory-limit", "2GB")
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

# Playwright script
pw_script <- "benchmarks/point_backends/measure_render_v2.mjs"
if (!file.exists(pw_script)) pw_script <- file.path(dirname(sys.frame(1)$ofile %||% "."), "measure_render_v2.mjs")
stopifnot("Playwright v2 script not found" = file.exists(pw_script))
cat("Playwright:", pw_script, "\n")

has_pkg <- function(p) requireNamespace(p, quietly = TRUE)
tmp_dir <- tempdir()

# ── All n_points values (each backend stops at its own max) ──────────────
all_n <- c(1000L, 5000L, 10000L, 50000L, 100000L, 250000L, 500000L, 1000000L, 5000000L)
n_override <- pa("n", "")
if (nzchar(n_override)) all_n <- as.integer(strsplit(n_override, ",", fixed = TRUE)[[1]])

# ── Backend definitions ──────────────────────────────────────────────────
backends <- list()
# Database-backed backends read the block's points table from a DuckDB file
# through a read-only connection instead of an R data.frame; the file is
# written outside every timed phase. Their exports go into the measurement's
# own directory so relative Arrow/Parquet URLs resolve when served.
# Every backend reads the block's table from the same read-only DuckDB file,
# so the timed construction phase starts from identical inputs (REVIEW-01).
db_backends <- c("ggplot2", "plotly_svg", "plotly_webgl", "mosaic_svg", "mosaic_raster",
                 "rdeckgl", "rdeckgl_arrow", "dbvisuals", "vitessce")
# One constant point colour and two columns (x, y) for every backend; earlier
# runs coloured the static paths by an eight-level cluster column (REVIEW-02).
point_colour <- "#4B8BBE"
point_query <- "SELECT x, y FROM points"
fetch_points <- function() DBI::dbGetQuery(block_env$con, point_query)
# The deck.gl scene: at OrthographicView zoom 0 one world unit is one pixel,
# which collapses N(0,1) coordinates into a few pixels of overdraw; zoom 6
# (64 px per unit) spreads the cloud over the viewport, as in the memory
# harness (REVIEW-03).
deck_view_state <- list(target = list(0, 0, 0), zoom = 6)
# macOS sleeps even under caffeinate when the machine runs on battery, which
# inflates any measurement the sleep falls inside. The wall clock advances
# across a sleep and the monotonic clock does not, so the pair bounds it.
clock_pair <- function() {
  out <- tryCatch(system2("python3", shQuote(file.path(repo_root, "benchmarks/lib/clock_pair.py")),
                          stdout = TRUE), error = function(e) character(0))
  if (!length(out)) return(c(NA_real_, NA_real_))
  as.numeric(strsplit(trimws(out[[length(out)]]), " ")[[1]])
}
sleep_gap <- function(before, after) {
  if (anyNA(before) || anyNA(after)) return(0)
  max(0, (after[[1]] - before[[1]]) - (after[[2]] - before[[2]]))
}

load_avg_1m <- function() {
  v <- tryCatch(system2("/usr/sbin/sysctl", c("-n", "vm.loadavg"), stdout = TRUE), error = function(e) "")
  as.numeric(strsplit(trimws(gsub("[{}]", "", paste(v, collapse = " "))), "\\s+")[[1]][1])
}
block_env <- new.env(parent = emptyenv())
block_env$con <- NULL
block_env$export_dir <- NULL

# ggplot2 — always available; max 5M (used in both figures)
backends$ggplot2 <- list(
  max_n   = 5000000L,
  figures = c("svg", "gpu"),
  build   = function(df) {
    rows <- fetch_points()
    p <- ggplot2::ggplot(rows, ggplot2::aes(x = x, y = y)) +
      ggplot2::geom_point(colour = point_colour, size = ggplot_point_size, alpha = 0.7, stroke = 0) +
      ggplot2::theme_void()
    list(type = "ggplot", obj = p)
  }
)

# plotly SVG (type = "scatter") — max 50K
if (has_pkg("plotly")) {
  backends$plotly_svg <- list(
    max_n   = 50000L,
    figures = c("svg"),
    build   = function(df) {
      p <- plotly::plot_ly(
        data = fetch_points(), x = ~x, y = ~y,
        type = "scatter", mode = "markers", showlegend = FALSE,
        marker = list(size = 4, opacity = 0.7, color = point_colour)
      )
      list(type = "htmlwidget", obj = plotly::plotly_build(p))
    }
  )
}

# plotly WebGL (type = "scattergl") — max 1M
if (has_pkg("plotly")) {
  backends$plotly_webgl <- list(
    max_n   = 1000000L,
    figures = c("gpu"),
    build   = function(df) {
      p <- plotly::plot_ly(
        data = fetch_points(), x = ~x, y = ~y,
        type = "scattergl", mode = "markers", showlegend = FALSE,
        marker = list(size = 4, opacity = 0.7, color = point_colour)
      )
      list(type = "htmlwidget", obj = plotly::plotly_build(p))
    }
  )
}

# Mosaic SVG (dot mark) — max 50K
if (has_pkg("rMosaic")) {
  backends$mosaic_svg <- list(
    max_n   = 50000L,
    figures = c("svg"),
    build   = function(df) {
      spec <- list(
        plot = list(list(
          mark = "dot",
          data = list(from = "points"),
          x = "x", y = "y",
          r = 2
        )),
        width = canvas_px[["width"]], height = canvas_px[["height"]]
      )
      list(type = "htmlwidget", obj = rMosaic::mosaic(
        spec = spec,
        data = list(points = fetch_points()),
        backend = "wasm"
      ))
    }
  )
}

# Mosaic Raster — max 500K, spec from dynamic-rendering vignette. The table is a
# SQL string on the block's connection with file transport (rMosaic 0.2.0): DuckDB
# exports it and DuckDB-WASM registers the file, so rows are not serialised as
# JSON inside saveWidget(), the historical transport the earlier runs measured.
if (has_pkg("rMosaic")) {
  backends$mosaic_raster <- list(
    max_n   = 500000L,
    figures = c("svg"),
    build   = function(df) {
      spec <- list(
        params = list(pixel = 2),
        plot = list(
          list(
            mark      = "raster",
            data      = list(from = "points"),
            x         = "x",
            y         = "y",
            fill      = "density",
            pixelSize = "$pixel"
          ),
          list(select = "panZoom", x = "$xs", y = "$ys")
        ),
        width       = canvas_px[["width"]],
        height      = canvas_px[["height"]],
        colorScale  = "sqrt",
        colorScheme = "viridis"
      )
      list(type = "htmlwidget", obj = rMosaic::mosaic(
        spec = spec,
        data = list(points = point_query),
        backend = "wasm", con = block_env$con,
        data_transport = "file", data_dir = block_env$export_dir
      ))
    }
  )
}

# rDeckgl — max 5M
if (has_pkg("rDeckgl")) {
  backends$rdeckgl <- list(
    max_n   = 5000000L,
    figures = c("gpu"),
    build   = function(df) {
      spec <- list(
        initialViewState = deck_view_state,
        views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
        layers = list(list(
          # A bare table name is not a data node rDeckgl resolves: deck.gl treats the
          # string as a URL and the layer renders zero rows (POINT-01/NEW-01).
          "@@type" = "ScatterplotLayer", id = "points",
          data = list(type = "duckdb", query = point_query),
          getPosition = "@@=[x, y, 0]", getRadius = 2, radiusUnits = "pixels",
          getFillColor = list(75, 139, 190, 180), pickable = FALSE
        ))
      )
      # Query the block's file through the shared connection; rows are hydrated
      # into the widget as JSON (the historical default pathway).
      list(type = "htmlwidget", obj = rDeckgl::deckgl(spec = spec, con = block_env$con))
    }
  )
}

# rDeckgl, Arrow transport — the query result is streamed by DuckDB into a file
# next to the widget and bound in the browser as binary attributes.
if (has_pkg("rDeckgl")) {
  backends$rdeckgl_arrow <- list(
    max_n   = 20000000L,
    figures = c("gpu"),
    build   = function(df) {
      spec <- list(
        initialViewState = deck_view_state,
        views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
        layers = list(list(
          "@@type" = "ScatterplotLayer", id = "points",
          data = list(type = "duckdb", query = point_query, format = "arrow"),
          getPosition = "@@=[x, y, 0]", getRadius = 2, radiusUnits = "pixels",
          getFillColor = list(75, 139, 190, 180), pickable = FALSE
        ))
      )
      list(type = "htmlwidget", obj = rDeckgl::deckgl(
        spec = spec, con = block_env$con,
        data_transport = "file", data_dir = block_env$export_dir
      ))
    }
  )
}

# dbVisuals combined viewer (Mosaic + deck.gl over one DuckDB-WASM), Arrow
# file transport from the R-side DuckDB connection.
if (has_pkg("dbVisuals")) {
  backends$dbvisuals <- list(
    max_n   = 20000000L,
    figures = c("gpu"),
    build   = function(df) {
      spec <- dbVisuals::mgl_spec(
        data = list(points = dbVisuals::mgl_data(type = "duckdb",
          query = point_query, format = "arrow")),
        hconcat = list(dbVisuals::mgl_deckgl(
          id = "main", width = canvas_px[["width"]], height = canvas_px[["height"]], tools = character(0),
          initialViewState = deck_view_state,
          layers = list(list(
            "@@type" = "ScatterplotLayer", id = "points", data = "points",
            getPosition = "@@=[x, y]", getRadius = 2, radiusUnits = "pixels",
            getFillColor = c(75L, 139L, 190L, 180L), pickable = FALSE
          ))
        ))
      )
      list(type = "htmlwidget", obj = dbVisuals::mosaic_gl(
        spec, con = block_env$con,
        data_transport = "file", data_dir = block_env$export_dir
      ))
    }
  )
}

# vitessceR (Vitessce's R htmlwidget; GitHub only, installed at a pinned commit by
# benchmarks/setup_vitessce_source.R). Vitessce's R API reads its inputs from
# files, so DuckDB writes the two coordinate columns and a row index as the
# obsEmbedding CSV the scatterplot view loads (rows never pass through R), and
# the widget points at it by relative URL, like the Arrow files above. The
# widget fetches Vitessce, React and an import-map shim from unpkg/esm.sh at
# runtime; the probe serves pinned copies (benchmarks/lib/browser_assets.lock),
# so no network time is measured. Marks: the scatterplot's default radius
# rule, recorded in the manifest rather than forced to 4 px.
if (has_pkg("vitessceR")) {
  backends$vitessce <- list(
    max_n   = 20000000L,
    figures = c("gpu"),
    build   = function(df) {
      csv <- file.path(block_env$export_dir, "points.csv")
      DBI::dbExecute(block_env$con, sprintf(
        "COPY (SELECT rowid::VARCHAR AS id, x, y FROM points) TO '%s' (HEADER, DELIMITER ',')",
        gsub("'", "''", csv, fixed = TRUE)))
      vc <- vitessceR::VitessceConfig$new(schema_version = "1.0.16", name = "bench")
      ds <- vc$add_dataset("points")$add_object(vitessceR::CsvWrapper$new(
        csv_url = "points.csv", data_type = "obsEmbedding",
        options = list(obsIndex = "id", obsEmbedding = c("x", "y")),
        coordination_values = list(obsType = "cell", embeddingType = "bench")
      ))
      scatter <- vc$add_view(ds, vitessceR::Component$SCATTERPLOT, mapping = "bench")
      vc$layout(scatter)
      list(type = "htmlwidget", obj = vitessceR::vitessce_widget(
        vc, theme = "light", serve = FALSE, base_url = ".",
        width = canvas_px[["width"]], height = canvas_px[["height"]]))
    }
  )
}

if (nzchar(cap_override)) {
  for (pair in strsplit(cap_override, ",", fixed = TRUE)[[1]]) {
    parts <- strsplit(pair, ":", fixed = TRUE)[[1]]
    stopifnot(length(parts) == 2L)
    if (!parts[[1]] %in% names(backends)) {
      cat("Cap override ignored for unavailable backend:", parts[[1]], "\n")
      next
    }
    backends[[parts[[1]]]]$max_n <- as.integer(parts[[2]])
  }
}
backend_caps <- vapply(backends, function(b) b$max_n, integer(1))

# Write the block's points into a DuckDB file and open it read-only for the
# database-backed backends. Returns NULL when none of them is active.
open_block_db <- function(df, active) {
  if (!any(active %in% db_backends)) return(NULL)
  path <- tempfile(fileext = ".duckdb")
  writer <- DBI::dbConnect(duckdb::duckdb(), dbdir = path)
  DBI::dbWriteTable(writer, "points", as.data.frame(df[, c("x", "y", "cluster")]))
  DBI::dbExecute(writer, "CHECKPOINT")
  DBI::dbDisconnect(writer, shutdown = TRUE)
  block_env$con <- DBI::dbConnect(duckdb::duckdb(), dbdir = path, read_only = TRUE)
  if (nzchar(duckdb_memory_limit)) DBI::dbExecute(block_env$con, sprintf("SET memory_limit='%s'", duckdb_memory_limit))
  path
}
close_block_db <- function(path) {
  if (is.null(path)) return(invisible())
  try(DBI::dbDisconnect(block_env$con, shutdown = TRUE), silent = TRUE)
  block_env$con <- NULL
  unlink(c(path, paste0(path, ".wal")))
}

# Which DuckDB export rung produced a widget's payload (file-transport backends only).
export_method_of <- function(widget) {
  if (is.null(widget) || !identical(widget$type, "htmlwidget")) return(NA_character_)
  x <- widget$obj$x
  node <- tryCatch(x$spec$layers[[1]]$data$`__export_method`, error = function(e) NULL)
  if (is.null(node)) node <- tryCatch(x$dataEnv[[1]]$exportMethod, error = function(e) NULL)
  # rMosaic 0.2.0 records the rung per SQL-string table under input_exports.
  if (is.null(node)) node <- tryCatch(x$input_exports[[1]]$method, error = function(e) NULL)
  if (is.null(node)) NA_character_ else as.character(node)
}

cat("Backends:", paste(names(backends), collapse = ", "), "\n")
cat("Replicates:", replicates, "| Timeout:", timeout_sec, "s\n\n")

repo_root <- normalizePath(file.path(dirname(gsub("~+~", " ",
  sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[[1]]), fixed = TRUE)), "..", ".."))

# ── Data generation ──────────────────────────────────────────────────────
make_points <- function(n, seed) {
  set.seed(seed)
  tibble::tibble(
    x = stats::rnorm(n), y = stats::rnorm(n),
    cluster = sample(sprintf("C%02d", 1:8), n, replace = TRUE)
  )
}

# ── Measurement helpers ──────────────────────────────────────────────────
measure_ggplot <- function(widget, n) {
  # For ggplot2, the real cost is R-side rasterization via ggsave.
  tmp_png <- tempfile(fileext = ".png")
  t0 <- proc.time()
  suppressMessages(ggplot2::ggsave(
    tmp_png, plot = widget$obj, device = ragg::agg_png,
    width = canvas_px[["width"]] / ggplot_dpi, height = canvas_px[["height"]] / ggplot_dpi,
    units = "in", dpi = ggplot_dpi
  ))
  render_ms <- (proc.time() - t0)[["elapsed"]] * 1000
  payload_bytes <- file.info(tmp_png)$size
  unlink(tmp_png)
  # No separate serialization phase here, and the bytes are a PNG rather than the
  # self-contained HTML the browser backends report (NEW-08).
  list(render_ms = render_ms, save_ms = NA_real_, success = TRUE,
       payload_bytes = payload_bytes, payload_artifact = "png",
       observed_rows = NA_real_)
}

measure_browser <- function(widget, html_path, expected_rows) {
  # saveWidget() is a real phase of the browser path and used to sit outside every
  # reported time (POINT-03); it costs seconds once the layer carries data.
  t0 <- proc.time()
  htmlwidgets::saveWidget(widget$obj, html_path, selfcontained = html_selfcontained)
  save_ms <- (proc.time() - t0)[["elapsed"]] * 1000
  # Bytes the workflow wrote for this widget: the HTML plus any Arrow/Parquet
  # data files beside it; the shared dependency directory is excluded.
  export_files <- list.files(dirname(html_path), full.names = TRUE)
  export_files <- export_files[!file.info(export_files)$isdir]
  payload_bytes <- sum(file.info(export_files)$size)

  fail <- function(msg) list(
    render_ms = NA_real_, save_ms = save_ms, success = FALSE,
    payload_bytes = payload_bytes, payload_artifact = "html",
    observed_rows = NA_real_, error = msg
  )

  # Keep the child's stderr. Every failure used to collapse to "render_failed", so a
  # crashed browser, a timeout and a missing script were indistinguishable (NEW-09).
  stderr_file <- tempfile(fileext = ".err")
  # Every backend is loaded over a local HTTP server rooted at its export
  # directory (RStudio Viewer semantics); relative data URLs need it.
  cmd <- sprintf("node %s %s %d %d --serve 2> %s",
                  shQuote(pw_script), shQuote(html_path),
                  as.integer(browser_timeout), as.integer(expected_rows),
                  shQuote(stderr_file))
  json_out <- tryCatch(
    system(cmd, intern = TRUE, timeout = timeout_sec + 30),
    error = function(e) NA_character_,
    warning = function(w) NA_character_
  )
  child_stderr <- if (file.exists(stderr_file)) {
    paste(readLines(stderr_file, warn = FALSE), collapse = " | ")
  } else ""
  unlink(stderr_file)
  unlink(dirname(html_path), recursive = TRUE)

  if (length(json_out) == 0 || is.na(json_out[1]))
    return(fail(if (nzchar(child_stderr)) child_stderr else "detector produced no output"))

  res <- tryCatch(jsonlite::fromJSON(json_out[length(json_out)]),
                   error = function(e) NULL)
  if (is.null(res))
    return(fail(paste("unparsable detector output:", json_out[length(json_out)])))

  res$save_ms <- save_ms
  res$payload_bytes <- payload_bytes
  res$payload_artifact <- "html"
  res$observed_rows <- res$observed_rows %||% NA_real_
  res$webgl_renderer <- res$webgl_renderer %||% NA_character_
  res$load_mode <- res$load_mode %||% NA_character_
  if (!isTRUE(res$success)) {
    res$error <- paste(c(
      sprintf("detector: %s (rows %s of %s)", res$method %||% "unknown",
              res$observed_rows %||% NA, expected_rows),
      if (!is.null(res$console_errors)) paste(res$console_errors, collapse = " | "),
      if (nzchar(child_stderr)) child_stderr
    ), collapse = " | ")
  }
  res
}

# ── Main benchmark loop ─────────────────────────────────────────────────
raw_path <- file.path(out_dir, "figures_raw.csv")
header_written <- FALSE
all_results <- list()

active_backends <- function(n) {
  names(backends)[vapply(backends, function(b) {
    n <= b$max_n && (!nzchar(figure_filter) || figure_filter %in% b$figures)
  }, logical(1))]
}
# A planned condition that produced no measurement is still an observation
# (POINT-06): one failed row per active backend, never a missing row.
failed_block <- function(n, rep_id, msg) {
  active <- active_backends(n)
  if (!length(active)) return(NULL)
  tibble::tibble(
    method = active, n_points = n, replicate = rep_id, method_order = seq_along(active),
    load_avg_1m = NA_real_, export_method = NA_character_,
    build_ms = NA_real_, save_ms = NA_real_, render_ms = NA_real_,
    total_ms = NA_real_, total_phases = NA_character_,
    payload_bytes = NA_real_, payload_artifact = NA_character_,
    observed_rows = NA_real_, expected_rows = n, webgl_renderer = NA_character_, load_mode = NA_character_,
    sleep_seconds = NA_real_, slept_retries = NA_integer_,
    status = "failed", ok = FALSE, error = msg
  )
}

if (isolate_replicates) {
  # Fresh R state per size/replicate prevents earlier cases' allocator history
  # from changing later startup measurements. Every backend follows the same
  # policy; the child retains the original seed, warmup and rotated order.
  child_root <- paste0(out_dir, "_shards")
  stopifnot(!dir.exists(child_root))
  dir.create(child_root, recursive = TRUE)
  # Preserve the working relative path: Rscript encodes spaces in absolute
  # --file arguments as ~+~ on this platform.
  script_path <- sub("^--file=", "",
    grep("^--file=", commandArgs(FALSE), value = TRUE)[[1]])
  replaced <- c("--out=", "--n=", "--status=", "--replicate-id=", "--isolate-replicates=")
  forwarded <- args[!vapply(args, function(a) any(startsWith(a, replaced)), logical(1))]
  shards <- list()
  runtime <- NULL
  for (n in all_n) for (rep_id in seq_len(replicates)) {
    child_out <- file.path(child_root, sprintf("n%d_rep%d", n, rep_id))
    log <- paste0(child_out, ".log")
    command <- c(script_path, forwarded, paste0("--n=", n),
      paste0("--replicate-id=", rep_id), "--isolate-replicates=false",
      "--status=pilot", paste0("--out=", child_out))
    code <- system2(file.path(R.home("bin"), "Rscript"), shQuote(command),
                    stdout = log, stderr = log)
    cat(readLines(log, warn = FALSE), sep = "\n")
    manifest_path <- file.path(child_out, "manifest.json")
    if (code != 0L || !file.exists(manifest_path) || !file.exists(file.path(child_out, "figures_raw.csv"))) {
      # The stage used to abort here, so a promoted figures_raw.csv could never
      # show a failed condition. Record the failure for every active backend and
      # go on; the result gate (check_package_run.py) still rejects the run.
      msg <- sprintf("isolated child exited with status %d (see %s)", code, basename(log))
      cat("  CHILD FAIL:", msg, "\n")
      block_df <- failed_block(n, rep_id, msg)
      if (!is.null(block_df)) {
        all_results[[length(all_results) + 1L]] <- block_df
        readr::write_csv(block_df, raw_path, append = header_written, col_names = !header_written)
        header_written <- TRUE
      }
      shards[[length(shards) + 1L]] <- list(n_points = n, replicate = rep_id, failed = TRUE,
        child_exit_code = code, manifest_md5 = NA_character_, manifest = NULL)
      jsonlite::write_json(shards, file.path(out_dir, "figures_shards.json"),
                          auto_unbox = TRUE, pretty = TRUE, null = "null")
      next
    }
    m <- jsonlite::fromJSON(manifest_path, simplifyVector = FALSE)
    # Integrity conditions (same sources, GC policy, runtime) remain hard stops:
    # a block measured by a different harness is not a failed observation.
    stopifnot(identical(m$source_files, as.list(RUN_SOURCE_SUMS)),
      identical(m$r_gc_mem_grow, RUN_GC_MEM_GROW),
      identical(m$replicate_id, as.character(rep_id)))
    identity <- m[c("packages", "r_version", "node_version", "playwright_version", "browser_version",
                    "browser_renderer", "browser_extra_args", "hardware")]
    if (is.null(runtime)) runtime <- identity else stopifnot(identical(runtime, identity))
    for (entry in m$files) {
      file <- file.path(child_out, entry$name)
      stopifnot(unname(tools::md5sum(file)) == entry$md5,
                file.info(file)$size == entry$bytes)
    }
    block_df <- readr::read_csv(file.path(child_out, "figures_raw.csv"), show_col_types = FALSE)
    stopifnot(all(block_df$replicate == rep_id), all(block_df$n_points == n))
    if (!all(block_df$ok)) {
      cat(sprintf("  %d failed observation(s) retained for n=%d rep=%d\n", sum(!block_df$ok), n, rep_id))
    }
    all_results[[length(all_results) + 1L]] <- block_df
    readr::write_csv(block_df, raw_path, append = header_written, col_names = !header_written)
    header_written <- TRUE
    shards[[length(shards) + 1L]] <- list(n_points = n, replicate = rep_id, failed = FALSE,
      manifest_md5 = unname(tools::md5sum(manifest_path)), manifest = m)
    jsonlite::write_json(shards, file.path(out_dir, "figures_shards.json"),
                        auto_unbox = TRUE, pretty = TRUE, null = "null")
  }
} else {
for (n in all_n) {
  active <- active_backends(n)
  if (length(active) == 0L) next

  fail_count  <- setNames(rep(0L, length(active)), active)
  skip_methods <- character(0)
  block <- list()

  # POINT-05: one discarded build per method, so the first measured replicate does
  # not absorb library load and JIT cost. A cold build measured 1,614 ms against
  # 120 ms warm, which is larger than most of the differences being compared.
  warmup_df <- make_points(1000L, 1L)
  warmup_db <- open_block_db(warmup_df, active)
  block_env$export_dir <- tempfile("warmup_")
  dir.create(block_env$export_dir)
  for (method in active) {
    try(suppressWarnings(backends[[method]]$build(warmup_df)), silent = TRUE)
  }
  unlink(block_env$export_dir, recursive = TRUE)
  close_block_db(warmup_db)
  rm(warmup_df)

  for (rep_id in replicate_ids) {
    seed <- 2000L + rep_id + as.integer(n %% 1e6)
    df <- make_points(n, seed)
    block_db <- open_block_db(df, active)
    # One-minute load average at block start: evidence of external machine
    # activity that a fresh process cannot exclude (REVIEW-04).
    block_load <- load_avg_1m()

    # Rotate the order each replicate so no method permanently occupies the first
    # slot, where cache and allocator state differ from the rest (POINT-05).
    shift <- (rep_id - 1L) %% length(active)
    ordered <- if (shift == 0L) active else c(active[(shift + 1L):length(active)], active[seq_len(shift)])

    for (method_idx in seq_along(ordered)) {
      method <- ordered[[method_idx]]
      if (method %in% skip_methods) {
        block[[length(block) + 1L]] <- tibble::tibble(
          method = method, n_points = n, replicate = rep_id, method_order = method_idx,
        load_avg_1m = block_load,
          export_method = NA_character_,
          build_ms = NA_real_, save_ms = NA_real_, render_ms = NA_real_,
          total_ms = NA_real_, total_phases = NA_character_,
          payload_bytes = NA_real_, payload_artifact = NA_character_,
          observed_rows = NA_real_, expected_rows = n,
          webgl_renderer = NA_character_, load_mode = NA_character_,
          status = "skipped", ok = FALSE,
          error = "skipped after repeated failures at this n"
        )
        next
      }

      cat(sprintf("  n=%s  method=%-16s  rep=%d/%d",
                   scales::comma(n), method, rep_id, replicates))

      # Each measurement exports into its own directory, created outside the
      # timed phases; database-backed builders write their data files there.
      export_dir <- file.path(tmp_dir, sprintf("bench_%s_%d_%d", gsub(" ", "_", method), n, rep_id))
      unlink(export_dir, recursive = TRUE)
      dir.create(export_dir, recursive = TRUE)
      block_env$export_dir <- export_dir

      # A measurement that straddles a system sleep is redone; the attempt is
      # counted, never averaged in.
      sleep_tolerance <- 5
      slept_attempts <- 0L
      build_failed <- FALSE
      repeat {
      clock_before <- clock_pair()
      # R-side build
      build_res <- tryCatch({
        setTimeLimit(cpu = timeout_sec, elapsed = timeout_sec, transient = TRUE)
        on.exit(setTimeLimit(cpu = Inf, elapsed = Inf), add = TRUE)
        t0 <- proc.time()
        widget <- backends[[method]]$build(df)
        bms <- (proc.time() - t0)[["elapsed"]] * 1000
        setTimeLimit(cpu = Inf, elapsed = Inf)
        list(widget = widget, build_ms = bms, err = NA_character_)
      }, error = function(e) {
        setTimeLimit(cpu = Inf, elapsed = Inf)
        list(widget = NULL, build_ms = NA_real_, err = conditionMessage(e))
      })

      if (!is.na(build_res$err)) {
        cat(sprintf("  BUILD FAIL: %s\n", build_res$err))
        unlink(export_dir, recursive = TRUE)
        fail_count[[method]] <- fail_count[[method]] + 1L
        if (fail_count[[method]] >= 2L) {
          skip_methods <- c(skip_methods, method)
          cat(sprintf("    -> %s skipped\n", method))
        }
        block[[length(block) + 1L]] <- tibble::tibble(
          method = method, n_points = n, replicate = rep_id, method_order = method_idx,
        load_avg_1m = block_load,
          export_method = NA_character_,
          build_ms = NA_real_, save_ms = NA_real_, render_ms = NA_real_,
          total_ms = NA_real_, total_phases = NA_character_,
          payload_bytes = NA_real_, payload_artifact = NA_character_,
          observed_rows = NA_real_, expected_rows = n,
          webgl_renderer = NA_character_, load_mode = NA_character_,
          sleep_seconds = NA_real_, slept_retries = NA_integer_,
          status = "failed", ok = FALSE, error = build_res$err
        )
        build_failed <- TRUE
        break
      }

      # Measure render
      if (build_res$widget$type == "ggplot") {
        meas <- tryCatch(measure_ggplot(build_res$widget, n),
                          error = function(e) list(render_ms = NA_real_, success = FALSE,
                                                   payload_bytes = NA_real_, error = conditionMessage(e)))
      } else {
        hp <- file.path(export_dir, "widget.html")
        meas <- tryCatch(measure_browser(build_res$widget, hp, n),
                          error = function(e) list(render_ms = NA_real_, success = FALSE,
                                                   payload_bytes = NA_real_, error = conditionMessage(e)))
      }

      measurement_sleep <- sleep_gap(clock_before, clock_pair())
      if (measurement_sleep > sleep_tolerance && slept_attempts < 3L) {
        slept_attempts <- slept_attempts + 1L
        cat(sprintf("  SLEPT %.0fs inside the measurement; retry %d\n", measurement_sleep, slept_attempts))
        rm(build_res)
        unlink(export_dir, recursive = TRUE)
        dir.create(export_dir, recursive = TRUE)
        invisible(gc())
        next
      }
      break
      }
      if (build_failed) next

      ok <- isTRUE(meas$success) && !is.na(meas$render_ms) && measurement_sleep <= sleep_tolerance
      # total_ms is the sum of the phases the backend actually has: ggplot2 rasterizes
      # in one step, the browser backends build, serialize and then render (POINT-03).
      phase_ms <- c(build = build_res$build_ms,
                    save = meas$save_ms %||% NA_real_,
                    render = meas$render_ms %||% NA_real_)
      total <- if (ok) sum(phase_ms, na.rm = TRUE) else NA_real_
      total_phases <- paste(names(phase_ms)[!is.na(phase_ms)], collapse = "+")

      cat(sprintf("  build=%6.0fms  save=%6.0fms  render=%6.0fms  total=%6.0fms%s\n",
                   build_res$build_ms, meas$save_ms %||% -1, meas$render_ms %||% -1,
                   total %||% -1, if (!ok) "  [FAIL]" else ""))

      if (!ok) {
        fail_count[[method]] <- fail_count[[method]] + 1L
        if (fail_count[[method]] >= 2L) {
          skip_methods <- c(skip_methods, method)
          cat(sprintf("    -> %s skipped\n", method))
        }
      } else {
        fail_count[[method]] <- 0L
      }

      block[[length(block) + 1L]] <- tibble::tibble(
        method = method, n_points = n, replicate = rep_id, method_order = method_idx,
        load_avg_1m = block_load,
        export_method = export_method_of(build_res$widget),
        build_ms = build_res$build_ms, save_ms = meas$save_ms %||% NA_real_,
        render_ms = meas$render_ms %||% NA_real_,
        total_ms = total, total_phases = total_phases,
        payload_bytes = meas$payload_bytes %||% NA_real_,
        payload_artifact = meas$payload_artifact %||% NA_character_,
        observed_rows = as.numeric(meas$observed_rows %||% NA_real_),
        expected_rows = n,
        webgl_renderer = as.character(meas$webgl_renderer %||% NA_character_),
        load_mode = as.character(meas$load_mode %||% NA_character_),
        sleep_seconds = round(measurement_sleep, 1), slept_retries = slept_attempts,
        status = if (ok) "ok" else if (measurement_sleep > sleep_tolerance) "slept" else "failed", ok = ok,
        error = if (ok) NA_character_ else if (measurement_sleep > sleep_tolerance)
          sprintf("system slept %.0f s inside the measurement after %d retries", measurement_sleep, slept_attempts)
          else (meas$error %||% "render_failed")
      )
      # Release the preceding widget outside timing instead of retaining a large
      # JSON object while constructing the next backend (5M heap-order effect).
      rm(build_res, widget)
      unlink(export_dir, recursive = TRUE)
      invisible(gc())
    }
    close_block_db(block_db)
  }

  block_df <- dplyr::bind_rows(block)
  all_results[[length(all_results) + 1L]] <- block_df
  readr::write_csv(block_df, raw_path, append = header_written, col_names = !header_written)
  if (!header_written) header_written <- TRUE
  cat(sprintf("  [saved n=%s]\n\n", scales::comma(n)))
}
}

raw <- dplyr::bind_rows(all_results)

# ── Summary ──────────────────────────────────────────────────────────────
# POINT-06: account for every planned condition, not only the ones that ran.
status_counts <- raw %>%
  group_by(method, n_points) %>%
  summarise(n_planned = dplyr::n(),
            n_ok = sum(status == "ok"),
            n_failed = sum(status == "failed"),
            n_skipped = sum(status == "skipped"),
            .groups = "drop")

# POINT-07: a mean alone hides the spread the large conditions actually carry, so
# report a robust centre and dispersion beside it.
summary_df <- raw %>%
  filter(ok) %>%
  group_by(method, n_points) %>%
  summarise(n = n(),
            mean_build_ms = mean(build_ms),
            mean_save_ms = mean(save_ms, na.rm = TRUE),
            mean_render_ms = mean(render_ms),
            mean_total_ms = mean(total_ms),
            median_total_ms = stats::median(total_ms),
            iqr_total_ms = stats::IQR(total_ms),
            min_total_ms = min(total_ms),
            max_total_ms = max(total_ms),
            mean_payload_bytes = mean(payload_bytes, na.rm = TRUE),
            payload_artifact = paste(unique(payload_artifact), collapse = ","),
            .groups = "drop") %>%
  dplyr::left_join(status_counts, by = c("method", "n_points"))

readr::write_csv(summary_df, file.path(out_dir, "figures_summary.csv"))

cat("\nBenchmark completed.\n")
cat("Raw:", raw_path, "\n")
cat("Summary:", file.path(out_dir, "figures_summary.csv"), "\n\n")
print(summary_df %>% select(method, n_points, n_planned, n_ok, n_failed, n_skipped,
                            mean_total_ms, median_total_ms, iqr_total_ms), n = 60)

# Drawn diameter of one ggplot2 point at the run's size and dpi, measured on a
# ragg capture device (non-transparent pixel extent), so the manifest states the
# scene that was rasterised rather than a nominal size. Outside every timing.
measure_ggplot_point_px <- function() {
  cap <- tryCatch(ragg::agg_capture(width = 64, height = 64, units = "px", res = ggplot_dpi, background = "white"),
                  error = function(e) NULL)
  if (is.null(cap)) return(NA_real_)
  on.exit(grDevices::dev.off(), add = TRUE)
  tryCatch({
    print(ggplot2::ggplot(data.frame(x = 0, y = 0), ggplot2::aes(x, y)) +
      ggplot2::geom_point(colour = point_colour, size = ggplot_point_size, alpha = 1, stroke = 0) +
      ggplot2::theme_void() + ggplot2::coord_cartesian(xlim = c(-1, 1), ylim = c(-1, 1), expand = FALSE))
    # cap() returns a matrix of colour names / hex strings; any non-white pixel
    # is part of the dot (0.9 mm at 150 dpi measured 4 px on this rule, ragg 1.5.0).
    px <- cap(native = FALSE)
    drawn <- !(toupper(px) %in% c("WHITE", "TRANSPARENT", "#FFFFFF", "#FFFFFFFF"))
    dim(drawn) <- dim(px)
    rows <- which(apply(drawn, 1, any)); cols <- which(apply(drawn, 2, any))
    if (!length(rows)) return(NA_real_)
    max(diff(range(rows)), diff(range(cols))) + 1
  }, error = function(e) NA_real_)
}
ggplot_point_px <- measure_ggplot_point_px()

write_run_manifest(
  out_dir, run_status, "benchmark_figures.R",
  extra = list(replicates = replicates, n_points = all_n,
               backend_caps = paste0(names(backend_caps), ":", backend_caps),
               process_isolation = if (isolate_replicates) "size-replicate" else "none",
               data_source = "block DuckDB file through one read-only connection, every backend",
               point_columns = "x,y", point_colour = "constant",
               deck_view_state = "OrthographicView zoom 6 target 0,0,0",
               replicate_id = replicate_id, r_pid = Sys.getpid(),
               figure = if (nzchar(figure_filter)) figure_filter else "all",
               ggplot_dpi = ggplot_dpi, html_selfcontained = html_selfcontained,
               ggplot_device = ggplot_device,
               ragg_version = as.character(utils::packageVersion("ragg")),
               ragg_loaded = isNamespaceLoaded("ragg"),
               canvas_px = paste(canvas_px, collapse = "x"),
               browser_viewport = "1280x720",
               ggplot_point_size_mm = ggplot_point_size,
               point_diameter_px = c(sprintf("ggplot2:%s(measured)", format(ggplot_point_px)),
                                     "plotly_svg:4", "plotly_webgl:4", "mosaic_svg:4", "mosaic_raster:2px-bins",
                                     "rdeckgl:4", "rdeckgl_arrow:4", "dbvisuals:4",
                                     "vitessce:scatterplot-default"),
               vitessce_input = "obsEmbedding.csv written by DuckDB COPY; vitessceR defaults (Vitessce JS from pinned CDN copies)",
               duckdb_memory_limit = duckdb_memory_limit)
)
