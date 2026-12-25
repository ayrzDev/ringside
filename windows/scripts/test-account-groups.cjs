// The grouped card and the strings of several accounts, run from the pages themselves.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const read = name => fs.readFileSync(path.join(__dirname, '../codenotch/ui', name), 'utf8');
const notch = read('notch.html'), settings = read('settings.html');
const LANGUAGES = ['en', 'pt-BR', 'zh', 'zh-Hant', 'ja', 'ko', 'ru', 'uk', 'es', 'tr'];

function between(source, begin, end) {
  const from = source.indexOf(begin), to = source.indexOf(end, from);
  assert.ok(from >= 0 && to > from, begin);
  return source.slice(from, to);
}

function page(lang = 'en') {
  const esc = s => String(s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  const context = vm.createContext({
    Date, Math, uiLang: lang, showRemaining: false, stateSnap: { sessions: [], clock_24h: true }, activity: [],
    SESSION_ROWS: 5, STATE_DOT: {}, WATCH: 'w', INK: 'i', esc, glyphHtml: () => '', moreRow: n => (n > 0 ? `+${n}` : ''),
    ui: () => ({ locale: 'en-GB', resetting: 'Resetting…' }), textCopy: v => v || '', ago: () => 'then', staleOf: () => false,
    tone: () => 'red', barWidth: w => Math.round(w.used * 100), pctText: f => String(Math.round(f * 100)),
    leftPctText: f => String(100 - Math.round(f * 100)), trPercent: f => '%' + f,
    daysApart: (a, b) => Math.round((b - a) / 86400000),
  });
  vm.runInContext(between(notch, '// GROUP_CARD_START', '// GROUP_CARD_END').replace('const GROUP_COPY', 'var GROUP_COPY'), context);
  return context;
}

const row = (id, used, over = {}) => ({ window: { id, used, resets_at: Date.now() + 3600000 * 3, duration_ms: id === 'primary' ? 18000000 : 604800000 }, lapsed: false, ...over });
const account = (label, over = {}) => ({ label, rows: [row('primary', 0.42), row('secondary', 0.1)], fetched_at: Date.now(), note: '', ...over });
const cell = accounts => ({ base: 'codex', name: 'Codex', group: { available: 1, total: 2, accounts } });

test('every language has the whole of the grouped card', () => {
  const copy = page().GROUP_COPY;
  assert.deepEqual(Object.keys(copy).sort(), [...LANGUAGES].sort());
  for (const lang of LANGUAGES) {
    assert.deepEqual(Object.keys(copy[lang]), Object.keys(copy.en), lang);
    for (const [key, value] of Object.entries(copy.en)) assert.equal(typeof copy[lang][key], typeof value, `${lang}.${key}`);
  }
  assert.equal(copy.tr.spent('14:20'), 'Doldu · 14:20');
  assert.equal(copy.tr.available(1, 3), '1/3 hesap müsait');
});

test('the notes that are matched whole are translated in every language', () => {
  const TEXT = vm.runInNewContext(between(notch, 'const TEXT={', '\nconst PATTERNS={') + '\n;TEXT');
  for (const lang of LANGUAGES.filter(l => l !== 'en'))
    for (const note of ["Run gh auth login — Ringside borrows the GitHub CLI's session.", 'Signed out — sign in again from Settings']) {
      assert.ok(TEXT[lang] && TEXT[lang][note], `${lang}: ${note}`);
      assert.notEqual(TEXT[lang][note], note, lang);
    }
});

test('the settings strings of ChatGPT accounts exist in every language', () => {
  const tables = between(settings, 'const CODEX_COPY = {', 'const DEEPSEEK_COPY = {');
  const STATIC_TEXT = Object.fromEntries(LANGUAGES.filter(l => l !== 'en').map(l => [l, {}]));
  const keys = vm.runInNewContext(tables + ';CODEX_KEYS', { STATIC_TEXT });
  assert.equal(keys.length, 6);
  for (const [lang, values] of Object.entries(STATIC_TEXT))
    for (const key of keys) assert.ok(values[key] && values[key] !== key, `${lang}: ${key}`);
});

test('a spent account takes one line and says when it opens', () => {
  const p = page('tr');
  const html = p.accountBlock(account('b@example.com', { spent_until: Date.now() + 30 * 60000 }), false);
  assert.match(html, /Doldu · 30 dk/);
  assert.doesNotMatch(html, /a-row|a-note/);
});

test('signed-out and duplicate accounts say so, and a lapsed figure is not shown as current', () => {
  const p = page();
  assert.match(p.accountBlock(account('a', { signed_out: true }), false), /Signed out — sign in again from Settings/);
  assert.match(p.accountBlock(account('a', { same_as: 'work@example.com', rows: [] }), false), /Same account as work@example.com/);
  const lapsed = p.accountBlock(account('a', { rows: [row('primary', 0.9, { lapsed: true })] }), false);
  assert.match(lapsed, /a-pct">—</);
  assert.doesNotMatch(lapsed, /a-fill|90%/);
});

test('names from accounts are escaped', () => {
  const p = page();
  const nasty = '<img src=x onerror=alert(1)>';
  const html = p.groupCardHtml(cell([account(nasty), account('b', { same_as: nasty, rows: [] })]), 2, false, 5);
  assert.doesNotMatch(html, /<img/);
  assert.match(html, /&lt;img/);
});

test('accounts that do not fit are counted, never dropped silently', () => {
  const p = page();
  const accounts = Array.from({ length: 8 }, (_, i) => account('acc' + i));
  const layouts = p.groupLayouts(8);
  assert.equal(layouts[0].join(), '8,false,5');
  assert.equal(layouts.at(-1).join(), '1,true,1');
  for (const [listed, brief, sessions] of layouts) {
    const html = p.groupCardHtml(cell(accounts), listed, brief, sessions);
    assert.equal((html.match(/class="acc"/g) || []).length, listed);
    assert.equal(html.includes(`+${8 - listed} more`), listed < 8);
  }
});

test('a provider is one ring only with two or more cells and grouping on', () => {
  const context = vm.createContext({});
  vm.runInContext(between(notch, "// Rust's ranking of each provider", 'function loadGroups') + ';var setRings = r => { rings = r; };', context);
  const cells = n => Array.from({ length: n }, (_, i) => ({ id: i ? 'codex@' + i : 'codex', base: 'codex', glyph: 'Cx' }));
  const best = { status: 'ok', note: '', fetched_at: 1, windows: [], backoff_until: 0 };
  context.setRings({ grouped: true, groups: [{ provider: 'codex', accounts: [best], available: 1, total: 1 }] });
  for (const n of [0, 1]) assert.equal(context.groupedCells('codex', cells(n)).length, n);
  for (const n of [2, 8]) {
    const out = context.groupedCells('codex', cells(n));
    assert.deepEqual([out.length, out[0].id, out[0].name], [1, 'group:codex', 'Codex']);
  }
  assert.equal(context.groupedCells('claude', cells(2)).length, 2, 'no group for this provider');
  context.setRings({ grouped: false, groups: [{ provider: 'codex', accounts: [best] }] });
  assert.equal(context.groupedCells('codex', cells(2)).length, 2);
});

test('the card takes the fullest layout that fits, and the smallest when none does', () => {
  const draw = fits => {
    const tried = [];
    const c = { set innerHTML(v) { tried.push(v); }, get scrollHeight() { return fits(tried.length) ? 10 : 999; } };
    const context = vm.createContext({
      cardRoom: () => 100, placeCard: () => {}, groupCardHtml: (p, ...layout) => layout.join(),
      SESSION_ROWS: 5,
    });
    vm.runInContext(between(notch, 'function groupLayouts', '// GROUP_CARD_END') + between(notch, 'function renderGroupCard', '// The card follows'), context);
    context.renderGroupCard(c, { group: { accounts: Array(3) } });
    return tried;
  };
  assert.deepEqual(draw(() => true), ['3,false,5']);
  assert.deepEqual(draw(n => n === 2), ['3,false,5', '3,true,5']);
  assert.equal(draw(() => false).at(-1), '1,true,1');
});

test('hostile names stay text in every place a card puts them', () => {
  const p = page();
  const nasty = `"><script>x()</script>&amp;'`;
  p.activity.push({ provider: 'codex', state: 'busy', since: 1, name: nasty });
  const g = cell([account(nasty, { spent_until: Date.now() + 60000 }), account('b', { same_as: nasty, rows: [] }),
    account('c', { rows: [], note: nasty })]);
  const html = p.groupCardHtml(g, 3, false, 5);
  assert.doesNotMatch(html, /<script/);
  assert.equal(html.split('&lt;script&gt;').length - 1, 4, 'name, duplicate line, note and session');
  assert.match(html, /&amp;amp;/);
});

test('the Turkish card puts the percent sign first and speaks Turkish throughout', () => {
  const p = page('tr');
  const html = p.groupCardHtml(cell([account('a', { rows: [row('primary', 0.42), row('secondary', 0.1)] }),
    account('b', { same_as: 'a', rows: [] }), account('c', { signed_out: true })]), 2, false, 5);
  for (const text of ['1/2 hesap müsait', '5 sa', 'Hafta', '%42', '%10', 'a ile aynı hesap', '+1 hesap daha']) assert.ok(html.includes(text), text);
  assert.doesNotMatch(html.replace(/<[^>]*>/g, ' '), /42%|available|Week|more/);
  assert.match(p.accountBlock(account('c', { signed_out: true }), false), /Çıkış yapılmış/);
});

// The only ChatGPT account left can be one that was switched off while there were two of them (the
// other folder since deleted). Its row is then the provider's own, whose switch never turns the
// account back on, so Codex cannot be brought back from Settings.
test('a lone ChatGPT account that was switched off can be switched back on', () => {
  const panes = {};
  const calls = [];
  const context = vm.createContext({
    providerList: () => [{ id: 'codex' }, { id: 'cursor' }],
    notchOn: () => context.slots.map(provider => ({ provider })),
    slots: ['codex', 'cursor'], claudeAccounts: [], codexAccounts: [{ id: 'default', enabled: false, name: 'Codex' }],
    claudeBlock: () => '', addClaudeBlock: () => '', addCodexBlock: () => '',
    codexBlock: a => `<i data-codex="${a.id}"></i>`, accountBlock: p => `<i data-np="${p.id}"></i>`,
    document: { getElementById: id => (panes[id] ||= { innerHTML: '' }) },
    ui: a => a, esc: String, ONE_STAYS: '', toast: () => {},
    saveNotch: on => { context.slots = on.map(s => s.provider); },
    setCodexEnabled: (id, enabled) => { calls.push([id, enabled]); return Promise.resolve(); },
  });
  const source = between(settings, 'function toggleCodex', '\nfunction renderAccounts')
    + between(settings, 'function renderAccounts', "  const locked = connected") + '  panes(connected, off);\n}\n'
    + between(settings, 'function toggleNotch', 'const accountsPane');
  let rows = [];
  context.panes = (on, off) => { rows = [...on, ...off]; };
  vm.runInContext(source, context);
  // Off and on again, by whatever control the Codex row offers
  for (let click = 0; click < 2; click++) {
    context.renderAccounts();
    const html = rows.map(r => r.html(false)).join('');
    if (html.includes('data-codex="default"')) context.toggleCodex('default');
    else context.toggleNotch('codex');
  }
  assert.ok(calls.some(([id, enabled]) => id === 'default' && enabled), 'the account was never switched back on');
});
