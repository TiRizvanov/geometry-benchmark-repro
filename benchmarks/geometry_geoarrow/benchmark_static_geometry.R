#!/usr/bin/env Rscript
# Static ggplot2 baseline for the polygon geometry benchmark. The polygons are
# the same synthetic dataset benchmark_package_geometry.R writes into DuckDB
# (identical generator and seeds), read back as WKT and drawn with
# geom_polygon, then rasterised with ggsave at the point benchmark's 150 dpi.
# The stage sum is query + coordinate expansion + build + ggsave, the static
# counterpart of export + construction + browser completion.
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
out <- arg("out", "benchmarks/geometry_geoarrow/outputs_static")
sizes <- as.integer(strsplit(arg("n", "500,2000,5000,10000,20000,30000,50000,100000"), ",", fixed = TRUE)[[1]])
reps <- as.integer(arg("replicates", "5"))
dpi <- as.numeric(arg("dpi", "150"))
# ggplot2 rasterises through ragg, as in the point stages (B1); the device is
# recorded in the manifest. Canvas unchanged (8 x 6 in at 150 dpi).
ggplot_device <- "ragg::agg_png"
stopifnot(requireNamespace("ragg", quietly = TRUE))
vertices <- 32L
status <- arg("status", "pilot")
stopifnot(reps >= 2, all(sizes > 0))
dir.create(out, recursive = TRUE, showWarnings = FALSE)
# Optional pinned DuckDB extension directory (DUCKDB_EXTENSION_DIRECTORY): the
# spatial extension is loaded from there instead of DuckDB's default location;
# recorded in the manifest when set. Empty = default.
duckdb_extension_dir <- Sys.getenv("DUCKDB_EXTENSION_DIRECTORY", unset = "")
extension_directory_sql <- if (nzchar(duckdb_extension_dir)) sprintf("SET extension_directory='%s'", duckdb_extension_dir) else NULL
clock <- function() unname(proc.time()[["elapsed"]] * 1000)
time_it <- function(fun) {t <- clock(); value <- fun(); list(value = value, ms = clock() - t)}

# Same generator as benchmark_package_geometry.R::make_dataset, kept verbatim so
# both benchmarks draw byte-identical polygons for a given n.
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

# Expand ring vertices in DuckDB so R receives one row per vertex, the shape
# geom_polygon needs; this is the static path's transport cost.
vertex_query <- "
  WITH idx AS (
    SELECT poly_id, geom, unnest(generate_series(1, ST_NPoints(ST_ExteriorRing(geom)))) AS k
    FROM polygons
  ),
  pts AS (
    SELECT poly_id, k, ST_PointN(ST_ExteriorRing(geom), CAST(k AS INTEGER)) AS p FROM idx
  )
  SELECT poly_id, k, ST_X(p) AS x, ST_Y(p) AS y FROM pts ORDER BY poly_id, k"

run_one <- function(con, n, replicate) {
  row <- list(approach = "ggplot2_static", n_polygons = n, vertices = vertices, replicate = replicate,
    query_or_export_ms = NA_real_, build_ms = NA_real_, save_ms = NA_real_, total_ms = NA_real_,
    observed_rows = NA_real_, expected_rows = n, status = "failed", ok = FALSE, error = NA_character_)
  tryCatch({
    fetched <- time_it(function() DBI::dbGetQuery(con, vertex_query))
    coords <- fetched$value
    row$query_or_export_ms <- fetched$ms
    row$observed_rows <- length(unique(coords$poly_id))
    stopifnot(row$observed_rows == n)
    built <- time_it(function() ggplot2::ggplot(coords, ggplot2::aes(x, y, group = poly_id)) +
      ggplot2::geom_polygon(fill = "#50AAF0", alpha = 150 / 255, colour = "#184080", linewidth = 0.2) +
      ggplot2::theme_void())
    row$build_ms <- built$ms
    png <- tempfile(fileext = ".png")
    saved <- time_it(function() suppressMessages(ggplot2::ggsave(png, plot = built$value, device = ragg::agg_png,
      width = 8, height = 6, dpi = dpi)))
    row$save_ms <- saved$ms
    row$png_bytes <- file.info(png)$size
    unlink(png)
    row$total_ms <- row$query_or_export_ms + row$build_ms + row$save_ms
    row$ok <- TRUE; row$status <- "ok"
    rm(coords); invisible(gc())
  }, error = function(e) {row$error <<- conditionMessage(e)})
  cat(sprintf("n=%d rep=%d ggplot2_static ok=%s total=%.1fms\n", n, replicate, row$ok, row$total_ms))
  tibble::as_tibble(row)
}

all_rows <- list()
for (n in sizes) {
  file <- tempfile(fileext = ".duckdb")
  con <- dbConnect(duckdb::duckdb(), dbdir = file)
  if (!is.null(extension_directory_sql)) dbExecute(con, extension_directory_sql)
  dbExecute(con, "LOAD spatial")
  make_dataset(con, n)
  for (replicate in 0:reps) {
    # replicate 0 is the discarded warmup, matching the package geometry benchmark
    row <- measure_without_sleep(function() run_one(con, n, replicate))
    if (replicate > 0L) {
      all_rows[[length(all_rows) + 1L]] <- row
      write_csv(row, file.path(out, "geometry_static_raw.csv"), append = length(all_rows) > 1L,
                col_names = length(all_rows) == 1L)
    }
  }
  dbDisconnect(con, shutdown = TRUE); unlink(file)
}
raw <- bind_rows(all_rows)
summary <- raw %>% filter(ok) %>% group_by(approach, n_polygons) %>%
  summarise(n = n(), median_total_ms = median(total_ms), q1_total_ms = quantile(total_ms, .25),
            q3_total_ms = quantile(total_ms, .75), median_query_ms = median(query_or_export_ms),
            median_build_ms = median(build_ms), median_save_ms = median(save_ms), .groups = "drop")
write_csv(summary, file.path(out, "geometry_static_summary.csv"))
print(summary, n = 50)
writeLines(capture.output(sessionInfo()), file.path(out, "session_info.txt"))
write_run_manifest(out, status, "benchmark_static_geometry.R",
  extra = list(n_polygons = sizes, replicates = reps, vertices = vertices, ggplot_dpi = dpi,
               ggplot_device = ggplot_device, ragg_version = as.character(utils::packageVersion("ragg")),
               ragg_loaded = isNamespaceLoaded("ragg"), canvas_px = sprintf("%dx%d", 8 * dpi, 6 * dpi),
               approach = "ggplot2_static", generator = "identical to benchmark_package_geometry.R",
               duckdb_extension_directory = if (nzchar(duckdb_extension_dir)) duckdb_extension_dir else "default"))
