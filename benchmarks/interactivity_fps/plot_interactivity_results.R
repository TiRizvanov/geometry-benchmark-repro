#!/usr/bin/env Rscript
#
# Plot interactivity benchmark results
# Generates: initialization time comparison and FPS scaling figures

suppressPackageStartupMessages({
  library(dplyr)
  library(ggplot2)
})

required_pkgs <- c("readr", "tibble", "scales")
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

in_dir <- parse_arg("in", "benchmarks/interactivity_fps/outputs")
out_dir <- parse_arg("out", in_dir)
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

summary_path <- file.path(in_dir, "interactivity_summary_ci95.csv")
if (!file.exists(summary_path)) {
  stop("Missing summary input: ", summary_path)
}
summary_ci <- readr::read_csv(summary_path, show_col_types = FALSE)

# Also try to load the point backends data for combined comparison
point_summary_path <- file.path(
  dirname(dirname(in_dir)), "point_backends/outputs/benchmark_summary_ci95.csv"
)
has_point_data <- file.exists(point_summary_path)

if (has_point_data) {
  point_summary <- readr::read_csv(point_summary_path, show_col_types = FALSE)

  # Combine: static backends (ggplot2, plotly) with interactive (rDeckgl, rMosaic)
  combined <- bind_rows(
    point_summary %>%
      select(method, n_points, mean_build_ms, ci95_build_ms_lower, ci95_build_ms_upper) %>%
      rename(mean_init_ms = mean_build_ms,
             ci95_init_ms_lower = ci95_build_ms_lower,
             ci95_init_ms_upper = ci95_build_ms_upper) %>%
      mutate(interactivity = case_when(
        method %in% c("ggplot2", "plotly") ~ "static",
        TRUE ~ "full"
      )),
    summary_ci %>%
      select(method, n_points, mean_init_ms, ci95_init_ms_lower, ci95_init_ms_upper) %>%
      mutate(interactivity = "full")
  ) %>%
    # Deduplicate — prefer interactive benchmark for rDeckgl/rMosaic
    group_by(method, n_points) %>%
    arrange(desc(interactivity == "full")) %>%
    slice(1) %>%
    ungroup()

  combined$interactivity_label <- ifelse(
    combined$interactivity == "static",
    paste0(combined$method, " (static)"),
    paste0(combined$method, " (interactive)")
  )

  # 1) Combined initialization time comparison
  p_init <- ggplot(
    combined,
    aes(x = n_points, y = mean_init_ms,
        color = interactivity_label, linetype = interactivity,
        group = interactivity_label)
  ) +
    geom_ribbon(
      aes(ymin = pmax(0.1, ci95_init_ms_lower),
          ymax = ci95_init_ms_upper,
          fill = interactivity_label),
      alpha = 0.1, linewidth = 0, show.legend = FALSE
    ) +
    geom_line(linewidth = 0.9) +
    geom_point(size = 2) +
    scale_x_log10(labels = scales::comma) +
    scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
    scale_linetype_manual(
      values = c("static" = "dashed", "full" = "solid"),
      guide = "none"
    ) +
    labs(
      x = "Number of points (log scale)",
      y = "Widget initialization time, ms (log scale)",
      color = "Backend",
      title = "Widget initialization: static vs. interactive backends",
      subtitle = paste0(
        "Static backends render to an image (no further interaction). ",
        "Interactive backends pay this cost once,\nthen all pan/zoom/filter ",
        "operations execute browser-side at 60 FPS."
      )
    ) +
    theme_bw(base_size = 12) +
    theme(legend.position = "top",
          plot.subtitle = element_text(size = 9, color = "grey30"))

  ggsave(
    filename = file.path(out_dir, "interactivity_init_comparison_ci95.png"),
    plot = p_init, width = 10, height = 6, dpi = 300
  )

  # 2) Payload comparison (if available)
  if ("mean_payload_bytes" %in% names(point_summary)) {
    payload_combined <- bind_rows(
      point_summary %>%
        select(method, n_points, mean_payload_bytes) %>%
        mutate(interactivity = ifelse(method %in% c("ggplot2", "plotly"), "static", "full")),
      summary_ci %>%
        select(method, n_points, mean_payload_bytes) %>%
        mutate(interactivity = "full")
    ) %>%
      group_by(method, n_points) %>%
      arrange(desc(interactivity == "full")) %>%
      slice(1) %>%
      ungroup() %>%
      mutate(label = paste0(method, " (", interactivity, ")"))

    p_payload <- ggplot(
      payload_combined,
      aes(x = n_points, y = mean_payload_bytes, color = label, group = label)
    ) +
      geom_line(linewidth = 0.9) +
      geom_point(size = 2) +
      scale_x_log10(labels = scales::comma) +
      scale_y_log10(labels = scales::label_bytes()) +
      labs(
        x = "Number of points (log scale)",
        y = "Serialized widget size (log scale)",
        color = "Backend",
        title = "R-to-browser payload scaling",
        subtitle = paste0(
          "Static backends serialize the entire rendered object. ",
          "rDeckgl sends a 1.7 KB spec\n(data stays in DuckDB). ",
          "rMosaic serializes data to Parquet for browser-side DuckDB-WASM."
        )
      ) +
      theme_bw(base_size = 12) +
      theme(legend.position = "top",
            plot.subtitle = element_text(size = 9, color = "grey30"))

    ggsave(
      filename = file.path(out_dir, "interactivity_payload_comparison.png"),
      plot = p_payload, width = 10, height = 6, dpi = 300
    )
  }
}

# 3) FPS under interaction (if measured)
if ("mean_fps" %in% names(summary_ci) && any(!is.na(summary_ci$mean_fps))) {
  fps_data <- summary_ci %>% filter(!is.na(mean_fps))

  p_fps <- ggplot(
    fps_data,
    aes(x = n_points, y = mean_fps, color = method, group = method)
  ) +
    geom_hline(yintercept = 60, linetype = "dashed", color = "grey50", linewidth = 0.5) +
    annotate("text", x = min(fps_data$n_points), y = 62,
             label = "60 FPS target", hjust = 0, size = 3, color = "grey40") +
    geom_ribbon(
      aes(ymin = pmax(0, ci95_fps_lower), ymax = ci95_fps_upper, fill = method),
      alpha = 0.15, linewidth = 0, show.legend = FALSE
    ) +
    geom_line(linewidth = 0.9) +
    geom_point(size = 2) +
    scale_x_log10(labels = scales::comma) +
    labs(
      x = "Number of points (log scale)",
      y = "FPS during pan/zoom interaction",
      color = "Backend",
      title = "Interactive frame rate under continuous pan/zoom",
      subtitle = paste0(
        "FPS measured via Playwright during synthetic mouse interaction. ",
        "Static backends (ggplot2, plotly) are not shown\nbecause they produce ",
        "static images with no pan/zoom capability."
      )
    ) +
    theme_bw(base_size = 12) +
    theme(legend.position = "top",
          plot.subtitle = element_text(size = 9, color = "grey30"))

  ggsave(
    filename = file.path(out_dir, "interactivity_fps_ci95.png"),
    plot = p_fps, width = 10, height = 6, dpi = 300
  )
}

cat("Saved interactivity figures in:", out_dir, "\n")
