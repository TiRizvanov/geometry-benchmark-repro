#!/usr/bin/env Rscript
source("benchmarks/lib/run_manifest.R")
suppressPackageStartupMessages({library(DBI);library(duckdb)})
out <- commandArgs(TRUE)[[1]]
dir.create(out, recursive=TRUE, showWarnings=FALSE)
stopifnot(!file.exists(file.path(out,"widget.html")))
e <- parse("benchmarks/geometry_geoarrow/benchmark_package_geometry.R")
for (x in e) if (is.call(x) && identical(x[[1]],as.name("<-")) && as.character(x[[2]]) %in% c("make_spec","make_dataset")) eval(x)
vertices <- 32L
con <- dbConnect(duckdb()); dbExecute(con,"LOAD spatial"); make_dataset(con,10000L)
f <- file.path(out,"geometry.parquet")
arrow::write_parquet(dbGetQuery(con,"SELECT CAST(poly_id AS VARCHAR) AS poly_id, ST_AsWKB(geom) AS geometry FROM polygons WHERE geom IS NOT NULL"),f)
w <- rDeckgl::deckgl(spec=make_spec(list(`__parquet`=base64enc::base64encode(f,linewidth=0))),con=con)
htmlwidgets::saveWidget(w,file.path(out,"widget.html"),selfcontained=FALSE)
jsonlite::write_json(list(version=as.character(packageVersion("rDeckgl")),binding_md5=unname(tools::md5sum(system.file("htmlwidgets/deckgl.js",package="rDeckgl"))),html_bytes=file.info(file.path(out,"widget.html"))$size),file.path(out,"fixture_identity.json"),auto_unbox=TRUE,pretty=TRUE)
dbDisconnect(con,shutdown=TRUE)
