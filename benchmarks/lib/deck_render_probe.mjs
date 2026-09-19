// Browser-side semantic probe shared by point and geometry benchmarks.
// Installed before navigation. Checks the live layer, not the input R row count.
export function installDeckProbe() {
  const state = {deck: null, frames: 0, frameMs: null};
  window.__dbvizDeckProbe = state;
  const attach = () => {
    if (!state.deck) {
      // rDeckgl stores the Deck on the widget element; the dbVisuals viewer
      // stores it on its canvas and board, which carry no id attribute.
      const el = document.querySelector('.deckgl.html-widget') || [...document.querySelectorAll('*')].find(e => e.__deckInstance);
      const deck = el?.__deckInstance;
      if (deck) {
        state.deck = deck;
        const previous = deck.props.onAfterRender;
        deck.setProps({onAfterRender: (...args) => {
          previous?.(...args);
          state.frames += 1;
          state.frameMs = performance.now();
        }});
        deck.redraw(true);
      }
      requestAnimationFrame(attach);
    }
  };
  requestAnimationFrame(attach);
}

export function inspectDeck(expectedRows) {
  const state = window.__dbvizDeckProbe;
  const deck = state?.deck;
  if (!deck) return null;
  const layers = deck.layerManager?.getLayers() || [];
  const top = layers.find(l => !l.parent) || layers[0];
  if (!top) return {rows: 0, valid: false, reason: 'no layer'};
  const data = top.props.data;
  const rows = data?.numRows ?? (Array.isArray(data) ? data.length : data?.length);
  const out = {rows: rows ?? null, valid: false, frames: state.frames, frame_ms: state.frameMs};
  if (rows !== expectedRows || rows <= 0 || !state.frames || !top.isLoaded || top.props.visible === false) return out;
  const indices = [...new Set([0, Math.floor(rows / 2), rows - 1])];
  if (data?.schema || top.constructor.layerName === 'SolidPolygonLayer') {
    const name = top.props.geometryColumn || 'geometry';
    const geometry = data.getChild?.(name);
    const field = data.schema?.fields.find(f => f.name === name);
    const extension = field?.metadata?.get('ARROW:extension:name');
    if (data.schema && (!geometry || geometry.nullCount !== 0 || !['geoarrow.polygon', 'geoarrow.multipolygon'].includes(extension))) return out;
    if (!data.schema && data.startIndices?.length !== rows + 1) return out;
    const leaves = layers.filter(l => !l.isComposite && l.id.startsWith(top.id));
    const filled = leaves.find(l => l.constructor.layerName === 'SolidPolygonLayer');
    const attrs = filled?.getAttributeManager()?.getAttributes();
    const positions = attrs?.vertexPositions?.value;
    if (!positions?.length || !attrs?.indices?.value?.length) return out;
    for (const i of [0, Math.floor(positions.length / 2), positions.length - 1]) {
      if (!Number.isFinite(positions[i])) return out;
    }
    if (geometry && indices.some(i => geometry.get(i) == null)) return out;
  } else if (data?.attributes?.getPosition?.value) {
    // Binary attribute binding (Arrow/Parquet transport): positions are an
    // interleaved typed array; the row count is data.length.
    const value = data.attributes.getPosition.value;
    const size = data.attributes.getPosition.size || 3;
    if (value.length !== rows * size) return out;
    for (const index of indices) {
      if (!Number.isFinite(value[index * size]) || !Number.isFinite(value[index * size + 1])) return out;
    }
    out.binding = 'binary';
  } else {
    if (!Array.isArray(data) || typeof top.props.getPosition !== 'function') return out;
    for (const index of indices) {
      const position = top.props.getPosition(data[index], {index, data, target: []});
      if (!position || position.length < 2 || !Number.isFinite(position[0]) || !Number.isFinite(position[1])) return out;
    }
    out.binding = 'rows';
  }
  // A fully transparent or undrawn layer must fail even with correct row binding.
  const canvas = deck.canvas;
  if (!canvas?.width || !canvas?.height) return out;
  const sample = document.createElement('canvas');
  sample.width = sample.height = 128;
  const ctx = sample.getContext('2d', {willReadFrequently: true});
  ctx.drawImage(canvas, 0, 0, 128, 128);
  const pixels = ctx.getImageData(0, 0, 128, 128).data;
  let opaque = 0;
  for (let i = 3; i < pixels.length; i += 4) if (pixels[i] > 0) opaque++;
  out.opaque_pixels = opaque;
  out.valid = opaque > 0;
  return out;
}

export async function waitForDeck(page, expectedRows, timeoutMs) {
  await page.evaluate(source => {window.__dbvizInspectDeck = (0, eval)(`(${source})`);}, inspectDeck.toString());
  return page.evaluate(async ({expectedRows, timeoutMs}) => {
    const end = performance.now() + timeoutMs;
    let last = null;
    while (performance.now() < end) {
      try { last = window.__dbvizInspectDeck(expectedRows); } catch (e) { last = {valid: false, reason: String(e)}; }
      if (last?.valid) return {...last, render_ms: performance.now(), success: true};
      await new Promise(resolve => requestAnimationFrame(resolve));
    }
    return {...last, success: false, render_ms: null, error: 'Expected valid, drawn geometry/points not observed'};
  }, {expectedRows, timeoutMs});
}
