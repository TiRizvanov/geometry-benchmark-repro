#!/usr/bin/env Rscript
# Canonical package geometry benchmark. Historic *_4paths* scripts are retained
# only to explain archived runs. All approaches share the same prepared DBI con.
suppressPackageStartupMessages({library(DBI); library(duckdb); library(dplyr); library(readr)})
args <- commandArgs(TRUE)
arg <- function(name, default) {
  hit <- args[startsWith(args, paste0("--", name, "="))]
  if (length(hit)) sub(paste0("^--", name, "="), "", hit[[1]]) else default
}
script <- normalizePath(sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[[1]]))
repo_root <- normalizePath(file.path(dirname(script), "..", ".."))
# macOS sleeps even under caffeinate on battery power, which inflates any
# measurement the sleep falls inside. The wall clock advances across a sleep and
# the monotonic clock does not, so the pair bounds it; a measurement that
# straddles one is redone and the attempt is counted, never averaged in.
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
measure_without_sleep <- function(fn, tolerance = 5, retries = 3L) {
  for (attempt in 0:retries) {
    before <- clock_pair()
    value <- fn()
    gap <- sleep_gap(before, clock_pair())
    if (gap <= tolerance) break
    cat(sprintf("  SLEPT %.0fs inside the measurement; retry %d\n", gap, attempt + 1L))
    invisible(gc())
  }
  value$sleep_seconds <- round(gap, 1)
  value$slept_retries <- attempt
  value$ok <- isTRUE(value$ok) && gap <= tolerance
  value
}

source(file.path(dirname(script), "..", "lib", "run_manifest.R"))
`%||%` <- function(a, b) if (is.null(a)) b else a
out <- arg("out", "benchmarks/geometry_geoarrow/outputs_package")
sizes <- as.integer(strsplit(arg("n", "500,2000,5000,10000,20000,30000,50000,100000"), ",", fixed = TRUE)[[1]])
reps <- as.integer(arg("replicates", "20"))
vertices <- 32L
status <- arg("status", "pilot")
timeout <- as.integer(arg("browser-timeout-ms", "60000"))
stopifnot(reps >= 3, all(sizes > 0))
dir.create(out, recursive = TRUE, showWarnings = FALSE)
# Optional pinned DuckDB extension directory (DUCKDB_EXTENSION_DIRECTORY): the
# spatial extension is loaded from there instead of DuckDB's default location;
# recorded in the manifest when set. Empty = default.
duckdb_extension_dir <- Sys.getenv("DUCKDB_EXTENSION_DIRECTORY", unset = "")
extension_directory_sql <- if (nzchar(duckdb_extension_dir)) sprintf("SET extension_directory='%s'", duckdb_extension_dir) else NULL
clock <- function() unname(proc.time()[["elapsed"]] * 1000)
earcut_worker <- file.path(repo_root, "benchmarks/lib/vendor/earcut-worker.min.js")
stopifnot(file.exists(earcut_worker))
time_it <- function(fun) {t <- clock(); value <- fun(); list(value = value, ms = clock() - t)}

# The scene is fitted to the data. make_dataset() lays n polygons on a
# side x side unit grid (side = ceiling(sqrt(n))) with radii 0.25-0.45 units, so
# the extent is about -0.6 .. side - 0.4 in both axes. The earlier runs kept
# OrthographicView at zoom 0 and target (0, 0): one world unit was one pixel,
# the whole 100K-polygon grid covered ~317 px of the viewport and each polygon
# was below a pixel. Now the view centres on the grid and the zoom is the
# floor, in half steps, of log2(viewport / grid extent), so the grid fills at
# least ~70% of the shorter viewport side at every n (deck.gl zoom z draws 2^z
# px per world unit). The viewport is the probe's: 1280 x 720
# (measure_first_frame_playwright.mjs defaults, passed explicitly below).
viewport_px <- c(width = 1280L, height = 720L)
fit_view <- function(n) {
  side <- ceiling(sqrt(n))
  extent <- side + 1.2  # grid plus the polygon radius overhang on both sides
  zoom <- floor(log2(min(viewport_px) / extent) * 2) / 2
  list(side = side, extent = extent, zoom = zoom,
       target = c((side - 1) / 2, (side - 1) / 2),
       px_per_unit = 2^zoom)
}

make_spec <- function(data, view) list(
  initialViewState = list(target = list(view$target[[1]], view$target[[2]], 0), zoom = view$zoom),
  views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
  layers = list(list("@@type" = "GeoArrowPolygonLayer", id = "geom-polygons",
    data = data, geometryColumn = "geometry", filled = TRUE, stroked = TRUE,
    getFillColor = list(80, 170, 240, 150), getLineColor = list(24, 64, 128, 220),
    lineWidthMinPixels = 1, pickable = TRUE,
    # GeoArrowSolidPolygonLayer fetches its tessellation worker from jsDelivr by
    # default. The copy is vendored in the repository and served from the page's
    # own directory, so the measurement neither depends on the network nor
    # varies with it (checksum in the run manifest).
    earcutWorkerUrl = "earcut-worker.min.js")))

make_dataset <- function(con, n) {
  set.seed(42L + n + vertices)
  side <- ceiling(sqrt(n)); i <- seq_len(n)
  x <- (i - 1L) %% side + runif(n, -.15, .15)
  y <- (i - 1L) %/% side + runif(n, -.15, .15)
  radius <- runif(n, .25, .45); angle <- seq(0, 2*pi, length.out = vertices + 1L)
  wkt <- vapply(i, function(j) paste0("POLYGON((", paste(sprintf("%.6f %.6f",
    x[j] + radius[j]*cos(angle), y[j] + radius[j]*sin(angle)), collapse = ","), "))"), character(1))
  dbWriteTable(con, "poly_wkt", data.frame(poly_id = sprintf("p%07d", i), wkt), overwrite = TRUE)
  dbExecute(con, "CREATE OR REPLACE TABLE polygons AS SELECT poly_id, ST_GeomFromText(wkt) AS geom FROM poly_wkt")
  dbExecute(con, "DROP TABLE poly_wkt"); dbExecute(con, "CHECKPOINT")
}

adbc_bytes <- function(con, query) {
  stmt <- adbcdrivermanager::adbc_statement_init(con)
  on.exit(adbcdrivermanager::adbc_statement_release(stmt))
  adbcdrivermanager::adbc_statement_set_sql_query(stmt, query)
  stream <- nanoarrow::nanoarrow_allocate_array_stream()
  adbcdrivermanager::adbc_statement_execute_query(stmt, stream)
  file <- tempfile(fileext = ".arrows"); on.exit(unlink(file), add = TRUE)
  nanoarrow::write_nanoarrow(stream, file, format = "stream")
  readBin(file, "raw", file.info(file)$size)
}

methods <- c("query_direct_custom_decoder", "query_st_aswkb", "arrow_file_geoarrow",
             "geoparquet_file", "geoarrow_wkb", "geoarrow_polygon2d", "geoarrow_wkb_direct")
run_one <- function(method, con, adbc, n, replicate, order) {
  view <- fit_view(n)
  dir <- tempfile("package_geometry_"); dir.create(dir)
  on.exit(unlink(dir, recursive = TRUE))
  html <- file.path(dir, "widget.html")
  query <- switch(method,
    query_direct_custom_decoder = "geom::BLOB",
    geoarrow_wkb = "geom", geoarrow_polygon2d = "geom::POLYGON_2D", "ST_AsWKB(geom)")
  query <- paste0("SELECT CAST(poly_id AS VARCHAR) AS poly_id, ", query,
                  " AS geometry FROM polygons WHERE geom IS NOT NULL")
  row <- list(approach = paste0("deckgl_", method), n_polygons = n, vertices = vertices,
    replicate = replicate, method_order = order, query_or_export_ms = 0, transport_ms = 0,
    build_ms = NA_real_, save_ms = NA_real_, browser_first_frame_ms = NA_real_,
    total_ms = NA_real_, observed_rows = NA_real_, expected_rows = n,
    detection = NA_character_, grid_side = view$side, view_zoom = view$zoom,
    view_target_x = view$target[[1]], view_target_y = view$target[[2]], px_per_unit = view$px_per_unit,
    html_bytes = NA_real_, opaque_pixels = NA_real_, central_opaque_pixels = NA_real_,
    webgl_renderer = NA_character_, load_mode = NA_character_, status = "failed", ok = FALSE, error = NA_character_)
  tryCatch({
    if (startsWith(method, "query_")) {
      node <- list(type = "duckdb", query = query, format = "geoarrow")
    } else {
      exported <- time_it(function() {
        if (method == "arrow_file_geoarrow") {
          file <- file.path(dir, "geometry.arrow")
          nanoarrow::write_nanoarrow(DBI::dbGetQueryArrow(con, query), file)
          return(file)
        }
        if (method == "geoparquet_file") {
          file <- file.path(dir, "geometry.parquet")
          arrow::write_parquet(DBI::dbGetQuery(con, query), file)
          return(file)
        }
        adbc_bytes(adbc, query)
      })
      row$query_or_export_ms <- exported$ms
      packed <- time_it(function() base64enc::base64encode(exported$value, linewidth = 0))
      row$transport_ms <- packed$ms
      node <- setNames(list(packed$value), if (method == "geoparquet_file") "__parquet" else "__arrow")
      if (startsWith(method, "geoarrow_")) {node$`__arrow_format` <- "stream"; node$`__geoarrow` <- TRUE}
    }
    # Every approach reuses con. Construction includes hydration where applicable.
    built <- time_it(function() rDeckgl::deckgl(spec = make_spec(node, view), con = con))
    row$build_ms <- built$ms
    saved <- time_it(function() htmlwidgets::saveWidget(built$value, html, selfcontained = FALSE))
    file.copy(earcut_worker, file.path(dirname(html), "earcut-worker.min.js"), overwrite = TRUE)
    row$save_ms <- saved$ms
    row$html_bytes <- file.info(html)$size
    measured <- system2("node", c(shQuote(file.path(dirname(script), "measure_first_frame_playwright.mjs")),
      "--html", shQuote(html), "--expected-rows", n, "--timeout-ms", timeout,
      "--width", viewport_px[["width"]], "--height", viewport_px[["height"]]), stdout = TRUE, stderr = TRUE)
    browser <- jsonlite::fromJSON(tail(measured, 1L))
    row$observed_rows <- browser$observed_rows %||% NA_real_
    row$detection <- browser$detection %||% NA_character_
    row$opaque_pixels <- browser$opaque_pixels %||% NA_real_
    row$central_opaque_pixels <- browser$central_opaque_pixels %||% NA_real_
    row$webgl_renderer <- browser$webgl_renderer %||% NA_character_
    row$load_mode <- browser$load_mode %||% NA_character_
    if (!isTRUE(browser$ok) || !identical(as.numeric(row$observed_rows), as.numeric(n))) {
      stop(paste(browser$error, paste(browser$console_errors, collapse = " | ")))
    }
    row$browser_first_frame_ms <- browser$first_frame_ms
    row$total_ms <- row$query_or_export_ms + row$transport_ms + row$build_ms + row$save_ms + row$browser_first_frame_ms
    row$ok <- TRUE; row$status <- "ok"
  }, error = function(e) {row$error <<- conditionMessage(e)})
  cat(sprintf("n=%d rep=%d method=%s ok=%s total=%.1fms\n", n, replicate, method, row$ok, row$total_ms))
  tibble::as_tibble(row)
}

all_rows <- list()
for (n in sizes) {
  file <- tempfile(fileext = ".duckdb")
  con <- dbConnect(duckdb::duckdb(), dbdir = file)
  if (!is.null(extension_directory_sql)) dbExecute(con, extension_directory_sql)
  dbExecute(con, "LOAD spatial")
  make_dataset(con, n)
  adb <- adbcdrivermanager::adbc_database_init(duckdb::duckdb_adbc(), path = file)
  adc <- adbcdrivermanager::adbc_connection_init(adb)
  for (sql in c(extension_directory_sql, "LOAD spatial")) {
    stmt <- adbcdrivermanager::adbc_statement_init(adc)
    adbcdrivermanager::adbc_statement_set_sql_query(stmt, sql)
    adbcdrivermanager::adbc_statement_execute_query(stmt)
    adbcdrivermanager::adbc_statement_release(stmt)
  }
  for (replicate in 0:reps) {
    shift <- replicate %% length(methods)
    ordered <- methods[((seq_along(methods) + shift - 1L) %% length(methods)) + 1L]
    for (order in seq_along(ordered)) {
      # Warmup is a full discarded execution. Discard widgets/Arrow objects before
      # GC, outside every measured phase, instead of retaining seven large widgets.
      row <- measure_without_sleep(function()
        run_one(ordered[[order]], con, adc, n, replicate, order))
      if (replicate > 0L) {
        all_rows[[length(all_rows) + 1L]] <- row
        write_csv(row, file.path(out, "geometry_raw.csv"), append = length(all_rows) > 1L,
                  col_names = length(all_rows) == 1L)
      }
      invisible(gc())
    }
  }
  adbcdrivermanager::adbc_connection_release(adc)
  adbcdrivermanager::adbc_database_release(adb)
  dbDisconnect(con, shutdown = TRUE); unlink(file)
}
raw <- bind_rows(all_rows)
summary <- raw %>% group_by(approach, n_polygons) %>% summarise(
  n_planned = n(), n_ok = sum(ok), n_failed = sum(!ok),
  mean_total_ms = mean(total_ms[ok]), median_total_ms = median(total_ms[ok]),
  iqr_total_ms = IQR(total_ms[ok]), min_total_ms = min(total_ms[ok]), max_total_ms = max(total_ms[ok]),
  sd_total_ms = sd(total_ms[ok]),
  across(c(query_or_export_ms, transport_ms, build_ms, save_ms, browser_first_frame_ms), ~mean(.x[ok]), .names = "mean_{.col}"),
  .groups = "drop") %>% mutate(
    ci95_lower = mean_total_ms - qt(.975, pmax(1, n_ok - 1))*sd_total_ms/sqrt(n_ok),
    ci95_upper = mean_total_ms + qt(.975, pmax(1, n_ok - 1))*sd_total_ms/sqrt(n_ok))
write_csv(summary, file.path(out, "geometry_summary.csv"))
writeLines(capture.output(sessionInfo()), file.path(out, "session_info.txt"))
views <- lapply(sizes, fit_view)
write_run_manifest(out, status, basename(script), extra = list(replicates = reps, n_polygons = sizes,
  vertices = vertices, html_selfcontained = FALSE, warmup = "one full pass per size", order = "rotating",
  endpoint = "live rows, valid geometry sample, drawn frame, nontransparent pixels, no fatal errors",
  browser_viewport = paste(viewport_px, collapse = "x"),
  view_fit = "OrthographicView target = grid centre ((side-1)/2, (side-1)/2), zoom = floor(2*log2(min(viewport)/(side+1.2)))/2, side = ceiling(sqrt(n))",
  view_zoom = vapply(views, function(v) v$zoom, numeric(1)),
  view_px_per_unit = vapply(views, function(v) v$px_per_unit, numeric(1)),
  transport = "export bytes base64-inlined into the widget HTML (html_bytes); file transport not used in this stage",
  duckdb_extension_directory = if (nzchar(duckdb_extension_dir)) duckdb_extension_dir else "default"))
