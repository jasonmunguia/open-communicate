// Minimal DOM good enough to exercise the runtime's collect/apply/revert.
global.NodeFilter = { SHOW_TEXT: 4, FILTER_ACCEPT: 1, FILTER_REJECT: 2 };
class TextNode {
  constructor(v, parent) { this.nodeValue = v; this.parentElement = parent; this.isConnected = true; }
}
class Element {
  constructor(tag, opts = {}) {
    this.tagName = tag;
    this.children = [];
    this.textNodes = [];
    this.id = opts.id || '';
    this.isContentEditable = !!opts.editable;
    this.hidden = !!opts.hidden;
    this.style = { cssText: '' };
  }
  appendChild(c) { this.children.push(c); return c; }
  addText(v) { const t = new TextNode(v, this); this.textNodes.push(t); return t; }
  getBoundingClientRect() { return { top: 10, bottom: 30, left: 0, width: 200, height: 20 }; }
  closest() { return null; }
  remove() {}
  get ownerDocument() { return global.document; }
  setAttribute() {}
  addEventListener() {}
}
function walkAll(el, out) {
  for (const t of el.textNodes) out.push(t);
  for (const c of el.children) walkAll(c, out);
}
const body = new Element('BODY');
const p1 = body.appendChild(new Element('P'));
const t1 = p1.addText('  Hello world  ');          // leading/trailing space preserved
const p2 = body.appendChild(new Element('P'));
const t2 = p2.addText('Second sentence here');
const scriptEl = body.appendChild(new Element('SCRIPT'));
scriptEl.addText('var x = 1;');                     // must be skipped
const editable = body.appendChild(new Element('DIV', { editable: true }));
editable.addText('user is typing');                 // must be skipped
const numeric = body.appendChild(new Element('SPAN'));
numeric.addText('12345');                           // no letters: skipped

global.document = {
  body,
  documentElement: body,
  title: 'stub',
  createTreeWalker(root, what, filter) {
    const all = []; walkAll(root, all);
    let i = 0;
    return { nextNode() {
      while (i < all.length) {
        const n = all[i++];
        if (filter.acceptNode(n) === NodeFilter.FILTER_ACCEPT) return n;
      }
      return null;
    } };
  },
  querySelectorAll() { return []; },
  getElementById() { return null; },
  createElement(tag) { return new Element(tag.toUpperCase()); },
  defaultView: null
};
global.window = {
  screenX: 0, screenY: 0, innerHeight: 800, outerHeight: 900,
  addEventListener() {}, getComputedStyle() { return { visibility: 'visible', display: 'block' }; }
};
document.defaultView = window;
global.self = window;
global.isSecureContext = true;
global.location = { href: 'https://example.test/', origin: 'https://example.test' };
global.performance = { now: () => Date.now() };
global.MutationObserver = class { constructor(cb) { this.cb = cb; } observe() {} };
global.addEventListener = () => {};
module.exports = { t1, t2, body };
