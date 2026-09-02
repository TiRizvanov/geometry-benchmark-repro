#!/usr/bin/env Rscript
#
# FPS benchmark v3: forced interaction cycles with explicit redraw verification
# ============================================================================
#
# After measuring at each n_points, a backend is dropped for larger n
# when its median FPS (across replicates at that n) is below 10.
#
# Usage:
#   Rscript benchmarks/point_backends/benchmark_fps.R \
#     --replicates=5 --fps-nframes=30 --timeout=300 \
#     --out=benchmarks/point_backends/outputs_fps

suppressPackageStartupMessages({ library(dplyr) })

required_pkgs <- c("readr", "tibble", "scales", "htmlwidgets", "jsonlite", "ggplot2")
missing <- required_pkgs[!vapply(required_pkgs, requireNamespace, logical(1), quietly = TRUE)]
if (length(missing) > 0L) stop("Missing: ", paste(missing, collapse = ", "))

args <- commandArgs(trailingOnly = TRUE)
pa <- function(flag, default) {
  key <- paste0("--", flag, "=")
  hit <- args[startsWith(args, key)]
  if (length(hit) == 0L) return(default)
  sub(key, "", hit[[1]], fixed = TRUE)
}

pa_any <- function(flags, default) {
  for (flag in flags) {
    value <- pa(flag, NA_character_)
    if (!is.na(value)) return(value)
  }
  default
}

replicates   <- as.integer(pa("replicates", "1"))
fps_nframes <- as.integer(pa_any(c("fps-nframes", "frames"), "30"))
timeout_sec  <- as.numeric(pa("timeout", "300"))
out_dir      <- pa("out", "benchmarks/point_backends/outputs_fps")
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

fps_script <- "benchmarks/point_backends/measure_fps.mjs"
ofile <- tryCatch(sys.frame(1)$ofile, error = function(e) NULL)
if (!file.exists(fps_script) && !is.null(ofile)) {
  fps_script <- file.path(dirname(ofile), "measure_fps.mjs")
}
stopifnot("measure_fps.mjs not found" = file.exists(fps_script))

has_pkg <- function(p) requireNamespace(p, quietly = TRUE)
tmp_dir <- tempdir()

all_n <- as.integer(strsplit(
  pa(
    "n",
    "1000,5000,10000,50000,100000,250000,500000,1000000,5000000,10000000"
  ),
  ",",
  fixed = TRUE
)[[1]])

# ── Widget builders (plotly configured for scroll-zoom + pan) ────────────
builders <- list()

if (has_pkg("plotly")) {
  builders$plotly_svg <- function(df) {
    p <- plotly::plot_ly(df, x = ~x, y = ~y, type = "scatter", mode = "markers",
                          color = ~cluster, showlegend = FALSE,
                          marker = list(size = 4, opacity = 0.7)) %>%
      plotly::layout(dragmode = "pan") %>%
      plotly::config(scrollZoom = TRUE)
    plotly::plotly_build(p)
  }
  builders$plotly_webgl <- function(df) {
    p <- plotly::plot_ly(df, x = ~x, y = ~y, type = "scattergl", mode = "markers",
                          color = ~cluster, showlegend = FALSE,
                          marker = list(size = 4, opacity = 0.7)) %>%
      plotly::layout(dragmode = "pan") %>%
      plotly::config(scrollZoom = TRUE)
    plotly::plotly_build(p)
  }
}

if (has_pkg("rMosaic")) {
  builders$mosaic_svg <- function(df) {
    spec <- list(
      plot = list(
        list(mark = "dot", data = list(from = "pts"), x = "x", y = "y", r = 2),
        list(select = "panZoom", x = "$xs", y = "$ys")
      ),
      width = 800, height = 600
    )
    rMosaic::mosaic(spec = spec, data = list(pts = as.data.frame(df[, c("x","y")])), backend = "wasm")
  }
  builders$mosaic_raster <- function(df) {
    spec <- list(
      params = list(pixel = 2),
      plot = list(
        list(mark = "raster", data = list(from = "pts"), x = "x", y = "y",
             fill = "density", pixelSize = "$pixel"),
        list(select = "panZoom", x = "$xs", y = "$ys")
      ),
      width = 800, height = 600, colorScale = "sqrt", colorScheme = "viridis"
    )
    rMosaic::mosaic(spec = spec, data = list(pts = as.data.frame(df[, c("x","y")])), backend = "wasm")
  }
}

if (has_pkg("rDeckgl")) {
  builders$rdeckgl <- function(df) {
    spec <- list(
      initialViewState = list(target = list(mean(df$x), mean(df$y), 0), zoom = 0),
      views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
      layers = list(list(
        # A bare table name is not a data node rDeckgl resolves: deck.gl treats the
        # string as a URL and the layer renders zero rows (POINT-01/NEW-01).
        "@@type" = "ScatterplotLayer", id = "pts",
        data = list(type = "duckdb", query = "SELECT x, y FROM pts"),
        getPosition = "@@=[x, y, 0]", getRadius = 2, radiusUnits = "pixels",
        getFillColor = list(75, 139, 190, 180), pickable = FALSE
      ))
    )
    rDeckgl::deckgl(spec = spec, data = list(pts = as.data.frame(df[, c("x","y","cluster")])))
  }
}

cat("FPS backends:", paste(names(builders), collapse = ", "), "\n")
cat("Replicates:", replicates, "| FPS frames:", fps_nframes, "\n")
cat("Dynamic stop: backend dropped when median FPS < 10 at current n\n\n")

make_points <- function(n, seed) {
  set.seed(seed)
  tibble::tibble(x = rnorm(n), y = rnorm(n), cluster = sample(sprintf("C%02d", 1:8), n, TRUE))
}

# ── Main loop (dynamic stopping) ────────────────────────────────────────
raw_path <- file.path(out_dir, "fps_raw.csv")
if (file.exists(raw_path)) file.remove(raw_path)
header_written <- FALSE
all_results <- list()
dropped <- character(0)

for (n in all_n) {
  active <- setdiff(names(builders), dropped)
  if (length(active) == 0L) { cat("All backends dropped. Stopping.\n"); break }

  block <- list()
  method_fps <- list()

  for (rep_id in seq_len(replicates)) {
    seed <- 4000L + rep_id + as.integer(n %% 1e6)
    df <- make_points(n, seed)

    for (method in active) {
      cat(sprintf("  n=%s  method=%-16s  rep=%d/%d", scales::comma(n), method, rep_id, replicates))

      # Build widget
      widget <- tryCatch({
        setTimeLimit(cpu = timeout_sec, elapsed = timeout_sec, transient = TRUE)
        on.exit(setTimeLimit(cpu = Inf, elapsed = Inf), add = TRUE)
        w <- builders[[method]](df)
        setTimeLimit(cpu = Inf, elapsed = Inf)
        w
      }, error = function(e) { setTimeLimit(cpu = Inf, elapsed = Inf); NULL })

      if (is.null(widget)) {
        cat("  BUILD FAIL\n")
        block[[length(block) + 1L]] <- tibble::tibble(
          method = method, n_points = n, replicate = rep_id,
          mean_fps = NA_real_, median_fps = NA_real_, p5_fps = NA_real_,
          frame_count = NA_integer_, ok = FALSE)
        next
      }

      hp <- file.path(tmp_dir, sprintf("fps_%s_%d_%d.html", gsub(" ", "_", method), n, rep_id))
      htmlwidgets::saveWidget(widget, hp, selfcontained = TRUE)

      cmd <- sprintf("node %s %s %d %d 2>/dev/null",
                      shQuote(fps_script), shQuote(hp), fps_nframes, as.integer(timeout_sec * 1000))
      json_out <- tryCatch(
        system(cmd, intern = TRUE, timeout = timeout_sec + 30),
        error = function(e) NA_character_,
        warning = function(w) NA_character_
      )
      unlink(hp)

      fps_res <- if (!is.na(json_out[1]) && length(json_out) > 0) {
        tryCatch(jsonlite::fromJSON(json_out[length(json_out)]),
                  error = function(e) list(mean_fps = NA_real_, median_fps = NA_real_, p5_fps = NA_real_, frame_count = 0L, success = FALSE))
      } else list(mean_fps = NA_real_, median_fps = NA_real_, p5_fps = NA_real_, frame_count = 0L, success = FALSE)

      ok <- isTRUE(fps_res$success)
      cat(sprintf("  median=%.1f  mean=%.1f  p5=%.1f  frames=%d%s\n",
                   ifelse(is.null(fps_res$median_fps), 0, fps_res$median_fps),
                   ifelse(is.null(fps_res$mean_fps), 0, fps_res$mean_fps),
                   ifelse(is.null(fps_res$p5_fps), 0, fps_res$p5_fps),
                   ifelse(is.null(fps_res$frame_count), 0L, fps_res$frame_count),
                   if (!ok) "  [FAIL]" else ""))

      if (ok) method_fps[[method]] <- c(method_fps[[method]], fps_res$median_fps)

      block[[length(block) + 1L]] <- tibble::tibble(
        method = method, n_points = n, replicate = rep_id,
        mean_fps = if (ok) fps_res$mean_fps else NA_real_,
        median_fps = if (ok) fps_res$median_fps else NA_real_,
        p5_fps = if (ok) fps_res$p5_fps else NA_real_,
        frame_count = as.integer(if (is.null(fps_res$frame_count)) 0L else fps_res$frame_count),
        ok = ok)
    }
  }

  block_df <- dplyr::bind_rows(block)
  all_results[[length(all_results) + 1L]] <- block_df
  readr::write_csv(block_df, raw_path, append = header_written, col_names = !header_written)
  if (!header_written) header_written <- TRUE

  # Dynamic drop: if median of medians < 10 FPS, drop the backend
  for (method in active) {
    fps_vals <- method_fps[[method]]
    if (length(fps_vals) > 0 && median(fps_vals) < 10) {
      dropped <- c(dropped, method)
      cat(sprintf("    -> %s DROPPED (median FPS = %.1f < 10)\n", method, median(fps_vals)))
    }
  }

  still_active <- setdiff(names(builders), dropped)
  cat(sprintf("  [saved n=%s | active: %s]\n\n", scales::comma(n),
              if (length(still_active) > 0) paste(still_active, collapse = ", ") else "none"))

  if (length(still_active) == 0L) break
}

raw <- dplyr::bind_rows(all_results)

summary_fps <- raw %>%
  filter(ok) %>%
  group_by(method, n_points) %>%
  summarise(
    n_rep = dplyr::n(),
    mean_fps = mean(mean_fps, na.rm = TRUE),
    median_fps = median(median_fps, na.rm = TRUE),
    mean_p5_fps = mean(p5_fps, na.rm = TRUE),
    sd_fps = stats::sd(mean_fps, na.rm = TRUE),
    ci95 = if (dplyr::n() > 1L) {
      stats::qt(0.975, df = dplyr::n() - 1L) * stats::sd(mean_fps, na.rm = TRUE) / sqrt(dplyr::n())
    } else {
      NA_real_
    },
    ci_lo = mean_fps - ci95,
    ci_hi = mean_fps + ci95,
    .groups = "drop"
  )

readr::write_csv(summary_fps, file.path(out_dir, "fps_summary.csv"))

cat("\nFPS benchmark completed.\n")
print(summary_fps %>% select(method, n_points, n_rep, mean_fps, median_fps, mean_p5_fps), n = 60)
