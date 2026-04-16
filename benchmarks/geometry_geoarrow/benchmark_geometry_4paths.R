#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(DBI)
  library(duckdb)
  library(dplyr)
  library(tidyr)
  library(nanoarrow)
  library(base64enc)
})

required_pkgs <- c("tibble", "readr", "rDeckgl")
missing_pkgs <- required_pkgs[!vapply(required_pkgs, requireNamespace, logical(1), quietly = TRUE)]
if (length(missing_pkgs) > 0L) {
  stop(
    "Missing required package(s): ",
    paste(missing_pkgs, collapse = ", "),
    ". Install them before running this script."
  )
}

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

dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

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

make_polygon_wkt <- function(cx, cy, r, vertices) {
  ang <- seq(0, 2 * pi, length.out = vertices + 1)
  xs <- cx + r * cos(ang)
  ys <- cy + r * sin(ang)
  coords <- paste0(sprintf("%.6f %.6f", xs, ys), collapse = ",")
  sprintf("POLYGON((%s))", coords)
}

measure_ms <- function(expr) {
  start <- proc.time()[["elapsed"]]
  value <- expr()
  elapsed_ms <- (proc.time()[["elapsed"]] - start) * 1000
  list(value = value, elapsed_ms = as.numeric(elapsed_ms))
}

sql_quote <- function(x) {
  x <- gsub("'", "''", x, fixed = TRUE)
  paste0("'", x, "'")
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

  poly_wkt <- tibble::tibble(poly_id = sprintf("p%07d", idx), wkt = wkt)

  DBI::dbWriteTable(con, "poly_wkt", poly_wkt, overwrite = TRUE, temporary = TRUE)
  DBI::dbExecute(
    con,
    "CREATE OR REPLACE TEMP TABLE polygons AS
       SELECT poly_id, ST_GeomFromText(wkt) AS geom
       FROM poly_wkt"
  )
  DBI::dbExecute(con, "DROP TABLE IF EXISTS poly_wkt")
}

geometry_fetch_stats <- function(con, query, geometry_col = "geometry") {
  df <- DBI::dbGetQuery(con, query)
  if (!geometry_col %in% names(df)) {
    return(list(rows = nrow(df), bytes = NA_real_))
  }
  bytes <- sum(vapply(df[[geometry_col]], value_byte_length, numeric(1)))
  list(rows = nrow(df), bytes = as.numeric(bytes))
}

con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
on.exit(try(DBI::dbDisconnect(con, shutdown = TRUE), silent = TRUE), add = TRUE)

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

cat("Geometry 4-path benchmark\n")
cat("n_polygons:", paste(n_polygons, collapse = ", "), "\n")
cat("vertices:", vertices, "\n")
cat("replicates:", replicates, "\n")

all_rows <- list()
row_idx <- 0L

for (n in n_polygons) {
  cat("Preparing synthetic polygon dataset for n=", n, " ...\n", sep = "")
  build_dataset(con, n = n, vertices = vertices, seed = seed)

  n_rows_geom <- DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM polygons WHERE geom IS NOT NULL")$n[[1]]

  for (rep_id in seq_len(replicates)) {
    # 1) direct query path (+ browser custom decoder in app pipeline)
    q_direct <- "SELECT CAST(poly_id AS VARCHAR) AS poly_id, geom AS geometry FROM polygons WHERE geom IS NOT NULL"
    one_prep <- measure_ms(function() make_deckgl_query_spec(q_direct))
    one_sql <- measure_ms(function() geometry_fetch_stats(con, q_direct, "geometry"))
    one_widget <- tryCatch(
      measure_ms(function() rDeckgl::deckgl(spec = one_prep$value, con = con)),
      error = function(e) e
    )

    # 2) ST_AsWKB query path
    q_wkb <- "SELECT CAST(poly_id AS VARCHAR) AS poly_id, ST_AsWKB(geom) AS geometry FROM polygons WHERE geom IS NOT NULL"
    two_prep <- measure_ms(function() make_deckgl_query_spec(q_wkb))
    two_sql <- measure_ms(function() geometry_fetch_stats(con, q_wkb, "geometry"))
    two_widget <- tryCatch(
      measure_ms(function() rDeckgl::deckgl(spec = two_prep$value, con = con)),
      error = function(e) e
    )

    # 3) Arrow IPC file -> base64 -> deck.gl GeoArrow layer
    arrow_file <- file.path(tempdir(), sprintf("geom4_%d_%d.arrow", n, rep_id))
    if (file.exists(arrow_file)) {
      unlink(arrow_file)
    }

    three_export <- tryCatch(
      measure_ms(function() {
        stream <- DBI::dbGetQueryArrow(con, q_wkb)
        nanoarrow::write_nanoarrow(stream, arrow_file)
        unname(file.info(arrow_file)$size)
      }),
      error = function(e) e
    )

    three_prep <- if (!inherits(three_export, "error")) {
      measure_ms(function() {
        payload <- base64enc::base64encode(arrow_file, linewidth = 0)
        make_deckgl_embedded_spec("__arrow", payload)
      })
    } else {
      NULL
    }

    three_widget <- if (!is.null(three_prep)) {
      tryCatch(
        measure_ms(function() rDeckgl::deckgl(spec = three_prep$value)),
        error = function(e) e
      )
    } else {
      NULL
    }

    # 4) GeoParquet file -> base64 -> deck.gl GeoArrow layer
    parquet_file <- file.path(tempdir(), sprintf("geom4_%d_%d.parquet", n, rep_id))
    if (file.exists(parquet_file)) {
      unlink(parquet_file)
    }

    four_export <- tryCatch(
      measure_ms(function() {
        parquet_df <- DBI::dbGetQuery(con, q_wkb)
        arrow::write_parquet(parquet_df, parquet_file)
        unname(file.info(parquet_file)$size)
      }),
      error = function(e) e
    )

    four_prep <- if (!inherits(four_export, "error")) {
      measure_ms(function() {
        payload <- base64enc::base64encode(parquet_file, linewidth = 0)
        make_deckgl_embedded_spec("__parquet", payload)
      })
    } else {
      NULL
    }

    four_widget <- if (!is.null(four_prep)) {
      tryCatch(
        measure_ms(function() rDeckgl::deckgl(spec = four_prep$value)),
        error = function(e) e
      )
    } else {
      NULL
    }

    rows <- list(
      tibble::tibble(
        approach = "deckgl_query_direct_custom_decoder",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = one_prep$elapsed_ms,
        db_sql_ms = one_sql$elapsed_ms,
        widget_build_ms = if (inherits(one_widget, "error")) NA_real_ else one_widget$elapsed_ms,
        payload_bytes = one_sql$value$bytes,
        payload_rows = one_sql$value$rows,
        widget_bytes = if (inherits(one_widget, "error")) NA_real_ else as.numeric(length(serialize(one_widget$value, NULL, version = 3))),
        ok = !inherits(one_widget, "error"),
        error = if (inherits(one_widget, "error")) conditionMessage(attr(one_widget, "condition")) else NA_character_
      ),
      tibble::tibble(
        approach = "deckgl_query_st_aswkb",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = two_prep$elapsed_ms,
        db_sql_ms = two_sql$elapsed_ms,
        widget_build_ms = if (inherits(two_widget, "error")) NA_real_ else two_widget$elapsed_ms,
        payload_bytes = two_sql$value$bytes,
        payload_rows = two_sql$value$rows,
        widget_bytes = if (inherits(two_widget, "error")) NA_real_ else as.numeric(length(serialize(two_widget$value, NULL, version = 3))),
        ok = !inherits(two_widget, "error"),
        error = if (inherits(two_widget, "error")) conditionMessage(attr(two_widget, "condition")) else NA_character_
      ),
      tibble::tibble(
        approach = "deckgl_arrow_file_geoarrow",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = if (is.null(three_prep)) NA_real_ else three_prep$elapsed_ms,
        db_sql_ms = if (inherits(three_export, "error")) NA_real_ else three_export$elapsed_ms,
        widget_build_ms = if (is.null(three_widget) || inherits(three_widget, "error")) NA_real_ else three_widget$elapsed_ms,
        payload_bytes = if (inherits(three_export, "error")) NA_real_ else as.numeric(three_export$value),
        payload_rows = n_rows_geom,
        widget_bytes = if (is.null(three_widget) || inherits(three_widget, "error")) NA_real_ else as.numeric(length(serialize(three_widget$value, NULL, version = 3))),
        ok = !inherits(three_export, "error") && !is.null(three_widget) && !inherits(three_widget, "error"),
        error = dplyr::coalesce(
          if (inherits(three_export, "error")) conditionMessage(attr(three_export, "condition")) else NA_character_,
          if (!is.null(three_widget) && inherits(three_widget, "error")) conditionMessage(attr(three_widget, "condition")) else NA_character_
        )
      ),
      tibble::tibble(
        approach = "deckgl_geoparquet_file",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = if (is.null(four_prep)) NA_real_ else four_prep$elapsed_ms,
        db_sql_ms = if (inherits(four_export, "error")) NA_real_ else four_export$elapsed_ms,
        widget_build_ms = if (is.null(four_widget) || inherits(four_widget, "error")) NA_real_ else four_widget$elapsed_ms,
        payload_bytes = if (inherits(four_export, "error")) NA_real_ else as.numeric(four_export$value),
        payload_rows = n_rows_geom,
        widget_bytes = if (is.null(four_widget) || inherits(four_widget, "error")) NA_real_ else as.numeric(length(serialize(four_widget$value, NULL, version = 3))),
        ok = !inherits(four_export, "error") && !is.null(four_widget) && !inherits(four_widget, "error"),
        error = dplyr::coalesce(
          if (inherits(four_export, "error")) conditionMessage(attr(four_export, "condition")) else NA_character_,
          if (!is.null(four_widget) && inherits(four_widget, "error")) conditionMessage(attr(four_widget, "condition")) else NA_character_
        )
      )
    )

    unlink(c(arrow_file, parquet_file), force = TRUE)

    row_idx <- row_idx + 1L
    all_rows[[row_idx]] <- dplyr::bind_rows(rows)
  }
}

raw <- dplyr::bind_rows(all_rows) %>%
  mutate(end_to_end_ms = prep_ms + dplyr::coalesce(widget_build_ms, 0))

raw_path <- file.path(out_dir, "geometry4_benchmark_raw.csv")
readr::write_csv(raw, raw_path)

summary_ci <- raw %>%
  filter(ok) %>%
  group_by(approach, n_polygons, vertices) %>%
  summarise(
    n = dplyr::n(),
    mean_end_to_end_ms = mean(end_to_end_ms, na.rm = TRUE),
    sd_end_to_end_ms = stats::sd(end_to_end_ms, na.rm = TRUE),
    se_end_to_end_ms = sd_end_to_end_ms / sqrt(n),
    ci95_end_to_end_ms = stats::qt(0.975, df = pmax(1, n - 1)) * se_end_to_end_ms,
    ci95_end_to_end_ms_lower = mean_end_to_end_ms - ci95_end_to_end_ms,
    ci95_end_to_end_ms_upper = mean_end_to_end_ms + ci95_end_to_end_ms,
    mean_db_sql_ms = mean(db_sql_ms, na.rm = TRUE),
    sd_db_sql_ms = stats::sd(db_sql_ms, na.rm = TRUE),
    se_db_sql_ms = sd_db_sql_ms / sqrt(n),
    ci95_db_sql_ms = stats::qt(0.975, df = pmax(1, n - 1)) * se_db_sql_ms,
    ci95_db_sql_ms_lower = mean_db_sql_ms - ci95_db_sql_ms,
    ci95_db_sql_ms_upper = mean_db_sql_ms + ci95_db_sql_ms,
    mean_payload_bytes = mean(payload_bytes, na.rm = TRUE),
    sd_payload_bytes = stats::sd(payload_bytes, na.rm = TRUE),
    se_payload_bytes = sd_payload_bytes / sqrt(n),
    ci95_payload_bytes = stats::qt(0.975, df = pmax(1, n - 1)) * se_payload_bytes,
    ci95_payload_bytes_lower = mean_payload_bytes - ci95_payload_bytes,
    ci95_payload_bytes_upper = mean_payload_bytes + ci95_payload_bytes,
    .groups = "drop"
  )

summary_path <- file.path(out_dir, "geometry4_benchmark_summary_ci95.csv")
readr::write_csv(summary_ci, summary_path)

paired <- raw %>%
  filter(ok) %>%
  select(n_polygons, replicate, approach, end_to_end_ms) %>%
  tidyr::pivot_wider(names_from = approach, values_from = end_to_end_ms)

pair_targets <- c(
  "deckgl_query_direct_custom_decoder",
  "deckgl_query_st_aswkb",
  "deckgl_arrow_file_geoarrow",
  "deckgl_geoparquet_file"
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

      if (nrow(sub) < 3L) {
        next
      }

      ratio <- sub[[baseline]] / sub[[method]]
      ci <- bootstrap_ci(ratio, conf = 0.95, B = bootstrap_iters)

      pval <- tryCatch(
        stats::t.test(log(sub[[baseline]]), log(sub[[method]]), paired = TRUE)$p.value,
        error = function(e) NA_real_
      )

      idx <- idx + 1L
      speedup_rows[[idx]] <- tibble::tibble(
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
speedup_path <- file.path(out_dir, "geometry4_pairwise_speedup_ci95.csv")
readr::write_csv(speedup, speedup_path)

si_path <- file.path(out_dir, "geometry4_session_info.txt")
writeLines(capture.output(sessionInfo()), si_path)

cat("\nGeometry 4-path benchmark completed. Outputs:\n")
cat(" - ", raw_path, "\n", sep = "")
cat(" - ", summary_path, "\n", sep = "")
cat(" - ", speedup_path, "\n", sep = "")
cat(" - ", si_path, "\n", sep = "")
