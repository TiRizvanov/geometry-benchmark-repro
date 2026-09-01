#!/usr/bin/env Rscript
#
# Acceptance test for POINT-01 / SIZE-02
# =====================================
#
# Builds the rDeckgl point widget twice at each size: once with the layer
# binding the point benchmarks use (`data = "points"`, a bare table name) and
# once with the binding `rDeckgl::hydrate_deckgl_spec()` actually resolves
# (`data = list(type = "duckdb", query = ...)`), then reports what each one
# costs and how large its serialized spec is.
#
# The bare-string variant must be shown to produce a constant payload and a
# spec that still holds the literal string; the query variant must grow with n.
# Pair it with verify_render_endpoint.mjs to check the live layer row count.
#
# Usage:
#   Rscript benchmarks/verify/verify_point_binding.R \
#     --out=benchmarks/verify/outputs --n=1000,100000

suppressPackageStartupMessages({
  library(tibble)
})

args <- commandArgs(trailingOnly = TRUE)
pa <- function(flag, default) {
  key <- paste0("--", flag, "=")
  hit <- args[startsWith(args, key)]
  if (length(hit) == 0L) return(default)
  sub(key, "", hit[[1]], fixed = TRUE)
}

out_dir <- pa("out", "benchmarks/verify/outputs")
sizes   <- as.integer(strsplit(pa("n", "1000,100000"), ",", fixed = TRUE)[[1]])
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)

make_points <- function(n, seed) {
  set.seed(seed)
  tibble(
    x = stats::rnorm(n), y = stats::rnorm(n),
    cluster = sample(sprintf("C%02d", 1:8), n, replace = TRUE)
  )
}

# The two candidate data nodes for the ScatterplotLayer.
data_node <- function(variant) {
  switch(variant,
    bare_string  = "points",
    duckdb_query = list(type = "duckdb", query = "SELECT x, y FROM points"),
    stop("unknown variant: ", variant)
  )
}

# Layer/view specification copied from benchmark_figures.R:166-174 so the only
# difference between the variants is the data node.
build_spec <- function(df, variant) {
  list(
    initialViewState = list(target = list(mean(df$x), mean(df$y), 0), zoom = 0),
    views = list(list("@@type" = "OrthographicView", controller = TRUE, flipY = FALSE)),
    layers = list(list(
      "@@type" = "ScatterplotLayer", id = "points", data = data_node(variant),
      getPosition = "@@=[x, y, 0]", getRadius = 2, radiusUnits = "pixels",
      getFillColor = list(75, 139, 190, 180), pickable = FALSE
    ))
  )
}

rows <- list()
for (n in sizes) {
  df <- make_points(n, 2001L)
  for (variant in c("bare_string", "duckdb_query")) {
    html <- file.path(out_dir, sprintf("%s_%d.html", variant, n))

    t0 <- proc.time()
    widget <- rDeckgl::deckgl(
      spec = build_spec(df, variant),
      data = list(points = as.data.frame(df[, c("x", "y", "cluster")]))
    )
    build_ms <- (proc.time() - t0)[["elapsed"]] * 1000

    # saveWidget() is the phase benchmark_figures.R runs but leaves out of total_ms.
    t1 <- proc.time()
    htmlwidgets::saveWidget(widget, html, selfcontained = TRUE)
    save_ms <- (proc.time() - t1)[["elapsed"]] * 1000

    hydrated <- widget$x$spec$layers[[1]]$data
    rows[[length(rows) + 1L]] <- tibble(
      variant = variant,
      n_points = n,
      build_ms = build_ms,
      save_ms = save_ms,
      spec_serialized_bytes = length(serialize(widget$x$spec, NULL, version = 3)),
      html_bytes = file.info(html)$size,
      hydrated_data_is_literal = is.character(hydrated) && length(hydrated) == 1L,
      html = html
    )

    cat(sprintf("%-13s n=%8d  build=%7.0f ms  save=%7.0f ms  spec=%12s B  html=%14s B  literal=%s\n",
                variant, n, build_ms, save_ms,
                format(length(serialize(widget$x$spec, NULL, version = 3)), big.mark = ","),
                format(file.info(html)$size, big.mark = ","),
                is.character(hydrated) && length(hydrated) == 1L))
  }
}

result <- dplyr::bind_rows(rows)
csv_path <- file.path(out_dir, "point_binding.csv")
utils::write.csv(result, csv_path, row.names = FALSE)
cat("\nSaved:", csv_path, "\n")
