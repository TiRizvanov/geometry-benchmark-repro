#!/usr/bin/env Rscript
#
# End-to-end benchmark: R build + browser render time
# =====================================================
#
# Measures TOTAL time from R widget construction through browser rendering.
# Uses Playwright to detect when the visualization actually appears.
#
# Usage:
#   Rscript benchmarks/point_backends/benchmark_e2e.R \
#     --replicates=2 --timeout=60 \
#     --n=1000,5000,10000,50000,100000,250000,500000,1000000,5000000 \
#     --out=benchmarks/point_backends/outputs_e2e
#
# Prerequisites:
#   npm install playwright
#   npx playwright install chromium

suppressPackageStartupMessages({
  library(dplyr)
  library(ggplot2)
})

required_pkgs <- c("readr", "tibble", "scales", "htmlwidgets")
missing_pkgs <- required_pkgs[!vapply(required_pkgs, requireNamespace, logical(1), quietly = TRUE)]
if (length(missing_pkgs) > 0L) {
  stop("Missing: ", paste(missing_pkgs, collapse = ", "))
}

args <- commandArgs(trailingOnly = TRUE)
parse_arg <- function(flag, default) {
  key <- paste0("--", flag, "=")
  hit <- args[startsWith(args, key)]
  if (length(hit) == 0L) return(default)
  sub(key, "", hit[[1]], fixed = TRUE)
}

replicates <- as.integer(parse_arg("replicates", "2"))
timeout_sec <- as.numeric(parse_arg("timeout", "60"))
browser_timeout_ms <- as.numeric(parse_arg("browser-timeout", "30000"))
out_dir <- parse_arg("out", "benchmarks/point_backends/outputs_e2e")
n_points <- as.integer(strsplit(parse_arg("n", "1000,5000,10000,50000,100000,250000,500000,1000000,5000000"), ",", fixed = TRUE)[[1]])

dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

# Check Playwright availability
playwright_script <- "benchmarks/point_backends/measure_render_v2.mjs"
if (!file.exists(playwright_script)) {
  # Try relative to this script's location
  script_dir <- tryCatch(dirname(normalizePath(sys.frame(1)$ofile)), error = function(e) NULL)
  if (!is.null(script_dir)) {
    playwright_script <- file.path(script_dir, "measure_render_v2.mjs")
  }
}
has_playwright <- system("which node", intern = FALSE, ignore.stdout = TRUE, ignore.stderr = TRUE) == 0 &&
  file.exists(playwright_script)

if (!has_playwright) {
  stop("Node.js and Playwright are required. Run: npm install playwright && npx playwright install chromium")
}
cat("Using Playwright script:", playwright_script, "\n")

# ------------------------------------------------------------------
# Available backends
# ------------------------------------------------------------------
has_pkg <- function(pkg) requireNamespace(pkg, quietly = TRUE)

available_backends <- c("ggplot2")
if (has_pkg("plotly")) available_backends <- c(available_backends, "plotly")
if (has_pkg("rDeckgl")) available_backends <- c(available_backends, "rDeckgl")
if (has_pkg("rMosaic")) available_backends <- c(available_backends, "Mosaic Raster")

cat("Backends:", paste(available_backends, collapse = ", "), "\n")
cat("Replicates:", replicates, "| R timeout:", timeout_sec, "s | Browser timeout:", browser_timeout_ms, "ms\n\n")

# ------------------------------------------------------------------
# Data generation
# ------------------------------------------------------------------
make_points <- function(n, seed) {
  set.seed(seed)
  tibble::tibble(
    x = stats::rnorm(n, mean = 0, sd = 1),
    y = stats::rnorm(n, mean = 0, sd = 1),
    cluster = sample(sprintf("C%02d", 1:8), n, replace = TRUE),
    fill_color = "#4B8BBE"
  )
}

# ------------------------------------------------------------------
# Widget builders (return htmlwidget objects)
# ------------------------------------------------------------------
build_ggplot2 <- function(df) {
  p <- ggplot2::ggplot(df, ggplot2::aes(x = x, y = y, color = cluster)) +
    ggplot2::geom_point(size = 0.3, alpha = 0.7, stroke = 0) +
    ggplot2::theme_void() +
    ggplot2::guides(color = "none")
  # ggplot2 doesn't produce an htmlwidget; we use plotly::ggplotly to make it interactive
  # But for fairness, let's save ggplot as a static HTML with embedded PNG
  list(type = "ggplot", obj = p)
}

build_plotly <- function(df) {
  p <- plotly::plot_ly(
    data = df, x = ~x, y = ~y,
    type = "scattergl", mode = "markers",
    color = ~cluster, showlegend = FALSE,
    marker = list(size = 4, opacity = 0.7)
  )
  list(type = "htmlwidget", obj = plotly::plotly_build(p))
}

build_rdeckgl <- function(df) {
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
    data = list(points = as.data.frame(df[, c("x", "y", "cluster", "fill_color")]))
  ))
}

build_mosaic_raster <- function(df) {
  spec <- list(
    plot = list(list(
      mark = "raster",
      data = list(from = "points"),
      x = "x", y = "y",
      bandwidth = 20
    )),
    width = 800, height = 600
  )
  list(type = "htmlwidget", obj = rMosaic::mosaic(
    spec = spec,
    data = list(points = as.data.frame(df[, c("x", "y")])),
    backend = "wasm"
  ))
}

builders <- list(
  ggplot2 = build_ggplot2,
  plotly = build_plotly,
  rDeckgl = build_rdeckgl,
  `Mosaic Raster` = build_mosaic_raster
)
builders <- builders[available_backends]

# ------------------------------------------------------------------
# Save widget to HTML and measure browser render time
# ------------------------------------------------------------------
save_and_measure <- function(result, html_path, expected_rows) {
  if (result$type == "ggplot") {
    # Save ggplot as self-contained HTML with embedded image
    tmp_png <- tempfile(fileext = ".png")
    ggplot2::ggsave(tmp_png, plot = result$obj, width = 8, height = 6, dpi = 150)
    png_b64 <- base64enc::base64encode(tmp_png)
    html_content <- sprintf(
      '<!DOCTYPE html><html><body><img src="data:image/png;base64,%s" style="width:100%%"></body></html>',
      png_b64
    )
    writeLines(html_content, html_path)
    unlink(tmp_png)
  } else {
    htmlwidgets::saveWidget(result$obj, html_path, selfcontained = TRUE)
  }

  # Measure browser render time with Playwright
  cmd <- sprintf("node %s %s %d %d 2>/dev/null",
                  shQuote(playwright_script), shQuote(html_path), browser_timeout_ms,
                  as.integer(expected_rows))
  json_out <- tryCatch(
    system(cmd, intern = TRUE, timeout = timeout_sec + 10),
    error = function(e) NA_character_,
    warning = function(w) NA_character_
  )

  if (is.na(json_out[1]) || length(json_out) == 0) {
    return(list(render_ms = NA_real_, success = FALSE, method = "error"))
  }

  tryCatch(
    jsonlite::fromJSON(json_out[length(json_out)]),
    error = function(e) list(render_ms = NA_real_, success = FALSE, method = "parse_error")
  )
}

# ------------------------------------------------------------------
# Main benchmark loop (incremental save)
# ------------------------------------------------------------------
raw_path <- file.path(out_dir, "e2e_raw_results.csv")
header_written <- FALSE
all_results <- list()
tmp_dir <- tempdir()

for (n in n_points) {
  fail_count <- setNames(rep(0L, length(builders)), names(builders))
  skip_methods <- character(0)

  block_results <- list()

  for (rep_id in seq_len(replicates)) {
    seed <- 1000L + rep_id + as.integer(n)
    df <- make_points(n = n, seed = seed)

    for (method in names(builders)) {
      if (method %in% skip_methods) {
        block_results[[length(block_results) + 1L]] <- tibble::tibble(
          method = method, n_points = n, replicate = rep_id,
          build_ms = NA_real_, render_ms = NA_real_, total_ms = NA_real_,
          payload_bytes = NA_real_, render_method = "SKIPPED",
          ok = FALSE, error = "SKIPPED (prior failures)"
        )
        next
      }

      cat(sprintf("  n=%s  method=%-14s  rep=%d/%d",
                   scales::comma(n), method, rep_id, replicates))

      # 1) R-side build with timeout
      build_result <- tryCatch({
        setTimeLimit(cpu = timeout_sec, elapsed = timeout_sec, transient = TRUE)
        on.exit(setTimeLimit(cpu = Inf, elapsed = Inf, transient = FALSE), add = TRUE)
        t0 <- proc.time()
        widget <- builders[[method]](df)
        build_ms <- (proc.time() - t0)[["elapsed"]] * 1000
        setTimeLimit(cpu = Inf, elapsed = Inf, transient = FALSE)
        list(widget = widget, build_ms = build_ms, error = NA_character_)
      }, error = function(e) {
        setTimeLimit(cpu = Inf, elapsed = Inf, transient = FALSE)
        list(widget = NULL, build_ms = NA_real_, error = conditionMessage(e))
      })

      if (!is.na(build_result$error)) {
        cat(sprintf("  BUILD FAILED: %s\n", build_result$error))
        fail_count[[method]] <- fail_count[[method]] + 1L
        if (fail_count[[method]] >= 2L) {
          skip_methods <- c(skip_methods, method)
          cat(sprintf("    -> %s skipped for remaining reps at n=%s\n", method, scales::comma(n)))
        }
        block_results[[length(block_results) + 1L]] <- tibble::tibble(
          method = method, n_points = n, replicate = rep_id,
          build_ms = NA_real_, render_ms = NA_real_, total_ms = NA_real_,
          payload_bytes = NA_real_, render_method = "build_failed",
          ok = FALSE, error = build_result$error
        )
        next
      }

      # 2) Payload size
      payload_bytes <- as.numeric(length(serialize(build_result$widget$obj, NULL, version = 3)))

      # 3) Save to HTML and measure browser render
      html_path <- file.path(tmp_dir, sprintf("bench_%s_%d_%d.html", gsub(" ", "_", method), n, rep_id))
      browser_result <- tryCatch(
        save_and_measure(build_result$widget, html_path, n),
        error = function(e) list(render_ms = NA_real_, success = FALSE, method = "save_error")
      )
      unlink(html_path)

      render_ms <- if (isTRUE(browser_result$success)) browser_result$render_ms else NA_real_
      total_ms <- if (!is.na(render_ms)) build_result$build_ms + render_ms else NA_real_
      ok <- !is.na(total_ms)

      cat(sprintf("  build=%5.0fms  render=%5.0fms  total=%5.0fms  [%s]\n",
                   build_result$build_ms, render_ms %||% -1, total_ms %||% -1,
                   browser_result$method %||% "?"))

      if (!ok) {
        fail_count[[method]] <- fail_count[[method]] + 1L
        if (fail_count[[method]] >= 2L) {
          skip_methods <- c(skip_methods, method)
          cat(sprintf("    -> %s skipped for remaining reps at n=%s\n", method, scales::comma(n)))
        }
      } else {
        fail_count[[method]] <- 0L
      }

      block_results[[length(block_results) + 1L]] <- tibble::tibble(
        method = method, n_points = n, replicate = rep_id,
        build_ms = build_result$build_ms, render_ms = render_ms,
        total_ms = total_ms, payload_bytes = payload_bytes,
        render_method = browser_result$method %||% NA_character_,
        ok = ok, error = if (ok) NA_character_ else (browser_result$error %||% "render_failed")
      )
    }
  }

  block_df <- dplyr::bind_rows(block_results)
  all_results[[length(all_results) + 1L]] <- block_df

  readr::write_csv(block_df, raw_path, append = header_written, col_names = !header_written)
  if (!header_written) header_written <- TRUE
  cat(sprintf("  [saved n=%s to %s]\n\n", scales::comma(n), raw_path))
}

raw_results <- dplyr::bind_rows(all_results)

# ------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------
summary_e2e <- raw_results %>%
  filter(ok) %>%
  group_by(method, n_points) %>%
  summarise(
    n = n(),
    mean_build_ms = mean(build_ms, na.rm = TRUE),
    mean_render_ms = mean(render_ms, na.rm = TRUE),
    mean_total_ms = mean(total_ms, na.rm = TRUE),
    mean_payload_bytes = mean(payload_bytes, na.rm = TRUE),
    .groups = "drop"
  )

summary_path <- file.path(out_dir, "e2e_summary.csv")
readr::write_csv(summary_e2e, summary_path)

cat("\nEnd-to-end benchmark completed. Outputs:\n")
cat(" - ", raw_path, "\n", sep = "")
cat(" - ", summary_path, "\n", sep = "")
cat("\nSummary:\n")
print(summary_e2e %>% select(method, n_points, n, mean_build_ms, mean_render_ms, mean_total_ms), n = 50)
