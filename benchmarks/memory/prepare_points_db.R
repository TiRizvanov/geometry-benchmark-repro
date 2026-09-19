#!/usr/bin/env Rscript
# Write the synthetic point table for one size into a DuckDB file. This is the
# database-backed input every memory workflow opens read-only; generating it is
# a preparation step outside every measurement. The generator matches
# point_backends/benchmark_figures.R (rnorm x/y, eight cluster labels) and is
# produced in 5,000,000-row chunks so the preparation process itself stays small.
suppressPackageStartupMessages({library(DBI); library(duckdb)})
args <- commandArgs(TRUE)
arg <- function(name, default) {
  hit <- args[startsWith(args, paste0("--", name, "="))]
  if (length(hit)) sub(paste0("^--", name, "="), "", hit[[1]]) else default
}
n <- as.numeric(arg("n", "1000000"))
out <- arg("out", "")
seed <- as.integer(arg("seed", "2001"))
stopifnot(nzchar(out), n >= 1)
if (file.exists(out)) unlink(out)
con <- dbConnect(duckdb(), dbdir = out)
dbExecute(con, "CREATE TABLE points (x DOUBLE, y DOUBLE, cluster VARCHAR)")
chunk <- 5e6
written <- 0
index <- 0L
while (written < n) {
  size <- as.integer(min(chunk, n - written))
  set.seed(seed + index)
  df <- data.frame(x = stats::rnorm(size), y = stats::rnorm(size),
                   cluster = sample(sprintf("C%02d", 1:8), size, replace = TRUE))
  dbAppendTable(con, "points", df)
  written <- written + size
  index <- index + 1L
  rm(df); invisible(gc())
}
dbExecute(con, "CHECKPOINT")
count <- dbGetQuery(con, "SELECT COUNT(*) AS n FROM points")$n
dbDisconnect(con, shutdown = TRUE)
stopifnot(count == n)
cat(sprintf("prepared %s rows in %s (%.1f MB)\n", format(count, big.mark = ","), out, file.size(out) / 1e6))
