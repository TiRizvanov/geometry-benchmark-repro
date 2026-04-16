#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(dplyr)
  library(ggplot2)
})

required_pkgs <- c("readr", "tibble", "scales")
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

in_dir <- parse_arg("in", "benchmarks/point_backends/outputs")
out_dir <- parse_arg("out", in_dir)
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

summary_path <- file.path(in_dir, "benchmark_summary_ci95.csv")
speedup_path <- file.path(in_dir, "pairwise_speedup_ci95.csv")

if (!file.exists(summary_path)) {
  stop("Missing summary input: ", summary_path)
}

summary_ci <- readr::read_csv(summary_path, show_col_types = FALSE)
speedup <- if (file.exists(speedup_path)) {
  readr::read_csv(speedup_path, show_col_types = FALSE)
} else {
  tibble::tibble()
}

method_levels <- unique(summary_ci$method)
summary_ci$method <- factor(summary_ci$method, levels = method_levels)

runtime_plot <- ggplot(
  summary_ci,
  aes(x = n_points, y = mean_build_ms, color = method, fill = method, group = method)
) +
  geom_ribbon(
    aes(ymin = pmax(1e-9, ci95_build_ms_lower), ymax = ci95_build_ms_upper),
    alpha = 0.15,
    linewidth = 0,
    show.legend = FALSE
  ) +
  geom_line(linewidth = 0.9) +
  geom_point(size = 2) +
  scale_x_log10(labels = scales::comma) +
  scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
  labs(
    x = "Number of points (log10)",
    y = "Build time, ms (log10)",
    title = "Backend build time scaling",
    subtitle = "Mean with 95% CI across replicates"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "top")

ggplot2::ggsave(
  filename = file.path(out_dir, "benchmark_runtime_ci95.png"),
  plot = runtime_plot,
  width = 9,
  height = 5,
  dpi = 300
)

payload_plot <- ggplot(
  summary_ci,
  aes(x = n_points, y = mean_payload_bytes, color = method, fill = method, group = method)
) +
  geom_ribbon(
    aes(ymin = pmax(1, ci95_payload_bytes_lower), ymax = ci95_payload_bytes_upper),
    alpha = 0.15,
    linewidth = 0,
    show.legend = FALSE
  ) +
  geom_line(linewidth = 0.9) +
  geom_point(size = 2) +
  scale_x_log10(labels = scales::comma) +
  scale_y_log10(labels = scales::label_number(scale_cut = scales::cut_short_scale())) +
  labs(
    x = "Number of points (log10)",
    y = "Serialized object size, bytes (log10)",
    title = "Payload scaling",
    subtitle = "Mean with 95% CI across replicates"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "top")

ggplot2::ggsave(
  filename = file.path(out_dir, "benchmark_payload_ci95.png"),
  plot = payload_plot,
  width = 9,
  height = 5,
  dpi = 300
)

if (nrow(speedup) > 0) {
  speedup$comparison <- paste0(speedup$baseline, " / ", speedup$method)

  speedup_plot <- ggplot(
    speedup,
    aes(x = n_points, y = mean_speedup, color = comparison, group = comparison)
  ) +
    geom_hline(yintercept = 1, linetype = 2, color = "grey40") +
    geom_errorbar(
      aes(ymin = ci95_speedup_lower, ymax = ci95_speedup_upper),
      width = 0,
      alpha = 0.7
    ) +
    geom_line(linewidth = 0.9) +
    geom_point(size = 2) +
    scale_x_log10(labels = scales::comma) +
    scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
    labs(
      x = "Number of points (log10)",
      y = "Speedup ratio (log10)",
      title = "Pairwise speedup relative to baseline backends",
      subtitle = "Mean speedup with bootstrap 95% CI"
    ) +
    theme_bw(base_size = 12) +
    theme(legend.position = "top")

  ggplot2::ggsave(
    filename = file.path(out_dir, "benchmark_speedup_ci95.png"),
    plot = speedup_plot,
    width = 9,
    height = 5,
    dpi = 300
  )
}

cat("Saved benchmark figures in:", out_dir, "\n")
