// libghostty-vt WebAssembly bridge for the Flutter web terminal.
//
// Loads ghostty-vt.wasm and exposes a small API on window.GhosttyVt. The call
// sequence mirrors the native FFI TerminalState and was verified end-to-end in
// Node (feedBytes -> render grid). The terminal handle and render-state handles
// are opaque pointer-sized values into the wasm linear memory.
(function () {
  const DATA_ROW_ITERATOR = 4;
  const ROW_DATA_CELLS = 3;
  const GLEN = 3;
  const GBUF = 4;
  const BG_COLOR = 5;
  const FG_COLOR = 6;
  const CURSOR_VISIBLE = 11;
  const CURSOR_HAS_VALUE = 14;
  const CURSOR_X = 15;
  const CURSOR_Y = 16;
  const TERMINAL_DATA_ACTIVE_SCREEN = 6;
  const TERMINAL_DATA_SCROLLBAR = 9;
  const TERMINAL_DATA_VIEWPORT_ACTIVE = 32;
  const TERMINAL_DATA_MODE = 37;
  const TERMINAL_OPT_SCROLLBACK_MAX_BYTES = 28;
  const TERMINAL_OPT_SCROLLBACK_MAX_LINES = 29;
  const SCROLL_VIEWPORT_BOTTOM = 1;
  const SCROLL_VIEWPORT_ROW = 3;
  const RENDER_STATE_OPTION_OVERSCAN = 2;
  const MODE_BRACKETED_PASTE = 2004;

  let e = null; // wasm exports
  const dv = () => new DataView(e.memory.buffer);
  const u8 = () => new Uint8Array(e.memory.buffer);
  const alloc = (n) => e.ghostty_wasm_alloc(n);
  const rdU32 = (p) => dv().getUint32(p, true);
  const textEncoder = new TextEncoder();

  // Scratch slots (allocated once after load).
  let rsSlot, iterSlot, cellsSlot, lenSlot;
  let graphemeBuffer, graphemeBytes, graphemeCapacity;
  let terminalDataSlot, scrollbarSlot, scrollViewportSlot;
  let keyEncoder, keyEvent, keyBuf, keyLenSlot, pasteModeSlot;
  let keyText, keyTextBuf, keyTextCapacity;

  const freeBytes = (ptr, len) => {
    if (ptr && e.ghostty_wasm_free) {
      e.ghostty_wasm_free(ptr, len);
    }
  };

  const readScrollbar = (term) => {
    e.ghostty_terminal_get(term, TERMINAL_DATA_SCROLLBAR, scrollbarSlot);
    const d = dv();
    return {
      total: Number(d.getBigUint64(scrollbarSlot, true)),
      offset: Number(d.getBigUint64(scrollbarSlot + 8, true)),
      len: Number(d.getBigUint64(scrollbarSlot + 16, true)),
    };
  };

  const readActiveScreen = (term) => {
    e.ghostty_terminal_get(term, TERMINAL_DATA_ACTIVE_SCREEN, terminalDataSlot);
    return rdU32(terminalDataSlot);
  };

  const readViewportActive = (term) => {
    e.ghostty_terminal_get(term, TERMINAL_DATA_VIEWPORT_ACTIVE, terminalDataSlot);
    return dv().getUint8(terminalDataSlot) !== 0;
  };

  const readGrapheme = (cells) => {
    if (e.ghostty_render_state_row_cells_get(cells, GLEN, lenSlot) !== 0) return '';
    const length = rdU32(lenSlot);
    if (!length) return '';
    if (length > graphemeCapacity) {
      freeBytes(graphemeBytes, graphemeCapacity * 4);
      while (graphemeCapacity < length) graphemeCapacity *= 2;
      graphemeBytes = alloc(graphemeCapacity * 4);
    }
    const d = dv();
    d.setUint32(graphemeBuffer, graphemeBytes, true);
    d.setUint32(graphemeBuffer + 4, graphemeCapacity, true);
    d.setUint32(graphemeBuffer + 8, 0, true);
    if (e.ghostty_render_state_row_cells_get(cells, GBUF, graphemeBuffer) !== 0) return '';
    let text = '';
    for (let i = 0; i < rdU32(graphemeBuffer + 8); i++) {
      text += String.fromCodePoint(d.getUint32(graphemeBytes + i * 4, true));
    }
    return text;
  };

  const scrollViewport = (term, tag, value = 0) => {
    // GhosttyTerminalScrollViewport is a 4-byte tag followed by an 8-byte
    // aligned, 16-byte union. intptr_t is 32-bit for wasm32.
    u8().fill(0, scrollViewportSlot, scrollViewportSlot + 24);
    const d = dv();
    d.setUint32(scrollViewportSlot, tag, true);
    if (tag === SCROLL_VIEWPORT_ROW) {
      d.setUint32(scrollViewportSlot + 8, Math.max(0, Math.trunc(value)), true);
    }
    e.ghostty_terminal_scroll_viewport(term, scrollViewportSlot);
  };

  const api = {
    ready: null,

    // Create a terminal of the given grid size; returns an opaque handle.
    newTerminal(cols, rows) {
      const slot = alloc(4);
      e.ghostty_terminal_new(0, slot, cols, rows);
      const terminal = rdU32(slot);
      freeBytes(slot, 4);

      // Use Ghostty's physical-line limit. The constructor also installs a
      // small byte limit, so remove it before enabling the 10,000-line cap.
      const limit = alloc(4); // wasm32 size_t
      dv().setUint32(limit, 0xffffffff, true); // SIZE_MAX disables the byte limit.
      e.ghostty_terminal_set(terminal, TERMINAL_OPT_SCROLLBACK_MAX_BYTES, limit);
      dv().setUint32(limit, 10000, true);
      e.ghostty_terminal_set(terminal, TERMINAL_OPT_SCROLLBACK_MAX_LINES, limit);
      freeBytes(limit, 4);
      return terminal;
    },

    freeTerminal(term) {
      if (term) e.ghostty_terminal_free(term);
    },

    resize(term, cols, rows, cw, ch) {
      if (e.ghostty_terminal_resize) e.ghostty_terminal_resize(term, cols, rows, cw, ch);
    },

    scrollToOffset(term, offset) {
      scrollViewport(term, SCROLL_VIEWPORT_ROW, offset);
    },

    scrollToBottom(term) {
      scrollViewport(term, SCROLL_VIEWPORT_BOTTOM);
    },

    scrollbarMetricsJson(term) {
      return JSON.stringify(readScrollbar(term));
    },

    // Feed bytes (Uint8Array) from the remote PTY into the engine.
    write(term, bytes) {
      const buf = alloc(bytes.length);
      u8().set(bytes, buf);
      e.ghostty_terminal_vt_write(term, buf, bytes.length);
      if (e.ghostty_wasm_free) e.ghostty_wasm_free(buf, bytes.length);
      // Ghostty owns viewport following and history anchoring across writes.
    },

    // Encode one semantic key event against the terminal's current modes.
    // key/action/mods use the public Ghostty C API enum values.
    encodeKey(term, key, action, mods, text, unshiftedCodepoint) {
      e.ghostty_key_encoder_set_from_terminal(keyEncoder, term);
      e.ghostty_key_event_set_key(keyEvent, key);
      e.ghostty_key_event_set_action(keyEvent, action);
      e.ghostty_key_event_set_mods(keyEvent, mods);
      e.ghostty_key_event_set_unshifted_codepoint(keyEvent, unshiftedCodepoint);

      let textLen = 0;
      if (text) {
        const encoded = textEncoder.encode(text);
        textLen = encoded.length;
        if (textLen > keyTextCapacity) {
          freeBytes(keyTextBuf, keyTextCapacity);
          keyTextCapacity = 1;
          while (keyTextCapacity < textLen) keyTextCapacity *= 2;
          keyTextBuf = alloc(keyTextCapacity);
        }
        if (textLen) u8().set(encoded, keyTextBuf);
      }
      dv().setUint32(keyText, textLen ? keyTextBuf : 0, true);
      dv().setUint32(keyText + 4, textLen, true);
      e.ghostty_key_event_set_utf8(keyEvent, keyText);
      const result = e.ghostty_key_encoder_encode(
        keyEncoder,
        keyEvent,
        keyBuf,
        256,
        keyLenSlot,
      );
      const written = rdU32(keyLenSlot);
      const output = result === 0 && written ? u8().slice(keyBuf, keyBuf + written) : new Uint8Array();
      // The event doesn't own the text pointer; don't retain it between calls.
      dv().setUint32(keyText, 0, true);
      dv().setUint32(keyText + 4, 0, true);
      e.ghostty_key_event_set_utf8(keyEvent, keyText);
      return output;
    },

    // Sanitize and encode a paste according to DEC mode 2004.
    encodePaste(term, bytes) {
      if (!bytes.length) return new Uint8Array();
      const d = dv();
      d.setUint16(pasteModeSlot, MODE_BRACKETED_PASTE, true);
      d.setUint8(pasteModeSlot + 2, 0);
      const modeResult = e.ghostty_terminal_get(term, TERMINAL_DATA_MODE, pasteModeSlot);
      const bracketed = modeResult === 0 && d.getUint8(pasteModeSlot + 2) !== 0;
      const input = alloc(bytes.length);
      u8().set(bytes, input);
      const outputCapacity = bytes.length + 12;
      const output = alloc(outputCapacity);
      const result = e.ghostty_paste_encode(
        input,
        bytes.length,
        bracketed,
        output,
        outputCapacity,
        keyLenSlot,
      );
      const written = rdU32(keyLenSlot);
      const encoded = result === 0 && written
        ? u8().slice(output, output + written)
        : new Uint8Array();
      freeBytes(input, bytes.length);
      freeBytes(output, outputCapacity);
      return encoded;
    },

    // Extract the visible grid as text (one string per row, joined by \n).
    gridText(term) {
      e.ghostty_render_state_update(rsSlot.rs, term);
      e.ghostty_render_state_get(rsSlot.rs, DATA_ROW_ITERATOR, iterSlot);
      const iter = () => rdU32(iterSlot);
      const cells = () => rdU32(cellsSlot);
      const rows = [];
      let guard = 0;
      while (e.ghostty_render_state_row_iterator_next(iter()) && guard++ < 1000) {
        e.ghostty_render_state_row_get(iter(), ROW_DATA_CELLS, cellsSlot);
        let line = '';
        let cg = 0;
        while (e.ghostty_render_state_row_cells_next(cells()) && cg++ < 2000) {
          line += readGrapheme(cells());
        }
        rows.push(line.replace(/\s+$/, ''));
      }
      while (rows.length && rows[rows.length - 1] === '') rows.pop();
      return rows.join('\n');
    },

    // Extract the visible grid WITH per-cell colors, as a JSON string:
    // { rows: [ [ {t, f:[r,g,b], b:[r,g,b]} ... ] ... ] }. Adjacent cells with
    // the same fg/bg are coalesced into one run.
    gridCellsJson(term) {
      this._colorSlot = this._colorSlot || alloc(4);
      const cslot = this._colorSlot;
      e.ghostty_render_state_update(rsSlot.rs, term);
      e.ghostty_render_state_get(rsSlot.rs, DATA_ROW_ITERATOR, iterSlot);
      const iter = () => rdU32(iterSlot);
      const cells = () => rdU32(cellsSlot);
      const rgb = () => {
        const d = dv();
        return [d.getUint8(cslot), d.getUint8(cslot + 1), d.getUint8(cslot + 2)];
      };
      e.ghostty_render_state_get(rsSlot.rs, FG_COLOR, cslot);
      const defaultForeground = rgb();
      e.ghostty_render_state_get(rsSlot.rs, BG_COLOR, cslot);
      const defaultBackground = rgb();
      const readColor = (kind, fallback) => {
        // An unstyled cell has no explicit color and leaves the output untouched.
        const result = e.ghostty_render_state_row_cells_get(cells(), kind, cslot);
        return result === 0 ? rgb() : fallback;
      };
      const rows = [];
      let guard = 0;
      while (e.ghostty_render_state_row_iterator_next(iter()) && guard++ < 1000) {
        e.ghostty_render_state_row_get(iter(), ROW_DATA_CELLS, cellsSlot);
        const runs = [];
        let cur = null;
        let cg = 0;
        while (e.ghostty_render_state_row_cells_next(cells()) && cg++ < 2000) {
          const ch = readGrapheme(cells()) || ' ';
          const f = readColor(FG_COLOR, defaultForeground);
          const b = readColor(BG_COLOR, defaultBackground);
          if (cur && cur.f[0] === f[0] && cur.f[1] === f[1] && cur.f[2] === f[2] &&
              cur.b[0] === b[0] && cur.b[1] === b[1] && cur.b[2] === b[2]) {
            cur.t += ch;
          } else {
            cur = { t: ch, f, b };
            runs.push(cur);
          }
        }
        rows.push(runs);
      }
      // Cursor position (viewport coords) + visibility.
      const rsGet = (kind, bytes) => {
        if (e.ghostty_render_state_get(rsSlot.rs, kind, cslot) !== 0) return 0;
        const d = dv();
        return bytes === 1 ? d.getUint8(cslot) : d.getUint16(cslot, true);
      };
      const cursor = {
        vis: rsGet(CURSOR_VISIBLE, 1) !== 0 && rsGet(CURSOR_HAS_VALUE, 1) !== 0,
        x: rsGet(CURSOR_X, 2),
        y: rsGet(CURSOR_Y, 2),
      };
      const alternateScreenActive = readActiveScreen(term) === 1;
      return JSON.stringify({
        rows,
        cursor,
        scrollbar: readScrollbar(term),
        alternateScreenActive,
        viewportActive: readViewportActive(term),
      });
    },
  };

  // NOTE: WebAssembly.instantiate's first arg must be a BufferSource/Module,
  // not a Promise — so resolve the arrayBuffer first, THEN instantiate.
  api.ready = fetch('ghostty-vt.wasm')
    .then((r) => r.arrayBuffer())
    .then((buf) => WebAssembly.instantiate(buf, { env: { log: () => {} } }))
    .then((res) => {
      e = res.instance.exports;
      // Persistent render-state + iterator/cells handles.
      const rsSlotPtr = alloc(4);
      e.ghostty_render_state_new(0, rsSlotPtr);
      rsSlot = { rs: rdU32(rsSlotPtr) };
      const verticalOverscan = alloc(4);
      dv().setUint16(verticalOverscan, 1, true);
      dv().setUint16(verticalOverscan + 2, 1, true);
      e.ghostty_render_state_set(
        rsSlot.rs,
        RENDER_STATE_OPTION_OVERSCAN,
        verticalOverscan,
      );
      freeBytes(verticalOverscan, 4);
      iterSlot = alloc(4);
      e.ghostty_render_state_row_iterator_new(0, iterSlot);
      cellsSlot = alloc(4);
      e.ghostty_render_state_row_cells_new(0, cellsSlot);
      lenSlot = alloc(4);
      graphemeBuffer = alloc(12); // GhosttyCodepointBuffer on wasm32
      graphemeCapacity = 64;
      graphemeBytes = alloc(graphemeCapacity * 4);
      terminalDataSlot = alloc(4);
      scrollbarSlot = alloc(24);
      scrollViewportSlot = alloc(24);
      const keyEncoderSlot = alloc(4);
      const keyEventSlot = alloc(4);
      e.ghostty_key_encoder_new(0, keyEncoderSlot);
      e.ghostty_key_event_new(0, keyEventSlot);
      keyEncoder = rdU32(keyEncoderSlot);
      keyEvent = rdU32(keyEventSlot);
      keyBuf = alloc(256);
      keyLenSlot = alloc(4);
      pasteModeSlot = alloc(4); // GhosttyTerminalModeConfig
      keyText = alloc(8); // GhosttyString on wasm32
      keyTextCapacity = 64;
      keyTextBuf = alloc(keyTextCapacity);
      return true;
    })
    .catch((err) => {
      console.error('GhosttyVt load failed:', err);
      return false;
    });

  window.GhosttyVt = api;
})();
