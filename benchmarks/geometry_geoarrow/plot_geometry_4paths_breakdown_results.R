#!/usr/bin/env Rscript

suppressPackageStartupMessages({
  library(dplyr)
  library(ggplot2)
  library(tidyr)
  library(readr)
  library(scales)
})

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

summary_path <- file.path(in_dir, "geometry4_breakdown_summary_ci95.csv")
if (!file.exists(summary_path)) {
  stop("Missing summary input: ", summary_path)
}

summary_ci <- readr::read_csv(summary_path, show_col_types = FALSE)

label_map <- c(
  deckgl_query_direct_custom_decoder = "Direct + decoder",
  deckgl_query_st_aswkb = "Query ST_AsWKB",
  deckgl_arrow_file_geoarrow = "Arrow file",
  deckgl_geoparquet_file = "GeoParquet file",
  deckgl_geoarrow_wkb = "GeoArrow WKB",
  deckgl_geoarrow_polygon2d = "GeoArrow Polygon2D",
  deckgl_geoarrow_wkb_direct = "GeoArrow WKB (direct)"
)

phase_levels <- c(
  "Query/Export",
  "Transport/Packaging",
  "Decode",
  "Render Setup",
  "Browser First Frame"
)

phase_long <- summary_ci %>%
  mutate(
    approach_label = dplyr::coalesce(unname(label_map[approach]), approach)
  ) %>%
  select(
    approach_label,
    n_polygons,
    mean_query_or_export_ms,
    mean_transport_ms,
    mean_decode_ms,
    mean_render_ms,
    dplyr::any_of("mean_browser_first_frame_ms")
  ) %>%
  tidyr::pivot_longer(
    cols = starts_with("mean_"),
    names_to = "phase",
    values_to = "ms"
  ) %>%
  mutate(
    phase = dplyr::recode(
      phase,
      mean_query_or_export_ms = "Query/Export",
      mean_transport_ms = "Transport/Packaging",
      mean_decode_ms = "Decode",
      mean_render_ms = "Render Setup",
      mean_browser_first_frame_ms = "Browser First Frame"
    ),
    phase = factor(phase, levels = phase_levels)
  ) %>%
  filter(is.finite(ms), ms >= 0)

p_stack <- ggplot(
  phase_long,
  aes(x = factor(n_polygons), y = pmax(ms, 0), fill = phase)
) +
  geom_col(position = position_stack(reverse = TRUE)) +
  facet_wrap(~approach_label) +
  labs(
    x = "Number of polygons",
    y = "Mean phase time (ms)",
    title = "Geometry 4-path phase breakdown",
    subtitle = "Stacked means by query/export, transport, decode, render setup"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "top") +
  guides(fill = guide_legend(reverse = FALSE))

ggsave(
  filename = file.path(out_dir, "geometry4_breakdown_stacked_ms.png"),
  plot = p_stack,
  width = 11,
  height = 7,
  dpi = 300
)

p_compare <- ggplot(
  phase_long,
  aes(x = approach_label, y = pmax(ms, 0), fill = phase)
) +
  geom_col(position = position_stack(reverse = TRUE)) +
  facet_wrap(~paste0("n = ", scales::comma(n_polygons)), scales = "free_x") +
  coord_flip() +
  labs(
    x = NULL,
    y = "Mean phase time (ms)",
    title = "Phase breakdown by method",
    subtitle = "All approaches compared at each polygon count"
  ) +
  theme_bw(base_size = 12) +
  theme(legend.position = "top") +
  guides(fill = guide_legend(reverse = FALSE))

ggsave(
  filename = file.path(out_dir, "geometry4_breakdown_compare_methods.png"),
  plot = p_compare,
  width = 12,
  height = 8,
  dpi = 300
)

summary_ci <- summary_ci %>%
  mutate(
    approach_label = dplyr::coalesce(unname(label_map[approach]), approach),
    mean_total_ms_safe = pmax(mean_total_ms, 1e-9),
    ci95_total_ms_lower_safe = pmax(ci95_total_ms_lower, 1e-9),
    ci95_total_ms_upper_safe = pmax(ci95_total_ms_upper, 1e-9)
  )

p_total <- ggplot(
  summary_ci,
  aes(
    x = n_polygons,
    y = mean_total_ms_safe,
    color = approach_label,
    fill = approach_label,
    group = approach_label
  )
) +
  geom_ribbon(
    aes(ymin = ci95_total_ms_lower_safe, ymax = ci95_total_ms_upper_safe),
    alpha = 0.15,
    linewidth = 0,
    show.legend = FALSE
  ) +
  geom_line(linewidth = 0.9) +
  geom_point(size = 2) +
  scale_x_log10(
    breaks = sort(unique(summary_ci$n_polygons)),
    labels = scales::comma
  ) +
  scale_y_log10(
    breaks = scales::breaks_log(n = 6),
    labels = scales::label_number(accuracy = 0.1)
  ) +
  annotation_logticks(sides = "lb") +
  labs(
    x = "Number of polygons",
    y = "Total mean time (ms)",
    title = "Geometry 4-path total time",
    subtitle = "Mean total with 95% CI"
  ) +
  theme_bw(base_size = 12) +
  theme(
    legend.position = "bottom",
    legend.title = element_blank()
  ) +
  guides(
    color = guide_legend(nrow = 2, byrow = TRUE),
    fill = "none"
  )

ggsave(
  filename = file.path(out_dir, "geometry4_breakdown_total_ci95.png"),
  plot = p_total,
  width = 11,
  height = 6.5,
  dpi = 300
)

raw_path <- file.path(in_dir, "geometry4_breakdown_raw.csv")
if (file.exists(raw_path)) {
  raw_df <- readr::read_csv(raw_path, show_col_types = FALSE) %>%
    filter(ok) %>%
    mutate(
      approach_label = dplyr::coalesce(unname(label_map[approach]), approach)
    )

  phase_ci <- raw_df %>%
    select(
      approach_label,
      n_polygons,
      query_or_export_ms,
      transport_ms,
      decode_ms,
      render_ms,
      dplyr::any_of("browser_first_frame_ms")
    ) %>%
    pivot_longer(
      cols = -c(approach_label, n_polygons),
      names_to = "phase_raw",
      values_to = "ms"
    ) %>%
    mutate(
      phase = dplyr::recode(
        phase_raw,
        query_or_export_ms = "Query/Export",
        transport_ms = "Transport/Packaging",
        decode_ms = "Decode",
        render_ms = "Render Setup",
        browser_first_frame_ms = "Browser First Frame"
      ),
      phase = factor(phase, levels = phase_levels)
    ) %>%
    filter(is.finite(ms), ms > 0) %>%
    group_by(approach_label, n_polygons, phase) %>%
    summarise(
      n = dplyr::n(),
      mean_ms = mean(ms, na.rm = TRUE),
      sd_ms = sd(ms, na.rm = TRUE),
      se_ms = sd_ms / sqrt(n),
      ci95_ms = stats::qt(0.975, df = pmax(1, n - 1)) * se_ms,
      ci95_ms_lower = pmax(mean_ms - ci95_ms, 1e-9),
      ci95_ms_upper = pmax(mean_ms + ci95_ms, 1e-9),
      .groups = "drop"
    ) %>%
    mutate(mean_ms_safe = pmax(mean_ms, 1e-9))

  if (nrow(phase_ci) > 0L) {
    p_phase_facet <- ggplot(
      phase_ci,
      aes(
        x = n_polygons,
        y = mean_ms_safe,
        color = approach_label,
        fill = approach_label,
        group = approach_label
      )
    ) +
      geom_ribbon(
        aes(ymin = ci95_ms_lower, ymax = ci95_ms_upper),
        alpha = 0.12,
        linewidth = 0,
        show.legend = FALSE
      ) +
      geom_line(linewidth = 0.9) +
      geom_point(size = 2) +
      scale_x_log10(
        breaks = sort(unique(phase_ci$n_polygons)),
        labels = scales::comma
      ) +
      scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
      facet_wrap(~phase, scales = "free_y") +
      labs(
        x = "Number of polygons",
        y = "Mean phase time (ms)",
        title = "Geometry 4-path per-phase CI95 comparison",
        subtitle = "Each panel shows one phase"
      ) +
      theme_bw(base_size = 12) +
      theme(
        legend.position = "bottom",
        legend.title = element_blank()
      ) +
      guides(color = guide_legend(nrow = 2, byrow = TRUE), fill = "none")

    ggsave(
      filename = file.path(out_dir, "geometry4_breakdown_phase_ci95_facet.png"),
      plot = p_phase_facet,
      width = 12,
      height = 8,
      dpi = 300
    )

    phase_values <- phase_ci %>%
      filter(!is.na(phase)) %>%
      distinct(phase) %>%
      arrange(phase) %>%
      pull(phase) %>%
      as.character()

    phase_slug <- function(x) {
      x %>%
        tolower() %>%
        gsub("[^a-z0-9]+", "_", ., perl = TRUE) %>%
        gsub("^_+|_+$", "", ., perl = TRUE)
    }

    for (ph in phase_values) {
      sub <- phase_ci %>% filter(as.character(phase) == ph)
      if (nrow(sub) == 0L) next
      p_one <- ggplot(
        sub,
        aes(
          x = n_polygons,
          y = mean_ms_safe,
          color = approach_label,
          fill = approach_label,
          group = approach_label
        )
      ) +
        geom_ribbon(
          aes(ymin = ci95_ms_lower, ymax = ci95_ms_upper),
          alpha = 0.15,
          linewidth = 0,
          show.legend = FALSE
        ) +
        geom_line(linewidth = 0.9) +
        geom_point(size = 2) +
        scale_x_log10(
          breaks = sort(unique(sub$n_polygons)),
          labels = scales::comma
        ) +
        scale_y_log10(labels = scales::label_number(accuracy = 0.1)) +
        labs(
          x = "Number of polygons",
          y = "Mean phase time (ms)",
          title = paste0("CI95 comparison: ", ph)
        ) +
        theme_bw(base_size = 12) +
        theme(
          legend.position = "bottom",
          legend.title = element_blank()
        ) +
        guides(color = guide_legend(nrow = 2, byrow = TRUE), fill = "none")

      ggsave(
        filename = file.path(out_dir, paste0("geometry4_breakdown_phase_ci95_", phase_slug(ph), ".png")),
        plot = p_one,
        width = 10,
        height = 6,
        dpi = 300
      )
    }
  }
}

cat("Saved geometry4 breakdown figures in:", out_dir, "\n")

if ("mean_browser_first_frame_ms" %in% names(summary_ci)) {
  first_frame_df <- summary_ci %>%
    filter(is.finite(mean_browser_first_frame_ms)) %>%
    mutate(
      approach_label = dplyr::coalesce(unname(label_map[approach]), approach),
      mean_browser_first_frame_ms_safe = pmax(mean_browser_first_frame_ms, 1e-9),
      ci95_browser_first_frame_ms_lower_safe = pmax(ci95_browser_first_frame_ms_lower, 1e-9),
      ci95_browser_first_frame_ms_upper_safe = pmax(ci95_browser_first_frame_ms_upper, 1e-9)
    )

  if (nrow(first_frame_df) > 0L) {
    p_first <- ggplot(
      first_frame_df,
      aes(
        x = n_polygons,
        y = mean_browser_first_frame_ms_safe,
        color = approach_label,
        fill = approach_label,
        group = approach_label
      )
    ) +
      geom_ribbon(
        aes(ymin = ci95_browser_first_frame_ms_lower_safe, ymax = ci95_browser_first_frame_ms_upper_safe),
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
        y = "Browser first-frame time (ms)",
        title = "Geometry 4-path browser first-frame timing",
        subtitle = "Mean first-frame with 95% CI (Playwright headless)"
      ) +
      theme_bw(base_size = 12) +
      theme(legend.position = "top")

    ggsave(
      filename = file.path(out_dir, "geometry4_breakdown_browser_first_frame_ci95.png"),
      plot = p_first,
      width = 9,
      height = 5,
      dpi = 300
    )
  }
}

if ("mean_mem_peak_delta_mb" %in% names(summary_ci)) {
  memory_peak_df <- summary_ci %>%
    filter(is.finite(mean_mem_peak_delta_mb)) %>%
    mutate(
      approach_label = dplyr::coalesce(unname(label_map[approach]), approach),
      ci95_mem_peak_delta_mb_lower = pmax(ci95_mem_peak_delta_mb_lower, 0),
      ci95_mem_peak_delta_mb_upper = pmax(ci95_mem_peak_delta_mb_upper, 0)
    )

  if (nrow(memory_peak_df) > 0L) {
    p_mem_peak <- ggplot(
      memory_peak_df,
      aes(
        x = n_polygons,
        y = mean_mem_peak_delta_mb,
        color = approach_label,
        fill = approach_label,
        group = approach_label
      )
    ) +
      geom_ribbon(
        aes(ymin = ci95_mem_peak_delta_mb_lower, ymax = ci95_mem_peak_delta_mb_upper),
        alpha = 0.15,
        linewidth = 0,
        show.legend = FALSE
      ) +
      geom_line(linewidth = 0.9) +
      geom_point(size = 2) +
      scale_x_log10(
        breaks = sort(unique(memory_peak_df$n_polygons)),
        labels = scales::comma
      ) +
      labs(
        x = "Number of polygons",
        y = "Peak heap increase (MB)",
        title = "Geometry 4-path memory overhead",
        subtitle = "Mean peak R heap delta with 95% CI"
      ) +
      theme_bw(base_size = 12) +
      theme(
        legend.position = "bottom",
        legend.title = element_blank()
      ) +
      guides(color = guide_legend(nrow = 2, byrow = TRUE), fill = "none")

    ggsave(
      filename = file.path(out_dir, "geometry4_breakdown_memory_peak_ci95.png"),
      plot = p_mem_peak,
      width = 10,
      height = 6,
      dpi = 300
    )
  }
}

if ("mean_mem_end_delta_mb" %in% names(summary_ci)) {
  memory_end_df <- summary_ci %>%
    filter(is.finite(mean_mem_end_delta_mb)) %>%
    mutate(
      approach_label = dplyr::coalesce(unname(label_map[approach]), approach),
      ci95_mem_end_delta_mb_lower = pmax(ci95_mem_end_delta_mb_lower, 0),
      ci95_mem_end_delta_mb_upper = pmax(ci95_mem_end_delta_mb_upper, 0)
    )

  if (nrow(memory_end_df) > 0L) {
    p_mem_end <- ggplot(
      memory_end_df,
      aes(
        x = n_polygons,
        y = mean_mem_end_delta_mb,
        color = approach_label,
        fill = approach_label,
        group = approach_label
      )
    ) +
      geom_ribbon(
        aes(ymin = ci95_mem_end_delta_mb_lower, ymax = ci95_mem_end_delta_mb_upper),
        alpha = 0.15,
        linewidth = 0,
        show.legend = FALSE
      ) +
      geom_line(linewidth = 0.9) +
      geom_point(size = 2) +
      scale_x_log10(
        breaks = sort(unique(memory_end_df$n_polygons)),
        labels = scales::comma
      ) +
      labs(
        x = "Number of polygons",
        y = "End heap increase (MB)",
        title = "Geometry 4-path memory retained after setup",
        subtitle = "Mean end-of-run R heap delta with 95% CI"
      ) +
      theme_bw(base_size = 12) +
      theme(
        legend.position = "bottom",
        legend.title = element_blank()
      ) +
      guides(color = guide_legend(nrow = 2, byrow = TRUE), fill = "none")

    ggsave(
      filename = file.path(out_dir, "geometry4_breakdown_memory_end_ci95.png"),
      plot = p_mem_end,
      width = 10,
      height = 6,
      dpi = 300
    )
  }
}
