const {readFileSync} = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');

// The "move accounts" dialogs of Settings: what comes out of a file is escaped, every answer the
// app can give has words, and they are there in every language.
const root = path.join(__dirname, '..');
const settings = readFileSync(path.join(root, 'codenotch/ui/settings.html'), 'utf8');
const between = (text, from, to) => text.slice(text.indexOf(from), text.indexOf(to));
const tables = vm.runInNewContext(between(settings, 'const PT_BR_STATIC', "let uiLang = 'en';")
  + '; ({STATIC_TEXT, TRANSFER_KEYS, TRANSFER_COPY})');

function page() {
  const context = {
    ui: key => key,
    esc: text => String(text).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'})[c]),
  };
  vm.createContext(context);
  vm.runInContext(between(settings, '// TRANSFER_PAGE_START', '// TRANSFER_PAGE_END')
    + ';var draw = s => { sheet = s; return s.kind === "export" ? exportSheet() : importSheet(); };'
    + 'var words = { TRANSFER_PROBLEMS, TRANSFER_REFUSALS, completeCode };', context);
  return context;
}

test('every language has every transfer string', () => {
  assert.equal(Object.keys(tables.TRANSFER_COPY).length, 9);
  for (const [lang, values] of Object.entries(tables.TRANSFER_COPY)) {
    assert.equal(values.length, tables.TRANSFER_KEYS.length, lang);
    assert.ok(values.every(Boolean), lang);
  }
});

test('every answer the app can give has words', () => {
  const rust = readFileSync(path.join(root, 'codenotch/src/transfer.rs'), 'utf8');
  const variants = between(rust, 'pub enum Problem {', '// ---------------- Strict JSON')
    .split('\n').slice(1).map(line => line.trim().replace(',', '')).filter(name => /^[A-Z]\w+$/.test(name));
  const {words} = page();
  assert.deepEqual(Object.keys(words.TRANSFER_PROBLEMS).sort(), variants.map(v => v[0].toLowerCase() + v.slice(1)).sort());
  for (const text of [...Object.values(words.TRANSFER_PROBLEMS), ...Object.values(words.TRANSFER_REFUSALS)]) {
    assert.ok(tables.TRANSFER_KEYS.includes(text), text);
  }
});

test('what a file says is never markup', () => {
  const hostile = '"><img src=x onerror=alert(1)>';
  const {draw} = page();
  const html = draw({ kind:'import', busy:false, failure:'', chosen:new Set([0]), results:null,
    items:[{ provider:hostile, label:hostile, address:hostile, problem:null }] })
    + draw({ kind:'export', code:'', busy:false, failure:'', chosen:new Set(),
      candidates:[{ id:hostile, name:hostile, address:hostile, problem:null }] })
    + draw({ kind:'import', busy:false, failure:'', items:null, typed:hostile });
  assert.ok(!html.includes('<img'), html);
});

test('a row with a problem cannot be chosen, and a code must be whole', () => {
  const {draw, words} = page();
  const html = draw({ kind:'export', code:'', busy:false, failure:'', chosen:new Set(),
    candidates:[{ id:'codex:default', name:'Codex', address:null, problem:'apiKey' }] });
  assert.match(html, /disabled[^>]*><div>Codex/);
  assert.match(html, /data-act="save" disabled/);
  assert.ok(words.completeCode(' abcde fghjk-mnpqr stuvw '));
  assert.ok(!words.completeCode('ABCDE-FGHJK-MNPQR-STUV'));
  assert.ok(!words.completeCode('ABCDE-FGHJK-MNPQR-STUV0'));
});
