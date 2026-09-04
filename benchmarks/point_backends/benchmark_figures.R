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

required_pkgs <- c("readr", "tibble", "scales", "htmlwidgets", "jsonlite")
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
# One resolution for the whole sweep. It used to drop to 72 dpi above 500K points,
# about 4.3x fewer pixels, exactly at the crossover the manuscript cites (NEW-05).
ggplot_dpi     <- as.numeric(pa("dpi", "150"))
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

# ggplot2 — always available; max 5M (used in both figures)
backends$ggplot2 <- list(
  max_n   = 5000000L,
  figures = c("svg", "gpu"),
  build   = function(df) {
    p <- ggplot2::ggplot(df, ggplot2::aes(x = x, y = y, color = cluster)) +
      ggplot2::geom_point(size = 0.3, alpha = 0.7, stroke = 0) +
      ggplot2::theme_void() + ggplot2::guides(color = "none")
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
        data = df, x = ~x, y = ~y,
        type = "scatter", mode = "markers",
        color = ~cluster, showlegend = FALSE,
        marker = list(size = 4, opacity = 0.7)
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
        data = df, x = ~x, y = ~y,
        type = "scattergl", mode = "markers",
        color = ~cluster, showlegend = FALSE,
        marker = list(size = 4, opacity = 0.7)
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
        width = 800, height = 600
      )
      list(type = "htmlwidget", obj = rMosaic::mosaic(
        spec = spec,
        data = list(points = as.data.frame(df[, c("x", "y")])),
        backend = "wasm"
      ))
    }
  )
}

# Mosaic Raster — max 500K, spec from dynamic-rendering vignette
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
        width       = 800,
        height      = 600,
        colorScale  = "sqrt",
        colorScheme = "viridis"
      )
      list(type = "htmlwidget", obj = rMosaic::mosaic(
        spec = spec,
        data = list(points = as.data.frame(df[, c("x", "y")])),
        backend = "wasm"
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
        initialViewState = list(target = list(mean(df$x), mean(df$y), 0), zoom = 0),
        views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
        layers = list(list(
          # A bare table name is not a data node rDeckgl resolves: deck.gl treats the
          # string as a URL and the layer renders zero rows (POINT-01/NEW-01).
          "@@type" = "ScatterplotLayer", id = "points",
          data = list(type = "duckdb", query = "SELECT x, y FROM points"),
          getPosition = "@@=[x, y, 0]", getRadius = 2, radiusUnits = "pixels",
          getFillColor = list(75, 139, 190, 180), pickable = FALSE
        ))
      )
      list(type = "htmlwidget", obj = rDeckgl::deckgl(
        spec = spec,
        data = list(points = as.data.frame(df[, c("x", "y", "cluster")]))
      ))
    }
  )
}

cat("Backends:", paste(names(backends), collapse = ", "), "\n")
cat("Replicates:", replicates, "| Timeout:", timeout_sec, "s\n\n")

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
    tmp_png, plot = widget$obj, width = 8, height = 6, dpi = ggplot_dpi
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
  htmlwidgets::saveWidget(widget$obj, html_path, selfcontained = TRUE)
  save_ms <- (proc.time() - t0)[["elapsed"]] * 1000
  payload_bytes <- file.info(html_path)$size

  fail <- function(msg) list(
    render_ms = NA_real_, save_ms = save_ms, success = FALSE,
    payload_bytes = payload_bytes, payload_artifact = "html",
    observed_rows = NA_real_, error = msg
  )

  # Keep the child's stderr. Every failure used to collapse to "render_failed", so a
  # crashed browser, a timeout and a missing script were indistinguishable (NEW-09).
  stderr_file <- tempfile(fileext = ".err")
  cmd <- sprintf("node %s %s %d %d 2> %s",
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
  unlink(c(html_path, stderr_file))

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

for (n in all_n) {
  active <- names(backends)[vapply(backends, function(b) {
    n <= b$max_n && (!nzchar(figure_filter) || figure_filter %in% b$figures)
  }, logical(1))]
  if (length(active) == 0L) next

  fail_count  <- setNames(rep(0L, length(active)), active)
  skip_methods <- character(0)
  block <- list()

  # POINT-05: one discarded build per method, so the first measured replicate does
  # not absorb library load and JIT cost. A cold build measured 1,614 ms against
  # 120 ms warm, which is larger than most of the differences being compared.
  warmup_df <- make_points(1000L, 1L)
  for (method in active) {
    try(suppressWarnings(backends[[method]]$build(warmup_df)), silent = TRUE)
  }
  rm(warmup_df)

  for (rep_id in seq_len(replicates)) {
    seed <- 2000L + rep_id + as.integer(n %% 1e6)
    df <- make_points(n, seed)

    # Rotate the order each replicate so no method permanently occupies the first
    # slot, where cache and allocator state differ from the rest (POINT-05).
    shift <- (rep_id - 1L) %% length(active)
    ordered <- if (shift == 0L) active else c(active[(shift + 1L):length(active)], active[seq_len(shift)])

    for (method_idx in seq_along(ordered)) {
      method <- ordered[[method_idx]]
      if (method %in% skip_methods) {
        block[[length(block) + 1L]] <- tibble::tibble(
          method = method, n_points = n, replicate = rep_id, method_order = method_idx,
          build_ms = NA_real_, save_ms = NA_real_, render_ms = NA_real_,
          total_ms = NA_real_, total_phases = NA_character_,
          payload_bytes = NA_real_, payload_artifact = NA_character_,
          observed_rows = NA_real_, expected_rows = n,
          status = "skipped", ok = FALSE,
          error = "skipped after repeated failures at this n"
        )
        next
      }

      cat(sprintf("  n=%s  method=%-16s  rep=%d/%d",
                   scales::comma(n), method, rep_id, replicates))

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
        fail_count[[method]] <- fail_count[[method]] + 1L
        if (fail_count[[method]] >= 2L) {
          skip_methods <- c(skip_methods, method)
          cat(sprintf("    -> %s skipped\n", method))
        }
        block[[length(block) + 1L]] <- tibble::tibble(
          method = method, n_points = n, replicate = rep_id, method_order = method_idx,
          build_ms = NA_real_, save_ms = NA_real_, render_ms = NA_real_,
          total_ms = NA_real_, total_phases = NA_character_,
          payload_bytes = NA_real_, payload_artifact = NA_character_,
          observed_rows = NA_real_, expected_rows = n,
          status = "failed", ok = FALSE, error = build_res$err
        )
        next
      }

      # Measure render
      if (build_res$widget$type == "ggplot") {
        meas <- tryCatch(measure_ggplot(build_res$widget, n),
                          error = function(e) list(render_ms = NA_real_, success = FALSE,
                                                   payload_bytes = NA_real_, error = conditionMessage(e)))
      } else {
        hp <- file.path(tmp_dir, sprintf("bench_%s_%d_%d.html", gsub(" ", "_", method), n, rep_id))
        meas <- tryCatch(measure_browser(build_res$widget, hp, n),
                          error = function(e) list(render_ms = NA_real_, success = FALSE,
                                                   payload_bytes = NA_real_, error = conditionMessage(e)))
      }

      ok <- isTRUE(meas$success) && !is.na(meas$render_ms)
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
        build_ms = build_res$build_ms, save_ms = meas$save_ms %||% NA_real_,
        render_ms = meas$render_ms %||% NA_real_,
        total_ms = total, total_phases = total_phases,
        payload_bytes = meas$payload_bytes %||% NA_real_,
        payload_artifact = meas$payload_artifact %||% NA_character_,
        observed_rows = as.numeric(meas$observed_rows %||% NA_real_),
        expected_rows = n,
        status = if (ok) "ok" else "failed", ok = ok,
        error = if (ok) NA_character_ else (meas$error %||% "render_failed")
      )
    }
  }

  block_df <- dplyr::bind_rows(block)
  all_results[[length(all_results) + 1L]] <- block_df
  readr::write_csv(block_df, raw_path, append = header_written, col_names = !header_written)
  if (!header_written) header_written <- TRUE
  cat(sprintf("  [saved n=%s]\n\n", scales::comma(n)))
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

write_run_manifest(
  out_dir, run_status, "benchmark_figures.R",
  extra = list(replicates = replicates, n_points = all_n,
               figure = if (nzchar(figure_filter)) figure_filter else "all",
               ggplot_dpi = ggplot_dpi)
)
