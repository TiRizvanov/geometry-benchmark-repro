#!/usr/bin/env Rscript
# Shiny apps for the two server-side linked-selection workflows. Started by
# benchmark_linked_selection.R in its own R process, one app per measurement:
#
#   rmosaic_native  rMosaic with backend = "r": Mosaic in the browser sends its
#                   SQL through the widget's Shiny query channel to the DuckDB
#                   connection of this process (the connection is writable
#                   because Mosaic's crossfilter index creates tables).
#   shiny_ggplot    the static baseline: a ggplot2 histogram of x with a Shiny
#                   brush; each brush makes the server aggregate the linked
#                   histogram of y in DuckDB and redraw it, and redraw the
#                   spatial scatter of every point with the selection
#                   highlighted, as a workflow built on static plots must.
#
# Both read the same table, points(id, x, y), and use the same brush semantics
# (x BETWEEN lo AND hi) as the browser workflows. Each finished render of the
# baseline posts {output, count, lo, hi} to the page ("bench" message) for the
# probe's count check.
#
#   Rscript linked_selection_app.R --workflow=... --db=... --port=... --pid-file=... [--spec-file=...]
args <- commandArgs(trailingOnly = TRUE)
pa <- function(flag, default = NULL) {
  hit <- args[startsWith(args, paste0("--", flag, "="))]
  if (length(hit)) sub(paste0("--", flag, "="), "", hit[[1]], fixed = TRUE) else default
}
workflow <- pa("workflow")
db <- pa("db")
port <- as.integer(pa("port"))
stopifnot(workflow %in% c("rmosaic_native", "shiny_ggplot"), file.exists(db), !is.na(port))
if (dir.exists(".benchmark-library/rDeckgl")) .libPaths(c(normalizePath(".benchmark-library"), .libPaths()))
writeLines(as.character(Sys.getpid()), pa("pid-file"))
suppressPackageStartupMessages({ library(shiny); library(ggplot2) })
options(shiny.useragg = TRUE)

bins <- 50L
plot_w <- 600L
plot_h <- 220L
point_colour <- "#4B8BBE"

con <- DBI::dbConnect(duckdb::duckdb(), dbdir = db, read_only = workflow == "shiny_ggplot")
DBI::dbExecute(con, sprintf("SET memory_limit='%s'", pa("duckdb-memory-limit", "2GB")))
range <- DBI::dbGetQuery(con, "SELECT min(x) AS x0, max(x) AS x1, min(y) AS y0, max(y) AS y1 FROM points")

if (workflow == "rmosaic_native") {
  # The same spec as the WASM workflow (benchmark_linked_selection.R), with
  # the table queried in place on this connection.
  spec <- jsonlite::read_json(pa("spec-file"), simplifyVector = FALSE)
  ui <- fluidPage(rMosaic::mosaicOutput("m", width = "1240px", height = "300px"))
  server <- function(input, output, session) {
    output$m <- rMosaic::renderMosaic(rMosaic::mosaic(spec, backend = "r", con = con))
  }
} else {
  bin_query <- function(col, lo, hi, where) {
    w <- (hi - lo) / bins
    sprintf(paste("SELECT %.17g + (LEAST(FLOOR((%s - %.17g) / %.17g), %d) + 0.5) * %.17g AS mid,",
                  "count(*) AS n FROM points %s GROUP BY 1"), lo, col, lo, w, bins - 1L, w, where)
  }
  hist_plot <- function(df, lo, hi, fill) {
    ggplot(df, aes(mid, n)) +
      geom_col(width = (hi - lo) / bins, fill = fill) +
      scale_x_continuous(limits = c(lo, hi), expand = c(0, 0)) +
      scale_y_continuous(expand = c(0, 0)) +
      theme_void()
  }
  ui <- fluidPage(
    tags$script(HTML(paste(
      "window.__bench = [];",
      "Shiny.addCustomMessageHandler('bench', function (m) {",
      "  window.__bench.push(Object.assign({t: performance.now()}, m)); });"))),
    fluidRow(
      column(6, plotOutput("xhist", width = plot_w, height = plot_h,
        brush = brushOpts("brush", direction = "x", delay = 0, delayType = "debounce", resetOnNew = FALSE))),
      column(6, plotOutput("yhist", width = plot_w, height = plot_h))),
    plotOutput("map", width = 1240, height = 360))
  server <- function(input, output, session) {
    where <- reactive({
      b <- input$brush
      if (is.null(b)) list(sql = "", lo = NA_real_, hi = NA_real_)
      else list(sql = sprintf("WHERE x BETWEEN %.17g AND %.17g", b$xmin, b$xmax), lo = b$xmin, hi = b$xmax)
    })
    output$xhist <- renderPlot({
      hist_plot(DBI::dbGetQuery(con, bin_query("x", range$x0, range$x1, "")), range$x0, range$x1, point_colour)
    })
    output$yhist <- renderPlot({
      w <- where()
      df <- DBI::dbGetQuery(con, bin_query("y", range$y0, range$y1, w$sql))
      session$sendCustomMessage("bench", list(output = "yhist", count = sum(df$n), lo = w$lo, hi = w$hi))
      hist_plot(df, range$y0, range$y1, "#34a853")
    })
    output$map <- renderPlot({
      w <- where()
      sel <- if (nzchar(w$sql)) sprintf("x BETWEEN %.17g AND %.17g", w$lo, w$hi) else "TRUE"
      rows <- DBI::dbGetQuery(con, sprintf("SELECT x, y, %s AS sel FROM points", sel))
      session$sendCustomMessage("bench", list(output = "map", count = sum(rows$sel), lo = w$lo, hi = w$hi))
      ggplot(rows, aes(x, y, colour = sel)) +
        geom_point(size = 0.9, alpha = 0.7, stroke = 0) +
        scale_colour_manual(values = c(`TRUE` = point_colour, `FALSE` = "#D9D9D9"), guide = "none") +
        theme_void()
    })
  }
}

onStop(function() try(DBI::dbDisconnect(con, shutdown = TRUE), silent = TRUE))
runApp(shinyApp(ui, server), host = "127.0.0.1", port = port, launch.browser = FALSE)
