#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(dplyr)
  library(purrr)
  library(tidyr)
  library(ggplot2)
})

required_pkgs <- c("readr", "tibble", "scales", "jsonlite")
missing_pkgs <- required_pkgs[!vapply(required_pkgs, requireNamespace, logical(1), quietly = TRUE)]
if (length(missing_pkgs) > 0L) {
  stop(
    "Missing required package(s): ",
    paste(missing_pkgs, collapse = ", "),
    ". Install them before running this script."
  )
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
out_dir <- parse_arg("out", "benchmarks/point_backends/outputs")

timeout_sec <- as.numeric(parse_arg("timeout", "120"))
run_status <- parse_arg("status", "pilot")
n_points <- as.integer(strsplit(parse_arg("n", "1000,5000,10000,50000,100000,250000,500000,1000000,5000000,10000000"), ",", fixed = TRUE)[[1]])
if (any(!is.finite(n_points)) || any(n_points <= 0)) {
  stop("Invalid --n argument. Use a comma-separated list of positive integers.")
}
if (replicates < 2L) {
  stop("Use at least 2 replicates.")
}
if (bootstrap_iters < 200L) {
  stop("Use at least 200 bootstrap iterations.")
}

dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

has_pkg <- function(pkg) {
  requireNamespace(pkg, quietly = TRUE)
}

available_backends <- c("ggplot2")
if (has_pkg("plotly")) available_backends <- c(available_backends, "plotly")
if (has_pkg("rDeckgl")) available_backends <- c(available_backends, "rDeckgl")
if (has_pkg("rMosaic")) available_backends <- c(available_backends, "rMosaic")

if (length(available_backends) < 2L) {
  stop(
    "Need at least two available backends. Install one or more of: plotly, rDeckgl, rMosaic"
  )
}

cat("Backends to benchmark:\n")
cat(" -", paste(available_backends, collapse = "\n - "), "\n\n")

make_points <- function(n, seed) {
  set.seed(seed)
  tibble::tibble(
    x = stats::rnorm(n, mean = 0, sd = 1),
    y = stats::rnorm(n, mean = 0, sd = 1),
    cluster = sample(sprintf("C%02d", 1:8), n, replace = TRUE),
    fill_color = "#4B8BBE"
  )
}

serialize_size_bytes <- function(x) {
  length(serialize(x, NULL, version = 3))
}

# The R-serialized widget is not what reaches the browser (SIZE-01), and a size
# number means nothing without the transport that produced it (SIZE-04/NEW-03).
# Report the JSON spec that actually travels alongside the object size, and name
# the transport: every builder here calls deckgl() without a data_dir, so the rows
# are inlined into the spec rather than externalized to a sidecar.
widget_size_parts <- function(obj) {
  spec <- obj$x$spec
  if (is.null(spec)) {
    return(list(
      payload_bytes = as.numeric(serialize_size_bytes(obj)),
      spec_json_bytes = NA_real_,
      data_transport = NA_character_
    ))
  }
  json_bytes <- tryCatch(
    as.numeric(nchar(jsonlite::toJSON(spec, auto_unbox = TRUE, null = "null"), type = "bytes")),
    error = function(e) NA_real_
  )
  list(
    payload_bytes = as.numeric(serialize_size_bytes(obj)),
    spec_json_bytes = json_bytes,
    data_transport = "inline"
  )
}

build_ggplot2 <- function(df) {
  p <- ggplot2::ggplot(df, ggplot2::aes(x = x, y = y, color = cluster)) +
    ggplot2::geom_point(size = 0.3, alpha = 0.7, stroke = 0) +
    ggplot2::theme_void() +
    ggplot2::guides(color = "none")
  ggplot2::ggplot_build(p)
}

build_plotly <- function(df) {
  p <- plotly::plot_ly(
    data = df,
    x = ~x,
    y = ~y,
    type = "scattergl",
    mode = "markers",
    color = ~cluster,
    showlegend = FALSE,
    marker = list(size = 4, opacity = 0.7)
  )
  plotly::plotly_build(p)
}

build_rdeckgl <- function(df) {
  spec <- list(
    initialViewState = list(
      target = list(mean(df$x), mean(df$y), 0),
      zoom = 0
    ),
    views = list(
      list(
        "@@type" = "OrthographicView",
        controller = TRUE,
        flipY = FALSE
      )
    ),
    layers = list(
      list(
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
      )
    )
  )

  rDeckgl::deckgl(
    spec = spec,
    data = list(points = as.data.frame(df[, c("x", "y", "cluster", "fill_color")]))
  )
}

build_rmosaic <- function(df) {
  spec <- list(
    plot = list(
      list(
        mark = "dot",
        data = list(from = "points"),
        x = "x",
        y = "y",
        r = 1.5,
        fill = "fill_color",
        opacity = 0.9
      )
    ),
    colorScale = "identity",
    margin = 0,
    yReverse = FALSE
  )

  rMosaic::mosaic(
    spec = spec,
    data = list(points = as.data.frame(df[, c("x", "y", "fill_color")])) ,
    backend = "wasm"
  )
}

builders <- list(
  ggplot2 = build_ggplot2,
  plotly = build_plotly,
  rDeckgl = build_rdeckgl,
  rMosaic = build_rmosaic
)
builders <- builders[available_backends]

measure_once <- function(method, df, timeout = timeout_sec) {
  gc(verbose = FALSE)

  result <- tryCatch(
    {
      setTimeLimit(cpu = timeout, elapsed = timeout, transient = TRUE)
      on.exit(setTimeLimit(cpu = Inf, elapsed = Inf, transient = FALSE), add = TRUE)
      t <- system.time({
        obj <- builders[[method]](df)
      })[["elapsed"]]
      parts <- widget_size_parts(obj)
      list(
        elapsed_ms = as.numeric(t) * 1000,
        payload_bytes = parts$payload_bytes,
        spec_json_bytes = parts$spec_json_bytes,
        data_transport = parts$data_transport,
        error = NA_character_
      )
    },
    error = function(e) {
      setTimeLimit(cpu = Inf, elapsed = Inf, transient = FALSE)
      msg <- conditionMessage(e)
      if (grepl("time limit|timeout|reached elapsed", msg, ignore.case = TRUE)) {
        msg <- paste0("TIMEOUT after ", timeout, "s")
      }
      list(
        elapsed_ms = NA_real_,
        payload_bytes = NA_real_,
        spec_json_bytes = NA_real_,
        data_transport = NA_character_,
        error = msg
      )
    }
  )

  tibble::tibble(
    method = method,
    build_ms = result$elapsed_ms,
    payload_bytes = result$payload_bytes,
    spec_json_bytes = result$spec_json_bytes,
    data_transport = result$data_transport,
    ok = is.na(result$error),
    error = result$error
  )
}

bootstrap_ci <- function(x, conf = 0.95, B = 2000L) {
  x <- x[is.finite(x)]
  if (length(x) < 2L) {
    return(c(lower = NA_real_, upper = NA_real_))
  }
  probs <- c((1 - conf) / 2, 1 - (1 - conf) / 2)
  means <- replicate(B, mean(sample(x, length(x), replace = TRUE)))
  qs <- stats::quantile(means, probs = probs, na.rm = TRUE, names = FALSE)
  c(lower = as.numeric(qs[1]), upper = as.numeric(qs[2]))
}

cat("Running benchmarks...\n")
cat("Timeout per measurement:", timeout_sec, "seconds\n\n")

raw_path <- file.path(out_dir, "raw_benchmark_results.csv")

# Write header once, then append after each n_points block (incremental save)
header_written <- FALSE

all_results <- list()

for (n in n_points) {
  fail_count <- setNames(rep(0L, length(builders)), names(builders))
  skip_methods <- character(0)

  block_results <- purrr::map_dfr(seq_len(replicates), function(rep_id) {
    seed <- 1000L + rep_id + as.integer(n)
    df <- make_points(n = n, seed = seed)

    purrr::map_dfr(names(builders), function(method) {
      if (method %in% skip_methods) {
        return(tibble::tibble(
          method = method, build_ms = NA_real_, payload_bytes = NA_real_,
          spec_json_bytes = NA_real_, data_transport = NA_character_,
          ok = FALSE, error = "SKIPPED (prior failures at this n)",
          n_points = n, replicate = rep_id, seed = seed
        ))
      }
      cat(sprintf("  n=%s  method=%-8s  rep=%d/%d\n", scales::comma(n), method, rep_id, replicates))
      res <- measure_once(method, df) %>%
        dplyr::mutate(n_points = n, replicate = rep_id, seed = seed)
      if (!res$ok[1]) {
        fail_count[[method]] <<- fail_count[[method]] + 1L
        if (fail_count[[method]] >= 2L) {
          skip_methods <<- c(skip_methods, method)
          cat(sprintf("    -> %s skipped for remaining replicates at n=%s (%s)\n",
                      method, scales::comma(n), res$error[1]))
        }
      } else {
        fail_count[[method]] <<- 0L
      }
      res
    })
  })

  all_results[[length(all_results) + 1L]] <- block_results

  # Incremental save: write/append raw results after each n_points block
  readr::write_csv(block_results, raw_path, append = header_written, col_names = !header_written)
  if (!header_written) header_written <- TRUE
  cat(sprintf("  [saved %d rows for n=%s to %s]\n\n", nrow(block_results), scales::comma(n), raw_path))
}

raw_results <- dplyr::bind_rows(all_results)

summary_ci <- raw_results %>%
  filter(ok) %>%
  group_by(method, n_points) %>%
  summarise(
    n = dplyr::n(),
    mean_build_ms = mean(build_ms, na.rm = TRUE),
    sd_build_ms = stats::sd(build_ms, na.rm = TRUE),
    se_build_ms = sd_build_ms / sqrt(n),
    ci95_build_ms = stats::qt(0.975, df = pmax(1, n - 1)) * se_build_ms,
    ci95_build_ms_lower = mean_build_ms - ci95_build_ms,
    ci95_build_ms_upper = mean_build_ms + ci95_build_ms,
    mean_payload_bytes = mean(payload_bytes, na.rm = TRUE),
    mean_spec_json_bytes = mean(spec_json_bytes, na.rm = TRUE),
    data_transport = paste(unique(stats::na.omit(data_transport)), collapse = ","),
    sd_payload_bytes = stats::sd(payload_bytes, na.rm = TRUE),
    se_payload_bytes = sd_payload_bytes / sqrt(n),
    ci95_payload_bytes = stats::qt(0.975, df = pmax(1, n - 1)) * se_payload_bytes,
    ci95_payload_bytes_lower = mean_payload_bytes - ci95_payload_bytes,
    ci95_payload_bytes_upper = mean_payload_bytes + ci95_payload_bytes,
    .groups = "drop"
  )

summary_path <- file.path(out_dir, "benchmark_summary_ci95.csv")
readr::write_csv(summary_ci, summary_path)

paired <- raw_results %>%
  filter(ok) %>%
  select(n_points, replicate, method, build_ms) %>%
  tidyr::pivot_wider(names_from = method, values_from = build_ms)

baselines <- intersect(c("ggplot2", "plotly"), names(paired))
comparison_methods <- setdiff(names(builders), baselines)

speedup_rows <- list()
for (baseline in baselines) {
  for (method in comparison_methods) {
    for (n in n_points) {
      sub <- paired %>%
        filter(n_points == n) %>%
        select(all_of(c("replicate", baseline, method))) %>%
        filter(is.finite(.data[[baseline]]), is.finite(.data[[method]]))

      if (nrow(sub) < 3L) {
        next
      }

      ratio <- sub[[baseline]] / sub[[method]]
      ci <- bootstrap_ci(ratio, conf = 0.95, B = bootstrap_iters)

      log_p <- tryCatch(
        stats::t.test(log(sub[[baseline]]), log(sub[[method]]), paired = TRUE)$p.value,
        error = function(e) NA_real_
      )

      speedup_rows[[length(speedup_rows) + 1L]] <- tibble::tibble(
        baseline = baseline,
        method = method,
        n_points = n,
        n = length(ratio),
        mean_speedup = mean(ratio),
        ci95_speedup_lower = ci[["lower"]],
        ci95_speedup_upper = ci[["upper"]],
        paired_log_ttest_p = log_p
      )
    }
  }
}

speedup <- dplyr::bind_rows(speedup_rows)
speedup_path <- file.path(out_dir, "pairwise_speedup_ci95.csv")
readr::write_csv(speedup, speedup_path)

si_path <- file.path(out_dir, "session_info.txt")
writeLines(capture.output(sessionInfo()), con = si_path)

cat("\nBenchmark completed. Outputs:\n")
cat(" - ", raw_path, "\n", sep = "")
cat(" - ", summary_path, "\n", sep = "")
cat(" - ", speedup_path, "\n", sep = "")
cat(" - ", si_path, "\n", sep = "")

write_run_manifest(
  out_dir, run_status, "benchmark_visual_backends.R",
  extra = list(replicates = replicates, n_points = n_points, bootstrap = bootstrap_iters)
)
