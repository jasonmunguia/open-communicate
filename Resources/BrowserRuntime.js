// SwiftyCrow in-page runtime for DOM translation of Chromium browsers.
//
// Installed once per page. Owns a Map from a numeric id to the live text node
// and its ORIGINAL string, so revert is exact and markup/styling are never
// touched — only nodeValue is written. A MutationObserver plus scroll/resize
// listeners mark the page dirty, so the host only re-walks when something
// actually changed.
//
// Never leaves the machine: this file only reads and writes the DOM. The
// strings go to the app, which translates them with Apple's on-device
// Translation framework.
(function () {
  if (!window.__swiftyCrow) {
    var state = {
      map: new Map(),      // id -> { node, original }
      seq: 0,
      dirty: true,
      version: 1
    };
    window.__swiftyCrow = state;

    var markDirty = function () { state.dirty = true; };
    try {
      state.observer = new MutationObserver(function (records) {
        for (var i = 0; i < records.length; i++) {
          var r = records[i];
          // Ignore our own writes: they are characterData changes on nodes we
          // already own, otherwise every apply() would re-dirty the page.
          if (r.type === 'characterData' && state.writing) continue;
          state.dirty = true;
          break;
        }
      });
      state.observer.observe(document.documentElement, {
        childList: true, subtree: true, characterData: true
      });
    } catch (e) { /* observer unavailable: fall back to dirty-always */ }
    addEventListener('scroll', markDirty, { passive: true, capture: true });
    addEventListener('resize', markDirty, { passive: true });
  }

  var S = window.__swiftyCrow;
  var SKIP_TAGS = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEXTAREA: 1, CODE: 1, PRE: 1, SVG: 1 };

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
          // Needs at least one letter; pure punctuation/numbers add nothing.
          if (trimmed.length < 2 || !/[^\W\d_]/.test(trimmed)) return NodeFilter.FILTER_REJECT;
          if (n.__scId !== undefined) return NodeFilter.FILTER_REJECT; // already ours
          var p = n.parentElement;
          if (!p) return NodeFilter.FILTER_REJECT;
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

    // Same-origin iframes only; cross-origin frames throw and are skipped
    // (they would need their own injection, which the host cannot reach).
    var frames = doc.querySelectorAll ? doc.querySelectorAll('iframe') : [];
    for (var i = 0; i < frames.length && out.length < limit; i++) {
      try {
        var sub = frames[i].contentDocument;
        if (sub && seenDocs.indexOf(sub) === -1) {
          seenDocs.push(sub);
          collectFrom(sub, out, limit, seenDocs);
        }
      } catch (e) { /* cross-origin */ }
    }
  }

  var cmd = '__CMD__';

  if (cmd === 'collect') {
    var limit = __LIMIT__;
    var out = [];
    collectFrom(document, out, limit, [document]);
    S.dirty = false;
    return JSON.stringify({
      ok: true,
      nodes: out,
      pending: S.map.size,
      title: document.title,
      url: location.href
    });
  }

  if (cmd === 'apply') {
    var pairs = __PAYLOAD__;
    var applied = 0;
    S.writing = true;
    for (var k = 0; k < pairs.length; k++) {
      var entry = S.map.get(pairs[k].i);
      if (!entry || !entry.node) continue;
      try {
        // Preserve the original leading/trailing whitespace so inline layout
        // (spacing between adjacent inline elements) is unchanged.
        var raw = entry.original;
        var lead = raw.match(/^\s*/)[0];
        var tail = raw.match(/\s*$/)[0];
        entry.node.nodeValue = lead + pairs[k].x + tail;
        applied++;
      } catch (e) { /* node detached */ }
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
    return JSON.stringify({ ok: true, reverted: reverted });
  }

  if (cmd === 'status') {
    return JSON.stringify({ ok: true, dirty: S.dirty, owned: S.map.size, url: location.href });
  }

  return JSON.stringify({ ok: false, error: 'unknown command' });
})()
