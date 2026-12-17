# Counts SQL executions issued through DBI (POLY-03).
#
# A phase breakdown can only be summed as one execution if each phase runs once.
# `rDeckgl::deckgl(con = )` resolves its own data node, so a benchmark that also
# fetches the same query in R executes it more than once and the summed total
# double-counts. Tracing the DBI generics makes that count observable instead of
# something the reader has to infer.

QUERY_COUNTER <- new.env(parent = emptyenv())
QUERY_COUNTER$n <- 0L
QUERY_COUNTER$traced <- character(0)

query_counter_start <- function() {
  if (length(QUERY_COUNTER$traced)) return(invisible(QUERY_COUNTER$traced))
  generics <- c("dbSendQuery", "dbGetQuery", "dbSendQueryArrow", "dbGetQueryArrow")
  for (g in generics) {
    ok <- tryCatch({
      suppressMessages(trace(
        g, where = asNamespace("DBI"), print = FALSE,
        tracer = quote(QUERY_COUNTER$n <- QUERY_COUNTER$n + 1L)
      ))
      TRUE
    }, error = function(e) FALSE)
    if (ok) QUERY_COUNTER$traced <- c(QUERY_COUNTER$traced, g)
  }
  invisible(QUERY_COUNTER$traced)
}

query_counter_stop <- function() {
  for (g in QUERY_COUNTER$traced) {
    try(suppressMessages(untrace(g, where = asNamespace("DBI"))), silent = TRUE)
  }
  QUERY_COUNTER$traced <- character(0)
  invisible(NULL)
}

query_counter_reset <- function() {
  QUERY_COUNTER$n <- 0L
  invisible(NULL)
}

query_counter_value <- function() {
  if (!length(QUERY_COUNTER$traced)) return(NA_real_)
  as.numeric(QUERY_COUNTER$n)
}
