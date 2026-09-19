# Run serially: Rscript compare.R BASELINE_ROOT CURRENT_ROOT N REPS OUT_DIR
# No package installation; elapsed and Rprofmem passes are separate.
args <- commandArgs(trailingOnly = TRUE)
stopifnot(length(args) == 5L)
roots <- setNames(normalizePath(args[1:2], mustWork = TRUE), c("baseline", "current"))
n <- as.integer(args[3]); reps <- as.integer(args[4]); out <- args[5]
stopifnot(!is.na(n), n >= 1L, !is.na(reps), reps >= 5L)
dir.create(out, recursive = TRUE, showWarnings = FALSE)
paths <- file.path(out, c("elapsed.csv", "allocations.csv", "equality.csv"))
if (any(file.exists(paths))) stop("Use a fresh output directory; observations are never overwritten")
load_source <- function(root) {
  env <- new.env(parent = globalenv())
  sys.source(file.path(root, "R/deckgl.R"), env)
  sys.source(file.path(root, "R/json-export.R"), env)
  # Extract the actual live payload expression from each source, not a reimplementation.
  found <- list()
  walk <- function(expr) {
    if (missing(expr)) return(invisible(NULL))
    if (!is.call(expr)) return(invisible(NULL))
    if (identical(expr[[1]], as.name("<-")) && identical(expr[[2]], as.name("payload"))) {
      found[[length(found) + 1L]] <<- expr[[3]]
    }
    for (part in as.list(expr)[-1L]) walk(part)
  }
  walk(body(env$deckgl)); stopifnot(length(found) == 1L)
  payload_expr <- found[[1]]
  env$live_rows <- function(dfres) eval(payload_expr, list(dfres = dfres), env)
  env
}
envs <- lapply(roots, load_source)
files <- unlist(lapply(roots, function(root) file.path(root, c("R/deckgl.R", "R/json-export.R", "DESCRIPTION"))))
write.csv(data.frame(path = files, md5 = unname(tools::md5sum(files))), file.path(out, "source-hashes.csv"), row.names = FALSE)
capture.output(sessionInfo(), file = file.path(out, "session-info.txt"))
df <- data.frame(x = seq_len(n) / 7, y = seq_len(n),
  flag = rep(c(TRUE, FALSE, NA), length.out = n),
  label = rep(c("a", "quote\"", "é", NA_character_), length.out = n))
rows <- envs$baseline$live_rows(df)
attr(rows, "rdeckgl_json_rows") <- TRUE
payload <- list(spec = list(layers = list(list(data = rows))))
phases <- c("live_rows", "serializer_prepare", "serializer_export")
run <- function(variant, phase) {
  env <- envs[[variant]]
  switch(phase, live_rows = env$live_rows(df),
    serializer_prepare = env$.deckgl_to_json(payload, .prepare_only = TRUE),
    serializer_export = env$.deckgl_to_json(payload))
}
append_csv <- function(record, path) {
  exists <- file.exists(path)
  write.table(record, path, sep = ",", row.names = FALSE,
    col.names = !exists, append = exists, qmethod = "double")
}
# Equality + warmup occur outside all timing and allocation windows.
for (phase in phases) {
  a <- run("baseline", phase); b <- run("current", phase)
  equal <- identical(a, b)
  wire_equal <- if (phase == "live_rows") {
    identical(getFromNamespace("toJSON", "shiny")(a), getFromNamespace("toJSON", "shiny")(b))
  } else equal
  append_csv(data.frame(n = n, phase = phase, output_identical = equal,
    wire_identical = wire_equal), paths[3])
  if (!equal || !wire_equal) stop("Output mismatch in ", phase)
}
for (phase in phases) for (replicate in seq_len(reps)) {
  order <- if (replicate %% 2L) names(envs) else rev(names(envs))
  for (variant in order) {
    gc()
    error <- NA_character_
    start <- proc.time()[["elapsed"]]
    value <- tryCatch(run(variant, phase), error = function(e) {error <<- conditionMessage(e); NULL})
    elapsed <- proc.time()[["elapsed"]] - start
    append_csv(data.frame(variant, n, replicate, phase, elapsed_s = elapsed,
      error = error), paths[1])
  }
}
# Independent allocation pass: never report these profiled durations as timing.
for (phase in phases) for (replicate in seq_len(reps)) {
  order <- if (replicate %% 2L) names(envs) else rev(names(envs))
  for (variant in order) {
    gc()
    profile <- file.path(out, sprintf("alloc-%s-%s-%s.txt", phase, replicate, variant))
    error <- NA_character_
    Rprofmem(profile)
    value <- tryCatch(run(variant, phase), error = function(e) {error <<- conditionMessage(e); NULL})
    Rprofmem(NULL)
    lines <- readLines(profile, warn = FALSE)
    bytes <- suppressWarnings(as.numeric(sub(" .*", "", lines)))
    append_csv(data.frame(variant, n, replicate, phase,
      allocated_bytes = sum(bytes, na.rm = TRUE), allocation_events = sum(!is.na(bytes)),
      error = error), paths[2])
  }
}
cat("Equality verified; raw elapsed/allocation tables:", normalizePath(out), "\n")
print(aggregate(elapsed_s ~ variant + phase, read.csv(paths[1]), median))
print(aggregate(allocated_bytes ~ variant + phase, read.csv(paths[2]), median))
stopifnot(nrow(read.csv(paths[1])) == length(phases) * 2L * reps,
          nrow(read.csv(paths[2])) == length(phases) * 2L * reps,
          all(is.na(read.csv(paths[1])$error)), all(is.na(read.csv(paths[2])$error)))
