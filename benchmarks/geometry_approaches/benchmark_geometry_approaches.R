#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(DBI)
  library(duckdb)
  library(dplyr)
  library(purrr)
  library(tidyr)
})

required_pkgs <- c("tibble", "readr")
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

replicates <- as.integer(parse_arg("replicates", "30"))
bootstrap_iters <- as.integer(parse_arg("bootstrap", "2000"))
out_dir <- parse_arg("out", "benchmarks/geometry_approaches/outputs")
seed <- as.integer(parse_arg("seed", "42"))
n_polygons <- as.integer(strsplit(parse_arg("n", "500,2000,5000,10000"), ",", fixed = TRUE)[[1]])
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

has_pkg <- function(pkg) requireNamespace(pkg, quietly = TRUE)
has_rdeckgl <- has_pkg("rDeckgl")
has_rmosaic <- has_pkg("rMosaic")

if (!has_rdeckgl) {
  warning("Package 'rDeckgl' is not available; widget build for deck.gl approaches will be skipped.")
}
if (!has_rmosaic) {
  warning("Package 'rMosaic' is not available; widget build for mosaic approach will be skipped.")
}

raw_to_hex_string <- function(value) {
  if (is.null(value) || length(value) == 0) {
    return(NA_character_)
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
    return(paste0(toupper(format(value)), collapse = ""))
  }

  if (is.numeric(value)) {
    ints <- suppressWarnings(as.integer(value))
    if (all(!is.na(ints)) && all(ints >= 0L & ints <= 255L)) {
      return(paste0(sprintf("%02X", ints), collapse = ""))
    }
  }

  if (is.character(value) && length(value) == 1L) {
    candidate <- trimws(value)
    candidate <- sub("^\\\\x", "", candidate, perl = TRUE)
    if (nzchar(candidate) && grepl("^[0-9A-Fa-f]+$", candidate)) {
      return(toupper(candidate))
    }
  }

  NA_character_
}

serialize_size_bytes <- function(x) {
  as.numeric(length(serialize(x, NULL, version = 3)))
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

make_polygon_wkt <- function(cx, cy, r, vertices) {
  ang <- seq(0, 2 * pi, length.out = vertices + 1)
  xs <- cx + r * cos(ang)
  ys <- cy + r * sin(ang)
  coords <- paste0(sprintf("%.6f %.6f", xs, ys), collapse = ",")
  sprintf("POLYGON((%s))", coords)
}

load_spatial <- function(con) {
  ok <- tryCatch({
    DBI::dbExecute(con, "LOAD spatial")
    TRUE
  }, error = function(e) FALSE)

  if (!ok) {
    ok <- tryCatch({
      DBI::dbExecute(con, "INSTALL spatial")
      DBI::dbExecute(con, "LOAD spatial")
      TRUE
    }, error = function(e) FALSE)
  }

  if (!ok) {
    stop(
      "DuckDB spatial extension could not be loaded. ",
      "Install DuckDB spatial and re-run."
    )
  }
}

make_deckgl_spec <- function(query) {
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

make_mosaic_spec <- function(geometry_col = "geometry_wkb_hex") {
  list(
    plot = list(
      list(
        mark = "geo",
        data = list(from = "polygons"),
        geometry = geometry_col,
        fill = "fill_color",
        stroke = "line_color",
        strokeWidth = 0.3,
        opacity = 0.6,
        tip = FALSE
      )
    ),
    colorScale = "identity",
    margin = 0,
    projectionType = "identity"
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

  invisible(TRUE)
}

measure_ms <- function(expr) {
  start <- proc.time()[["elapsed"]]
  value <- expr()
  elapsed_ms <- (proc.time()[["elapsed"]] - start) * 1000
  list(value = value, elapsed_ms = as.numeric(elapsed_ms))
}

con <- DBI::dbConnect(duckdb::duckdb(), dbdir = ":memory:")
on.exit(try(DBI::dbDisconnect(con, shutdown = TRUE), silent = TRUE), add = TRUE)

load_spatial(con)

cat("Geometry approaches benchmark\n")
cat("n_polygons:", paste(n_polygons, collapse = ", "), "\n")
cat("vertices:", vertices, "\n")
cat("replicates:", replicates, "\n")

all_rows <- list()
row_idx <- 0L

for (n in n_polygons) {
  cat("Preparing synthetic polygon dataset for n=", n, " ...\n", sep = "")
  build_dataset(con, n = n, vertices = vertices, seed = seed)

  for (rep_id in seq_len(replicates)) {
    # A) deck.gl query-backed direct geometry
    a_query <- "SELECT poly_id, geom AS geometry FROM polygons WHERE geom IS NOT NULL"

    a_prep <- measure_ms(function() {
      list(
        backend = "deckgl",
        mode = "query-direct",
        spec = make_deckgl_spec(a_query)
      )
    })

    a_sql <- measure_ms(function() {
      DBI::dbGetQuery(con, "SELECT COUNT(*) AS n FROM polygons WHERE geom IS NOT NULL")
    })

    a_widget <- list(elapsed_ms = NA_real_, bytes = NA_real_, error = NA_character_)
    if (has_rdeckgl) {
      tmp <- tryCatch(
        measure_ms(function() {
          rDeckgl::deckgl(spec = make_deckgl_spec(a_query), con = con)
        }),
        error = function(e) e
      )
      if (!inherits(tmp, "error")) {
        a_widget$elapsed_ms <- tmp$elapsed_ms
        a_widget$bytes <- serialize_size_bytes(tmp$value)
      } else {
        a_widget$error <- conditionMessage(tmp)
      }
    }

    # B) deck.gl query-backed ST_AsWKB
    b_query <- "SELECT poly_id, ST_AsWKB(geom) AS geometry FROM polygons WHERE geom IS NOT NULL"

    b_prep <- measure_ms(function() {
      list(
        backend = "deckgl",
        mode = "query-st_aswkb",
        spec = make_deckgl_spec(b_query)
      )
    })

    b_sql <- measure_ms(function() {
      DBI::dbGetQuery(
        con,
        "SELECT SUM(OCTET_LENGTH(ST_AsWKB(geom))) AS bytes FROM polygons WHERE geom IS NOT NULL"
      )
    })

    b_widget <- list(elapsed_ms = NA_real_, bytes = NA_real_, error = NA_character_)
    if (has_rdeckgl) {
      tmp <- tryCatch(
        measure_ms(function() {
          rDeckgl::deckgl(spec = make_deckgl_spec(b_query), con = con)
        }),
        error = function(e) e
      )
      if (!inherits(tmp, "error")) {
        b_widget$elapsed_ms <- tmp$elapsed_ms
        b_widget$bytes <- serialize_size_bytes(tmp$value)
      } else {
        b_widget$error <- conditionMessage(tmp)
      }
    }

    # C) mosaic WKB hex embedded (current path)
    c_prep <- tryCatch(
      measure_ms(function() {
        df <- DBI::dbGetQuery(
          con,
          "SELECT poly_id, ST_AsWKB(geom) AS geometry_wkb FROM polygons WHERE geom IS NOT NULL"
        )

        geometry_wkb_hex <- vapply(df$geometry_wkb, raw_to_hex_string, character(1))
        valid <- !is.na(geometry_wkb_hex) & nzchar(geometry_wkb_hex)

        tibble::tibble(
          poly_id = as.character(df$poly_id[valid]),
          geometry_wkb_hex = geometry_wkb_hex[valid],
          fill_color = "#5DA5DA",
          line_color = "#1E3A5F"
        )
      }),
      error = function(e) e
    )

    c_sql <- measure_ms(function() {
      DBI::dbGetQuery(
        con,
        "SELECT SUM(OCTET_LENGTH(ST_AsWKB(geom))) AS bytes FROM polygons WHERE geom IS NOT NULL"
      )
    })

    c_widget <- list(elapsed_ms = NA_real_, bytes = NA_real_, error = NA_character_)
    c_payload_bytes <- NA_real_
    c_payload_rows <- NA_real_
    c_prep_ms <- NA_real_
    c_error <- NA_character_

    if (!inherits(c_prep, "error")) {
      c_payload <- c_prep$value
      c_payload_rows <- nrow(c_payload)
      c_payload_bytes <- serialize_size_bytes(c_payload)
      c_prep_ms <- c_prep$elapsed_ms

      if (has_rmosaic) {
        tmp <- tryCatch(
          measure_ms(function() {
            rMosaic::mosaic(
              spec = make_mosaic_spec("geometry_wkb_hex"),
              data = list(polygons = as.data.frame(c_payload)),
              backend = "wasm"
            )
          }),
          error = function(e) e
        )
        if (!inherits(tmp, "error")) {
          c_widget$elapsed_ms <- tmp$elapsed_ms
          c_widget$bytes <- serialize_size_bytes(tmp$value)
        } else {
          c_widget$error <- conditionMessage(tmp)
        }
      }
    } else {
      c_error <- conditionMessage(c_prep)
    }

    # D) mosaic legacy GeoJSON embedded (reference baseline)
    d_prep <- tryCatch(
      measure_ms(function() {
        df <- DBI::dbGetQuery(
          con,
          "SELECT poly_id, CAST(ST_AsGeoJSON(geom) AS VARCHAR) AS geometry_json FROM polygons WHERE geom IS NOT NULL"
        )
        tibble::tibble(
          poly_id = as.character(df$poly_id),
          geometry_json = as.character(df$geometry_json),
          fill_color = "#5DA5DA",
          line_color = "#1E3A5F"
        )
      }),
      error = function(e) e
    )

    d_sql <- measure_ms(function() {
      DBI::dbGetQuery(
        con,
        "SELECT SUM(LENGTH(CAST(ST_AsGeoJSON(geom) AS VARCHAR))) AS chars FROM polygons WHERE geom IS NOT NULL"
      )
    })

    d_payload_bytes <- NA_real_
    d_payload_rows <- NA_real_
    d_prep_ms <- NA_real_
    d_error <- NA_character_

    if (!inherits(d_prep, "error")) {
      d_payload <- d_prep$value
      d_payload_rows <- nrow(d_payload)
      d_payload_bytes <- serialize_size_bytes(d_payload)
      d_prep_ms <- d_prep$elapsed_ms
    } else {
      d_error <- conditionMessage(d_prep)
    }

    rows <- list(
      tibble::tibble(
        approach = "deckgl_query_direct",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = a_prep$elapsed_ms,
        db_sql_ms = a_sql$elapsed_ms,
        widget_build_ms = a_widget$elapsed_ms,
        payload_bytes = serialize_size_bytes(a_prep$value),
        payload_rows = 0,
        widget_bytes = a_widget$bytes,
        ok = is.na(a_widget$error),
        error = a_widget$error
      ),
      tibble::tibble(
        approach = "deckgl_query_st_aswkb",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = b_prep$elapsed_ms,
        db_sql_ms = b_sql$elapsed_ms,
        widget_build_ms = b_widget$elapsed_ms,
        payload_bytes = serialize_size_bytes(b_prep$value),
        payload_rows = 0,
        widget_bytes = b_widget$bytes,
        ok = is.na(b_widget$error),
        error = b_widget$error
      ),
      tibble::tibble(
        approach = "mosaic_wkb_hex",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = c_prep_ms,
        db_sql_ms = c_sql$elapsed_ms,
        widget_build_ms = c_widget$elapsed_ms,
        payload_bytes = c_payload_bytes,
        payload_rows = c_payload_rows,
        widget_bytes = c_widget$bytes,
        ok = is.na(c_error) && is.na(c_widget$error),
        error = dplyr::coalesce(c_error, c_widget$error)
      ),
      tibble::tibble(
        approach = "mosaic_geojson_legacy",
        n_polygons = n,
        vertices = vertices,
        replicate = rep_id,
        prep_ms = d_prep_ms,
        db_sql_ms = d_sql$elapsed_ms,
        widget_build_ms = NA_real_,
        payload_bytes = d_payload_bytes,
        payload_rows = d_payload_rows,
        widget_bytes = NA_real_,
        ok = is.na(d_error),
        error = d_error
      )
    )

    row_idx <- row_idx + 1L
    all_rows[[row_idx]] <- dplyr::bind_rows(rows)
  }
}

raw <- dplyr::bind_rows(all_rows) %>%
  mutate(
    end_to_end_ms = prep_ms + dplyr::coalesce(widget_build_ms, 0)
  )

raw_path <- file.path(out_dir, "geometry_benchmark_raw.csv")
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

summary_path <- file.path(out_dir, "geometry_benchmark_summary_ci95.csv")
readr::write_csv(summary_ci, summary_path)

paired <- raw %>%
  filter(ok) %>%
  select(n_polygons, replicate, approach, end_to_end_ms) %>%
  tidyr::pivot_wider(names_from = approach, values_from = end_to_end_ms)

pair_targets <- c("deckgl_query_direct", "deckgl_query_st_aswkb", "mosaic_wkb_hex", "mosaic_geojson_legacy")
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
speedup_path <- file.path(out_dir, "geometry_pairwise_speedup_ci95.csv")
readr::write_csv(speedup, speedup_path)

si_path <- file.path(out_dir, "geometry_session_info.txt")
writeLines(capture.output(sessionInfo()), si_path)

cat("\nGeometry benchmark completed. Outputs:\n")
cat(" - ", raw_path, "\n", sep = "")
cat(" - ", summary_path, "\n", sep = "")
cat(" - ", speedup_path, "\n", sep = "")
cat(" - ", si_path, "\n", sep = "")
