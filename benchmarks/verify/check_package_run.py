#!/usr/bin/env python3
"""Validate candidate completeness and report dispersion without deleting outliers."""
import argparse, csv, hashlib, json, math, re, statistics
from collections import defaultdict
from pathlib import Path


PACKAGE_PATCHES = {'rDeckgl': {'BenchmarkPatch': 'patches/rdeckgl-polygon-batches.patch',
                               'BenchmarkExportPatch': 'patches/rdeckgl-json-export.patch',
                               'BenchmarkTransportPatch': 'patches/rdeckgl-arrow-transport.patch'},
                   'rMosaic': {'BenchmarkRowsPatch': 'patches/rmosaic-row-conversion.patch',
                               'BenchmarkConPatch': 'patches/rmosaic-con-reuse.patch'}}


def verify(root, publication=True):
    root = Path(root)
    manifest = json.loads((root / 'manifest.json').read_text())
    if publication:
        assert manifest['status'] == 'publication_candidate', 'not a candidate run'
    for item in manifest['files']:
        content = (root / item['name']).read_bytes()
        assert hashlib.md5(content).hexdigest() == item['md5'], item['name'] + ' checksum mismatch'
        assert len(content) == item['bytes'], item['name'] + ' size mismatch'
    for field in ('started_utc', 'created_utc', 'hardware', 'packages', 'source_files', 'browser_version'):
        assert manifest.get(field), 'missing provenance: ' + field
    # A run measured either a patched CRAN build, which names every patch its
    # tree carried, or a CRAN release, which carries no patch identity. The
    # patch files stay in the tree either way, so only the build says which.
    for package, patches in PACKAGE_PATCHES.items():
        identity = manifest['packages'][package]
        if identity['Repository'] == 'Local-patched-CRAN' or any(f in identity for f in patches):
            assert identity['Repository'] == 'Local-patched-CRAN', package + ' patched runtime repository mismatch'
            for field, patch in patches.items():
                assert (field in identity) == (patch in manifest['source_files']), package + ' ' + field + ' identity mismatch'
                if field in identity:
                    assert identity[field] == manifest['source_files'][patch], package + ' ' + field + ' identity mismatch'
        else:
            assert identity['Repository'] == 'CRAN', package + ': a runtime without patch identity must be the CRAN release'
            assert re.fullmatch(r'\d+\.\d+(\.\d+)?', identity['Version']), package + ': ' + identity['Version'] + ' is not a released version'
    kind = ('geometry_static' if (root/'geometry_static_raw.csv').exists()
            else 'geometry' if (root/'geometry_raw.csv').exists()
            else 'memory' if (root/'memory_raw.csv').exists()
            else 'payload' if (root/'payload_raw.csv').exists() else 'figures')
    assert sum(f['name'] == f'{kind}_raw.csv' for f in manifest['files']) == 1, 'raw CSV needs exactly one checksum entry'
    with (root/f'{kind}_raw.csv').open() as stream:
        rows = list(csv.DictReader(stream))
    grouped = defaultdict(list)
    seen = set()
    for row in rows:
        method = row.get('method', row.get('approach'))
        n = int(row.get('n_points', row.get('n_polygons')))
        rep = int(row['replicate'])
        key = (method, n, rep)
        assert key not in seen, f'duplicate {key}'
        seen.add(key)
        # A run stopped by a guard is a retained observation of a limit, not a
        # failure; a run the system slept inside is neither and must have been
        # redone before the run set is promoted.
        limit_outcomes = ('memory_guard', 'swap_guard', 'wall_timeout')
        assert row.get('outcome', '') != 'slept' and row.get('status', '') != 'slept', f'slept observation {key}'
        assert row['ok'].lower() == 'true' or (kind == 'memory' and row.get('outcome') in limit_outcomes), \
            f'failed {key}: {row.get("error")}'
        grouped[(method,n)].append(row)
        if kind not in ('payload', 'memory'):
            phases = (['query_or_export_ms','transport_ms','build_ms','save_ms','browser_first_frame_ms'] if kind == 'geometry'
                      else ['query_or_export_ms','build_ms','save_ms'] if kind == 'geometry_static'
                      else ['build_ms','render_ms'] + ([] if method == 'ggplot2' else ['save_ms']))
            total = sum(float(row[p]) for p in phases)
            assert all(math.isfinite(float(row[p])) and float(row[p]) >= 0 for p in phases), f'invalid phase timing {key}'
            assert math.isclose(total, float(row['total_ms']), abs_tol=0.01), f'phase mismatch {key}'
            assert total > 0 and math.isfinite(total)
            if kind in ('geometry','geometry_static') or method in ('rdeckgl','rdeckgl_arrow','dbvisuals','mosaic_svg','plotly_svg','plotly_webgl'):
                assert float(row['observed_rows']) == n, f'row mismatch {key}'
    size_field = 'n_polygons' if kind in ('geometry', 'geometry_static') else 'n_points'
    # R writes large sizes in scientific notation into the manifest.
    sizes = [int(float(v.strip())) for v in manifest[size_field].split(',')]
    reps = int(manifest['replicates'])
    if manifest.get('process_isolation') == 'size-replicate':
        assert sum(f['name'] == 'figures_shards.json' for f in manifest['files']) == 1
        shards = json.loads((root/'figures_shards.json').read_text())
        expected_shards = {(n, r) for n in sizes for r in range(1, reps+1)}
        assert len(shards) == len(expected_shards), 'incomplete isolated run'
        assert {(s['n_points'], s['replicate']) for s in shards} == expected_shards
        pids = [s['manifest']['r_pid'] for s in shards]
        assert len(set(pids)) == len(pids) and manifest['r_pid'] not in pids, 'reused R process'
        for s in shards:
            m = s['manifest']
            assert m['replicate_id'] == str(s['replicate']) and m['n_points'] == str(s['n_points'])
            for field in ('source_files', 'packages', 'r_gc_mem_grow', 'r_version',
                          'node_version', 'playwright_version', 'browser_version', 'hardware'):
                assert m[field] == manifest[field], 'isolated runtime mismatch: ' + field
    if kind == 'geometry':
        methods = ['deckgl_'+m for m in ('query_direct_custom_decoder','query_st_aswkb','arrow_file_geoarrow','geoparquet_file','geoarrow_wkb','geoarrow_polygon2d','geoarrow_wkb_direct')]
        caps = dict.fromkeys(methods,max(sizes))
    elif kind == 'geometry_static':
        caps = dict.fromkeys(('ggplot2_static',),max(sizes))
    elif kind == 'memory':
        caps = dict.fromkeys([m.strip() for m in manifest['methods'].split(',')],max(sizes))
    elif kind == 'payload':
        caps = dict.fromkeys(('ggplot2','plotly_svg','plotly_webgl','rdeckgl','mosaic_native'),max(sizes))
    else:
        caps = dict(ggplot2=5000000,plotly_svg=50000,plotly_webgl=1000000,mosaic_svg=50000,mosaic_raster=500000,rdeckgl=5000000)
        if manifest.get('backend_caps'):
            # Newer runs record every backend's planned upper bound themselves.
            caps = {k: int(v) for k, v in (pair.split(':') for pair in manifest['backend_caps'].split(','))}
        if manifest.get('figure') == 'gpu':
            gpu = ('ggplot2','plotly_webgl','rdeckgl','rdeckgl_arrow','dbvisuals')
            caps = {k:v for k,v in caps.items() if k in gpu}
    planned = {(m,n,r) for m,cap in caps.items() for n in sizes if n <= cap for r in range(1,reps+1)}
    assert seen == planned, f'grid mismatch: {len(planned-seen)} missing, {len(seen-planned)} extra'
    spread = []
    for (method,n), group in sorted(grouped.items()):
        column = ('payload_bytes' if kind == 'payload'
                  else 'r_peak_bytes' if kind == 'memory' else 'total_ms')
        values = [float(r[column]) for r in group if r.get(column) not in (None, '')]
        if len(values) < 2:
            continue
        if max(values)/min(values) > 2:
            spread.append(dict(method=method,n=n,min=min(values),max=max(values),median=statistics.median(values)))
    result = dict(path=str(root),kind=kind,rows=len(rows),conditions=len(grouped),replicates=reps,
                  failures=0,over_2x_spread=spread)
    return result


if __name__ == '__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('directories',nargs='+')
    parser.add_argument('--allow-smoke',action='store_true')
    args=parser.parse_args()
    for directory in args.directories:
        print(json.dumps(verify(directory,not args.allow_smoke),indent=2))
