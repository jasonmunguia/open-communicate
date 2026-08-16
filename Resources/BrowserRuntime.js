// SwiftyCrow in-page runtime for DOM translation of Chromium browsers.
//
// Installed once per page. Owns a Map from a numeric id to the live text node
// and its ORIGINAL string, so revert is exact and markup/styling are never
// touched — only nodeValue is written. A MutationObserver plus scroll/resize
// listeners mark the page dirty, so the host only re-walks when something
// actually changed.
//
// Two translation engines are supported. Chromium 138+ ships an on-device
// Translator API which, once its model is downloaded, translates in-page with
// no app round trip. Its first use per language pair requires a real user
// gesture, so the runtime can render a one-time prompt whose click handler
// calls Translator.create() directly. When the engine is unavailable the host
// falls back to Apple Translation; both sit behind the app's shared disk
// cache, so warm hits are instant either way and switching engines never
// invalidates cached work.
//
// Nothing leaves the machine: this file only reads and writes the DOM, and
// both engines are on-device.
//
// NOTE: Chromium's AppleScript `execute` does NOT await Promises — it returns
// {} for an async function. Every async operation here is therefore split
// into a synchronous kick-off that stores state on window, plus a synchronous
// status command the host polls.
(function () {
  if (!window.__swiftyCrow) {
    var state = {
      map: new Map(),      // id -> { node, original }
      seq: 0,
      dirty: true,
      version: 2,
      engine: {
        supported: ('Translator' in self),
        availability: 'unknown',
        ready: false,
        state: 'idle',     // idle|probing|awaiting-gesture|downloading|ready|error|dismissed
        progress: 0,
        error: null,
        pair: null
      },
      job: null            // in-flight engine translation
    };
    window.__swiftyCrow = state;

    var markDirty = function () { state.dirty = true; };
    try {
      state.observer = new MutationObserver(function (records) {
        for (var i = 0; i < records.length; i++) {
          // Ignore our own writes: otherwise every apply() re-dirties the page
          // and we would fight the framework in a loop.
          if (records[i].type === 'characterData' && state.writing) continue;
          state.dirty = true;
          break;
        }
      });
      state.observer.observe(document.documentElement, {
        childList: true, subtree: true, characterData: true
      });
    } catch (e) { /* observer unavailable: dirty-always */ }
    addEventListener('scroll', markDirty, { passive: true, capture: true });
    addEventListener('resize', markDirty, { passive: true });
  }

  var S = window.__swiftyCrow;
  var SKIP_TAGS = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEXTAREA: 1, CODE: 1, PRE: 1, SVG: 1 };

  function isOurs(node) {
    return node && node.__scId !== undefined && S.map.has(node.__scId);
  }

  // SPA RESILIENCE. Frameworks like React replace DOM nodes wholesale on
  // re-render, so entries in our map go stale: the node is detached, our
  // translation went with it, and the map would grow without bound across a
  // long session. Sweep detached entries before each walk — that both frees
  // them and makes their text eligible for re-collection in its new node, so
  // a re-rendered region recovers on the next dirty pass instead of silently
  // reverting to source text forever.
  function sweepDetached() {
    var dead = [];
    S.map.forEach(function (entry, id) {
      var node = entry.node;
      if (!node || !node.isConnected) { dead.push(id); }
    });
    for (var i = 0; i < dead.length; i++) { S.map.delete(dead[i]); }
    return dead.length;
  }

  function collectFrom(doc, out, limit, seenDocs) {
    if (!doc || out.length >= limit) return;
    var walker;
    try {
      walker = doc.createTreeWalker(doc.body || doc.documentElement, NodeFilter.SHOW_TEXT, {
        acceptNode: function (n) {
          if (out.length >= limit) return NodeFilter.FILTER_REJECT;
          var v = n.nodeValue;
          if (!v) return NodeFilter.FILTER_REJECT;
          var trimmed = v.trim();
          if (trimmed.length < 2 || !/[^\W\d_]/.test(trimmed)) return NodeFilter.FILTER_REJECT;
          if (isOurs(n)) return NodeFilter.FILTER_REJECT;
          var p = n.parentElement;
          if (!p) return NodeFilter.FILTER_REJECT;
          // Never translate our own UI.
          if (p.id === '__scCard' || (p.closest && p.closest('#__scCard'))) return NodeFilter.FILTER_REJECT;
          if (SKIP_TAGS[p.tagName]) return NodeFilter.FILTER_REJECT;
          if (p.isContentEditable) return NodeFilter.FILTER_REJECT;
          if (p.closest && p.closest('[contenteditable="true"],input,textarea')) return NodeFilter.FILTER_REJECT;
          var style = p.ownerDocument.defaultView.getComputedStyle(p);
          if (!style || style.visibility === 'hidden' || style.display === 'none') return NodeFilter.FILTER_REJECT;
          return NodeFilter.FILTER_ACCEPT;
        }
      });
    } catch (e) { return; }

    var n;
    while ((n = walker.nextNode())) {
      if (out.length >= limit) break;
      var rect;
      try { rect = n.parentElement.getBoundingClientRect(); } catch (e) { continue; }
      if (rect.width === 0 && rect.height === 0) continue;
      var inViewport = rect.bottom > 0 && rect.top < (doc.defaultView.innerHeight || 0);
      var id = ++S.seq;
      n.__scId = id;
      S.map.set(id, { node: n, original: n.nodeValue });
      out.push({ i: id, t: n.nodeValue.trim(), v: inViewport ? 1 : 0 });
    }

    // Same-origin iframes only. Cross-origin frames throw on contentDocument
    // and are skipped — the page context cannot reach them at all. That is a
    // browser security boundary, not something the design can work around.
    var frames = doc.querySelectorAll ? doc.querySelectorAll('iframe') : [];
    for (var i = 0; i < frames.length && out.length < limit; i++) {
      try {
        var sub = frames[i].contentDocument;
        if (sub && seenDocs.indexOf(sub) === -1) {
          seenDocs.push(sub);
          collectFrom(sub, out, limit, seenDocs);
        }
      } catch (e) { /* cross-origin: unreachable by design */ }
    }
  }

  function writeNode(entry, text) {
    // Preserve the original leading/trailing whitespace so inline layout
    // (spacing between adjacent inline elements) is unchanged.
    var raw = entry.original;
    var lead = raw.match(/^\s*/)[0];
    var tail = raw.match(/\s*$/)[0];
    entry.node.nodeValue = lead + text + tail;
  }

  var cmd = '__CMD__';

  // ---- Text collection -----------------------------------------------------

  if (cmd === 'collect') {
    var limit = __LIMIT__;
    var out = [];
    var swept = sweepDetached();
    collectFrom(document, out, limit, [document]);
    S.dirty = false;
    return JSON.stringify({
      ok: true, nodes: out, pending: S.map.size, swept: swept, url: location.href
    });
  }

  if (cmd === 'apply') {
    var pairs = __PAYLOAD__;
    var applied = 0;
    S.writing = true;
    for (var k = 0; k < pairs.length; k++) {
      var entry = S.map.get(pairs[k].i);
      if (!entry || !entry.node) continue;
      try { writeNode(entry, pairs[k].x); applied++; } catch (e) { /* detached */ }
    }
    S.writing = false;
    return JSON.stringify({ ok: true, applied: applied });
  }

  if (cmd === 'revert') {
    var reverted = 0;
    S.writing = true;
    S.map.forEach(function (entry) {
      try {
        if (entry.node && entry.node.nodeValue !== entry.original) {
          entry.node.nodeValue = entry.original;
        }
        if (entry.node) { delete entry.node.__scId; }
        reverted++;
      } catch (e) { /* detached */ }
    });
    S.writing = false;
    S.map.clear();
    S.seq = 0;
    S.dirty = true;
    var card = document.getElementById('__scCard');
    if (card) card.remove();
    return JSON.stringify({ ok: true, reverted: reverted });
  }

  if (cmd === 'status') {
    return JSON.stringify({ ok: true, dirty: S.dirty, owned: S.map.size, url: location.href });
  }

  // ---- Browser translation engine -----------------------------------------

  if (cmd === 'engineProbe') {
    var probePair = __PAYLOAD__;
    S.engine.pair = probePair.source + '->' + probePair.target;
    if (!S.engine.supported) {
      S.engine.state = 'error';
      S.engine.error = 'Translator API not present';
      return JSON.stringify({ ok: true, started: false });
    }
    if (S.engine.state === 'dismissed') {
      return JSON.stringify({ ok: true, started: false, dismissed: true });
    }
    S.engine.state = 'probing';
    (async function () {
      try {
        S.engine.availability = await Translator.availability({
          sourceLanguage: probePair.source,
          targetLanguage: probePair.target
        });
        if (S.engine.availability === 'available') {
          // Already downloaded: no gesture required, create it now.
          S.engine.translator = await Translator.create({
            sourceLanguage: probePair.source,
            targetLanguage: probePair.target
          });
          S.engine.ready = true;
          S.engine.state = 'ready';
        } else if (S.engine.state !== 'dismissed') {
          S.engine.state = 'awaiting-gesture';
        }
      } catch (e) {
        S.engine.state = 'error';
        S.engine.error = String(e);
      }
    })();
    return JSON.stringify({ ok: true, started: true });
  }

  if (cmd === 'engineStatus') {
    return JSON.stringify({
      ok: true,
      supported: S.engine.supported,
      availability: S.engine.availability,
      ready: S.engine.ready,
      state: S.engine.state,
      progress: S.engine.progress,
      createMs: S.engine.createMs || 0,
      error: S.engine.error
    });
  }

  // One-time enablement card. Its click handler runs inside a REAL user
  // gesture, the only context where Translator.create() may start a model
  // download — which is precisely why this cannot be done silently.
  if (cmd === 'enginePrompt') {
    var promptInfo = __PAYLOAD__;
    if (document.getElementById('__scCard')) {
      return JSON.stringify({ ok: true, shown: true, already: true });
    }
    if (S.engine.state === 'dismissed' || S.engine.ready) {
      return JSON.stringify({ ok: true, shown: false });
    }
    var card = document.createElement('div');
    card.id = '__scCard';
    card.setAttribute('data-swiftycrow', 'card');
    card.style.cssText = [
      'position:fixed', 'right:20px', 'bottom:20px', 'z-index:2147483647',
      'width:320px', 'padding:14px 16px', 'box-sizing:border-box',
      'background:rgba(28,28,30,0.96)', 'color:#fff', 'border-radius:14px',
      'box-shadow:0 10px 30px rgba(0,0,0,0.35)',
      'font:13px -apple-system,BlinkMacSystemFont,system-ui,sans-serif',
      'line-height:1.4', 'display:flex', 'gap:12px', 'align-items:flex-start'
    ].join(';');

    var glyph = document.createElement('div');
    glyph.style.cssText = 'flex:0 0 auto;width:26px;height:26px;margin-top:1px';
    glyph.innerHTML = '<svg viewBox="0 0 24 24" width="26" height="26" aria-hidden="true">' +
      '<rect x="1.5" y="3.5" width="13" height="10" rx="3" fill="none" stroke="#fff" stroke-width="1.6"/>' +
      '<path d="M4.5 16.5l0-3.2 3.2 0z" fill="#fff"/>' +
      '<rect x="9.5" y="10.5" width="13" height="10" rx="3" fill="#fff"/>' +
      '<path d="M19.5 23.5l0-3.2-3.2 0z" fill="#fff"/>' +
      '<text x="8" y="11" font-size="7" fill="#fff" text-anchor="middle" font-family="system-ui">A</text>' +
      '<text x="16" y="18.5" font-size="7.5" fill="#1c1c1e" text-anchor="middle" font-weight="700" font-family="system-ui">A</text>' +
      '</svg>';

    var body = document.createElement('div');
    body.style.cssText = 'flex:1 1 auto;min-width:0';
    var line = document.createElement('div');
    line.textContent = 'Enable faster in-browser translation for ' +
      (promptInfo.language || 'this language') + ' — one time';
    line.style.cssText = 'margin-bottom:10px';
    var row = document.createElement('div');
    row.style.cssText = 'display:flex;gap:8px;align-items:center';

    var enable = document.createElement('button');
    enable.textContent = 'Enable';
    enable.style.cssText = 'font:600 13px system-ui;padding:6px 14px;border:0;border-radius:8px;' +
      'background:#0a84ff;color:#fff;cursor:pointer';
    var later = document.createElement('button');
    later.textContent = 'Not now';
    later.style.cssText = 'font:13px system-ui;padding:6px 10px;border:0;border-radius:8px;' +
      'background:transparent;color:#9b9b9f;cursor:pointer';
    var progressLabel = document.createElement('span');
    progressLabel.style.cssText = 'font:12px system-ui;color:#9b9b9f';

    enable.addEventListener('click', function () {
      enable.disabled = true;
      enable.textContent = 'Downloading…';
      S.engine.state = 'downloading';
      S.engine.progress = 0;
      (async function () {
        try {
          var t0 = performance.now();
          S.engine.translator = await Translator.create({
            sourceLanguage: promptInfo.source,
            targetLanguage: promptInfo.target,
            monitor: function (m) {
              m.addEventListener('downloadprogress', function (e) {
                S.engine.progress = Math.round((e.loaded || 0) * 100);
                progressLabel.textContent = S.engine.progress + '%';
              });
            }
          });
          S.engine.ready = true;
          S.engine.state = 'ready';
          S.engine.availability = 'available';
          S.engine.createMs = Math.round(performance.now() - t0);
          var done = document.getElementById('__scCard');
          if (done) done.remove();
        } catch (e) {
          S.engine.state = 'error';
          S.engine.error = String(e);
          enable.disabled = false;
          enable.textContent = 'Retry';
          progressLabel.textContent = 'failed';
        }
      })();
    });

    later.addEventListener('click', function () {
      S.engine.state = 'dismissed';
      var dismissed = document.getElementById('__scCard');
      if (dismissed) dismissed.remove();
    });

    row.appendChild(enable);
    row.appendChild(later);
    row.appendChild(progressLabel);
    body.appendChild(line);
    body.appendChild(row);
    card.appendChild(glyph);
    card.appendChild(body);
    document.body.appendChild(card);
    return JSON.stringify({ ok: true, shown: true });
  }

  // Translate with the browser engine, writing results straight into the page.
  // Async kick-off; the host polls engineJob for progress and stats.
  if (cmd === 'engineTranslate') {
    var work = __PAYLOAD__;
    if (!S.engine.ready || !S.engine.translator) {
      return JSON.stringify({ ok: false, error: 'engine not ready' });
    }
    // results are returned to the host so BOTH engines feed the same shared
    // disk cache — switching engines never invalidates cached work.
    S.job = { done: false, applied: 0, total: work.length, chars: 0, ms: 0, error: null, results: [] };
    (async function () {
      var t0 = performance.now();
      var chars = 0;
      var applied = 0;
      var index = 0;
      async function worker() {
        while (index < work.length) {
          var item = work[index++];
          var entry = S.map.get(item.i);
          if (!entry || !entry.node) continue;
          try {
            var translated = await S.engine.translator.translate(item.t);
            if (translated) {
              if (translated !== item.t) {
                S.writing = true;
                writeNode(entry, translated);
                S.writing = false;
                applied++;
              }
              S.job.results.push({ i: item.i, t: item.t, x: translated });
            }
            chars += item.t.length;
            S.job.applied = applied;
            S.job.chars = chars;
          } catch (e) { /* skip this node */ }
        }
      }
      try {
        // Four in flight: whether this engine parallelizes is unknown, and the
        // host logs the resulting chars/s either way.
        await Promise.all([worker(), worker(), worker(), worker()]);
      } catch (e) {
        S.job.error = String(e);
      }
      S.job.ms = Math.round(performance.now() - t0);
      S.job.done = true;
    })();
    return JSON.stringify({ ok: true, started: true, total: work.length });
  }

  if (cmd === 'engineJob') {
    return JSON.stringify({ ok: true, job: S.job || { done: true, applied: 0, chars: 0, ms: 0 } });
  }

  return JSON.stringify({ ok: false, error: 'unknown command' });
})()
