#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(DBI)
  library(duckdb)
  library(dplyr)
  library(tidyr)
  library(nanoarrow)
  library(base64enc)
  library(readr)
  library(tibble)
  library(arrow)
  library(wk)
  library(sf)
  library(htmlwidgets)
  library(jsonlite)
  library(adbcdrivermanager)
})

if (!requireNamespace("rDeckgl", quietly = TRUE)) {
  stop("Package 'rDeckgl' is required. Install it before running this script.")
}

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
source(file.path(lib_dir, "query_counter.R"))

args <- commandArgs(trailingOnly = TRUE)
parse_arg <- function(flag, default) {
  key <- paste0("--", flag, "=")
  hit <- args[startsWith(args, key)]
  if (length(hit) == 0L) {
    return(default)
  }
  sub(key, "", hit[[1]], fixed = TRUE)
}

replicates <- as.integer(parse_arg("replicates", "20"))
bootstrap_iters <- as.integer(parse_arg("bootstrap", "2000"))
out_dir <- parse_arg("out", "benchmarks/geometry_geoarrow/outputs")
seed <- as.integer(parse_arg("seed", "42"))
n_polygons <- as.integer(strsplit(parse_arg("n", "500,2000,5000,10000,20000,30000,50000"), ",", fixed = TRUE)[[1]])
vertices <- as.integer(parse_arg("vertices", "32"))
browser_first_frame <- tolower(parse_arg("browser-first-frame", "false")) %in% c("1", "true", "yes", "y")
browser_timeout_ms <- as.integer(parse_arg("browser-timeout-ms", "60000"))
browser_viewport_width <- as.integer(parse_arg("browser-width", "1280"))
browser_viewport_height <- as.integer(parse_arg("browser-height", "800"))
run_status <- parse_arg("status", "pilot")

if (any(!is.finite(n_polygons)) || any(n_polygons <= 0)) {
  stop("Invalid --n argument. Use comma-separated positive integers.")
}
if (!is.finite(vertices) || vertices < 4L) {
  stop("--vertices must be >= 4.")
}
if (replicates < 3L) {
  stop("Use at least 3 replicates for CI estimation.")
}
if (bootstrap_iters < 200L) {
  stop("Use at least 200 bootstrap iterations.")
}
if (!is.finite(browser_timeout_ms) || browser_timeout_ms < 1000L) {
  stop("--browser-timeout-ms must be >= 1000.")
}
if (!is.finite(browser_viewport_width) || browser_viewport_width < 200L) {
  stop("--browser-width must be >= 200.")
}
if (!is.finite(browser_viewport_height) || browser_viewport_height < 200L) {
  stop("--browser-height must be >= 200.")
}

dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

cmd_args_full <- commandArgs(trailingOnly = FALSE)
file_arg <- cmd_args_full[startsWith(cmd_args_full, "--file=")]
script_dir <- if (length(file_arg) > 0L) {
  dirname(normalizePath(sub("^--file=", "", file_arg[[1]], perl = TRUE)))
} else {
  normalizePath(file.path(getwd(), "benchmarks/geometry_geoarrow"))
}
playwright_script <- file.path(script_dir, "measure_first_frame_playwright.mjs")

measure_ms <- function(expr) {
  start <- proc.time()[["elapsed"]]
  value <- expr()
  elapsed_ms <- (proc.time()[["elapsed"]] - start) * 1000
  list(value = value, elapsed_ms = as.numeric(elapsed_ms))
}

current_heap_mb <- function() {
  # gc() can segfault while DuckDB/Arrow external pointers are live, so read the
  # process RSS from the OS instead of R's own accounting. This also counts the
  # Arrow and DuckDB allocations, which is what the geometry paths are made of.
  rss_kb <- tryCatch(
    suppressWarnings(as.numeric(system2(
      "ps", c("-o", "rss=", "-p", Sys.getpid()), stdout = TRUE, stderr = FALSE
    ))),
    error = function(e) NA_real_
  )
  if (length(rss_kb) != 1L || !is.finite(rss_kb)) NA_real_ else rss_kb / 1024
}

# The geometry rows this approach materialized in R. payload_rows used to be the
# source COUNT(*) for every approach, which made it a restatement of n_polygons
# (POLY-07). decode_wkb_list() returns the number of geometries it decoded, so the
# decode phase already carries the count; the GeoArrow paths decode browser-side
# and R has no count to report.
decoded_row_count <- function(decode) {
  if (is.null(decode) || inherits(decode, "error")) return(NA_real_)
  value <- decode$value
  if (!is.numeric(value) || length(value) != 1L) return(NA_real_)
  as.numeric(value)
}

memory_tracker_start <- function() {
  start_mb <- current_heap_mb()
  list(start_mb = start_mb, samples_mb = c(start_mb))
}

memory_tracker_sample <- function(tracker) {
  tracker$samples_mb <- c(tracker$samples_mb, current_heap_mb())
  tracker
}

memory_tracker_summarize <- function(tracker) {
  samples <- tracker$samples_mb[is.finite(tracker$samples_mb)]
  start_mb <- tracker$start_mb
  peak_mb <- if (length(samples) > 0L) max(samples) else NA_real_
  end_mb <- if (length(samples) > 0L) tail(samples, 1L) else NA_real_
  list(
    mem_start_mb = start_mb,
    mem_peak_mb = peak_mb,
    mem_end_mb = end_mb,
    mem_peak_delta_mb = if (is.finite(start_mb) && is.finite(peak_mb)) peak_mb - start_mb else NA_real_,
    mem_end_delta_mb = if (is.finite(start_mb) && is.finite(end_mb)) end_mb - start_mb else NA_real_
  )
}

bootstrap_ci <- function(x, conf = 0.95, B = 2000L) {
  x <- x[is.finite(x)]
  if (length(x) < 2L) {
    return(c(lower = NA_real_, upper = NA_real_))
  }
  probs <- c((1 - conf) / 2, 1 - (1 - conf) / 2)
  vals <- replicate(B, mean(sample(x, length(x), replace = TRUE)))
  qs <- stats::quantile(vals, probs = probs, na.rm = TRUE, names = FALSE)
  c(lower = as.numeric(qs[1]), upper = as.numeric(qs[2]))
}

safe_mean <- function(x) {
  x <- x[is.finite(x)]
  if (length(x) == 0L) {
    return(NA_real_)
  }
  mean(x)
}

safe_sd <- function(x) {
  x <- x[is.finite(x)]
  if (length(x) < 2L) {
    return(NA_real_)
  }
  stats::sd(x)
}

ci95_mean <- function(mean_val, sd_val, n_val, upper = TRUE) {
  if (!is.finite(mean_val) || !is.finite(sd_val) || !is.finite(n_val) || n_val <= 1L) {
    return(NA_real_)
  }
  delta <- stats::qt(0.975, df = n_val - 1L) * (sd_val / sqrt(n_val))
  if (upper) mean_val + delta else mean_val - delta
}

make_polygon_wkt <- function(cx, cy, r, vertices) {
  ang <- seq(0, 2 * pi, length.out = vertices + 1)
  xs <- cx + r * cos(ang)
  ys <- cy + r * sin(ang)
  coords <- paste0(sprintf("%.6f %.6f", xs, ys), collapse = ",")
  sprintf("POLYGON((%s))", coords)
}

make_deckgl_query_spec <- function(query) {
  list(
    initialViewState = list(target = list(0, 0, 0), zoom = 0),
    views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
    layers = list(
      list(
        "@@type" = "GeoArrowPolygonLayer",
        id = "geom-polygons",
        data = list(type = "duckdb", query = query, format = "geoarrow"),
        geometryColumn = "geometry",
        filled = TRUE,
        stroked = TRUE,
        getFillColor = list(80, 170, 240, 150),
        getLineColor = list(24, 64, 128, 220),
        lineWidthMinPixels = 1,
        pickable = TRUE,
        autoHighlight = TRUE,
        parameters = list(depthTest = FALSE)
      )
    )
  )
}

make_deckgl_embedded_spec <- function(payload_name, payload_b64) {
  payload <- stats::setNames(list(payload_b64), payload_name)
  list(
    initialViewState = list(target = list(0, 0, 0), zoom = 0),
    views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
    layers = list(
      list(
        "@@type" = "GeoArrowPolygonLayer",
        id = "geom-polygons",
        data = payload,
        geometryColumn = "geometry",
        filled = TRUE,
        stroked = TRUE,
        getFillColor = list(80, 170, 240, 150),
        getLineColor = list(24, 64, 128, 220),
        lineWidthMinPixels = 1,
        pickable = TRUE,
        autoHighlight = TRUE,
        parameters = list(depthTest = FALSE)
      )
    )
  )
}

build_dataset <- function(con, n, vertices, seed) {
  set.seed(seed + n + vertices)

  side <- ceiling(sqrt(n))
  idx <- seq_len(n)
  cx <- (idx - 1L) %% side
  cy <- (idx - 1L) %/% side

  jitter_x <- stats::runif(n, min = -0.15, max = 0.15)
  jitter_y <- stats::runif(n, min = -0.15, max = 0.15)
  radii <- stats::runif(n, min = 0.25, max = 0.45)

  wkt <- vapply(
    idx,
    function(i) {
      make_polygon_wkt(
        cx = cx[[i]] + jitter_x[[i]],
        cy = cy[[i]] + jitter_y[[i]],
        r = radii[[i]],
        vertices = vertices
      )
    },
    character(1)
  )

  poly_wkt <- tibble(poly_id = sprintf("p%07d", idx), wkt = wkt)
  DBI::dbWriteTable(con, "poly_wkt", poly_wkt, overwrite = TRUE)
  DBI::dbExecute(
    con,
    "CREATE OR REPLACE TABLE polygons AS
       SELECT poly_id, ST_GeomFromText(wkt) AS geom
       FROM poly_wkt"
  )
  DBI::dbExecute(con, "DROP TABLE IF EXISTS poly_wkt")
  # Flush to disk so ADBC connection can see the data
  DBI::dbExecute(con, "CHECKPOINT")
}

value_byte_length <- function(value) {
  if (is.null(value) || length(value) == 0L) {
    return(0)
  }
  if (is.list(value) && length(value) == 1L) {
    value <- value[[1]]
  }
  if (inherits(value, "blob")) {
    value <- unclass(value)
    if (is.list(value) && length(value) == 1L) {
      value <- value[[1]]
    }
  }
  if (is.raw(value)) {
    return(length(value))
  }
  if (is.numeric(value)) {
    ints <- suppressWarnings(as.integer(value))
    if (all(!is.na(ints)) && all(ints >= 0L & ints <= 255L)) {
      return(length(ints))
    }
  }
  if (is.character(value) && length(value) == 1L) {
    candidate <- trimws(value)
    candidate <- sub("^\\\\x", "", candidate, perl = TRUE)
    if (nzchar(candidate) && grepl("^[0-9A-Fa-f]+$", candidate)) {
      return(nchar(candidate) / 2)
    }
  }
  0
}

coerce_raw <- function(value) {
  if (is.null(value) || length(value) == 0L) {
    return(raw(0))
  }
  if (is.list(value) && length(value) == 1L) {
    value <- value[[1]]
  }
  if (inherits(value, "blob")) {
    value <- unclass(value)
    if (is.list(value) && length(value) == 1L) {
      value <- value[[1]]
    }
  }
  if (is.raw(value)) {
    return(value)
  }
  if (is.numeric(value)) {
    ints <- suppressWarnings(as.integer(value))
    if (all(!is.na(ints)) && all(ints >= 0L & ints <= 255L)) {
      return(as.raw(ints))
    }
  }
  if (is.character(value) && length(value) == 1L) {
    candidate <- trimws(value)
    candidate <- sub("^\\\\x", "", candidate, perl = TRUE)
    if (nzchar(candidate) && grepl("^[0-9A-Fa-f]+$", candidate)) {
      bytes <- substring(candidate, seq(1, nchar(candidate), 2), seq(2, nchar(candidate), 2))
      return(as.raw(strtoi(bytes, base = 16L)))
    }
  }
  raw(0)
}

is_wkb_raw <- function(x) {
  if (!is.raw(x) || length(x) < 5L) {
    return(FALSE)
  }
  x[[1]] %in% as.raw(c(0x00, 0x01))
}

read_u32_le <- function(raw_bytes, offset0) {
  offset1 <- offset0 + 1L
  if (offset1 + 3L > length(raw_bytes)) {
    stop("u32 out of bounds")
  }
  vals <- as.integer(raw_bytes[offset1 + 0:3])
  vals[1] + bitwShiftL(vals[2], 8) + bitwShiftL(vals[3], 16) + bitwShiftL(vals[4], 24)
}

read_f64_le <- function(raw_bytes, offset0) {
  offset1 <- offset0 + 1L
  if (offset1 + 7L > length(raw_bytes)) {
    stop("f64 out of bounds")
  }
  readBin(raw_bytes[offset1:(offset1 + 7L)], what = "double", n = 1L, size = 8L, endian = "little")
}

decode_duckdb_native_blob <- function(raw_bytes) {
  n <- length(raw_bytes)
  if (n < 8L || (n %% 8L) != 0L) {
    return(0L)
  }
  type_byte <- as.integer(raw_bytes[[1]])
  flags <- as.integer(raw_bytes[[2]])
  if (bitwAnd(flags, 0xC0) != 0L || bitwAnd(flags, 0x03) != 0L) {
    return(0L)
  }
  if (type_byte != 2L && type_byte != 5L) {
    return(0L)
  }
  has_bbox <- bitwAnd(flags, 0x04) != 0L
  cursor <- if (has_bbox) 24L else 8L
  if (cursor + 7L > n) {
    return(0L)
  }

  parse_body <- function(cursor, depth) {
    if (depth > 32L || cursor + 7L > n) {
      return(list(cursor = n + 1L, points = 0L, ok = FALSE))
    }
    inner_type <- read_u32_le(raw_bytes, cursor)
    cursor <- cursor + 4L
    if (inner_type == 2L) {
      ring_count <- read_u32_le(raw_bytes, cursor)
      cursor <- cursor + 4L
      if (ring_count <= 0L || ring_count > 100000L) {
        return(list(cursor = n + 1L, points = 0L, ok = FALSE))
      }
      ring_sizes <- integer(ring_count)
      for (i in seq_len(ring_count)) {
        ring_sizes[[i]] <- read_u32_le(raw_bytes, cursor)
        cursor <- cursor + 4L
      }
      if ((ring_count %% 2L) == 1L) {
        cursor <- cursor + 4L
      }
      points <- 0L
      for (sz in ring_sizes) {
        if (sz < 3L || sz > 200000L) {
          return(list(cursor = n + 1L, points = 0L, ok = FALSE))
        }
        need <- sz * 16L
        if (cursor + need > n) {
          return(list(cursor = n + 1L, points = 0L, ok = FALSE))
        }
        # parse full coordinate block in one vectorized call for realistic throughput
        coords <- readBin(
          raw_bytes[(cursor + 1L):(cursor + need)],
          what = "double",
          n = sz * 2L,
          size = 8L,
          endian = "little"
        )
        if (length(coords) != sz * 2L || any(!is.finite(coords))) {
          return(list(cursor = n + 1L, points = 0L, ok = FALSE))
        }
        cursor <- cursor + need
        points <- points + sz
      }
      return(list(cursor = cursor, points = points, ok = TRUE))
    }
    if (inner_type == 5L) {
      part_count <- read_u32_le(raw_bytes, cursor)
      cursor <- cursor + 4L
      if (part_count <= 0L || part_count > 10000L) {
        return(list(cursor = n + 1L, points = 0L, ok = FALSE))
      }
      total <- 0L
      for (i in seq_len(part_count)) {
        child <- parse_body(cursor, depth + 1L)
        if (!child$ok) {
          return(child)
        }
        cursor <- child$cursor
        total <- total + child$points
      }
      return(list(cursor = cursor, points = total, ok = TRUE))
    }
    list(cursor = n + 1L, points = 0L, ok = FALSE)
  }

  out <- parse_body(cursor, 0L)
  if (!out$ok || out$cursor != n) {
    return(0L)
  }
  out$points
}

decode_wkb_list <- function(raw_list) {
  wkb <- lapply(raw_list, coerce_raw)
  wkb <- Filter(function(x) length(x) > 0L, wkb)
  if (length(wkb) == 0L) {
    return(0L)
  }
  suppressWarnings(sf::st_as_sfc(wkb, EWKB = TRUE))
  length(wkb)
}

decode_mixed_geometry <- function(values) {
  raws <- lapply(values, coerce_raw)
  raws <- Filter(function(x) length(x) > 0L, raws)
  if (length(raws) == 0L) {
    return(0L)
  }
  wkb_flags <- vapply(raws, is_wkb_raw, logical(1))
  n_wkb <- sum(wkb_flags)
  n_native <- length(raws) - n_wkb
  if (n_wkb > 0L) {
    decode_wkb_list(raws[wkb_flags])
  }
  if (n_native > 0L) {
    invisible(vapply(raws[!wkb_flags], decode_duckdb_native_blob, integer(1)))
  }
  length(raws)
}

fetch_with_phases <- function(con, query) {
  send <- measure_ms(function() DBI::dbSendQuery(con, query))
  res <- send$value
  on.exit(try(DBI::dbClearResult(res), silent = TRUE), add = TRUE)
  fetch <- measure_ms(function() DBI::dbFetch(res))
  list(query_ms = send$elapsed_ms, transport_ms = fetch$elapsed_ms, data = fetch$value)
}

measure_browser_first_frame <- function(widget, timeout_ms, viewport_width, viewport_height, expected_rows = n_rows_geom) {
  disabled <- list(
    ms = NA_real_,
    ok = FALSE,
    detection = "disabled",
    error = NA_character_
  )
  if (!browser_first_frame) {
    return(disabled)
  }
  node_bin <- Sys.which("node")
  if (!nzchar(node_bin)) {
    return(list(
      ms = NA_real_,
      ok = FALSE,
      detection = NA_character_,
      error = "Node.js not found"
    ))
  }
  if (!file.exists(playwright_script)) {
    return(list(
      ms = NA_real_,
      ok = FALSE,
      detection = NA_character_,
      error = paste("Missing Playwright script:", playwright_script)
    ))
  }
  tmp_dir <- tempfile("deckgl_ff_")
  dir.create(tmp_dir, recursive = TRUE, showWarnings = FALSE)
  html_path <- file.path(tmp_dir, "widget.html")
  on.exit(unlink(tmp_dir, recursive = TRUE, force = TRUE), add = TRUE)

  save_ok <- tryCatch({
    htmlwidgets::saveWidget(widget, file = html_path, selfcontained = FALSE)
    TRUE
  }, error = function(e) {
    attr(FALSE, "error") <- conditionMessage(e)
    FALSE
  })

  if (!isTRUE(save_ok)) {
    return(list(
      ms = NA_real_,
      ok = FALSE,
      detection = NA_character_,
      error = paste("saveWidget failed:", attr(save_ok, "error"))
    ))
  }

  cmd <- c(
    shQuote(playwright_script),
    "--html", shQuote(html_path),
    "--expected-rows", as.character(expected_rows),
    "--timeout-ms", as.character(timeout_ms),
    "--width", as.character(viewport_width),
    "--height", as.character(viewport_height)
  )
  out <- tryCatch(
    system2(node_bin, cmd, stdout = TRUE, stderr = TRUE),
    error = function(e) {
      structure(character(), status = 1L, errmsg = conditionMessage(e))
    }
  )
  lines <- out[nzchar(out)]
  json_line <- if (length(lines) > 0L) tail(lines, 1L) else ""
  payload <- tryCatch(jsonlite::fromJSON(json_line), error = function(e) NULL)
  if (is.null(payload)) {
    err_msg <- attr(out, "errmsg")
    if (is.null(err_msg) || !nzchar(err_msg)) {
      err_msg <- paste(lines, collapse = "\n")
      if (!nzchar(err_msg)) {
        err_msg <- "Playwright timing returned no parsable JSON"
      }
    }
    return(list(
      ms = NA_real_,
      ok = FALSE,
      detection = NA_character_,
      error = err_msg
    ))
  }
  err_msg <- if (isTRUE(payload$ok)) {
    NA_character_
  } else {
    base_err <- as.character(payload$error %||% "Unknown Playwright error")
    console_msgs <- payload$console_errors %||% character()
    console_first <- console_msgs[!grepl("status of 404", console_msgs, ignore.case = TRUE)]
    if (length(console_first) == 0L) {
      console_first <- console_msgs
    }
    if (length(console_first) > 0L && nzchar(console_first[[1]])) {
      paste0(base_err, " | console: ", substr(console_first[[1]], 1L, 240L))
    } else {
      base_err
    }
  }

  list(
    ms = if (isTRUE(payload$ok) && is.finite(payload$first_frame_ms)) as.numeric(payload$first_frame_ms) else NA_real_,
    ok = isTRUE(payload$ok),
    detection = if (!is.null(payload$detection)) as.character(payload$detection) else NA_character_,
    error = err_msg
  )
}

`%||%` <- function(lhs, rhs) {
  if (is.null(lhs) || length(lhs) == 0L || all(is.na(lhs))) rhs else lhs
}

db_path <- tempfile(fileext = ".duckdb")
con <- DBI::dbConnect(duckdb::duckdb(), dbdir = db_path)
on.exit({
  try(DBI::dbDisconnect(con, shutdown = TRUE), silent = TRUE)
  unlink(db_path, force = TRUE)
}, add = TRUE)

ok_spatial <- tryCatch({
  DBI::dbExecute(con, "LOAD spatial")
  TRUE
}, error = function(e) FALSE)
if (!ok_spatial) {
  ok_spatial <- tryCatch({
    DBI::dbExecute(con, "INSTALL spatial")
    DBI::dbExecute(con, "LOAD spatial")
    TRUE
  }, error = function(e) FALSE)
}
if (!ok_spatial) {
  stop("DuckDB spatial extension could not be loaded.")
}

# ADBC connection will be opened per-n after build_dataset to see the data.
# DuckDB 1.5+ natively exports GEOMETRY as geoarrow.wkb via ADBC/Arrow.

# Helper: execute SQL query via ADBC and return Arrow IPC stream as raw bytes
adbc_query_to_ipc_bytes <- function(adbc_con, sql) {
  stmt <- adbcdrivermanager::adbc_statement_init(adbc_con)
  adbcdrivermanager::adbc_statement_set_sql_query(stmt, sql)
  stream <- nanoarrow::nanoarrow_allocate_array_stream()
  adbcdrivermanager::adbc_statement_execute_query(stmt, stream)
  tf <- tempfile(fileext = ".arrows")
  nanoarrow::write_nanoarrow(stream, tf, format = "stream")
  adbcdrivermanager::adbc_statement_release(stmt)
  raw_bytes <- readBin(tf, "raw", file.info(tf)$size)
  unlink(tf)
  raw_bytes
}

cat("Geometry 4-path breakdown benchmark\n")
cat("n_polygons:", paste(n_polygons, collapse = ", "), "\n")
cat("vertices:", vertices, "\n")
cat("replicates:", replicates, "\n")
cat("browser_first_frame:", browser_first_frame, "\n")

all_rows <- list()
query_counter_start()
on.exit(query_counter_stop(), add = TRUE)
row_idx <- 0L

for (n in n_polygons) {
  cat("Preparing synthetic polygon dataset for n=", n, " ...\n", sep = "")
  build_dataset(con, n = n, vertices = vertices, seed = seed)
  n_rows_geom <- DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM polygons WHERE geom IS NOT NULL")$n[[1]]

  # Open fresh ADBC connection after build_dataset so it sees the data
  adbc_drv <- duckdb::duckdb_adbc()
  adbc_db <- adbcdrivermanager::adbc_database_init(adbc_drv, path = db_path)
  adbc_con <- adbcdrivermanager::adbc_connection_init(adbc_db)
  # ADBC may use a different extension directory than the DBI connection (~/.duckdb vs R package path).
  # INSTALL ensures spatial exists where this connection resolves extensions.
  adbc_stmt_install <- adbcdrivermanager::adbc_statement_init(adbc_con)
  adbcdrivermanager::adbc_statement_set_sql_query(adbc_stmt_install, "INSTALL spatial")
  tryCatch(
    adbcdrivermanager::adbc_statement_execute_query(adbc_stmt_install),
    error = function(e) invisible(NULL)
  )
  adbcdrivermanager::adbc_statement_release(adbc_stmt_install)
  adbc_stmt <- adbcdrivermanager::adbc_statement_init(adbc_con)
  adbcdrivermanager::adbc_statement_set_sql_query(adbc_stmt, "LOAD spatial")
  adbcdrivermanager::adbc_statement_execute_query(adbc_stmt)
  adbcdrivermanager::adbc_statement_release(adbc_stmt)

  # NEW-10: one discarded pass per n, mirroring POINT-05 in benchmark_figures.R.
  # Without it replicate 1 is measured cold and was a Tukey high outlier in 9 of
  # 56 conditions on 2026-09-05. rep_id 0 runs the full body and is not recorded.
  for (rep_id in seq_len(replicates + 1L) - 1L) {
    q_direct <- "SELECT CAST(poly_id AS VARCHAR) AS poly_id, geom::BLOB AS geometry FROM polygons WHERE geom IS NOT NULL"
    q_wkb <- "SELECT CAST(poly_id AS VARCHAR) AS poly_id, ST_AsWKB(geom) AS geometry FROM polygons WHERE geom IS NOT NULL"

    # (1) Direct query + custom decoder
    one_mem <- memory_tracker_start()
    one_wall0 <- proc.time()[["elapsed"]]
    query_counter_reset()
    one_fetch <- fetch_with_phases(con, q_direct)
    one_mem <- memory_tracker_sample(one_mem)
    # POLY-04: the spec below carries the SQL string, not these rows, so deck.gl
    # refetches and decodes for itself. An R-side decode here reached nothing.
    one_decode <- list(value = NULL, elapsed_ms = 0)
    one_mem <- memory_tracker_sample(one_mem)
    one_spec <- measure_ms(function() make_deckgl_query_spec(q_direct))
    one_render <- tryCatch(
      measure_ms(function() rDeckgl::deckgl(spec = one_spec$value, con = con)),
      error = function(e) e
    )
    one_mem <- memory_tracker_sample(one_mem)
    # Close the measured span before the browser step: total_ms covers the
    # R-side phases only, so the comparison has to cover the same work (POLY-05).
    one_wall_ms <- (proc.time()[["elapsed"]] - one_wall0) * 1000
    one_queries <- query_counter_value()
    one_browser <- if (!inherits(one_render, "error")) {
      measure_browser_first_frame(one_render$value, browser_timeout_ms, browser_viewport_width, browser_viewport_height)
    } else {
      list(ms = NA_real_, ok = FALSE, detection = NA_character_, error = NA_character_)
    }
    one_mem <- memory_tracker_sample(one_mem)
    one_mem_stats <- memory_tracker_summarize(one_mem)
    one_payload_bytes <- sum(vapply(one_fetch$data$geometry, value_byte_length, numeric(1)))

    # (2) ST_AsWKB + deckgl
    two_mem <- memory_tracker_start()
    two_wall0 <- proc.time()[["elapsed"]]
    query_counter_reset()
    two_fetch <- fetch_with_phases(con, q_wkb)
    two_mem <- memory_tracker_sample(two_mem)
    two_decode <- list(value = NULL, elapsed_ms = 0)
    two_mem <- memory_tracker_sample(two_mem)
    two_spec <- measure_ms(function() make_deckgl_query_spec(q_wkb))
    two_render <- tryCatch(
      measure_ms(function() rDeckgl::deckgl(spec = two_spec$value, con = con)),
      error = function(e) e
    )
    two_mem <- memory_tracker_sample(two_mem)
    # Close the measured span before the browser step: total_ms covers the
    # R-side phases only, so the comparison has to cover the same work (POLY-05).
    two_wall_ms <- (proc.time()[["elapsed"]] - two_wall0) * 1000
    two_queries <- query_counter_value()
    two_browser <- if (!inherits(two_render, "error")) {
      measure_browser_first_frame(two_render$value, browser_timeout_ms, browser_viewport_width, browser_viewport_height)
    } else {
      list(ms = NA_real_, ok = FALSE, detection = NA_character_, error = NA_character_)
    }
    two_mem <- memory_tracker_sample(two_mem)
    two_mem_stats <- memory_tracker_summarize(two_mem)
    two_payload_bytes <- sum(vapply(two_fetch$data$geometry, value_byte_length, numeric(1)))

    # (3) Arrow file + GeoArrow layer
    three_mem <- memory_tracker_start()
    three_wall0 <- proc.time()[["elapsed"]]
    query_counter_reset()
    arrow_file <- file.path(tempdir(), sprintf("geom4_break_%d_%d.arrow", n, rep_id))
    if (file.exists(arrow_file)) unlink(arrow_file, force = TRUE)

    three_export <- tryCatch(
      measure_ms(function() {
        stream <- DBI::dbGetQueryArrow(con, q_wkb)
        nanoarrow::write_nanoarrow(stream, arrow_file)
        unname(file.info(arrow_file)$size)
      }),
      error = function(e) e
    )
    three_mem <- memory_tracker_sample(three_mem)

    three_transport <- if (!inherits(three_export, "error")) {
      measure_ms(function() base64enc::base64encode(arrow_file, linewidth = 0))
    } else {
      NULL
    }
    three_mem <- memory_tracker_sample(three_mem)

    # POLY-04: the layer is fed the base64 payload and decodes in the browser.
    # Reading the file back to decode it in R produced a timing nothing consumed.
    three_decode <- list(value = NULL, elapsed_ms = 0)
    three_mem <- memory_tracker_sample(three_mem)

    three_spec <- if (!is.null(three_transport)) {
      measure_ms(function() make_deckgl_embedded_spec("__arrow", three_transport$value))
    } else {
      NULL
    }

    three_render <- if (!is.null(three_spec)) {
      tryCatch(
        measure_ms(function() rDeckgl::deckgl(spec = three_spec$value)),
        error = function(e) e
      )
    } else {
      NULL
    }
    three_mem <- memory_tracker_sample(three_mem)
    # Close the measured span before the browser step: total_ms covers the
    # R-side phases only, so the comparison has to cover the same work (POLY-05).
    three_wall_ms <- (proc.time()[["elapsed"]] - three_wall0) * 1000
    three_queries <- query_counter_value()
    three_browser <- if (!is.null(three_render) && !inherits(three_render, "error")) {
      measure_browser_first_frame(three_render$value, browser_timeout_ms, browser_viewport_width, browser_viewport_height)
    } else {
      list(ms = NA_real_, ok = FALSE, detection = NA_character_, error = NA_character_)
    }
    three_mem <- memory_tracker_sample(three_mem)
    three_mem_stats <- memory_tracker_summarize(three_mem)

    # (4) GeoParquet file + GeoArrow layer
    four_mem <- memory_tracker_start()
    four_wall0 <- proc.time()[["elapsed"]]
    query_counter_reset()
    parquet_file <- file.path(tempdir(), sprintf("geom4_break_%d_%d.parquet", n, rep_id))
    if (file.exists(parquet_file)) unlink(parquet_file, force = TRUE)
    four_export <- tryCatch(
      measure_ms(function() {
        # parquet-wasm can fail on some DuckDB-produced parquet variants;
        # write via Arrow for compatibility with browser-side parquet-wasm decode.
        parquet_df <- DBI::dbGetQuery(con, q_wkb)
        arrow::write_parquet(parquet_df, parquet_file)
        unname(file.info(parquet_file)$size)
      }),
      error = function(e) e
    )
    four_mem <- memory_tracker_sample(four_mem)

    four_transport <- if (!inherits(four_export, "error")) {
      measure_ms(function() base64enc::base64encode(parquet_file, linewidth = 0))
    } else {
      NULL
    }
    four_mem <- memory_tracker_sample(four_mem)

    four_decode <- list(value = NULL, elapsed_ms = 0)
    four_mem <- memory_tracker_sample(four_mem)

    four_spec <- if (!is.null(four_transport)) {
      measure_ms(function() make_deckgl_embedded_spec("__parquet", four_transport$value))
    } else {
      NULL
    }

    four_render <- if (!is.null(four_spec)) {
      tryCatch(
        measure_ms(function() rDeckgl::deckgl(spec = four_spec$value)),
        error = function(e) e
      )
    } else {
      NULL
    }
    four_mem <- memory_tracker_sample(four_mem)
    # Close the measured span before the browser step: total_ms covers the
    # R-side phases only, so the comparison has to cover the same work (POLY-05).
    four_wall_ms <- (proc.time()[["elapsed"]] - four_wall0) * 1000
    four_queries <- query_counter_value()
    four_browser <- if (!is.null(four_render) && !inherits(four_render, "error")) {
      measure_browser_first_frame(four_render$value, browser_timeout_ms, browser_viewport_width, browser_viewport_height)
    } else {
      list(ms = NA_real_, ok = FALSE, detection = NA_character_, error = NA_character_)
    }
    four_mem <- memory_tracker_sample(four_mem)
    four_mem_stats <- memory_tracker_summarize(four_mem)

    unlink(c(arrow_file, parquet_file), force = TRUE)

    # (5) GeoArrow WKB via ADBC (GEOMETRY column, natively tagged geoarrow.wkb in DuckDB 1.5+)
    q_geom_as_geom <- "SELECT CAST(poly_id AS VARCHAR) AS poly_id, geom AS geometry FROM polygons WHERE geom IS NOT NULL"
    five_mem <- memory_tracker_start()
    five_wall0 <- proc.time()[["elapsed"]]
    query_counter_reset()

    five_export <- tryCatch(
      measure_ms(function() {
        raw_bytes <- adbc_query_to_ipc_bytes(adbc_con, q_geom_as_geom)
        raw_bytes
      }),
      error = function(e) e
    )
    five_mem <- memory_tracker_sample(five_mem)

    five_transport <- if (!inherits(five_export, "error")) {
      measure_ms(function() base64enc::base64encode(five_export$value, linewidth = 0))
    } else {
      NULL
    }
    five_mem <- memory_tracker_sample(five_mem)

    # Decode happens browser-side for GeoArrow paths
    five_decode <- list(value = NULL, elapsed_ms = 0)
    five_mem <- memory_tracker_sample(five_mem)

    five_spec <- if (!is.null(five_transport)) {
      measure_ms(function() {
        spec <- make_deckgl_embedded_spec("__arrow", five_transport$value)
        spec$layers[[1]]$data[["__arrow_format"]] <- "stream"
        spec$layers[[1]]$data[["__geoarrow"]] <- TRUE
        spec
      })
    } else {
      NULL
    }

    five_render <- if (!is.null(five_spec)) {
      tryCatch(
        measure_ms(function() rDeckgl::deckgl(spec = five_spec$value)),
        error = function(e) e
      )
    } else {
      NULL
    }
    five_mem <- memory_tracker_sample(five_mem)
    # Close the measured span before the browser step: total_ms covers the
    # R-side phases only, so the comparison has to cover the same work (POLY-05).
    five_wall_ms <- (proc.time()[["elapsed"]] - five_wall0) * 1000
    five_queries <- query_counter_value()
    five_browser <- if (!is.null(five_render) && !inherits(five_render, "error")) {
      measure_browser_first_frame(five_render$value, browser_timeout_ms, browser_viewport_width, browser_viewport_height)
    } else {
      list(ms = NA_real_, ok = FALSE, detection = NA_character_, error = NA_character_)
    }
    five_mem <- memory_tracker_sample(five_mem)
    five_mem_stats <- memory_tracker_summarize(five_mem)

    # (6) GeoArrow Polygon2D via ADBC (true columnar geoarrow.polygon layout)
    q_polygon2d <- "SELECT CAST(poly_id AS VARCHAR) AS poly_id, geom::POLYGON_2D AS geometry FROM polygons WHERE geom IS NOT NULL"
    six_mem <- memory_tracker_start()
    six_wall0 <- proc.time()[["elapsed"]]
    query_counter_reset()

    six_export <- tryCatch(
      measure_ms(function() {
        raw_bytes <- adbc_query_to_ipc_bytes(adbc_con, q_polygon2d)
        raw_bytes
      }),
      error = function(e) e
    )
    six_mem <- memory_tracker_sample(six_mem)

    six_transport <- if (!inherits(six_export, "error")) {
      measure_ms(function() base64enc::base64encode(six_export$value, linewidth = 0))
    } else {
      NULL
    }
    six_mem <- memory_tracker_sample(six_mem)

    six_decode <- list(value = NULL, elapsed_ms = 0)
    six_mem <- memory_tracker_sample(six_mem)

    six_spec <- if (!is.null(six_transport)) {
      measure_ms(function() {
        spec <- make_deckgl_embedded_spec("__arrow", six_transport$value)
        spec$layers[[1]]$data[["__arrow_format"]] <- "stream"
        spec$layers[[1]]$data[["__geoarrow"]] <- TRUE
        spec
      })
    } else {
      NULL
    }

    six_render <- if (!is.null(six_spec)) {
      tryCatch(
        measure_ms(function() rDeckgl::deckgl(spec = six_spec$value)),
        error = function(e) e
      )
    } else {
      NULL
    }
    six_mem <- memory_tracker_sample(six_mem)
    # Close the measured span before the browser step: total_ms covers the
    # R-side phases only, so the comparison has to cover the same work (POLY-05).
    six_wall_ms <- (proc.time()[["elapsed"]] - six_wall0) * 1000
    six_queries <- query_counter_value()
    six_browser <- if (!is.null(six_render) && !inherits(six_render, "error")) {
      measure_browser_first_frame(six_render$value, browser_timeout_ms, browser_viewport_width, browser_viewport_height)
    } else {
      list(ms = NA_real_, ok = FALSE, detection = NA_character_, error = NA_character_)
    }
    six_mem <- memory_tracker_sample(six_mem)
    six_mem_stats <- memory_tracker_summarize(six_mem)

    # (7) GeoArrow WKB direct — ADBC with ST_AsWKB (plain WKB via Arrow IPC, no geoarrow metadata)
    seven_mem <- memory_tracker_start()
    seven_wall0 <- proc.time()[["elapsed"]]
    query_counter_reset()

    seven_export <- tryCatch(
      measure_ms(function() {
        raw_bytes <- adbc_query_to_ipc_bytes(adbc_con, q_wkb)
        raw_bytes
      }),
      error = function(e) e
    )
    seven_mem <- memory_tracker_sample(seven_mem)

    seven_transport <- if (!inherits(seven_export, "error")) {
      measure_ms(function() base64enc::base64encode(seven_export$value, linewidth = 0))
    } else {
      NULL
    }
    seven_mem <- memory_tracker_sample(seven_mem)

    seven_decode <- list(value = NULL, elapsed_ms = 0)
    seven_mem <- memory_tracker_sample(seven_mem)

    seven_spec <- if (!is.null(seven_transport)) {
      measure_ms(function() {
        spec <- make_deckgl_embedded_spec("__arrow", seven_transport$value)
        spec$layers[[1]]$data[["__arrow_format"]] <- "stream"
        spec$layers[[1]]$data[["__geoarrow"]] <- TRUE
        spec
      })
    } else {
      NULL
    }

    seven_render <- if (!is.null(seven_spec)) {
      tryCatch(
        measure_ms(function() rDeckgl::deckgl(spec = seven_spec$value)),
        error = function(e) e
      )
    } else {
      NULL
    }
    seven_mem <- memory_tracker_sample(seven_mem)
    # Close the measured span before the browser step: total_ms covers the
    # R-side phases only, so the comparison has to cover the same work (POLY-05).
    seven_wall_ms <- (proc.time()[["elapsed"]] - seven_wall0) * 1000
    seven_queries <- query_counter_value()
    seven_browser <- if (!is.null(seven_render) && !inherits(seven_render, "error")) {
      measure_browser_first_frame(seven_render$value, browser_timeout_ms, browser_viewport_width, browser_viewport_height)
    } else {
      list(ms = NA_real_, ok = FALSE, detection = NA_character_, error = NA_character_)
    }
    seven_mem <- memory_tracker_sample(seven_mem)
    seven_mem_stats <- memory_tracker_summarize(seven_mem)

    # Paths 5-7 use in-memory raw bytes from ADBC, no temp files to clean up

    rows <- list(
      tibble(
        approach = "deckgl_query_direct_custom_decoder",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        query_or_export_ms = one_fetch$query_ms,
        transport_ms = one_fetch$transport_ms,
        decode_ms = one_decode$elapsed_ms,
        render_ms = if (inherits(one_render, "error")) NA_real_ else one_render$elapsed_ms,
        browser_first_frame_ms = one_browser$ms,
        browser_first_frame_ok = one_browser$ok,
        browser_first_frame_detection = one_browser$detection,
        mem_start_mb = one_mem_stats$mem_start_mb,
        mem_peak_mb = one_mem_stats$mem_peak_mb,
        mem_end_mb = one_mem_stats$mem_end_mb,
        mem_peak_delta_mb = one_mem_stats$mem_peak_delta_mb,
        mem_end_delta_mb = one_mem_stats$mem_end_delta_mb,
        payload_bytes = as.numeric(one_payload_bytes),
        payload_rows = as.numeric(nrow(one_fetch$data)),
        source_rows = as.numeric(n_rows_geom),
        wall_ms = one_wall_ms,
        query_executions = one_queries,
        decode_runtime = "browser",
        r_phases_feed_render = FALSE,
        ok = !inherits(one_render, "error"),
        error = dplyr::coalesce(
          if (inherits(one_render, "error")) conditionMessage(one_render) else NA_character_,
          if (!isTRUE(one_browser$ok)) one_browser$error else NA_character_
        )
      ),
      tibble(
        approach = "deckgl_query_st_aswkb",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        query_or_export_ms = two_fetch$query_ms,
        transport_ms = two_fetch$transport_ms,
        decode_ms = two_decode$elapsed_ms,
        render_ms = if (inherits(two_render, "error")) NA_real_ else two_render$elapsed_ms,
        browser_first_frame_ms = two_browser$ms,
        browser_first_frame_ok = two_browser$ok,
        browser_first_frame_detection = two_browser$detection,
        mem_start_mb = two_mem_stats$mem_start_mb,
        mem_peak_mb = two_mem_stats$mem_peak_mb,
        mem_end_mb = two_mem_stats$mem_end_mb,
        mem_peak_delta_mb = two_mem_stats$mem_peak_delta_mb,
        mem_end_delta_mb = two_mem_stats$mem_end_delta_mb,
        payload_bytes = as.numeric(two_payload_bytes),
        payload_rows = as.numeric(nrow(two_fetch$data)),
        source_rows = as.numeric(n_rows_geom),
        wall_ms = two_wall_ms,
        query_executions = two_queries,
        decode_runtime = "browser",
        r_phases_feed_render = FALSE,
        ok = !inherits(two_render, "error"),
        error = dplyr::coalesce(
          if (inherits(two_render, "error")) conditionMessage(two_render) else NA_character_,
          if (!isTRUE(two_browser$ok)) two_browser$error else NA_character_
        )
      ),
      tibble(
        approach = "deckgl_arrow_file_geoarrow",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        query_or_export_ms = if (inherits(three_export, "error")) NA_real_ else three_export$elapsed_ms,
        transport_ms = if (is.null(three_transport)) NA_real_ else three_transport$elapsed_ms,
        decode_ms = if (is.null(three_decode)) NA_real_ else three_decode$elapsed_ms,
        render_ms = if (is.null(three_render) || inherits(three_render, "error")) NA_real_ else three_render$elapsed_ms,
        browser_first_frame_ms = three_browser$ms,
        browser_first_frame_ok = three_browser$ok,
        browser_first_frame_detection = three_browser$detection,
        mem_start_mb = three_mem_stats$mem_start_mb,
        mem_peak_mb = three_mem_stats$mem_peak_mb,
        mem_end_mb = three_mem_stats$mem_end_mb,
        mem_peak_delta_mb = three_mem_stats$mem_peak_delta_mb,
        mem_end_delta_mb = three_mem_stats$mem_end_delta_mb,
        payload_bytes = if (inherits(three_export, "error")) NA_real_ else as.numeric(three_export$value),
        payload_rows = NA_real_,
        source_rows = as.numeric(n_rows_geom),
        wall_ms = three_wall_ms,
        query_executions = three_queries,
        decode_runtime = "browser",
        r_phases_feed_render = TRUE,
        ok = !inherits(three_export, "error") && !is.null(three_render) && !inherits(three_render, "error"),
        error = dplyr::coalesce(
          if (inherits(three_export, "error")) conditionMessage(three_export) else NA_character_,
          if (!is.null(three_render) && inherits(three_render, "error")) conditionMessage(three_render) else NA_character_,
          if (!isTRUE(three_browser$ok)) three_browser$error else NA_character_
        )
      ),
      tibble(
        approach = "deckgl_geoparquet_file",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        query_or_export_ms = if (inherits(four_export, "error")) NA_real_ else four_export$elapsed_ms,
        transport_ms = if (is.null(four_transport)) NA_real_ else four_transport$elapsed_ms,
        decode_ms = if (is.null(four_decode)) NA_real_ else four_decode$elapsed_ms,
        render_ms = if (is.null(four_render) || inherits(four_render, "error")) NA_real_ else four_render$elapsed_ms,
        browser_first_frame_ms = four_browser$ms,
        browser_first_frame_ok = four_browser$ok,
        browser_first_frame_detection = four_browser$detection,
        mem_start_mb = four_mem_stats$mem_start_mb,
        mem_peak_mb = four_mem_stats$mem_peak_mb,
        mem_end_mb = four_mem_stats$mem_end_mb,
        mem_peak_delta_mb = four_mem_stats$mem_peak_delta_mb,
        mem_end_delta_mb = four_mem_stats$mem_end_delta_mb,
        payload_bytes = if (inherits(four_export, "error")) NA_real_ else as.numeric(four_export$value),
        payload_rows = NA_real_,
        source_rows = as.numeric(n_rows_geom),
        wall_ms = four_wall_ms,
        query_executions = four_queries,
        decode_runtime = "browser",
        r_phases_feed_render = TRUE,
        ok = !inherits(four_export, "error") && !is.null(four_render) && !inherits(four_render, "error"),
        error = dplyr::coalesce(
          if (inherits(four_export, "error")) conditionMessage(four_export) else NA_character_,
          if (!is.null(four_render) && inherits(four_render, "error")) conditionMessage(four_render) else NA_character_,
          if (!isTRUE(four_browser$ok)) four_browser$error else NA_character_
        )
      ),
      tibble(
        approach = "deckgl_geoarrow_wkb",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        query_or_export_ms = if (inherits(five_export, "error")) NA_real_ else five_export$elapsed_ms,
        transport_ms = if (is.null(five_transport)) NA_real_ else five_transport$elapsed_ms,
        decode_ms = if (is.null(five_decode)) NA_real_ else five_decode$elapsed_ms,
        render_ms = if (is.null(five_render) || inherits(five_render, "error")) NA_real_ else five_render$elapsed_ms,
        browser_first_frame_ms = five_browser$ms,
        browser_first_frame_ok = five_browser$ok,
        browser_first_frame_detection = five_browser$detection,
        mem_start_mb = five_mem_stats$mem_start_mb,
        mem_peak_mb = five_mem_stats$mem_peak_mb,
        mem_end_mb = five_mem_stats$mem_end_mb,
        mem_peak_delta_mb = five_mem_stats$mem_peak_delta_mb,
        mem_end_delta_mb = five_mem_stats$mem_end_delta_mb,
        payload_bytes = if (inherits(five_export, "error")) NA_real_ else as.numeric(length(five_export$value)),
        payload_rows = NA_real_,
        source_rows = as.numeric(n_rows_geom),
        wall_ms = five_wall_ms,
        query_executions = five_queries,
        decode_runtime = "browser",
        r_phases_feed_render = TRUE,
        ok = !inherits(five_export, "error") && !is.null(five_render) && !inherits(five_render, "error"),
        error = dplyr::coalesce(
          if (inherits(five_export, "error")) conditionMessage(five_export) else NA_character_,
          if (!is.null(five_render) && inherits(five_render, "error")) conditionMessage(five_render) else NA_character_,
          if (!isTRUE(five_browser$ok)) five_browser$error else NA_character_
        )
      ),
      tibble(
        approach = "deckgl_geoarrow_polygon2d",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        query_or_export_ms = if (inherits(six_export, "error")) NA_real_ else six_export$elapsed_ms,
        transport_ms = if (is.null(six_transport)) NA_real_ else six_transport$elapsed_ms,
        decode_ms = if (is.null(six_decode)) NA_real_ else six_decode$elapsed_ms,
        render_ms = if (is.null(six_render) || inherits(six_render, "error")) NA_real_ else six_render$elapsed_ms,
        browser_first_frame_ms = six_browser$ms,
        browser_first_frame_ok = six_browser$ok,
        browser_first_frame_detection = six_browser$detection,
        mem_start_mb = six_mem_stats$mem_start_mb,
        mem_peak_mb = six_mem_stats$mem_peak_mb,
        mem_end_mb = six_mem_stats$mem_end_mb,
        mem_peak_delta_mb = six_mem_stats$mem_peak_delta_mb,
        mem_end_delta_mb = six_mem_stats$mem_end_delta_mb,
        payload_bytes = if (inherits(six_export, "error")) NA_real_ else as.numeric(length(six_export$value)),
        payload_rows = NA_real_,
        source_rows = as.numeric(n_rows_geom),
        wall_ms = six_wall_ms,
        query_executions = six_queries,
        decode_runtime = "browser",
        r_phases_feed_render = TRUE,
        ok = !inherits(six_export, "error") && !is.null(six_render) && !inherits(six_render, "error"),
        error = dplyr::coalesce(
          if (inherits(six_export, "error")) conditionMessage(six_export) else NA_character_,
          if (!is.null(six_render) && inherits(six_render, "error")) conditionMessage(six_render) else NA_character_,
          if (!isTRUE(six_browser$ok)) six_browser$error else NA_character_
        )
      ),
      tibble(
        approach = "deckgl_geoarrow_wkb_direct",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        query_or_export_ms = if (inherits(seven_export, "error")) NA_real_ else seven_export$elapsed_ms,
        transport_ms = if (is.null(seven_transport)) NA_real_ else seven_transport$elapsed_ms,
        decode_ms = if (is.null(seven_decode)) NA_real_ else seven_decode$elapsed_ms,
        render_ms = if (is.null(seven_render) || inherits(seven_render, "error")) NA_real_ else seven_render$elapsed_ms,
        browser_first_frame_ms = seven_browser$ms,
        browser_first_frame_ok = seven_browser$ok,
        browser_first_frame_detection = seven_browser$detection,
        mem_start_mb = seven_mem_stats$mem_start_mb,
        mem_peak_mb = seven_mem_stats$mem_peak_mb,
        mem_end_mb = seven_mem_stats$mem_end_mb,
        mem_peak_delta_mb = seven_mem_stats$mem_peak_delta_mb,
        mem_end_delta_mb = seven_mem_stats$mem_end_delta_mb,
        payload_bytes = if (inherits(seven_export, "error")) NA_real_ else as.numeric(length(seven_export$value)),
        payload_rows = NA_real_,
        source_rows = as.numeric(n_rows_geom),
        wall_ms = seven_wall_ms,
        query_executions = seven_queries,
        decode_runtime = "browser",
        r_phases_feed_render = TRUE,
        ok = !inherits(seven_export, "error") && !is.null(seven_render) && !inherits(seven_render, "error"),
        error = dplyr::coalesce(
          if (inherits(seven_export, "error")) conditionMessage(seven_export) else NA_character_,
          if (!is.null(seven_render) && inherits(seven_render, "error")) conditionMessage(seven_render) else NA_character_,
          if (!isTRUE(seven_browser$ok)) seven_browser$error else NA_character_
        )
      )
    )

    if (rep_id > 0L) {
      row_idx <- row_idx + 1L
      all_rows[[row_idx]] <- dplyr::bind_rows(rows)
    }
  }

  # Close ADBC connection for this n iteration
  try(adbcdrivermanager::adbc_connection_release(adbc_con), silent = TRUE)
  try(adbcdrivermanager::adbc_database_release(adbc_db), silent = TRUE)
}

raw <- dplyr::bind_rows(all_rows) %>%
  mutate(
    # Only phases whose output reaches the rendered widget belong in the total.
    # Approaches 1 and 2 hand deck.gl a SQL string and a connection, so their
    # R-side fetch is a probe of the same query the widget runs for itself
    # (POLY-03) and counting both would bill the same data twice.
    total_ms = dplyr::if_else(
      r_phases_feed_render,
      query_or_export_ms + transport_ms + decode_ms + dplyr::coalesce(render_ms, 0),
      render_ms
    ),
    # NA, not total_ms, when the browser frame was never observed: the field named
    # for including the first frame used to equal the field that excludes it (NEW-04).
    total_plus_first_frame_ms = dplyr::if_else(
      is.na(browser_first_frame_ms), NA_real_, total_ms + browser_first_frame_ms
    ),
    # A row carrying an error is not a row the summary may average (NEW-06).
    ok = ok & is.na(error),
    # total_ms sums independently timed component probes; wall_ms is one measured
    # span over the same work, so the two can be compared rather than conflated
    # (POLY-05). They differ by whatever falls between the probes.
    total_is_component_sum = r_phases_feed_render,
    total_wall_delta_ms = wall_ms - total_ms
  )

raw_path <- file.path(out_dir, "geometry4_breakdown_raw.csv")
readr::write_csv(raw, raw_path)

summary_ci <- raw %>%
  filter(ok) %>%
  group_by(approach, n_polygons, vertices) %>%
  summarise(
    n = dplyr::n(),
    query_executions = paste(sort(unique(query_executions)), collapse = "/"),
    mean_wall_ms = mean(wall_ms, na.rm = TRUE),
    mean_total_wall_delta_ms = mean(total_wall_delta_ms, na.rm = TRUE),
    decode_runtime = paste(unique(decode_runtime), collapse = ","),
    r_phases_feed_render = all(r_phases_feed_render),
    mean_query_or_export_ms = mean(query_or_export_ms, na.rm = TRUE),
    mean_transport_ms = mean(transport_ms, na.rm = TRUE),
    mean_decode_ms = mean(decode_ms, na.rm = TRUE),
    mean_render_ms = mean(render_ms, na.rm = TRUE),
    n_browser_first_frame = sum(is.finite(browser_first_frame_ms)),
    mean_browser_first_frame_ms = safe_mean(browser_first_frame_ms),
    sd_browser_first_frame_ms = safe_sd(browser_first_frame_ms),
    ci95_browser_first_frame_ms_lower = ci95_mean(mean_browser_first_frame_ms, sd_browser_first_frame_ms, n_browser_first_frame, upper = FALSE),
    ci95_browser_first_frame_ms_upper = ci95_mean(mean_browser_first_frame_ms, sd_browser_first_frame_ms, n_browser_first_frame, upper = TRUE),
    mean_total_ms = mean(total_ms, na.rm = TRUE),
    ci95_total_ms_lower = mean_total_ms - stats::qt(0.975, df = pmax(1, n - 1)) * (stats::sd(total_ms, na.rm = TRUE) / sqrt(n)),
    ci95_total_ms_upper = mean_total_ms + stats::qt(0.975, df = pmax(1, n - 1)) * (stats::sd(total_ms, na.rm = TRUE) / sqrt(n)),
    mean_mem_peak_delta_mb = safe_mean(mem_peak_delta_mb),
    sd_mem_peak_delta_mb = safe_sd(mem_peak_delta_mb),
    ci95_mem_peak_delta_mb_lower = mean_mem_peak_delta_mb - stats::qt(0.975, df = pmax(1, n - 1)) * (sd_mem_peak_delta_mb / sqrt(n)),
    ci95_mem_peak_delta_mb_upper = mean_mem_peak_delta_mb + stats::qt(0.975, df = pmax(1, n - 1)) * (sd_mem_peak_delta_mb / sqrt(n)),
    mean_mem_end_delta_mb = safe_mean(mem_end_delta_mb),
    sd_mem_end_delta_mb = safe_sd(mem_end_delta_mb),
    ci95_mem_end_delta_mb_lower = mean_mem_end_delta_mb - stats::qt(0.975, df = pmax(1, n - 1)) * (sd_mem_end_delta_mb / sqrt(n)),
    ci95_mem_end_delta_mb_upper = mean_mem_end_delta_mb + stats::qt(0.975, df = pmax(1, n - 1)) * (sd_mem_end_delta_mb / sqrt(n)),
    mean_payload_bytes = safe_mean(payload_bytes),
    .groups = "drop"
  ) %>%
  select(-sd_browser_first_frame_ms, -sd_mem_peak_delta_mb, -sd_mem_end_delta_mb)

summary_path <- file.path(out_dir, "geometry4_breakdown_summary_ci95.csv")
readr::write_csv(summary_ci, summary_path)

paired <- raw %>%
  filter(ok) %>%
  select(n_polygons, replicate, approach, total_ms) %>%
  tidyr::pivot_wider(names_from = approach, values_from = total_ms)

pair_targets <- c(
  "deckgl_query_direct_custom_decoder",
  "deckgl_query_st_aswkb",
  "deckgl_arrow_file_geoarrow",
  "deckgl_geoparquet_file",
  "deckgl_geoarrow_wkb",
  "deckgl_geoarrow_polygon2d",
  "deckgl_geoarrow_wkb_direct"
)
pair_targets <- intersect(pair_targets, names(paired))

speedup_rows <- list()
idx <- 0L
for (baseline in pair_targets) {
  for (method in setdiff(pair_targets, baseline)) {
    for (n in n_polygons) {
      sub <- paired %>%
        filter(n_polygons == n) %>%
        select(all_of(c("replicate", baseline, method))) %>%
        filter(is.finite(.data[[baseline]]), is.finite(.data[[method]]))
      if (nrow(sub) < 3L) next
      ratio <- sub[[baseline]] / sub[[method]]
      ci <- bootstrap_ci(ratio, conf = 0.95, B = bootstrap_iters)
      pval <- tryCatch(
        stats::t.test(log(sub[[baseline]]), log(sub[[method]]), paired = TRUE)$p.value,
        error = function(e) NA_real_
      )
      idx <- idx + 1L
      speedup_rows[[idx]] <- tibble(
        baseline = baseline,
        method = method,
        n_polygons = n,
        n = length(ratio),
        mean_speedup = mean(ratio),
        ci95_speedup_lower = ci[["lower"]],
        ci95_speedup_upper = ci[["upper"]],
        paired_log_ttest_p = pval
      )
    }
  }
}
speedup <- dplyr::bind_rows(speedup_rows)
speedup_path <- file.path(out_dir, "geometry4_breakdown_pairwise_speedup_ci95.csv")
readr::write_csv(speedup, speedup_path)

si_path <- file.path(out_dir, "geometry4_breakdown_session_info.txt")
writeLines(capture.output(sessionInfo()), si_path)

cat("\nGeometry 4-path breakdown benchmark completed. Outputs:\n")
cat(" - ", raw_path, "\n", sep = "")
cat(" - ", summary_path, "\n", sep = "")
cat(" - ", speedup_path, "\n", sep = "")
cat(" - ", si_path, "\n", sep = "")

query_counter_stop()
write_run_manifest(
  out_dir, run_status, "benchmark_geometry_4paths_breakdown.R",
  extra = list(
    replicates = replicates,
    n_polygons = n_polygons,
    vertices = vertices,
    browser_first_frame = browser_first_frame
  )
)
