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

in_dir <- parse_arg("in", "benchmarks/geometry_geoarrow/outputs")
out_dir <- parse_arg("out", in_dir)
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

summary_path <- file.path(in_dir, "geometry4_benchmark_summary_ci95.csv")
speedup_path <- file.path(in_dir, "geometry4_pairwise_speedup_ci95.csv")

if (!file.exists(summary_path)) {
  stop("Missing summary input: ", summary_path)
}

summary_ci <- readr::read_csv(summary_path, show_col_types = FALSE)
speedup <- if (file.exists(speedup_path)) {
  readr::read_csv(speedup_path, show_col_types = FALSE)
} else {
  tibble::tibble()
}

label_map <- c(
  deckgl_query_direct_custom_decoder = "Direct query + custom decoder",
  deckgl_query_st_aswkb = "Query ST_AsWKB + deck.gl",
  deckgl_arrow_file_geoarrow = "Arrow IPC file + GeoArrow layer",
  deckgl_geoparquet_file = "GeoParquet file + GeoArrow layer",
  deckgl_geoarrow_wkb = "GeoArrow WKB",
  deckgl_geoarrow_polygon2d = "GeoArrow Polygon2D",
  deckgl_geoarrow_wkb_direct = "GeoArrow WKB (direct)"
)

summary_ci <- summary_ci %>%
  mutate(
    approach_label = dplyr::coalesce(unname(label_map[approach]), approach),
    mean_end_to_end_ms_safe = pmax(mean_end_to_end_ms, 1e-9),
    mean_db_sql_ms_safe = pmax(mean_db_sql_ms, 1e-9),
    mean_payload_bytes_safe = pmax(mean_payload_bytes, 1),
    ci95_end_to_end_ms_lower_safe = pmax(ci95_end_to_end_ms_lower, 1e-9),
    ci95_end_to_end_ms_upper_safe = pmax(ci95_end_to_end_ms_upper, 1e-9),
    ci95_db_sql_ms_lower_safe = pmax(ci95_db_sql_ms_lower, 1e-9),
    ci95_db_sql_ms_upper_safe = pmax(ci95_db_sql_ms_upper, 1e-9),
    ci95_payload_bytes_lower_safe = pmax(ci95_payload_bytes_lower, 1),
    ci95_payload_bytes_upper_safe = pmax(ci95_payload_bytes_upper, 1)
  )

approach_levels <- unique(summary_ci$approach_label)
summary_ci$approach_label <- factor(summary_ci$approach_label, levels = approach_levels)

p_end <- ggplot(
  summary_ci,
  aes(
    x = n_polygons,
    y = mean_end_to_end_ms_safe,
    color = approach_label,
    fill = approach_label,
    group = approach_label
  )
) +
  geom_ribbon(
    aes(ymin = ci95_end_to_end_ms_lower_safe, ymax = ci95_end_to_end_ms_upper_safe),
    alpha = 0.15,
    linewidth = 0,
    show.legend = FALSE
  ) +
  geom_line(linewidth = 0.9) +
  geom_point(size = 2) +
  scale_x_log10(labels = scales::comma) +
  scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
  labs(
    x = "Number of polygons",
    y = "End-to-end preparation time, ms",
    title = "Geometry pipeline runtime (4 requested paths)",
    subtitle = "Mean with 95% CI"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "top")

ggsave(
  filename = file.path(out_dir, "geometry4_end_to_end_ci95.png"),
  plot = p_end,
  width = 9,
  height = 5,
  dpi = 300
)

p_payload <- ggplot(
  summary_ci,
  aes(
    x = n_polygons,
    y = mean_payload_bytes_safe,
    color = approach_label,
    fill = approach_label,
    group = approach_label
  )
) +
  geom_ribbon(
    aes(ymin = ci95_payload_bytes_lower_safe, ymax = ci95_payload_bytes_upper_safe),
    alpha = 0.15,
    linewidth = 0,
    show.legend = FALSE
  ) +
  geom_line(linewidth = 0.9) +
  geom_point(size = 2) +
  scale_x_log10(labels = scales::comma) +
  scale_y_log10(labels = scales::label_number(scale_cut = scales::cut_short_scale())) +
  labs(
    x = "Number of polygons",
    y = "Geometry payload size, bytes",
    title = "Geometry payload scaling (4 requested paths)",
    subtitle = "Mean with 95% CI"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "top")

ggsave(
  filename = file.path(out_dir, "geometry4_payload_ci95.png"),
  plot = p_payload,
  width = 9,
  height = 5,
  dpi = 300
)

p_sql <- ggplot(
  summary_ci,
  aes(
    x = n_polygons,
    y = mean_db_sql_ms_safe,
    color = approach_label,
    fill = approach_label,
    group = approach_label
  )
) +
  geom_ribbon(
    aes(ymin = ci95_db_sql_ms_lower_safe, ymax = ci95_db_sql_ms_upper_safe),
    alpha = 0.15,
    linewidth = 0,
    show.legend = FALSE
  ) +
  geom_line(linewidth = 0.9) +
  geom_point(size = 2) +
  scale_x_log10(labels = scales::comma) +
  scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
  labs(
    x = "Number of polygons",
    y = "Data extraction/export time, ms",
    title = "Geometry extraction/export cost",
    subtitle = "Mean with 95% CI"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "top")

ggsave(
  filename = file.path(out_dir, "geometry4_db_sql_ci95.png"),
  plot = p_sql,
  width = 9,
  height = 5,
  dpi = 300
)

if (nrow(speedup) > 0) {
  speedup <- speedup %>%
    mutate(
      baseline_label = dplyr::coalesce(unname(label_map[baseline]), baseline),
      method_label = dplyr::coalesce(unname(label_map[method]), method),
      comparison = paste0(baseline_label, " / ", method_label),
      mean_speedup_safe = pmax(mean_speedup, 1e-9),
      ci95_speedup_lower_safe = pmax(ci95_speedup_lower, 1e-9),
      ci95_speedup_upper_safe = pmax(ci95_speedup_upper, 1e-9)
    )

  p_speed <- ggplot(
    speedup,
    aes(x = n_polygons, y = mean_speedup_safe, color = comparison, group = comparison)
  ) +
    geom_hline(yintercept = 1, linetype = 2, color = "grey40") +
    geom_errorbar(
      aes(ymin = ci95_speedup_lower_safe, ymax = ci95_speedup_upper_safe),
      width = 0,
      alpha = 0.7
    ) +
    geom_line(linewidth = 0.9) +
    geom_point(size = 2) +
    scale_x_log10(labels = scales::comma) +
    scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
    labs(
      x = "Number of polygons",
      y = "Speedup ratio",
      title = "Pairwise speedup (4 requested paths)",
      subtitle = "Mean speedup with bootstrap 95% CI"
    ) +
    theme_bw(base_size = 12) +
    theme(legend.position = "top")

  ggsave(
    filename = file.path(out_dir, "geometry4_pairwise_speedup_ci95.png"),
    plot = p_speed,
    width = 10,
    height = 6,
    dpi = 300
  )
}

cat("Saved geometry4 benchmark figures in:", out_dir, "\n")
