#!/usr/bin/env Rscript
#
# Interactivity Benchmark: Widget initialization + browser FPS measurement
# =========================================================================
#
# Measures two fundamentally different performance dimensions:
#   1. Widget initialization time (R-side): time to build and serialize the
#      widget object. For static backends (ggplot2) this IS the total render
#      time. For interactive backends (rDeckgl, rMosaic) this is a one-time
#      setup cost after which all interaction happens browser-side.
#
#   2. Browser-side interactivity (via Playwright): frames per second (FPS)
#      during a synthetic pan/zoom sequence on the rendered widget. Static
#      backends produce images (no interactivity), while rDeckgl and rMosaic
#      allow real-time exploration.
#
# This benchmark highlights a key insight: comparing "build time" alone is
# misleading because static renderers pay zero interaction cost (they cannot
# interact), while web-native backends pay a one-time setup cost that unlocks
# unlimited subsequent interactions at browser-native speed.
#
# Usage:
#   Rscript benchmarks/interactivity_fps/benchmark_interactivity.R \
#     --n=1000,5000,10000,50000,100000,250000 \
#     --replicates=10 \
#     --out=benchmarks/interactivity_fps/outputs \
#     --fps=true
#
# The --fps=true option requires Node.js and Playwright:
#   npm install playwright
#   npx playwright install chromium

suppressPackageStartupMessages({
  library(dplyr)
  library(purrr)
  library(tidyr)
  library(ggplot2)
})

required_pkgs <- c("readr", "tibble")
missing_pkgs <- required_pkgs[!vapply(required_pkgs, requireNamespace, logical(1), quietly = TRUE)]
if (length(missing_pkgs) > 0L) {
  stop("Missing required package(s): ", paste(missing_pkgs, collapse = ", "))
}

args <- commandArgs(trailingOnly = TRUE)
parse_arg <- function(flag, default) {
  key <- paste0("--", flag, "=")
  hit <- args[startsWith(args, key)]
  if (length(hit) == 0L) return(default)
  sub(key, "", hit[[1]], fixed = TRUE)
}

replicates <- as.integer(parse_arg("replicates", "10"))
bootstrap_iters <- as.integer(parse_arg("bootstrap", "2000"))
out_dir <- parse_arg("out", "benchmarks/interactivity_fps/outputs")
measure_fps <- tolower(parse_arg("fps", "false")) %in% c("1", "true", "yes")

n_points <- as.integer(strsplit(parse_arg("n", "1000,5000,10000,50000,100000,250000"), ",", fixed = TRUE)[[1]])
if (any(!is.finite(n_points)) || any(n_points <= 0)) {
  stop("Invalid --n argument.")
}

dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

has_pkg <- function(pkg) requireNamespace(pkg, quietly = TRUE)

available_backends <- c()
if (has_pkg("rDeckgl")) available_backends <- c(available_backends, "rDeckgl")
if (has_pkg("rMosaic")) available_backends <- c(available_backends, "rMosaic")

if (length(available_backends) == 0L) {
  stop("Need at least one of rDeckgl, rMosaic installed.")
}

cat("Interactive backends to benchmark:\n")
cat(" -", paste(available_backends, collapse = "\n - "), "\n\n")

# ------------------------------------------------------------------
# Data generation
# ------------------------------------------------------------------
make_points <- function(n, seed = 42L) {
  set.seed(seed)
  tibble::tibble(
    x = stats::rnorm(n),
    y = stats::rnorm(n),
    cluster = sample(sprintf("C%02d", 1:8), n, replace = TRUE),
    fill_color = "#4B8BBE"
  )
}

# ------------------------------------------------------------------
# Widget builders
# ------------------------------------------------------------------
build_rdeckgl <- function(df) {
  spec <- list(
    initialViewState = list(
      target = list(mean(df$x), mean(df$y), 0),
      zoom = 0
    ),
    views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
    layers = list(list(
      "@@type" = "ScatterplotLayer",
      id = "points",
      # A bare table name is not a data node rDeckgl resolves: deck.gl treats the
      # string as a URL and the layer renders zero rows (POINT-01/NEW-01).
      data = list(type = "duckdb", query = "SELECT x, y FROM points"),
      getPosition = "@@=[x, y, 0]",
      getRadius = 2,
      radiusUnits = "pixels",
      getFillColor = list(75, 139, 190, 180),
      pickable = FALSE
    ))
  )
  rDeckgl::deckgl(
    spec = spec,
    data = list(points = as.data.frame(df[, c("x", "y", "cluster", "fill_color")]))
  )
}

build_rmosaic <- function(df) {
  spec <- list(
    plot = list(list(
      mark = "dot",
      data = list(from = "points"),
      x = "x", y = "y", r = 1.5,
      fill = "fill_color",
      opacity = 0.9
    )),
    colorScale = "identity",
    margin = 0,
    yReverse = FALSE
  )
  rMosaic::mosaic(
    spec = spec,
    data = list(points = as.data.frame(df[, c("x", "y", "fill_color")])),
    backend = "wasm"
  )
}

builders <- list(rDeckgl = build_rdeckgl, rMosaic = build_rmosaic)
builders <- builders[available_backends]

serialize_size_bytes <- function(x) {
  as.numeric(length(serialize(x, NULL, version = 3)))
}

# ------------------------------------------------------------------
# FPS measurement via Playwright (Node.js)
# ------------------------------------------------------------------
measure_fps_playwright <- function(html_path, duration_ms = 3000L) {
  script_dir <- normalizePath(file.path(getwd(), "benchmarks/interactivity_fps"))
  mjs <- file.path(script_dir, "measure_fps_playwright.mjs")
  if (!file.exists(mjs)) {
    warning("Playwright FPS script not found at ", mjs)
    return(list(fps_mean = NA_real_, fps_min = NA_real_, fps_max = NA_real_,
                frame_count = NA_integer_, duration_actual_ms = NA_real_))
  }

  html_abs <- normalizePath(html_path, mustWork = TRUE)
  cmd <- sprintf("node '%s' '%s' %d", mjs, html_abs, duration_ms)
  raw <- tryCatch(system(cmd, intern = TRUE), error = function(e) "")
  json_line <- tail(raw, 1)
  parsed <- tryCatch(jsonlite::fromJSON(json_line), error = function(e) NULL)

  if (is.null(parsed)) {
    return(list(fps_mean = NA_real_, fps_min = NA_real_, fps_max = NA_real_,
                frame_count = NA_integer_, duration_actual_ms = NA_real_))
  }
  parsed
}

# ------------------------------------------------------------------
# Main benchmark loop
# ------------------------------------------------------------------
cat("Running interactivity benchmark...\n")
if (measure_fps) {
  cat("FPS measurement enabled (requires Playwright)\n")
}

all_rows <- list()
row_idx <- 0L

for (n in n_points) {
  cat(sprintf("  n = %s ...\n", scales::comma(n)))
  for (rep_id in seq_len(replicates)) {
    df <- make_points(n = n, seed = 1000L + rep_id + as.integer(n))

    for (method in names(builders)) {
      gc(verbose = FALSE)

      res <- tryCatch({
        t0 <- proc.time()[["elapsed"]]
        widget <- builders[[method]](df)
        init_ms <- (proc.time()[["elapsed"]] - t0) * 1000
        payload_bytes <- serialize_size_bytes(widget)

        fps_result <- list(
          fps_mean = NA_real_, fps_min = NA_real_, fps_max = NA_real_,
          frame_count = NA_integer_, duration_actual_ms = NA_real_
        )

        if (measure_fps && requireNamespace("htmlwidgets", quietly = TRUE)) {
          tmp_html <- tempfile(fileext = ".html")
          on.exit(unlink(tmp_html), add = TRUE)
          htmlwidgets::saveWidget(widget, tmp_html, selfcontained = FALSE)
          fps_result <- measure_fps_playwright(tmp_html, duration_ms = 3000L)
        }

        list(
          init_ms = init_ms,
          payload_bytes = payload_bytes,
          fps_mean = fps_result$fps_mean,
          fps_min = fps_result$fps_min,
          fps_max = fps_result$fps_max,
          frame_count = fps_result$frame_count,
          ok = TRUE,
          error = NA_character_
        )
      }, error = function(e) {
        list(
          init_ms = NA_real_, payload_bytes = NA_real_,
          fps_mean = NA_real_, fps_min = NA_real_, fps_max = NA_real_,
          frame_count = NA_integer_, ok = FALSE,
          error = conditionMessage(e)
        )
      })

      row_idx <- row_idx + 1L
      all_rows[[row_idx]] <- tibble::tibble(
        method = method,
        n_points = n,
        replicate = rep_id,
        init_ms = res$init_ms,
        payload_bytes = res$payload_bytes,
        fps_mean = res$fps_mean,
        fps_min = res$fps_min,
        fps_max = res$fps_max,
        frame_count = res$frame_count,
        interactivity = "full",
        ok = res$ok,
        error = res$error
      )
    }
  }
}

raw <- dplyr::bind_rows(all_rows)
raw_path <- file.path(out_dir, "interactivity_raw.csv")
readr::write_csv(raw, raw_path)

# ------------------------------------------------------------------
# Summary statistics
# ------------------------------------------------------------------
bootstrap_ci <- function(x, conf = 0.95, B = 2000L) {
  x <- x[is.finite(x)]
  if (length(x) < 2L) return(c(lower = NA_real_, upper = NA_real_))
  probs <- c((1 - conf) / 2, 1 - (1 - conf) / 2)
  means <- replicate(B, mean(sample(x, length(x), replace = TRUE)))
  qs <- stats::quantile(means, probs = probs, na.rm = TRUE, names = FALSE)
  c(lower = as.numeric(qs[1]), upper = as.numeric(qs[2]))
}

summary_ci <- raw %>%
  filter(ok) %>%
  group_by(method, n_points) %>%
  summarise(
    n = dplyr::n(),
    mean_init_ms = mean(init_ms, na.rm = TRUE),
    ci95_init_ms_lower = bootstrap_ci(init_ms, B = bootstrap_iters)[["lower"]],
    ci95_init_ms_upper = bootstrap_ci(init_ms, B = bootstrap_iters)[["upper"]],
    mean_payload_bytes = mean(payload_bytes, na.rm = TRUE),
    mean_fps = mean(fps_mean, na.rm = TRUE),
    ci95_fps_lower = bootstrap_ci(fps_mean, B = bootstrap_iters)[["lower"]],
    ci95_fps_upper = bootstrap_ci(fps_mean, B = bootstrap_iters)[["upper"]],
    interactivity = first(interactivity),
    .groups = "drop"
  )

summary_path <- file.path(out_dir, "interactivity_summary_ci95.csv")
readr::write_csv(summary_ci, summary_path)

# ------------------------------------------------------------------
# Session info
# ------------------------------------------------------------------
si_path <- file.path(out_dir, "session_info.txt")
writeLines(capture.output(sessionInfo()), si_path)

cat("\nInteractivity benchmark completed. Outputs:\n")
cat(" - ", raw_path, "\n", sep = "")
cat(" - ", summary_path, "\n", sep = "")
cat(" - ", si_path, "\n", sep = "")
