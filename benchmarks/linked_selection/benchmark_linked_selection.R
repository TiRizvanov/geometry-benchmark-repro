#!/usr/bin/env Rscript
#
# Linked-selection latency: how long a brush on one view takes to reach the
# linked views, for the workflows the paper describes and a static baseline.
#
# Scene (identical for every workflow): a histogram of x with an interval brush,
# a histogram of y filtered by the brush and, where the workflow has one, a map
# of every point with the selection highlighted. Table points(id, x, y), with x
# and y standard normal (the startup benchmark's generator and seeds).
#
#   dbvisuals       dbVisuals::mosaic_gl(): Mosaic histograms and a deck.gl map
#                   over one DuckDB-WASM instance; Arrow file exported by DuckDB.
#   rmosaic_wasm    rMosaic, backend = "wasm", Arrow file exported by DuckDB.
#   rmosaic_native  rMosaic, backend = "r" in Shiny: the browser's Mosaic sends
#                   SQL to the R process's DuckDB connection.
#   shiny_ggplot    Shiny + ggplot2: every brush re-aggregates the y histogram in
#                   DuckDB and redraws it and the map as PNGs.
#
# Endpoints and checks: measure_linked_selection.mjs. Each brush's linked
# histogram total and map selection are compared here with an independent
# DuckDB count of the selection the page reports (Mosaic's clause predicate;
# x BETWEEN lo AND hi for the Shiny brush). Mosaic's crossfilter index answers
# brushes at pixel resolution, so its histogram total must lie between the
# counts of the same selection with each brush edge moved two pixels inward and
# outward (recorded per brush as expected_low/expected_high). Maps and the Shiny
# baseline must match exactly.
#
# Usage:
#   Rscript benchmarks/linked_selection/benchmark_linked_selection.R \
#     --n=100000,1000000,5000000,20000000 --replicates=3 --brushes=8 \
#     --status=publication_candidate --out=benchmarks/linked_selection/<tag>

suppressPackageStartupMessages(library(dplyr))
find_lib_dir <- function(start) {
  d <- start
  for (i in seq_len(4L)) {
    cand <- file.path(d, "lib")
    if (file.exists(file.path(cand, "run_manifest.R"))) return(cand)
    d <- dirname(d)
  }
  stop("cannot locate benchmarks/lib from ", start, call. = FALSE)
}
script_file <- normalizePath(sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[[1]]))
lib_dir <- find_lib_dir(dirname(script_file))
source(file.path(lib_dir, "run_manifest.R"))

args <- commandArgs(trailingOnly = TRUE)
pa <- function(flag, default) {
  hit <- args[startsWith(args, paste0("--", flag, "="))]
  if (length(hit)) sub(paste0("--", flag, "="), "", hit[[1]], fixed = TRUE) else default
}
all_n <- as.integer(strsplit(pa("n", "100000,1000000,5000000,20000000"), ",", fixed = TRUE)[[1]])
replicates <- as.integer(pa("replicates", "3"))
brushes <- as.integer(pa("brushes", "8"))
out_dir <- pa("out", "benchmarks/linked_selection/outputs")
run_status <- pa("status", "pilot")
quiet_ms <- as.integer(pa("quiet-ms", "1500"))
brush_timeout <- as.integer(pa("brush-timeout", "120000"))
ready_timeout <- as.integer(pa("ready-timeout", "600000"))
duckdb_memory_limit <- pa("duckdb-memory-limit", "2GB")
workflows <- strsplit(pa("workflows", "dbvisuals,rmosaic_wasm,rmosaic_native,shiny_ggplot"), ",", fixed = TRUE)[[1]]
# Size caps are experimental choices, recorded in the manifest. The static
# baseline redraws every point per brush and fetches them into R, so it stops
# at 5M (the largest size of the startup benchmark's ggplot2 grid).
caps <- c(dbvisuals = 20000000L, rmosaic_wasm = 20000000L, rmosaic_native = 20000000L, shiny_ggplot = 5000000L)
for (pair in strsplit(pa("caps", ""), ",", fixed = TRUE)[[1]]) {
  kv <- strsplit(pair, ":", fixed = TRUE)[[1]]
  caps[[kv[[1]]]] <- as.integer(kv[[2]])
}
stopifnot(all(workflows %in% names(caps)), replicates >= 1L, brushes >= 2L, !dir.exists(out_dir))
dir.create(out_dir, recursive = TRUE)
probe <- file.path(dirname(script_file), "measure_linked_selection.mjs")
app_script <- file.path(dirname(script_file), "linked_selection_app.R")
rscript <- file.path(R.home("bin"), "Rscript")
plot_px <- c(width = 600L, height = 220L)
map_px <- c(width = 1240L, height = 360L)
point_colour <- "#4B8BBE"
deck_view_state <- list(target = list(0, 0, 0), zoom = 5)

# ── Scene ────────────────────────────────────────────────────────────────
hist_plot <- function(column, brush) {
  marks <- list(list(mark = "rectY", data = list(from = "points", filterBy = "$sel"),
                     x = list(bin = column), y = list(count = NULL),
                     fill = if (brush) point_colour else "#34a853"))
  if (brush) marks <- c(marks, list(list(select = "intervalX", as = "$sel")))
  list(plot = marks, width = plot_px[["width"]], height = plot_px[["height"]])
}
mosaic_spec <- function() list(
  params = list(sel = list(select = "crossfilter")),
  hconcat = list(hist_plot("x", TRUE), hist_plot("y", FALSE)))

build_dbvisuals <- function(con, dir) {
  spec <- dbVisuals::mgl_spec(
    data = list(points = dbVisuals::mgl_data(type = "duckdb", query = "SELECT id, x, y FROM points", format = "arrow")),
    params = list(sel = list(select = "crossfilter")),
    vconcat = list(
      list(hconcat = list(hist_plot("x", TRUE), hist_plot("y", FALSE))),
      dbVisuals::mgl_deckgl(
        id = "map", filter_by = "$sel", tools = character(0),
        width = map_px[["width"]], height = map_px[["height"]], initialViewState = deck_view_state,
        layers = list(list(
          "@@type" = "ScatterplotLayer", id = "points", data = "points",
          getPosition = "@@=[x, y]", getRadius = 2, radiusUnits = "pixels",
          getFillColor = c(75L, 139L, 190L, 180L), pickable = FALSE)))))
  dbVisuals::mosaic_gl(spec, con = con, data_transport = "file", data_dir = dir)
}
build_rmosaic_wasm <- function(con, dir) {
  rMosaic::mosaic(mosaic_spec(), data = list(points = "SELECT id, x, y FROM points"),
                  backend = "wasm", con = con, data_transport = "file", data_dir = dir)
}

# ── Data ─────────────────────────────────────────────────────────────────
make_db <- function(n, seed, path) {
  set.seed(seed)
  df <- data.frame(id = seq_len(n) - 1, x = stats::rnorm(n), y = stats::rnorm(n))
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = path)
  DBI::dbWriteTable(con, "points", df)
  DBI::dbExecute(con, "CHECKPOINT")
  DBI::dbDisconnect(con, shutdown = TRUE)
  invisible(path)
}
open_ro <- function(path) {
  con <- DBI::dbConnect(duckdb::duckdb(), dbdir = path, read_only = TRUE)
  DBI::dbExecute(con, sprintf("SET memory_limit='%s'", duckdb_memory_limit))
  con
}

# ── Running one workflow ─────────────────────────────────────────────────
run_probe <- function(kind, target, n) {
  target_arg <- if (startsWith(target, "http")) paste0("--url=", target) else paste0("--html=", target)
  out <- tryCatch(system2("node", shQuote(c(probe, paste0("--kind=", kind), target_arg, paste0("--rows=", n),
      paste0("--brushes=", brushes), paste0("--quiet-ms=", quiet_ms), paste0("--brush-timeout=", brush_timeout),
      paste0("--ready-timeout=", ready_timeout))), stdout = TRUE, stderr = FALSE),
    error = function(e) character(0))
  res <- if (length(out)) tryCatch(jsonlite::fromJSON(out[[length(out)]], simplifyVector = FALSE), error = function(e) NULL)
  res %||% list(success = FALSE, error = "probe produced no output", brushes = list())
}
port_open <- function(port) {
  ok <- tryCatch({
    s <- suppressWarnings(socketConnection("127.0.0.1", port, open = "r+", blocking = TRUE, timeout = 1))
    close(s); TRUE
  }, error = function(e) FALSE)
  isTRUE(ok)
}
with_app <- function(workflow, db, dir, spec_file, f) {
  port <- httpuv::randomPort()
  pid_file <- file.path(dir, "app.pid")
  log <- file.path(dir, "app.log")
  app_args <- c(app_script, paste0("--workflow=", workflow), paste0("--db=", db), paste0("--port=", port),
                paste0("--pid-file=", pid_file), paste0("--duckdb-memory-limit=", duckdb_memory_limit),
                if (!is.null(spec_file)) paste0("--spec-file=", spec_file))
  system2(rscript, shQuote(app_args), wait = FALSE, stdout = log, stderr = log)
  deadline <- Sys.time() + 300
  while (Sys.time() < deadline && !(file.exists(pid_file) && port_open(port))) Sys.sleep(0.25)
  pid <- if (file.exists(pid_file)) as.integer(readLines(pid_file, warn = FALSE)[[1]]) else NA_integer_
  on.exit({
    if (!is.na(pid)) { tools::pskill(pid); Sys.sleep(1); tools::pskill(pid, tools::SIGKILL) }
  }, add = TRUE)
  if (!port_open(port)) return(list(success = FALSE, error = paste("app did not start:", paste(tail(readLines(log, warn = FALSE), 5), collapse = " | ")), brushes = list()))
  f(sprintf("http://127.0.0.1:%d/", port))
}
measure <- function(workflow, n, db, dir) {
  switch(workflow,
    dbvisuals = , rmosaic_wasm = {
      con <- open_ro(db)
      on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
      widget <- if (workflow == "dbvisuals") build_dbvisuals(con, dir) else build_rmosaic_wasm(con, dir)
      html <- file.path(dir, "widget.html")
      htmlwidgets::saveWidget(widget, html, selfcontained = FALSE)
      run_probe(if (workflow == "dbvisuals") "mosaic_gl" else "mosaic", html, n)
    },
    rmosaic_native = {
      # Mosaic's crossfilter index writes tables, so this workflow gets a
      # private writable copy of the block's database.
      copy <- file.path(dir, "points.duckdb")
      file.copy(db, copy)
      spec_file <- file.path(dir, "spec.json")
      jsonlite::write_json(mosaic_spec(), spec_file, auto_unbox = TRUE, null = "null")
      with_app(workflow, copy, dir, spec_file, function(url) run_probe("mosaic", url, n))
    },
    shiny_ggplot = with_app(workflow, db, dir, NULL, function(url) run_probe("shiny_ggplot", url, n)))
}

# The selection as a template in its brush interval. Mosaic workflows report
# their own SQL predicate (an interval brush on a binned histogram selects raw
# values or whole bins, depending on the Mosaic version); the Shiny brush is
# x BETWEEN lo AND hi. The predicate must hold exactly one BETWEEN whose bounds
# are the brush's, so the same selection can be evaluated with moved edges.
NUMBER_RX <- "-?[0-9]+(?:\\.[0-9]*)?(?:[eE][-+]?[0-9]+)?"
INTERVAL_RX <- paste0("BETWEEN\\s+(", NUMBER_RX, ")\\s+AND\\s+(", NUMBER_RX, ")")
interval_template <- function(predicate, lo, hi) {
  if (is.null(predicate) || !nzchar(predicate)) return("x BETWEEN %.17g AND %.17g")
  found <- regmatches(predicate, gregexpr(INTERVAL_RX, predicate, perl = TRUE))[[1]]
  bounds <- regmatches(predicate, regexec(INTERVAL_RX, predicate, perl = TRUE))[[1]]
  if (length(found) != 1L || !isTRUE(all.equal(as.numeric(bounds[2:3]), c(lo, hi))))
    stop("brush interval not found once in the selection predicate: ", predicate)
  sub(INTERVAL_RX, "BETWEEN %.17g AND %.17g", gsub("%", "%%", predicate, fixed = TRUE), perl = TRUE)
}

# Independent counts for one brush: the selection itself, and the same
# selection with each brush edge moved EDGE_PIXELS inward (low) and outward
# (high). Mosaic answers a brush from its crossfilter index, which bins the
# brushed axis at pixel resolution, after the brush edge itself was rounded to
# a pixel: up to one pixel each, so two in all. A bin-snapped selection can also
# include or drop a whole bin when an edge sits within that margin of a bin
# boundary (floating point decides which). A Mosaic histogram must lie within
# [low, high]; maps and the Shiny baseline must equal the exact count.
EDGE_PIXELS <- 2
check_counts <- function(con, lo, hi, pixel, predicate = NULL) {
  if (is.null(lo) || is.null(hi)) return(c(exact = NA_real_, low = NA_real_, high = NA_real_))
  template <- interval_template(predicate, lo, hi)
  selection <- function(a, b) sprintf(template, a, b)
  margin <- EDGE_PIXELS * pixel
  q <- DBI::dbGetQuery(con, sprintf(paste(
    "SELECT count(*) FILTER (WHERE %s) AS exact, count(*) FILTER (WHERE %s) AS low,",
    "count(*) FILTER (WHERE %s) AS high FROM points"),
    selection(lo, hi), selection(lo + margin, hi - margin), selection(lo - margin, hi + margin)))
  c(exact = as.numeric(q$exact), low = as.numeric(q$low), high = as.numeric(q$high))
}

# ── Main loop ────────────────────────────────────────────────────────────
raw_path <- file.path(out_dir, "linked_selection_raw.csv")
header <- FALSE
work <- tempfile("linked_selection_")
dir.create(work)
for (n in all_n) for (rep_id in seq_len(replicates)) {
  active <- workflows[caps[workflows] >= n]
  if (!length(active)) next
  db <- file.path(work, sprintf("points_%d_%d.duckdb", n, rep_id))
  make_db(n, 2000L + rep_id + as.integer(n %% 1e6), db)
  ro <- open_ro(db)
  range <- DBI::dbGetQuery(ro, "SELECT min(x) AS x0, max(x) AS x1 FROM points")
  shift <- (rep_id - 1L) %% length(active)
  ordered <- if (shift == 0L) active else c(active[(shift + 1L):length(active)], active[seq_len(shift)])
  for (order in seq_along(ordered)) {
    workflow <- ordered[[order]]
    dir <- file.path(work, sprintf("%s_%d_%d", workflow, n, rep_id))
    dir.create(dir)
    cat(sprintf("n=%s rep=%d %-15s", format(n, big.mark = ","), rep_id, workflow))
    clock_before <- tryCatch(system2("python3", shQuote(file.path(lib_dir, "clock_pair.py")), stdout = TRUE), error = function(e) NULL)
    res <- tryCatch(measure(workflow, n, db, dir), error = function(e) list(success = FALSE, error = conditionMessage(e), brushes = list()))
    pixel <- (range$x1 - range$x0) / max(1, (res$brush_px$x1 %||% plot_px[["width"]]) - (res$brush_px$x0 %||% 0))
    rows <- list()
    for (b in res$brushes) {
      counts <- tryCatch(check_counts(ro, b$lo, b$hi, pixel, b$predicate),
                         error = function(e) c(exact = NA_real_, low = NA_real_, high = NA_real_))
      for (endpoint in c("hist", "map")) {
        latency <- b[[paste0(endpoint, "_ms")]]
        if (endpoint == "map" && workflow %in% c("rmosaic_wasm", "rmosaic_native")) next
        observed <- if (endpoint == "hist") b$hist_total else b$map_selected
        # Exact for maps and for the Shiny baseline; a Mosaic histogram within
        # the counts of the selection with its edges moved two pixels.
        bounded <- endpoint == "hist" && workflow != "shiny_ggplot"
        low <- if (bounded) counts[["low"]] else counts[["exact"]]
        high <- if (bounded) counts[["high"]] else counts[["exact"]]
        count_ok <- !is.null(observed) && !is.na(low) && !is.na(high) &&
          as.numeric(observed) >= low && as.numeric(observed) <= high
        err <- b$error %||% if (is.null(latency)) "endpoint not observed" else if (!count_ok) "count mismatch" else NA_character_
        rows[[length(rows) + 1L]] <- tibble::tibble(
          workflow = workflow, n_points = n, replicate = rep_id, workflow_order = order, brush = b$index,
          first_brush = b$index == 1L, endpoint = endpoint,
          latency_ms = as.numeric(latency %||% NA_real_), observed = as.numeric(observed %||% NA_real_),
          expected = counts[["exact"]], expected_low = low, expected_high = high, lo = as.numeric(b$lo %||% NA_real_),
          hi = as.numeric(b$hi %||% NA_real_), predicate = as.character(b$predicate %||% NA_character_),
          updates = as.integer(b$updates %||% NA_integer_),
          ready_s = as.numeric(res$ready_s %||% NA_real_),
          webgl_renderer = as.character(res$webgl$webgl_renderer %||% NA_character_),
          load_mode = as.character(res$load_mode %||% NA_character_),
          ok = isTRUE(res$success) && is.na(err), error = if (is.na(err) && !isTRUE(res$success))
            paste(c(res$error, unlist(res$console_errors), unlist(res$missing_assets)), collapse = " | ") else err)
      }
    }
    if (!length(rows)) {
      rows[[1L]] <- tibble::tibble(workflow = workflow, n_points = n, replicate = rep_id, workflow_order = order,
        brush = NA_integer_, first_brush = NA, endpoint = NA_character_, latency_ms = NA_real_, observed = NA_real_,
        expected = NA_real_, expected_low = NA_real_, expected_high = NA_real_, lo = NA_real_, hi = NA_real_,
        predicate = NA_character_,
        updates = NA_integer_,
        ready_s = as.numeric(res$ready_s %||% NA_real_), webgl_renderer = NA_character_, load_mode = NA_character_,
        ok = FALSE, error = paste(c(res$error %||% "no brush measured", unlist(res$console_errors)), collapse = " | "))
    }
    block <- dplyr::bind_rows(rows)
    if (length(clock_before)) {
      slept <- tryCatch({
        a <- as.numeric(strsplit(clock_before, " ")[[1]]); b2 <- as.numeric(strsplit(system2("python3", shQuote(file.path(lib_dir, "clock_pair.py")), stdout = TRUE), " ")[[1]])
        (b2[[1]] - a[[1]]) - (b2[[2]] - a[[2]])
      }, error = function(e) NA_real_)
      block$sleep_seconds <- round(slept, 1)
      if (isTRUE(slept > 5)) { block$ok <- FALSE; block$error <- sprintf("system slept %.0f s inside the measurement", slept) }
    }
    readr::write_csv(block, raw_path, append = header, col_names = !header)
    header <- TRUE
    steady <- block$latency_ms[block$ok & !block$first_brush & block$endpoint == "hist"]
    cat(sprintf("  ok %d/%d  hist median %s ms\n", sum(block$ok), nrow(block),
                if (length(steady)) format(round(stats::median(steady))) else "-"))
    unlink(dir, recursive = TRUE)
  }
  DBI::dbDisconnect(ro, shutdown = TRUE)
  unlink(c(db, paste0(db, ".wal")))
}

raw <- readr::read_csv(raw_path, show_col_types = FALSE)
summary_df <- raw %>%
  filter(!is.na(endpoint)) %>%
  group_by(workflow, n_points, endpoint) %>%
  summarise(planned = n(), ok = sum(ok),
            first_median_ms = stats::median(latency_ms[ok & first_brush]),
            steady_median_ms = stats::median(latency_ms[ok & !first_brush]),
            steady_q1_ms = stats::quantile(latency_ms[ok & !first_brush], 0.25, names = FALSE, na.rm = TRUE),
            steady_q3_ms = stats::quantile(latency_ms[ok & !first_brush], 0.75, names = FALSE, na.rm = TRUE),
            .groups = "drop")
readr::write_csv(summary_df, file.path(out_dir, "linked_selection_summary.csv"))
print(summary_df, n = 100)

write_run_manifest(out_dir, run_status, "benchmark_linked_selection.R", extra = list(
  n_points = all_n, replicates = replicates, brushes = brushes,
  workflows = workflows, workflow_caps = paste0(names(caps), ":", caps),
  brush_starts = "0.10,0.45,0.20,0.55,0.05,0.40,0.70,0.15,0.50,0.25,0.60,0.30",
  brush_width = 0.25, hover_ms = 200, drag_steps = 5, quiet_ms = quiet_ms,
  brush_timeout_ms = brush_timeout, plot_px = paste(plot_px, collapse = "x"),
  map_px = paste(map_px, collapse = "x"), duckdb_memory_limit = duckdb_memory_limit,
  data_source = "points(id, x, y), x and y standard normal, one DuckDB file per size/replicate",
  endpoint = "first frame showing the final linked state after the last pointer move of the drag",
  count_check = paste("DuckDB count of the page's selection predicate (Mosaic) or x BETWEEN lo AND hi (Shiny);",
                      "Mosaic histograms between the counts with each brush edge moved two pixels inward and outward; maps exact")))
