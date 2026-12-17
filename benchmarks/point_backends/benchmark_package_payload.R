#!/usr/bin/env Rscript
# R serialization size is neither process RAM nor a standalone browser payload.
# Keep builders in separate call frames so one backend's object cannot capture
# another backend's state through a ggplot/plotly formula environment.
source("benchmarks/lib/run_manifest.R")
`%||%` <- function(a,b) if(is.null(a)) b else a
args <- commandArgs(TRUE)
arg <- function(key, default) {
  hit <- args[startsWith(args,paste0("--",key,"="))]
  if(length(hit)) sub(paste0("^--",key,"="),"",hit[[1]]) else default
}
out <- arg("out","benchmarks/point_backends/outputs_package_payload")
sizes <- as.integer(strsplit(arg("n","1000,5000,10000,50000,100000,250000,500000,1000000"),",",fixed=TRUE)[[1]])
reps <- as.integer(arg("replicates","3"))
dir.create(out,recursive=TRUE,showWarnings=FALSE)
builders <- list(
  ggplot2 = function(df) ggplot2::ggplot_build(ggplot2::ggplot(df,ggplot2::aes(x,y)) + ggplot2::geom_point()),
  plotly_svg = function(df) plotly::plotly_build(plotly::plot_ly(df,x=~x,y=~y,type="scatter",mode="markers")),
  plotly_webgl = function(df) plotly::plotly_build(plotly::plot_ly(df,x=~x,y=~y,type="scattergl",mode="markers")),
  rdeckgl = function(df) rDeckgl::deckgl(spec=list(
    views=list(list("@@type"="OrthographicView")),
    initialViewState=list(target=list(0,0,0),zoom=0),
    layers=list(list("@@type"="ScatterplotLayer",id="points",
      data=list(type="duckdb",query="SELECT x,y FROM points"),
      getPosition="@@=[x,y,0]",getRadius=2,radiusUnits="pixels"))),data=list(points=df)),
  mosaic_native = function(df) rMosaic::mosaic(spec=list(
    params=list(pixel=2),plot=list(list(mark="raster",data=list(from="points"),x="x",y="y",fill="density",pixelSize="$pixel"),
      list(select="panZoom",x="$xs",y="$ys")),width=800,height=600,colorScale="sqrt",colorScheme="viridis"),
    data=list(points=df),backend="r")
)
rows <- list()
for(n in sizes) for(rep in seq_len(reps)) {
  set.seed(7000L+rep+n%%100000L)
  df <- data.frame(x=rnorm(n),y=rnorm(n))
  for(method in names(builders)) {
    value <- builders[[method]](df)
    bytes <- length(serialize(value,NULL,version=3))
    row <- data.frame(method=method,n_points=n,replicate=rep,payload_bytes=bytes,
      artifact="R serialize(version=3); not peak RAM",ok=TRUE)
    rows[[length(rows)+1L]] <- row
    readr::write_csv(row,file.path(out,"payload_raw.csv"),append=length(rows)>1L,col_names=length(rows)==1L)
    rm(value);invisible(gc())
    cat(sprintf("n=%d rep=%d method=%s bytes=%d\n",n,rep,method,bytes))
  }
}
raw <- dplyr::bind_rows(rows)
summary <- dplyr::summarise(dplyr::group_by(raw,method,n_points),
  n_planned=dplyr::n(),n_ok=sum(ok),mean_payload_bytes=mean(payload_bytes),
  min_payload_bytes=min(payload_bytes),max_payload_bytes=max(payload_bytes),.groups="drop")
readr::write_csv(summary,file.path(out,"payload_summary.csv"))
writeLines(capture.output(sessionInfo()),file.path(out,"session_info.txt"))
write_run_manifest(out,arg("status","pilot"),"benchmark_package_payload.R",
  extra=list(n_points=sizes,replicates=reps,artifact="R serialization; no extrapolation; no RAM claim"))
