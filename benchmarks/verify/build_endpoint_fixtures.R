#!/usr/bin/env Rscript
# Real rDeckgl fixtures: invalid workload must never satisfy completion.
source("benchmarks/lib/run_manifest.R")
args <- commandArgs(trailingOnly = TRUE)
out <- if (length(args)) args[[1]] else tempfile("endpoint_fixtures_")
dir.create(out, recursive = TRUE, showWarnings = FALSE)
con <- DBI::dbConnect(duckdb::duckdb())
DBI::dbExecute(con, "LOAD spatial")
DBI::dbExecute(con, "CREATE TABLE polygons AS SELECT i AS id, ST_GeomFromText('POLYGON((0 0, 20 0, 20 20, 0 20, 0 0))') AS geom FROM range(12) t(i)")
view <- list(list("@@type" = "OrthographicView", controller = TRUE))
for (kind in c("points", "polygons")) {
  for (variant in c("valid", "empty", "partial", "invalid", "invisible", "error")) {
    n <- switch(variant, empty = 0L, partial = 6L, 12L)
    if (kind == "points") {
      d <- data.frame(x = seq_len(n), y = seq_len(n))
      if (variant == "invalid") d$x <- NA_real_
      DBI::dbWriteTable(con, "points", d, overwrite = TRUE)
      layer <- list("@@type" = "ScatterplotLayer", id = "fixture",
                    data = list(type = "duckdb", query = "SELECT x, y FROM points"),
                    getPosition = "@@=[x, y, 0]", getRadius = 3, radiusUnits = "pixels")
    } else {
      sql <- sprintf("SELECT id, ST_AsWKB(geom) AS geometry FROM polygons LIMIT %d", n)
      if (variant == "invalid") sql <- "SELECT id, NULL::BLOB AS geometry FROM polygons"
      layer <- list("@@type" = "GeoArrowPolygonLayer", id = "fixture",
                    data = list(type = "duckdb", query = sql, format = "geoarrow"),
                    geometryColumn = "geometry", filled = TRUE, stroked = FALSE)
    }
    layer$getFillColor <- if (variant == "invisible") list(50, 120, 210, 0) else list(50, 120, 210, 255)
    spec <- list(views = view, initialViewState = list(target = list(10, 10, 0), zoom = 0), layers = list(layer))
    widget <- rDeckgl::deckgl(spec = spec, con = con, width = 800, height = 600)
    if (variant == "error") widget <- htmlwidgets::onRender(widget, "function(){throw new Error('endpoint fixture failure');}")
    htmlwidgets::saveWidget(widget, file.path(out, paste0(kind, "_", variant, ".html")), selfcontained = FALSE)
  }
}
DBI::dbDisconnect(con, shutdown = TRUE)
cat(normalizePath(out), "\n")
