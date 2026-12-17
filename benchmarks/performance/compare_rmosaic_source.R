#!/usr/bin/env Rscript
# Development-only, serial matched comparison; never publication evidence.
# Rscript compare.R BASELINE_SOURCE CURRENT_SOURCE N REPS OUT.csv [timing|allocation]
# Timing and Rprofmem are intentionally separate invocations. REPS must be >=5.
args <- commandArgs(TRUE)
stopifnot(length(args) %in% c(5L, 6L))
old_root <- normalizePath(args[[1]], mustWork = TRUE)
new_root <- normalizePath(args[[2]], mustWork = TRUE)
n <- as.integer(args[[3]])
reps <- as.integer(args[[4]])
out <- args[[5]]
mode <- if (length(args) == 6L) args[[6]] else "timing"
stopifnot(n > 0L, reps >= 5L, mode %in% c("timing", "allocation"))
if (file.exists(out)) stop("Use a fresh output file; observations are never overwritten")
dir.create(dirname(out), recursive = TRUE, showWarnings = FALSE)
old <- new.env(parent = asNamespace("rMosaic"))
new <- new.env(parent = asNamespace("rMosaic"))
sys.source(file.path(old_root, "R", "mosaic.R"), old)
sys.source(file.path(new_root, "R", "mosaic.R"), new)
# Extract the actual frozen inline expression, rather than inventing a baseline.
find_rows <- function(node) {
  if (missing(node) || !is.call(node)) return(NULL)
  if (identical(node[[1]], quote(lapply)) &&
      identical(node[[2]], quote(seq_len(nrow(df))))) return(node)
  for (i in seq_along(node)[-1L]) {
    found <- find_rows(node[[i]])
    if (!is.null(found)) return(found)
  }
  NULL
}
old_expression <- find_rows(body(old$mosaic))
stopifnot(!is.null(old_expression))
old_rows <- function(df) NULL
body(old_rows) <- old_expression
environment(old_rows) <- old
functions <- list(baseline = compiler::cmpfun(old_rows),
                  current = compiler::cmpfun(new$.mosaic_rows))
# Regression fixtures and real Shiny/DuckDB calls run OUTSIDE timing windows.
Sys.setenv(RMOSAIC_SOURCE = new_root)
# Match R CMD check's top-level test environment so the custom S3 fixture
# method is equally visible to the baseline and package-namespace fallback.
checks <- globalenv()
sys.source(file.path(new_root, "tests", "row-conversion.R"), checks)
for (name in names(checks$fixtures)) {
  df <- checks$fixtures[[name]]
  expected <- functions$baseline(df)
  actual <- functions$current(df)
  stopifnot(identical(expected, actual))
  for (serializer in list(htmlwidgets:::toJSON, shiny:::toJSON)) {
    stopifnot(identical(checks$encode(serializer, expected),
                        checks$encode(serializer, actual)))
  }
  set.seed(2026)
  before <- old$mosaic(list(plot = list()), backend = "wasm",
                       data_transport = "inline", data = list(tbl = df))$x
  set.seed(2026)
  after <- new$mosaic(list(plot = list()), backend = "wasm",
                      data_transport = "inline", data = list(tbl = df))$x
  stopifnot(identical(before, after),
            identical(checks$encode(htmlwidgets:::toJSON, before),
                      checks$encode(htmlwidgets:::toJSON, after)))
}
df <- data.frame(id = seq_len(n), value = seq_len(n) * 0.125,
                 label = rep(c("a", "b", NA_character_), length.out = n),
                 flag = rep(c(TRUE, FALSE, NA), length.out = n))
before <- functions$baseline(df)
after <- functions$current(df)
stopifnot(identical(before, after),
          identical(htmlwidgets:::toJSON(before), htmlwidgets:::toJSON(after)),
          identical(shiny:::toJSON(before), shiny:::toJSON(after)))
rm(before, after)
phases <- list(rows = function(fun) fun(df),
               rows_json = function(fun) htmlwidgets:::toJSON(fun(df)))
for (phase in phases) for (fun in functions) invisible(phase(fun))
# Each observation is appended immediately. Memory profiling never wraps timings.
header <- data.frame(variant = character(), n = integer(), replicate = integer(),
                     phase = character(), elapsed_s = double(),
                     allocated_bytes = double(), allocations = integer())
write.csv(header, out, row.names = FALSE)
for (phase_name in names(phases)) {
  phase <- phases[[phase_name]]
  for (replicate in seq_len(reps)) {
    order <- if (replicate %% 2L) names(functions) else rev(names(functions))
    for (variant in order) {
      fun <- functions[[variant]]
      gc()
      elapsed <- allocated <- allocations <- NA_real_
      if (mode == "timing") {
        elapsed <- unname(system.time(value <- phase(fun))[["elapsed"]])
      } else {
        profile <- paste(out, phase_name, replicate, variant, "Rprofmem", sep = ".")
        Rprofmem(profile)
        tryCatch(value <- phase(fun), finally = Rprofmem(NULL))
        events <- readLines(profile, warn = FALSE)
        sizes <- suppressWarnings(as.numeric(sub(" .*", "", events)))
        allocated <- sum(sizes, na.rm = TRUE)
        allocations <- sum(!is.na(sizes))
      }
      rm(value)
      observation <- data.frame(variant = variant, n = n, replicate = replicate,
        phase = paste(phase_name, mode, sep = "_"), elapsed_s = elapsed,
        allocated_bytes = allocated, allocations = allocations)
      write.table(observation, out, sep = ",", row.names = FALSE,
                  col.names = FALSE, append = TRUE)
    }
  }
}
metadata <- list(n = n, reps = reps, mode = mode,
  baseline = old_root, current = new_root,
  baseline_version = read.dcf(file.path(old_root, "DESCRIPTION"))[, "Version"],
  current_version = read.dcf(file.path(new_root, "DESCRIPTION"))[, "Version"],
  source_md5 = tools::md5sum(c(file.path(old_root, "R", "mosaic.R"),
                               file.path(new_root, "R", "mosaic.R"))),
  exact_fixture_count = length(checks$fixtures), exact_R_and_JSON = TRUE,
  session = capture.output(sessionInfo()))
saveRDS(metadata, paste0(out, ".metadata.rds"))
observations <- read.csv(out)
stopifnot(nrow(observations) == length(phases) * length(functions) * reps)
metric <- if (mode == "timing") "elapsed_s" else "allocated_bytes"
print(aggregate(observations[[metric]], observations[c("variant", "phase")], median))
cat("PASS: exact frozen-source objects, wire JSON and real inline widgets;", nrow(observations), "observations saved\n")
