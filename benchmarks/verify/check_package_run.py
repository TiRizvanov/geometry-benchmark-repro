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
    # Runs from the harness that records the browser's WebGL identity (the
    # shared launch helper is in their checksum set) must carry the identity,
    # the graphics device and the high-water-mark memory fields; publication
    # candidates may not have been measured with extra Chromium switches.
    generation2 = 'benchmarks/lib/browser_launch.mjs' in manifest['source_files']
    if generation2:
        assert manifest.get('browser_renderer'), 'missing provenance: browser_renderer'
        assert 'browser_extra_args' in manifest, 'missing provenance: browser_extra_args'
        if publication:
            assert not manifest['browser_extra_args'], 'publication candidate measured with extra Chromium switches: ' + manifest['browser_extra_args']
        assert 'benchmarks/run_release_matrix.sh' in manifest['source_files'], 'driver script not in the checksum set'
        assert manifest['packages'].get('rMosaic', {}).get('binding_md5') and manifest['packages'].get('rMosaic', {}).get('bundle_md5'), 'rMosaic JS not hashed'
        assert manifest['packages'].get('ragg', {}).get('Version'), 'ragg version not recorded'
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
    if (root/'linked_selection_raw.csv').exists():
        return verify_linked_selection(root, manifest, publication)
    kind = ('geometry_static' if (root/'geometry_static_raw.csv').exists()
            else 'geometry' if (root/'geometry_raw.csv').exists()
            else 'memory' if (root/'memory_raw.csv').exists()
            else 'payload' if (root/'payload_raw.csv').exists() else 'figures')
    if generation2 and kind in ('figures', 'memory', 'geometry_static'):
        assert manifest.get('ggplot_device') == 'ragg::agg_png', 'ggplot2 device not ragg::agg_png: ' + str(manifest.get('ggplot_device'))
    if generation2 and kind == 'figures':
        assert manifest.get('point_diameter_px') and manifest.get('canvas_px') == '1280x720', 'scene parameters not recorded'
        assert manifest.get('duckdb_memory_limit'), 'timing-stage DuckDB memory_limit not recorded'
    if generation2 and kind == 'geometry':
        assert manifest.get('view_fit') and manifest.get('view_zoom'), 'geometry view parameters not recorded'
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
        if generation2:
            browser_row = (kind == 'geometry') or (kind == 'figures' and method != 'ggplot2') or \
                          (kind == 'memory' and row['ok'].lower() == 'true' and row.get('render_ms') not in (None, ''))
            if browser_row:
                assert row.get('webgl_renderer'), f'WebGL renderer not recorded {key}'
                # Widgets must have been loaded over the local HTTP server; the
                # interception fallback (load_mode "route") is for smoke tests only.
                assert row.get('load_mode'), f'load mode not recorded {key}'
                if publication:
                    assert row['load_mode'] == 'http', f'widget not loaded over local HTTP ({row["load_mode"]}) {key}'
            if kind == 'memory':
                hwm_r = float(row['r_peak_hwm_bytes']); hwm_b = float(row['browser_hwm_sum_bytes'])
                assert hwm_r > 0 and float(row['r_peak_bytes']) > 0, f'memory footprint missing {key}'
                if row['ok'].lower() == 'true':
                    # Completed runs: the kernel high-water mark is read from the
                    # exited process after its last sample, so it can never be
                    # below the sampled peak. A guard-killed run is not a
                    # measurement; its process may be reaped before the final
                    # read, so its HWM is only required to be present.
                    assert hwm_r >= float(row['r_peak_bytes']), f'R high-water mark below sampled peak {key}'
                    assert hwm_b >= float(row['browser_peak_bytes']), f'browser high-water mark below sampled peak {key}'
                assert float(row['realised_interval_s']) > 0, f'realised sampling period missing {key}'
            if kind == 'geometry':
                assert float(row['central_opaque_pixels']) > 0, f'central crop of the canvas is empty {key}'
                assert row.get('view_zoom') not in (None, ''), f'view zoom not recorded {key}'
        if kind not in ('payload', 'memory'):
            phases = (['query_or_export_ms','transport_ms','build_ms','save_ms','browser_first_frame_ms'] if kind == 'geometry'
                      else ['query_or_export_ms','build_ms','save_ms'] if kind == 'geometry_static'
                      else ['build_ms','render_ms'] + ([] if method == 'ggplot2' else ['save_ms']))
            total = sum(float(row[p]) for p in phases)
            assert all(math.isfinite(float(row[p])) and float(row[p]) >= 0 for p in phases), f'invalid phase timing {key}'
            assert math.isclose(total, float(row['total_ms']), abs_tol=0.01), f'phase mismatch {key}'
            assert total > 0 and math.isfinite(total)
            if kind in ('geometry','geometry_static') or method in ('rdeckgl','rdeckgl_arrow','dbvisuals','mosaic_svg','plotly_svg','plotly_webgl','vitessce'):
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
        failed_shards = [s for s in shards if s.get('failed') or not s.get('manifest')]
        assert not failed_shards, f'{len(failed_shards)} isolated child(ren) failed (retained as failed observations)'
        pids = [s['manifest']['r_pid'] for s in shards]
        assert len(set(pids)) == len(pids) and manifest['r_pid'] not in pids, 'reused R process'
        for s in shards:
            m = s['manifest']
            assert m['replicate_id'] == str(s['replicate']) and m['n_points'] == str(s['n_points'])
            for field in ('source_files', 'packages', 'r_gc_mem_grow', 'r_version',
                          'node_version', 'playwright_version', 'browser_version', 'hardware') + \
                         (('browser_renderer', 'browser_extra_args') if generation2 else ()):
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
            gpu = ('ggplot2','plotly_webgl','rdeckgl','rdeckgl_arrow','dbvisuals','vitessce')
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


# Linked-selection stage (benchmarks/linked_selection): one row per workflow,
# size, replicate, brush and endpoint. Every planned brush must have settled,
# within the deadline, on a linked view whose count matches an independent
# DuckDB count of the page's selection (Mosaic histograms between the counts
# with each brush edge moved two pixels inward and outward, maps and the Shiny
# baseline exactly).
LINKED_MAPS = ('dbvisuals', 'shiny_ggplot')


def verify_linked_selection(root, manifest, publication):
    assert sum(f['name'] == 'linked_selection_raw.csv' for f in manifest['files']) == 1, 'raw CSV needs exactly one checksum entry'
    assert manifest.get('browser_renderer'), 'missing provenance: browser_renderer'
    if publication:
        assert not manifest.get('browser_extra_args'), 'publication candidate measured with extra Chromium switches'
    for field in ('brushes', 'workflow_caps', 'quiet_ms', 'count_check'):
        assert manifest.get(field), 'missing provenance: ' + field
    with (root/'linked_selection_raw.csv').open() as stream:
        rows = list(csv.DictReader(stream))
    sizes = [int(float(v.strip())) for v in manifest['n_points'].split(',')]
    reps = int(manifest['replicates'])
    brushes = int(manifest['brushes'])
    caps = {k: int(float(v)) for k, v in (pair.split(':') for pair in manifest['workflow_caps'].split(','))}
    workflows = [w.strip() for w in manifest['workflows'].split(',')]
    planned = {(w, n, r, b, e) for w in workflows for n in sizes if n <= caps[w] for r in range(1, reps+1)
               for b in range(1, brushes+1) for e in (('hist', 'map') if w in LINKED_MAPS else ('hist',))}
    seen = set()
    grouped = defaultdict(list)
    for row in rows:
        assert row['endpoint'] not in ('', 'NA'), f"workflow without measured brushes: {row['workflow']} n={row['n_points']} rep={row['replicate']}: {row.get('error')}"
        key = (row['workflow'], int(float(row['n_points'])), int(row['replicate']), int(row['brush']), row['endpoint'])
        assert key not in seen, f'duplicate {key}'
        seen.add(key)
        assert row['ok'].lower() == 'true', f"failed {key}: {row.get('error')}"
        latency = float(row['latency_ms'])
        assert math.isfinite(latency) and latency > 0, f'invalid latency {key}'
        observed, expected = float(row['observed']), float(row['expected'])
        exact = row['endpoint'] == 'map' or row['workflow'] == 'shiny_ggplot'
        low, high = (expected, expected) if exact else (float(row['expected_low']), float(row['expected_high']))
        assert low <= expected <= high, f'bound does not contain the exact count {key}'
        assert low <= observed <= high, f'count mismatch {key}: {observed} outside [{low}, {high}]'
        assert row.get('webgl_renderer'), f'WebGL renderer not recorded {key}'
        if publication:
            assert row.get('load_mode') == 'http', f'not loaded over local HTTP {key}'
        grouped[key[:2] + (row['endpoint'],)].append(latency)
    assert seen == planned, f'grid mismatch: {len(planned-seen)} missing, {len(seen-planned)} extra'
    return dict(path=str(root), kind='linked_selection', rows=len(rows), conditions=len(grouped),
                replicates=reps, brushes=brushes, failures=0)


if __name__ == '__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('directories',nargs='+')
    parser.add_argument('--allow-smoke',action='store_true')
    args=parser.parse_args()
    for directory in args.directories:
        print(json.dumps(verify(directory,not args.allow_smoke),indent=2))
