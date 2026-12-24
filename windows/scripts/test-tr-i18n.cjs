const {readFileSync} = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const {test} = require('node:test');

// Turkish is complete or it is not offered: every string any page can translate has a Turkish one,
// carrying the same placeholders.
const page = name => readFileSync(path.join(__dirname, '../codenotch/ui', name), 'utf8');
const between = (text, from, to) => text.slice(text.indexOf(from), text.indexOf(to));

const notch = page('notch.html');
const card = vm.runInNewContext(between(notch, "let uiLang='en';", 'function setUiLanguage')
  + '; ({TEXT, PATTERNS, UI, textCopy, setLang: l => { uiLang = l; }, ui})');
const settingsHtml = page('settings.html');
const settings = vm.runInNewContext(between(settingsHtml, 'const PT_BR_STATIC', "let uiLang = 'en';")
  + '; ({STATIC_TEXT, STATUS_TEXT})');

const unionOfKeys = tables => [...new Set(Object.values(tables).flatMap(table => Object.keys(table)))];
const slots = text => (text.match(/\$\d/g) || []).sort();
const numbers = text => (text.match(/\d+/g) || []).sort();

test('the card has every string and pattern in Turkish', () => {
  for (const key of unionOfKeys(card.TEXT)) assert.ok(card.TEXT.tr[key], `TEXT.tr lacks ${key}`);
  const turkish = new Map(card.PATTERNS.tr.map(([re, to]) => [re.source, to]));
  for (const [lang, patterns] of Object.entries(card.PATTERNS)) {
    for (const [re, to] of patterns) {
      assert.ok(turkish.has(re.source), `PATTERNS.tr lacks ${re.source} (${lang})`);
      assert.deepEqual(slots(turkish.get(re.source)), slots(to), re.source);
    }
  }
});

test('the card writes every word of its own in Turkish', () => {
  for (const [key, english] of Object.entries(card.UI.en)) {
    const turkish = card.UI.tr[key];
    assert.ok(turkish, `UI.tr lacks ${key}`);
    if (typeof english !== 'function') continue;
    assert.equal(turkish.length, english.length, key);
    const args = ['11', '22'].slice(0, english.length);
    for (const arg of args) assert.ok(turkish(...args).includes(arg), `UI.tr.${key} drops an argument`);
  }
  card.setLang('tr');
  assert.equal(card.ui().usedLeft('~42', '58'), '~%42 kullanıldı · %58 kaldı');
  assert.equal(card.textCopy('Rate limited — retrying in 30s'), 'İstek sınırı — 30 sn içinde yeniden denenecek');
});

test('Settings has every string in Turkish', () => {
  const turkish = settings.STATIC_TEXT.tr;
  for (const key of unionOfKeys(settings.STATIC_TEXT)) {
    assert.ok(turkish[key], `STATIC_TEXT.tr lacks ${key}`);
    assert.deepEqual(numbers(turkish[key]), numbers(key), key);
  }
  assert.deepEqual(Object.keys(settings.STATUS_TEXT.tr), Object.keys(settings.STATUS_TEXT.en));
});

test('the Settings markup has no text left in English', () => {
  const body = between(settingsHtml, '<body', '<script')
    .replace(/<!--[\s\S]*?-->|<svg[\s\S]*?<\/svg>|<select id="lang"[^>]*>[\s\S]*?<\/select>/g, '')
    // Drawn over by accounts-taskbar.js in the language in use.
    .replace(/<[^>]*id="taskbar-(title|position-label|position|help)"[^>]*>[\s\S]*?<\/(div|span|select)>/g, '')
    .replace(/<[^>]*data-dynamic[^>]*>[^<]*/g, '')
    .replace(/<button class="link" id="author">[^<]*/, '');
  const written = body.split(/<[^>]+>/).map(text => text.trim()).filter(Boolean);
  for (const [, label] of body.matchAll(/(?:aria-label|title)="([^"]*)"/g)) written.push(label);
  for (const text of written) assert.ok(settings.STATIC_TEXT.tr[text], `no Turkish for "${text}"`);
});

test('the taskbar views pass Turkish with every translated string', () => {
  for (const [file, helper] of [['taskbar.html', 'tr'], ['accounts-taskbar.js', 't']]) {
    const source = page(file);
    const calls = [...source.matchAll(new RegExp(`(?<![\\w.$])${helper}\\(`, 'g'))];
    assert.ok(calls.length > 5, `${file} has no calls to check`);
    for (const call of calls) {
      let depth = 0, quote = '', commas = 0;
      for (let i = call.index + call[0].length; depth >= 0; i++) {
        const c = source[i];
        if (quote) { if (c === '\\') i++; else if (c === quote) quote = ''; }
        else if (`'"\``.includes(c)) quote = c;
        else if ('([{'.includes(c)) depth++;
        else if (')]}'.includes(c)) depth--;
        else if (c === ',' && depth === 0) commas++;
      }
      assert.equal(commas, 3, `${file}: ${source.slice(call.index, call.index + 60)}`);
    }
  }
});

test('a Turkish Windows picks Turkish and the picker offers it', () => {
  assert.match(settingsHtml, /<option value="tr">Türkçe<\/option>/);
  assert.match(settingsHtml, /const LANGS = \[[^\]]*'tr'[^\]]*\]/);
});
