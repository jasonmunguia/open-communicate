const stub = require('./domstub.js');
const fs = require('fs');
const path = require('path');
// Resolved from this file, so a fresh clone runs it from anywhere.
const runtimePath = path.resolve(__dirname, '..', '..', 'Resources', 'BrowserRuntime.js');
const src = fs.readFileSync(runtimePath, 'utf8');
function run(cmd, payload = '[]', limit = '400') {
  // Swift uses replacingOccurrences (replaces ALL); mirror that exactly.
  const code = src.replaceAll("'__CMD__'", `'${cmd}'`).replaceAll('__LIMIT__', limit).replaceAll('__PAYLOAD__', payload);
  return JSON.parse(eval(code));
}
let fails = 0;
const check = (cond, msg) => { if (!cond) { console.log('FAIL: ' + msg); fails++; } };

const before1 = stub.t1.nodeValue, before2 = stub.t2.nodeValue;

const c = run('collect');
check(c.ok, 'collect ok');
check(c.nodes.length === 2, `collect should find 2 translatable nodes, got ${c.nodes.length} (${c.nodes.map(n=>n.t)})`);
check(c.nodes.some(n => n.t === 'Hello world'), 'trimmed text returned');
check(!c.nodes.some(n => n.t.includes('var x')), 'script text skipped');
check(!c.nodes.some(n => n.t.includes('typing')), 'contenteditable skipped');
check(!c.nodes.some(n => n.t === '12345'), 'letterless text skipped');

const again = run('collect');
check(again.nodes.length === 0, 'second collect returns no already-owned nodes');

const ids = c.nodes.map(n => n.i);
const a = run('apply', JSON.stringify(ids.map((i, k) => ({ i, x: k === 0 ? 'Hola mundo' : 'Segunda frase' }))));
check(a.applied === 2, `apply should write 2, got ${a.applied}`);
check(stub.t1.nodeValue === '  Hola mundo  ', `whitespace preserved, got "${stub.t1.nodeValue}"`);
check(stub.t2.nodeValue === 'Segunda frase', 'second node written');

const r = run('revert');
check(r.reverted === 2, `revert should restore 2, got ${r.reverted}`);
check(stub.t1.nodeValue === before1, 'node 1 restored exactly');
check(stub.t2.nodeValue === before2, 'node 2 restored exactly');

const afterRevert = run('collect');
check(afterRevert.nodes.length === 2, 're-collect works after revert');

const st = run('engineStatus');
check(st.ok && st.supported === false, 'engineStatus degrades cleanly with no Translator API');
const et = run('engineTranslate', JSON.stringify([{ i: 1, t: 'x' }]));
check(et.ok === false, 'engineTranslate refuses when engine not ready');

console.log(fails === 0 ? 'CORE PASS' : `CORE FAILURES: ${fails}`);
if (fails > 0) process.exitCode = 1;

// --- SPA re-render: a framework replaces a node; the sweep must recover it.
(function spaTest() {
  let f = 0;
  run('revert');              // start from a clean, unowned page
  const c1 = run('collect');
  if (c1.nodes.length === 0) { console.log('SPA FAIL: nothing collected'); f++; }
  run('apply', JSON.stringify(c1.nodes.map(n => ({ i: n.i, x: 'TRANSLATED' }))));
  // React-style: detach the old text node, insert a fresh one with new text.
  stub.t2.isConnected = false;
  const fresh = stub.t2.parentElement.addText('Rewritten by the framework');
  const c2 = run('collect');
  if (c2.swept < 1) { console.log(`SPA FAIL: expected sweep of detached node, got ${c2.swept}`); f++; }
  if (!c2.nodes.some(n => n.t === 'Rewritten by the framework')) {
    console.log('SPA FAIL: re-rendered node not recovered'); f++;
  }
  console.log(f === 0 ? 'SPA PASS' : `SPA FAILURES: ${f}`);
  process.exitCode = f === 0 ? 0 : 1;
})();
