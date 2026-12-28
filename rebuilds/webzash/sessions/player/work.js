// work.js — the jobs people do in the books, each with room for the mistakes they make.
// Nothing here says what any one recording holds: the dice decide who, when, what and how badly.
const M = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const BOOKS = { 1: { name: 'acme', fmt: 'dMY', from: '2025-04-01', to: '2026-03-31', dp: 2, n: 160 }, 2: { name: 'gulf', fmt: 'MdY', from: '2026-01-01', to: '2026-03-20', dp: 3, n: 45 }, 3: { name: 'closed', fmt: 'YMd', from: '2024-04-01', to: '2025-03-31', dp: 2, n: 30 } };
const show = (iso, fmt) => { const [y, m, d] = iso.split('-'), k = M[m - 1]; return { dMY: `${d}-${k}-${y}`, MdY: `${k}-${d}-${y}`, YMd: `${y}-${k}-${d}` }[fmt]; };
const day = (iso, n) => new Date(Date.parse(iso) + n * 864e5).toISOString().slice(0, 10);

const NARR = ['Cheque no 004417', 'Cash sale at counter', 'Rent for March', 'Invoice 2026/118', "O'Brien & Sons, part payment", 'Fuel and tolls', 'Refund — order 5521', 'Correction of wrong posting', 'Café supplies für März', 'Paid "in full"', 'नमस्ते payment', '50% advance', 'line one\nline two\nline three', 'C:\\bills\\march', 'Stationery <A4 paper>', 'a_b%c', '  spaces around  ', ''];
const NASTY = ['', ' ', 'x'.repeat(300), '<b>bold</b>', '<script>alert(1)</script>', "Robert'); DROP TABLE x;--", 'Ünïcödé ñame', '日本語', '&amp; &lt;', '"quoted"', '0', '-1', 'null', '😀 smile', 'a/b\\c', '%d %s', 'tab\there'];
const BADDATE = ['', '31-Feb-2026', '2026-13-45', 'yesterday', 'tomorrow', '16/03/2026', 'garbage', '01-Jan-1970', '29-Feb-2025', '01-Apr-2031', '03-16-2026', '16 March', '2026-03-10', '0'];
const BADAMOUNT = ['', '0', '-5', '-0.01', '0.00', '1e3', 'abc', '12.345', '12.3456', '1,250.00', '99999999999999999999999.99', '999999999999999999999999999', '.5', '5.', ' 10 ', '10.10.10', '0x1F', '1/2', '١٢'];
const WORDS = ['Harbour', 'Blue', 'Summit', 'North', 'Garden', 'Metro', 'Silver', 'Quick', 'Prime', 'River', 'Oak', 'Star', 'Union', 'Delta', 'Coral'], KINDS = ['Services', 'Trading', 'Supplies', 'Rent', 'Repairs', 'Fees', 'Deposit', 'Sales', 'Travel', 'Insurance', 'Loan', 'Tools'];

class Worker {
  constructor(p, dice, user) { this.p = p; this.d = dice; this.user = user; this.book = null; this.pass = 'demo1234'; }
  name() { return `${this.d.pick(WORDS)} ${this.d.pick(KINDS)}${this.d.chance(.3) ? ' ' + this.d.int(1, 99) : ''}`; }
  code() { return this.d.chance(.4) ? '' : this.d.pick(['A', 'X', 'C', 'S', '']) + this.d.int(100, 9999); }
  b() { return BOOKS[this.book] || BOOKS[1]; }
  date(bad = .06) { const b = this.b(); if (this.d.chance(bad)) return this.d.pick(BADDATE); const n = (Date.parse(b.to) - Date.parse(b.from)) / 864e5; return show(day(b.from, this.d.chance(.5) ? n - this.d.int(5, 40) : this.d.int(0, n)), this.d.chance(.95) ? b.fmt : 'dMY'); }
  range() { const b = this.b(), n = (Date.parse(b.to) - Date.parse(b.from)) / 864e5, a = this.d.int(0, n - 5), z = this.d.int(a, n), r = [show(day(b.from, a), b.fmt), show(day(b.from, z), b.fmt)];
    return this.d.weighted([[r, 7], [[r[0], ''], 2], [['', r[1]], 2], [[r[1], r[0]], 1], [[this.d.pick(BADDATE), r[1]], 1], [[show(day(b.from, -200), b.fmt), show(day(b.to, 400), b.fmt)], .7]]); }
  amount(bad = .05) { if (this.d.chance(bad)) return this.d.pick(BADAMOUNT); const dp = this.b().dp; return this.d.weighted([[String(this.d.int(1, 5000)), 3], [(this.d.int(100, 900000) / 100).toFixed(2), 5], [(this.d.int(1, 9999999) / 10 ** dp).toFixed(dp), 2], [`${this.d.int(1, 400)}.5`, 1], ['123456789.' + '9'.repeat(dp), .15]]); }
  narration() { return this.d.chance(.08) ? this.d.pick(NASTY) : this.d.pick(NARR); }
  oops(p) { return this.d.chance(p); }

  // ------------------------------------------------ getting in and out
  async login(user = this.user, pass = this.pass) {
    const { p, d } = this;
    if (!/wzusers\/login/.test(p.path())) await (d.chance(.5) ? p.type('/') : p.type('/wzusers/login'));
    if (this.oops(.08)) { await p.fill({ 'Wzuser.username': user, 'Wzuser.password': pass + 'x' }); await p.submit(); }
    await p.fill({ 'Wzuser.username': user, 'Wzuser.password': pass }); await p.submit(); this.user = user; this.pass = pass;
  }
  async choose(id) {
    if (!/wzusers\/account/.test(this.p.path())) await this.p.go('/wzusers/account');
    await this.p.fill({ 'Wzuser.wzaccount_id': String(id) }); await this.p.submit(); this.book = BOOKS[id] ? id : null;
  }
  async recover() { // finding oneself signed out, or with no books open
    const { p } = this; if (await p.has('#WzuserLoginForm') || /wzusers\/(login|register|forgot|resend|verify)/.test(p.path())) { await p.go('/wzusers/login'); await this.login(); this.book = null; }
    if (!this.book && WHO[this.user]?.[2]?.length && this.d.chance(.85)) await this.choose(this.d.pick(WHO[this.user][2]));
  }
  async logout() { await this.p.go('/wzusers/logout'); }

  // ------------------------------------------------ forms in general
  value(f, bad) {
    const { d } = this, n = f.name.split('.').pop();
    if (f.type === 'checkbox') return f.many ? d.some(['0', '1', '2', '3', '4'], d.int(0, 3)) : d.chance(.5);
    if (f.type === 'radio') return d.pick(['0', '1', 'P', 'L', 'H', 'T']);
    if (n === 'db_datasource') return 'Database/Mysql';
    if (f.type.startsWith('select')) return f.many ? d.some(f.options, d.int(0, 3)) : d.pick(f.options);
    if (n === 'zero_padding') return bad ? d.pick(['', '-3', 'abc', '2.5', '300']) : String(d.int(0, 8));
    if (n === 'db_host') return bad ? d.pick(['', 'localhost', 'x'.repeat(300)]) : 'db';
    if (n === 'db_port' || n === 'email_port') return bad ? d.pick(['', '0', '-1', 'abc', '99999999999', '2.5']) : n === 'db_port' ? '3306' : '25';
    if (n === 'db_login' || n === 'db_password') return bad ? d.pick(['', 'wrong']) : 'webzash';
    if (n === 'db_schema') return bad ? 'public' : '';
    if (n === 'db_prefix') return bad ? d.pick(['a b', 'x'.repeat(300), 'wz-', 'Ü']) : d.pick(['', '', 'y27_', 'n']);
    if (n === 'db_settings') return '';
    if (n === 'db_database') return bad ? d.pick(['', 'nosuchdb', 'books1', 'x'.repeat(300)]) : d.pick(['fresh1', 'fresh2', 'books2']);
    if (n === 'email_host') return bad ? d.pick(['', 'localhost', 'x'.repeat(300)]) : 'mail';
    if (n === 'email' || n === 'email_username') return bad ? d.pick(['', 'nobody', 'a@b', 'two@example.com, three@example.com', 'mary@example.com', 'x'.repeat(300) + '@example.com', 'ü@example.com', '<b>@example.com']) : `${d.pick(WORDS).toLowerCase()}${d.int(1, 99)}@example.com`;
    if (/date|fy_/.test(n)) return bad ? d.pick(BADDATE) : this.date(0);
    if (/balance|print_|height|width/.test(n)) return bad ? d.pick(BADAMOUNT) : n === 'op_balance' ? this.amount(0) : d.pick(['0', '1.5', '8.27', '11.69', '0.25']);
    if (/^(color|background)$/.test(n)) return bad ? d.pick(['', 'red', '#ff0000', 'zzzzzz', '12345', '1234567']) : d.int(0, 0xffffff).toString(16).padStart(6, '0');
    if (n === 'code') return bad ? d.pick(['S001', 'BANK', '1010', ...NASTY]) : this.code();
    if (n === 'label') return bad ? d.pick(['receipt', 'acme2026', 'has space', 'UPPER', 'under_score', ...NASTY]) : `${d.pick(WORDS).toLowerCase()}${d.int(1, 99)}`;
    if (n === 'username') return bad ? d.pick(['admin', 'mary', 'has space', 'Dora', ...NASTY]) : `${d.pick(WORDS).toLowerCase()}${d.int(1, 99)}`;
    if (/password/.test(n)) return bad ? d.pick(['', 'abc', 'ab', ' ', 'x'.repeat(300), 'pässwörd']) : `pw-${d.pick(WORDS)}${d.int(1, 9999)}`.slice(0, 9);
    if (n === 'prefix' || n === 'suffix') return bad ? d.pick(NASTY) : d.pick(['', 'R-', '/26', 'No. ']);
    if (n === 'address' || n === 'notes' || n === 'description') return bad ? d.pick(NASTY) : d.pick(NARR);
    if (n === 'currency_symbol') return bad ? d.pick(NASTY) : d.pick(['$', '€', 'Rs.', '£', '']);
    return bad ? d.pick(['Petty Cash', 'Assets', 'Audited', 'Rent', ...NASTY]) : this.name();
  }
  // Changes some or all fields of the page's form. bad = how many of them wrongly.
  async form({ all = true, bad = 0, set = {}, keep = [] } = {}) {
    const fs = (await this.p.fields()).filter(f => !keep.includes(f.name.split('.').pop())), wrong = new Set(this.d.some(fs.map(f => f.name), bad)), v = {};
    for (const f of fs) if (all || wrong.has(f.name) || this.d.chance(.25)) v[f.name] = this.value(f, wrong.has(f.name));
    await this.p.fill({ ...v, ...set });
  }
  // Opens a form, perhaps sends it wrong a time or two, then right; sometimes gives up.
  async formJob(url, { all = true, set = {}, keep = [], good = .75, tries = 2 } = {}) {
    const { p, d } = this; await p.go(url); if (!await p.has('#content form')) return;
    for (let i = 0, n = d.weighted([[0, 4], [1, 4], [tries, 2]]); i < n && !p.full(); i++) {
      const empty = all && d.chance(.15); if (empty) { const v = {}; for (const f of await p.fields()) if (!/select|checkbox|radio/.test(f.type)) v[f.name] = ''; await p.fill(v); } else await this.form({ all: all && i === 0, bad: d.int(1, 2), set: d.chance(.5) ? set : {}, keep });
      await p.submit({ token: d.weighted([[undefined, 25], ['none', 1], ['bad', 1]]) });
      if (!await p.has('#content form:not([name^=post_])') || !p.path().startsWith(url)) await p.go(url);
    }
    if (!d.chance(good)) { const c = await p.links(/index|show/); if (c.length && d.chance(.5)) await p.go(d.pick(c)); return; }
    await this.form({ all, bad: 0, set, keep }); const twice = this.oops(.07); await p.submit({ twice });
    if (this.oops(.07)) { await p.back(); await p.submit(); }
  }

  // ------------------------------------------------ entries
  async rows() { return this.p.page.evaluate(() => [...document.querySelectorAll('.dc-dropdown')].map(e => +/\[(\d+)\]/.exec(e.name)[1])).catch(() => []); }
  async ledgerOptions(row) { return this.p.page.evaluate(r => [...(document.getElementsByName(`data[Entryitem][${r}][ledger_id]`)[0]?.options || [])].filter(o => +o.value > 0 && !o.disabled).map(o => o.value), row).catch(() => []); }
  async fillEntry(label, { fault = null, lines = null } = {}) {
    const { p, d } = this; let rows = await this.rows(); if (rows.length < 2) return;
    const opts = await this.ledgerOptions(rows[0]); if (!opts.length) return;
    const cash = ['1', '2', '3'].filter(x => opts.includes(x)), n = lines || d.weighted([[2, 6], [3, 3], [4, 2], [6, 1]]), room = d.chance(.3) ? rows.length + 1 : n; // some press Add though lines are free
    while (rows.length < Math.max(n, room) && !p.full()) { await p.page.evaluate(k => document.querySelectorAll('.addrow')[k]?.click(), d.int(0, rows.length - 1)); await p.page.waitForTimeout(60); await p.idle(); const r = await this.rows(); if (r.length === rows.length) break; rows = r; }
    const other = d.some(opts.filter(x => !['1', '2', '3'].includes(x)), n), first = { receipt: 'D', payment: 'C', contra: 'C', journal: 'D' }[label] || 'D';
    const parts = Array.from({ length: n - 1 }, () => fault === 'amount' ? d.pick(BADAMOUNT) : this.amount(0));
    const dp = this.b().dp, total = (parts.reduce((s, x) => s + Math.round((parseFloat(x) || 0) * 10 ** dp), 0) / 10 ** dp).toFixed(dp);
    const lines_ = [[first, label === 'journal' ? other.pop() : d.pick(cash.length ? cash : opts), total], ...parts.map((a, i) => [first === 'D' ? 'C' : 'D', label === 'contra' ? cash[(i + 1) % cash.length] || opts[0] : other[i] || d.pick(opts), a])];
    if (fault === 'unbalanced') lines_[0][2] = String((parseFloat(lines_[0][2]) || 1) + d.pick([1, .01, 100]));
    if (d.chance(.15) && rows.length > n) { await p.page.evaluate(k => document.querySelectorAll('.deleterow')[k]?.click(), d.int(0, rows.length - 1)); rows = await this.rows(); if (rows.length < n) return; }
    if (fault === 'cash') lines_.forEach(l => { l[1] = label === 'journal' || label === 'payment' ? d.pick(['1', '2', '3']) : other[0] || '4'; }); // the list leaves these out
    if (fault === 'oneside') lines_.forEach(l => { l[0] = 'D'; });
    const head = { 'Entry.date': fault === 'date' ? d.pick(BADDATE.concat(show(day(this.b().from, -d.int(1, 90)), this.b().fmt), show('2027-05-01', this.b().fmt))) : this.date(0), 'Entry.narration': this.narration(), 'Entry.tag_id': d.pick(['0', '0', '0', '1', '2', '3']) };
    if (label === 'salesinv' ? fault !== 'number' : d.chance(.15) || fault === 'number') head['Entry.number'] = fault === 'number' ? d.pick(['1', 'abc', '-4', '0', '99999999999999', '2.5']) : String(d.int(900, 99999));
    await p.fill(head); if (fault === 'empty') return;
    for (let i = 0; i < lines_.length && i < rows.length; i++) {
      const [dc, l, a] = lines_[i], k = 'Entryitem.' + rows[i];
      await p.fill({ [k + '.dc']: dc }); await p.fill({ [k + '.ledger_id']: String(l) }, { forge: fault === 'cash' });
      await p.fill({ [k + (dc === 'D' ? '.dr_amount' : '.cr_amount')]: a });
    }
  }
  fault() { return this.d.weighted([['unbalanced', 4], ['amount', 5], ['date', 4], ['cash', 2], ['number', 2], ['empty', 1], ['oneside', 1]]); }
  kind() { return this.d.weighted([['receipt', 5], ['payment', 5], ['contra', 2], ['journal', 4], ['salesinv', 3], ['memo', 2]]); }
  async addEntry(label = this.kind(), wrong = this.d.chance(.35)) {
    const { p, d } = this; await p.go(`/entries/add/${label}`); if (!await p.has('.dc-dropdown')) return;
    if (wrong) { await this.fillEntry(label, { fault: this.fault() }); await p.submit({ token: d.weighted([[undefined, 20], ['none', 1], ['bad', 1]]) }); if (d.chance(.15) || p.full()) return; if (!await p.has('.dc-dropdown')) await p.go(`/entries/add/${label}`); }
    await this.fillEntry(label); await p.submit({ twice: this.oops(.08) });
    if (this.oops(.08)) { await p.back(); await p.submit(); }
  }
  async someEntry(rx) { const l = await this.p.links(rx); return l.length ? this.d.pick(l) : null; }
  async listEntries() {
    const { p, d } = this; await p.go('/entries/index');
    if (d.chance(.3)) { await p.think(); await p.nav(() => p.fill({ 'Entry.show': d.pick(['0', 'receipt', 'payment', 'journal', 'contra', 'salesinv', 'memo']) })); }
    if (d.chance(.35)) { const l = await p.links(/entries\/.*(page|sort):/); if (l.length) await p.go(d.pick(l)); }
    if (d.chance(.12)) { const t = await p.links(/tag:/); if (t.length) await p.go(d.pick(t)); }
  }
  async editEntry() {
    const { p, d } = this; await this.listEntries(); const h = await this.someEntry(/^\/entries\/edit\//); if (!h) return; await p.go(h);
    if (!await p.has('.dc-dropdown')) return; const label = h.split('/')[3];
    const change = async bad => {
      const rows = await this.rows(), what = bad ? d.pick(['amount', 'date', 'both', 'number']) : d.pick(['text', 'date', 'amount', 'ledger', 'all', 'delrow', 'number']);
      if (what === 'text') await p.fill({ 'Entry.narration': this.narration(), 'Entry.tag_id': d.pick(['0', '1', '2', '3']) });
      else if (what === 'date') await p.fill({ 'Entry.date': bad ? d.pick(BADDATE) : this.date(0) });
      else if (what === 'number') await p.fill({ 'Entry.number': bad ? d.pick(['', 'abc', '1', '-2']) : String(d.int(1000, 9999)) });
      else if (what === 'delrow') { await p.page.evaluate(k => document.querySelectorAll('.deleterow')[k]?.click(), d.int(0, Math.max(0, rows.length - 1))); }
      else if (what === 'all') { await this.fillEntry(label); }
      else if (what === 'ledger') { const o = await this.ledgerOptions(rows[0]); if (o.length) await p.fill({ [`Entryitem.${d.pick(rows)}.ledger_id`]: d.pick(o) }); }
      else { const v = bad ? null : this.amount(0); await p.page.evaluate(([v, bad]) => { for (const e of document.querySelectorAll('.dr-item, .cr-item')) if (e.value && !e.disabled) { e.value = v ?? bad; jQuery(e).trigger('change'); if (v === null) break; } }, [v, d.pick(BADAMOUNT)]).catch(() => {}); }
    };
    if (d.chance(.35)) { await change(true); await p.submit(); if (!await p.has('.dc-dropdown') || p.full()) return; }
    await change(false); await p.submit({ twice: this.oops(.06) });
  }
  async viewEntries() {
    const { p, d } = this; await this.listEntries();
    for (let i = d.int(1, 3); i-- && !p.full();) {
      const h = await this.someEntry(/^\/entries\/view\//); if (!h) return; await p.go(h);
      const act = d.some(['print', 'download', 'email', 'edit', 'nothing', 'tag'], d.int(1, 2));
      if (act.includes('print')) await p.print();
      if (act.includes('download')) await p.download('a[href^="/entries/download/"]');
      if (act.includes('email')) await this.emailOne();
      if (act.includes('tag')) { const t = await p.links(/tag:/); if (t.length) await p.go(d.pick(t)); }
      if (act.includes('edit')) { const e = await this.someEntry(/^\/entries\/edit\//); if (e) await p.go(e); }
      if (d.chance(.5)) await p.back(); if (!await p.has('a[href^="/entries/view/"]')) await p.go('/entries/index');
    }
  }
  async emailOne(n = 0) {
    const { p, d } = this; if (!await p.has('a[data-target="#emailModal"]')) return;
    await p.page.evaluate(n => { const l = document.querySelectorAll('a[data-target="#emailModal"]'); l[n % l.length].click(); }, n); await p.page.waitForTimeout(400);
    for (const to of d.chance(.3) ? [d.pick(['', 'nobody', 'a@b', 'x y@example.com', 'a@example.com,b@example.com']), 'client@example.com'] : [d.pick(['client@example.com', 'zoe.cafe@example.com', "o'brien@example.com", 'Accounts+March@example.com'])]) {
      await p.think(); await p.page.evaluate(to => { document.querySelector('#email').value = to; document.querySelector('button#send').click(); }, to).catch(() => {}); await p.page.waitForTimeout(80); await p.idle();
    }
    await p.page.evaluate(() => document.querySelector('#emailModal .close')?.click()).catch(() => {}); await p.page.waitForTimeout(350);
  }
  async rowTools() { // the small icons in the list itself
    const { p, d } = this; await this.listEntries(); const k = d.int(0, 9);
    if (d.chance(.5)) await p.print(k); if (d.chance(.5)) await p.download('a[href^="/entries/download/"]', k); if (d.chance(.5)) await this.emailOne(k);
  }
  async deleteEntry() {
    const { p, d } = this; await this.listEntries(); if (d.chance(.4)) { const h = await this.someEntry(/^\/entries\/view\//); if (h) await p.go(h); }
    if (d.chance(.2)) { p.sayNo = true; await p.remove('/entries/delete/'); p.sayNo = false; }
    await p.remove('/entries/delete/', d.int(0, 9)); if (this.oops(.1)) { await p.back(); await p.remove('/entries/delete/', d.int(0, 9)); }
  }
  async twoTabs() { // the same record open twice; the older tab is saved last
    const { p, d } = this; const l = await this.pickRecord(); if (!l) return; const one = p.page;
    await p.go(l); const two = await p.tab(); p.page = two; await p.type(l); await p.submit(); p.page = one; if (d.chance(.3)) await p.wait(d.int(1700, 4000)); await p.submit(); await two.close();
  }
  async pickRecord() { const { p, d } = this; await p.go(d.pick(['/entries/index', '/accounts/show'])); const l = await p.links(/^\/(entries|ledgers|groups)\/edit\//); return l.length ? d.pick(l) : null; }

  // ------------------------------------------------ chart, tags, types
  async chart() { const { p, d } = this; await p.go('/accounts/show'); if (d.chance(.6)) { const l = await p.links(/ledgerstatement/); if (l.length) await p.go(d.pick(l)); } }
  async ledger() {
    const { p, d } = this; const op = d.weighted([['add', 5], ['edit', 4], ['delete', 3]]); if (op !== 'add') await p.go('/accounts/show');
    if (op === 'add') return this.formJob('/ledgers/add'); if (op === 'edit') { const h = await this.someEntry(/^\/ledgers\/edit\//); return h && this.formJob(h, { all: false }); }
    await p.remove('/ledgers/delete/', d.int(0, 22));
  }
  async group() {
    const { p, d } = this; const op = d.weighted([['add', 5], ['edit', 4], ['delete', 3]]); if (op !== 'add') await p.go('/accounts/show');
    if (op === 'add') return this.formJob('/groups/add'); if (op === 'edit') { const h = await this.someEntry(/^\/groups\/edit\//); return h && this.formJob(h, { all: false }); }
    await p.remove('/groups/delete/', d.int(0, 18));
  }
  async listed(ctl) { // a list with add, edit, delete: tags, entry types
    const { p, d } = this; await p.go(`/${ctl}/index`); const op = d.weighted([['add', 5], ['edit', 4], ['delete', 3], ['page', 1]]);
    if (op === 'add') await this.formJob(`/${ctl}/add`); if (op === 'edit') { const h = await this.someEntry(new RegExp(`^/${ctl}/edit/`)); if (h) await this.formJob(h, { all: false }); }
    if (op === 'delete') await p.remove(`/${ctl}/delete/`, d.int(0, 5)); if (op === 'page') { const l = await p.links(/sort:|page:/); if (l.length) await p.go(d.pick(l)); }
  }
  async useNewType() { // a new entry type, then an entry of it
    const { p, d } = this; const label = `${d.pick(WORDS).toLowerCase()}${d.int(1, 99)}`; await p.go('/entrytypes/add'); if (!await p.has('#content form')) return;
    const f = await p.fields(), v = {}; for (const x of f) v[x.name] = this.value(x, false); await p.fill({ ...v, 'Entrytype.label': label }); await p.submit(); await this.addEntry(label, d.chance(.3));
    if (d.chance(.5)) { await p.go('/entrytypes/index'); await p.remove('/entrytypes/delete/', 6); }
  }

  // ------------------------------------------------ reports, search
  async outputs() { const { p, d } = this; for (const o of d.some(['csv', 'xls', 'print'], d.int(1, 3))) { if (o === 'print') await p.print(); else await p.download(`a[href$="/download${o}:true"]`); } }
  async statement(kind = this.d.pick(['balancesheet', 'profitloss'])) {
    const { p, d } = this, K = { balancesheet: 'Balancesheet', profitloss: 'Profitloss' }[kind]; await p.go(`/reports/${kind}`);
    for (let i = d.int(1, 3); i-- && !p.full();) { const [a, b] = this.range(); await p.fill({ [K + '.opening']: d.chance(.25), [K + '.startdate']: a, [K + '.enddate']: b }); await p.submit(); if (d.chance(.45)) await this.outputs(); }
    if (d.chance(.3)) await this.outputs();
  }
  async trial() { await this.p.go('/reports/trialbalance'); if (this.d.chance(.7)) await this.outputs(); if (this.d.chance(.3)) { const l = await this.p.links(/ledgerstatement/); if (l.length) await this.p.go(this.d.pick(l)); } }
  async ledgerReport(kind = this.d.pick(['ledgerstatement', 'ledgerentries'])) {
    const { p, d } = this; await p.go(`/reports/${kind}`); const f = (await p.fields()).find(x => x.name === 'Report.ledger_id'); if (!f) return;
    for (let i = d.int(1, 3); i-- && !p.full();) {
      const [a, b] = d.chance(.6) ? this.range() : ['', '']; await p.fill({ 'Report.ledger_id': d.chance(.07) ? '0' : d.chance(.4) ? d.pick(['1', '4', '13']) : d.pick(f.options), 'Report.startdate': a, 'Report.enddate': b }); await p.submit();
      if (d.chance(.5)) { const l = await p.links(/page:/); if (l.length) await p.go(d.pick(l)); } if (d.chance(.4)) await this.outputs(); if (d.chance(.2)) { const l = await p.links(/entries\/(view|edit)/); if (l.length) { await p.go(d.pick(l)); await p.back(); } }
    }
  }
  async reconcile() {
    const { p, d } = this; await p.go('/reports/reconciliation'); const f = (await p.fields()).find(x => x.name === 'Report.ledger_id'); if (!f) return;
    const [a, b] = d.chance(.4) ? this.range() : ['', '']; await p.fill({ 'Report.ledger_id': d.chance(.08) ? '0' : d.pick(['1', '1', '2', '4', '6']), 'Report.showall': d.chance(.4), 'Report.startdate': a, 'Report.enddate': b }); await p.submit();
    for (let i = d.int(1, 3); i-- && !p.full();) {
      const n = await p.has('input[name$="[recdate]"]'); if (!n) break; const v = {}, bad = d.chance(.2);
      for (let k = d.int(1, 5); k--;) v[`ReportRec.${d.int(0, n - 1)}.recdate`] = bad && !k ? d.pick(BADDATE) : d.chance(.12) ? '' : this.date(0);
      await p.fill(v); await p.submit({ form: '#content form', nth: 1 }); if (d.chance(.4)) { const l = await p.links(/page:/); if (l.length) await p.go(d.pick(l)); }
    }
    if (d.chance(.5)) await this.outputs();
  }
  async search() {
    const { p, d } = this; await p.go(d.chance(.8) ? '/search' : '/search/index');
    for (let i = d.int(1, 4); i-- && !p.full();) {
      const v = {}, on = q => d.chance(q); const f = await p.fields(), led = f.find(x => x.name === 'Search.ledger_ids')?.options || ['0'];
      if (on(.4)) v['Search.ledger_ids'] = d.some(led, d.int(1, 3)); if (on(.3)) v['Search.entrytype_ids'] = d.some(['0', '1', '2', '3', '4', '5', '6'], d.int(1, 3)); if (on(.25)) v['Search.tag_ids'] = d.some(['0', '1', '2', '3'], d.int(1, 2));
      if (on(.3)) { v['Search.entrynumber_restriction'] = d.pick(['1', '2', '3', '4']); v['Search.entrynumber1'] = d.pick([String(d.int(1, 40)), 'abc', '0']); v['Search.entrynumber2'] = d.pick(['', String(d.int(10, 60))]); }
      if (on(.35)) { v['Search.amount_restriction'] = d.pick(['1', '2', '3', '4']); v['Search.amount1'] = this.amount(.15); v['Search.amount2'] = d.chance(.6) ? this.amount(0) : ''; } if (on(.25)) v['Search.amount_dc'] = d.pick(['D', 'C']);
      if (on(.35)) { const [a, b] = this.range(); v['Search.fromdate'] = a; v['Search.todate'] = b; } if (on(.3)) v['Search.narration'] = d.pick(['cheque', 'rush', "O'Brien", '%', '_', 'Façade', '<cash>', 'a/b', 'monthly order', 'x:y', '?', '#1', 'none of these', '  ', '"']);
      await p.fill(v); await p.submit(); if (d.chance(.5)) { const l = await p.links(/search.*(page|sort):/); if (l.length) await p.go(d.pick(l)); }
      if (d.chance(.2)) { const l = await p.links(/entries\/view/); if (l.length) { await p.go(d.pick(l)); await p.back(); } }
    }
  }

  // ------------------------------------------------ settings of the books
  async accountSettings() { const b = this.b(), keep = this.d.chance(.7) ? ['fy_start', 'fy_end'] : []; await this.p.go('/settings'); await this.formJob('/settings/account', { all: this.d.chance(.4), keep }); if (this.d.chance(.5)) await this.p.go('/reports/trialbalance'); void b; }
  async mailSettings() { await this.p.go('/settings'); await this.formJob('/settings/email', { set: this.d.chance(.6) ? { 'Setting.email_use_default': false, 'Setting.email_tls': false, 'Setting.email_host': 'mail', 'Setting.email_port': '25' } : { 'Setting.email_tls': false } }); if (this.d.chance(.6) && !this.p.full()) { await this.p.go('/entries/index'); await this.emailOne(this.d.int(0, 9)); } }
  async printer() { await this.p.go('/settings'); await this.formJob('/settings/printer', { all: this.d.chance(.5) }); }
  async lock() {
    const { p, d } = this; await p.go('/settings/lock'); if (!await p.has('input[type=checkbox]')) return; await p.fill({ 'Setting.account_locked': true }); await p.submit();
    for (const j of d.some([() => this.addEntry('receipt', false), () => p.go('/tags/add'), () => this.deleteEntry(), () => this.editEntry(), () => p.go('/ledgers/add'), () => this.reconcile(), () => this.ledger(), () => p.go('/entrytypes/add'), () => p.type('/logs/clear')], d.int(1, 3))) if (!p.full()) await j();
    if (d.chance(.8)) { await p.go('/settings/lock'); await p.fill({ 'Setting.account_locked': false }); await p.submit(); }
  }
  async backup() { await this.p.go('/settings'); await this.p.go('/settings/backup'); }
  async newYear() {
    const { p, d } = this; await p.go('/settings'); const start = this.book === 2 ? 2027 : 2026, fmt = this.b().fmt, db = d.pick(['fresh1', 'fresh2']), label = `next${d.int(10, 99)}`;
    const set = { 'Wzaccount.label': label, 'Wzaccount.fy_start': show(`${start}-04-01`, fmt), 'Wzaccount.fy_end': show(`${start + 1}-03-31`, fmt), 'Wzaccount.db_database': db, 'Wzaccount.db_prefix': d.pick(['', '', 'n']), 'Wzaccount.db_persistent': false };
    await this.formJob('/settings/cf', { set, good: .9 }); if (d.chance(.7)) await this.openByLabel(label);
  }
  async openByLabel(label) {
    const { p, d } = this; await p.go('/wzusers/account'); const id = await p.page.evaluate(l => [...document.querySelectorAll('select option')].find(o => o.textContent.trim() === l)?.value, label).catch(() => null); if (!id) return;
    const was = this.book; await p.fill({ 'Wzuser.wzaccount_id': id }); await p.submit(); this.book = was; for (const j of d.some([() => p.go('/accounts/show'), () => p.go('/reports/balancesheet'), () => this.addEntry('payment', false), () => p.go('/entries/index'), () => p.go('/logs')], d.int(1, 3))) if (!p.full()) await j();
    if (was) await this.choose(was);
  }
  async logs() { const { p, d } = this; await p.go('/logs'); if (d.chance(.6)) { const l = await p.links(/page:|sort:/); if (l.length) await p.go(d.pick(l)); } if (d.chance(.3)) await p.go('/logs/clear'); }

  // ------------------------------------------------ running the site
  async users() {
    const { p, d } = this; await p.go('/wzusers/index'); const op = d.weighted([['add', 5], ['edit', 4], ['delete', 2], ['reset', 2], ['sort', 1]]);
    if (op === 'add') return this.formJob('/wzusers/add'); if (op === 'sort') { const l = await p.links(/sort:|page:/); if (l.length) await p.go(d.pick(l)); }
    if (op === 'edit') { const h = await this.someEntry(/^\/wzusers\/edit\//); if (h) await this.formJob(h, { all: false, keep: /\/1$/.test(h) ? ['role', 'username', 'status'] : [] }); }
    if (op === 'delete') await p.remove('/wzusers/delete/', d.int(0, 8)); if (op === 'reset') { const h = await this.someEntry(/resetpass/); if (h) await this.formJob(h, {}); }
  }
  async books() {
    const { p, d } = this; await p.go('/wzaccounts/index'); const op = d.weighted([['create', 4], ['add', 3], ['edit', 3], ['delete', 2], ['sort', 1]]);
    if (op === 'create') { const label = `new${d.int(10, 99)}`, y = d.int(2024, 2027); await this.formJob('/wzaccounts/create', { good: .9, set: { 'Wzaccount.label': label, 'Wzaccount.fy_start': show(`${y}-01-01`, 'dMY'), 'Wzaccount.fy_end': show(`${y}-12-31`, 'dMY'), 'Wzaccount.db_database': d.pick(['fresh1', 'fresh2']), 'Wzaccount.db_persistent': false } }); if (d.chance(.7)) await this.openByLabel(label); }
    if (op === 'add') { const label = `imp${d.int(10, 99)}`; await this.formJob('/wzaccounts/add', { set: { 'Wzaccount.label': label, 'Wzaccount.db_database': d.pick(['books2', 'books3', 'books1', 'fresh1']), 'Wzaccount.db_prefix': '', 'Wzaccount.db_persistent': false } }); if (d.chance(.5)) await this.openByLabel(label); }
    if (op === 'edit') { const h = await this.someEntry(/^\/wzaccounts\/edit\//); if (h) await this.formJob(h, { all: false }); } if (op === 'delete') await p.remove('/wzaccounts/delete/', d.int(0, 3)); if (op === 'sort') { const l = await p.links(/sort:|page:/); if (l.length) await p.go(d.pick(l)); }
  }
  async site() {
    const { p, d } = this; await p.go('/admin'); await this.formJob('/wzsettings/edit', { all: d.chance(.4), set: { 'Wzsetting.email_tls': false } });
    if (d.chance(.6)) { const u = this.user, b = this.book; await this.logout(); if (d.chance(.35)) await this.register(false); if (!p.full()) { await this.login(u, this.pass); if (b) { await this.choose(b); if (!p.full()) await (d.chance(.5) ? p.go('/entries/index') : p.go('/entries/add/journal')); } } }
  }
  async sysinfo() { await this.p.go('/admin'); await this.p.go('/wzsettings/sysinfo'); await this.p.go(this.d.pick(['/help', '/help/index'])); }
  async setupAgain() { await this.p.type(this.d.pick(['/wzsetups', '/wzsetups/index', '/wzsetups/install', '/wzsetups/upgrade'])); await this.p.type('/'); }

  // ------------------------------------------------ one's own login
  async profile() { const { p, d } = this; await this.formJob('/wzusers/profile', { all: d.chance(.4) }); if (d.chance(.4)) await p.go('/wzusers/account'); }
  async changePassword() {
    const { p, d } = this; await p.go('/wzusers/changepass'); if (d.chance(.45)) { await p.fill({ 'Wzuser.existing_password': d.pick(['wrong', '', this.pass]), 'Wzuser.new_password': d.pick(['abc', '', 'longenough']) }); await p.submit(); await p.go('/wzusers/changepass'); }
    const next = d.pick(['Spring-2026', 'pass word', 'ünïcode9', '1234', '<b>x</b>']); await p.fill({ 'Wzuser.existing_password': this.pass, 'Wzuser.new_password': next }); await p.submit(); const u = this.user, old = this.pass, b = this.book;
    await this.logout(); if (d.chance(.4)) { await p.fill({ 'Wzuser.username': u, 'Wzuser.password': old }); await p.submit(); } await this.login(u, next); if (b && !p.full()) await this.choose(b);
  }
  async register(verify = this.d.chance(.8)) {
    const { p, d } = this; await p.go('/wzusers/register'); if (!await p.has('form')) return; if (d.chance(.45)) { await this.form({ bad: d.int(1, 2) }); await p.submit(); if (!/register/.test(p.path())) await p.go('/wzusers/register'); }
    const u = `${d.pick(WORDS).toLowerCase()}${d.int(1, 99)}`, pw = `pw${d.int(1000, 99999)}`; await p.fill({ 'Wzuser.username': u, 'Wzuser.password': pw, 'Wzuser.fullname': d.chance(.2) ? 'Zoë <Q> O\'Neil' : this.name(), 'Wzuser.email': `${u}@example.com` }); await p.submit(); if (!verify) return;
    if (d.chance(.4)) { await p.go('/wzusers/login'); await p.fill({ 'Wzuser.username': u, 'Wzuser.password': pw }); await p.submit(); } if (d.chance(.35)) await this.resend(u);
    const m = p.mails().find(x => x.link); if (m) { if (d.chance(.15)) await p.type(m.link.slice(0, -3)); await p.wait(d.int(30, 7200)); await p.type(m.link); if (d.chance(.2)) await p.type(m.link); await p.go('/wzusers/login'); await this.login(u, pw); await p.go('/wzusers/account'); }
  }
  async resend(who = this.d.pick(['newbie', 'newbie@example.com', 'nobody', '', 'mary'])) { const { p } = this; await p.go('/wzusers/resend'); await p.fill({ 'Wzuser.userinfo': who }); await p.submit(); if (who.startsWith('newbie') && this.d.chance(.7)) { const m = p.mails().find(x => x.link); if (m) { await p.type(m.link); await p.go('/wzusers/login'); await this.login('newbie', 'demo1234'); } } }
  async forgot() {
    const { p, d } = this; await p.go('/wzusers/forgot'); if (d.chance(.4)) { await p.fill({ 'Wzuser.userinfo': d.pick(['', 'nobody', "x' or 1=1", 'mary@example', 'x'.repeat(300)]) }); await p.submit(); }
    const u = d.pick(['mary', 'alan', 'dora', 'gus', 'admin']); await p.fill({ 'Wzuser.userinfo': d.chance(.5) ? u : `${u}@example.com` }); await p.submit(); const m = p.mails().find(x => x.password); if (d.chance(.3)) { await p.fill({ 'Wzuser.username': u, 'Wzuser.password': 'demo1234' }); await p.submit(); }
    if (m) { await this.login(u, m.password); this.user = u; if (d.chance(.7)) await this.changePassword(); }
  }
  async wrongLogins() {
    const { p, d } = this; await p.go('/wzusers/login'); const u = d.pick(['gus', 'dora', 'mary', 'alan', 'gone', 'newbie', 'waiting', 'nobody', '', "admin' --"]);
    for (let i = d.int(1, 6); i--;) { await p.fill({ 'Wzuser.username': u, 'Wzuser.password': d.pick(['guess', '', 'Demo1234', 'demo12345', ' demo1234']) }); await p.submit(); } if (['gone', 'newbie', 'waiting'].includes(u) || d.chance(.5)) { await p.fill({ 'Wzuser.username': u, 'Wzuser.password': 'demo1234' }); await p.submit(); }
    await p.go('/wzusers/login');
  }

  // ------------------------------------------------ getting lost
  async nameTaken() { // the same name, code or address as something that is there already
    const { p, d } = this; const [url, set] = d.pick([['/ledgers/add', { 'Ledger.name': 'Petty Cash', 'Ledger.group_id': '6' }], ['/ledgers/add', { 'Ledger.code': '1010' }], ['/groups/add', { 'Group.name': 'Suppliers' }], ['/groups/add', { 'Group.code': 'BANK' }], ['/tags/add', { 'Tag.title': 'Audited' }], ...(this.user === 'alan' ? [] : [['/entrytypes/add', { 'Entrytype.label': 'receipt' }]]), ...(this.user === 'admin' ? [['/wzusers/add', { 'Wzuser.username': 'mary' }], ['/wzusers/add', { 'Wzuser.email': 'alan@example.com' }], ['/wzaccounts/add', { 'Wzaccount.label': 'acme2026' }], ['/wzaccounts/create', { 'Wzaccount.label': 'gulf2026' }]] : [])]);
    await p.go(url); if (!await p.has('#content form')) return; await this.form({ set }); await p.submit(); if (d.chance(.6)) { await this.form({}); await p.submit(); }
  }
  async fieldByField() { // one form, wrong in one place after another, the way a careful tester or a very unlucky clerk would
    const { p, d } = this, L = [['/ledgers/add', 'amce'], ['/groups/add', 'amc'], ['/tags/add', 'amc'], ['/ledgers/edit/21', 'amce'], ['/groups/edit/21', 'amc'], ['/tags/edit/2', 'amc'], ['/entrytypes/add', 'am'], ['/entrytypes/edit/6', 'am'], ['/settings/account', 'am'], ['/settings/email', 'am'], ['/settings/printer', 'am'], ['/settings/cf', 'am'], ['/wzusers/profile', 'amceg'], ['/wzusers/changepass', 'amceg'], ['/wzusers/add', 'a'], ['/wzusers/edit/3', 'a'], ['/wzaccounts/add', 'a'], ['/wzaccounts/create', 'a'], ['/wzaccounts/edit/2', 'a'], ['/wzsettings/edit', 'a'], ['/entries/add/' + d.pick(['receipt', 'payment', 'contra', 'journal']), 'amce'], ['/wzusers/register', '-']];
    const who = { admin: 'a', mary: 'm', alan: 'c', dora: 'e', gus: 'g' }[this.user] || '-', url = d.pick(L.filter(x => x[1].includes(who)))[0];
    const TAKEN = { name: d.pick(['Petty Cash', 'Assets', 'Receipt', 'Suppliers', 'Bank Accounts']), code: d.pick(['1010', 'BANK', 'S001']), title: 'Audited', username: 'mary', email: 'alan@example.com', label: url.includes('wzacc') ? 'gulf2026' : 'receipt', db_database: 'books1', parent_id: '21' };
    const NUMBERS = /_port$|zero_padding|row_count|print_|height|width|balance|decimal|retry/, num = ['-1', '0', '1.5', 'abc', '70000', '101', '1000', '9'.repeat(30), ''], DATES = ['garbage', '', show('2026-06-01', this.b().fmt), show('2030-01-01', this.b().fmt), show('1999-01-01', this.b().fmt), '31-Feb-2026'];
    await p.go(url); if (!await p.has('#content form')) return;
    const names = d.some((await p.fields()).map(f => f.name).filter(x => !/submit/.test(x)), d.int(7, 14));
    for (const name of names) {
      if (p.full()) return; if (!p.path().startsWith(url) || !await p.has('#content form')) await p.go(url);
      const f = (await p.fields()).find(x => x.name === name); if (!f) continue; const n = name.split('.').pop();
      const v = TAKEN[n] && d.chance(.4) ? TAKEN[n] : f.type.startsWith('select') || f.type === 'radio' ? d.pick(['99', '99', 'abc', '-1', '1'.repeat(19), '']) : f.type === 'checkbox' ? d.pick([true, false, '7']) : NUMBERS.test(n) ? d.pick(num) : /date|fy_/.test(n) ? d.pick(DATES) : d.pick(['', 'x'.repeat(300), 'x'.repeat(300), 'two words!', this.value(f, true)]);
      if (url.startsWith('/entries')) await this.fillEntry(url.split('/').pop()); else await this.form({ all: d.chance(.8) });
      await p.fill({ [name]: v }, { forge: true }); await p.submit();
    }
  }
  async trespass() { // pages this person may not open, or may
    const { d, p } = this; if (d.chance(.6)) await p.go(d.pick(['/dashboard', '/entries/index', '/accounts/show']));
    for (const u of d.some(['/entrytypes/index', '/tags/index', '/settings/index', '/settings/account', '/settings/cf', '/settings/email', '/settings/printer', '/settings/lock', '/settings/backup', '/logs/index', '/logs/clear', '/reports/index', '/reports/balancesheet', '/reports/reconciliation', '/admin/index', '/wzusers/index', '/wzusers/add', '/wzaccounts/index', '/wzaccounts/create', '/wzsettings/edit', '/search', '/entries/add/receipt', '/ledgers/add', '/groups/add', '/entrytypes/add', '/tags/add', '/wzusers/edit/1', '/groups/edit/17', '/ledgers/edit/3'], d.int(2, 5))) await p.go(u);
  }
  async longWay() { // records that are not there, and those that may not be touched
    const { d, p } = this; for (const u of d.some(['/tags/edit', '/tags/edit/999', '/groups/edit', '/groups/edit/999', '/groups/edit/1', '/groups/edit/4', '/ledgers/edit', '/ledgers/edit/999', '/entrytypes/edit', '/entrytypes/edit/999', '/entries/edit/receipt', '/entries/edit/receipt/999', '/entries/view/receipt/999', '/entries/view/nosuch/3', '/entries/add', '/entries/add/nosuch', '/entries/addrow/nosuch', '/wzusers/edit', '/wzusers/edit/999', '/wzusers/resetpass', '/wzusers/resetpass/userid:999', '/wzaccounts/edit', '/wzaccounts/edit/999', '/reports/ledgerstatement/ledgerid:999', '/reports/ledgerentries/ledgerid:999', '/reports/reconciliation/ledgerid:7', '/tags/delete/2', '/groups/delete/21', '/ledgers/delete/21', '/entrytypes/delete/6', '/entries/delete/receipt/3', '/wzusers/delete/3', '/wzaccounts/delete/2', '/ledgers/cl', '/ledgers/cl?id=999', '/entries/download/999', '/entries/printpreview/999', '/entries/email/999'], d.int(5, 11))) if (!p.full()) await p.type(u);
    if (this.user === 'admin' && d.chance(.5)) { await p.go('/wzusers/index'); await p.remove('/wzusers/delete/1', 0); }
  }
  async refusals() { // everything this person's role is refused, one address after another
    const { d, p } = this, books = ['/entrytypes/index', '/entrytypes/add', '/entrytypes/edit/6', '/entrytypes/delete/6', '/settings/index', '/settings/account', '/settings/cf', '/settings/email', '/settings/printer', '/settings/lock', '/settings/backup', '/logs/index', '/logs/clear'], site = ['/admin/index', '/wzusers/index', '/wzusers/add', '/wzusers/edit/3', '/wzusers/delete/5', '/wzusers/resetpass/userid:2', '/wzusers/first', '/wzaccounts/index', '/wzaccounts/create', '/wzaccounts/add', '/wzaccounts/edit/1', '/wzaccounts/delete/2', '/wzaccounts/update', '/wzsettings/edit', '/wzsettings/sysinfo', '/ledgers/cl?id=1'];
    const work = ['/tags/index', '/tags/add', '/tags/edit/2', '/tags/delete/2', '/groups/add', '/groups/edit/21', '/groups/delete/21', '/ledgers/delete/21', '/entries/delete/receipt/3', '/reports/index', '/reports/balancesheet', '/reports/profitloss', '/reports/trialbalance', '/reports/ledgerstatement/ledgerid:1', '/reports/ledgerentries/ledgerid:1', '/reports/reconciliation/ledgerid:1'], entry = ['/entries/add/receipt', '/entries/add/journal', '/entries/edit/receipt/3', '/entries/addrow/1', '/ledgers/add', '/ledgers/edit/21', '/search'];
    const mine = { mary: site, alan: [...books, ...site], dora: [...books, ...site, ...work], gus: [...books, ...site, ...work, ...entry] }[this.user] || site;
    const say = d.some(mine, d.int(9, 18)); if (this.user === 'gus') say.splice(d.int(0, 3), 0, ...d.some(entry, 3)); for (const u of say) if (!p.full()) await p.type(u);
    if ('dora gus'.includes(this.user)) { // the pages show them links that they may not use
      await p.go('/accounts/show'); await p.remove(d.pick(['/ledgers/delete/', '/groups/delete/']), d.int(0, 9)); await p.go('/entries/index'); await p.remove('/entries/delete/', d.int(0, 9));
      if (this.user === 'gus') { await p.go('/entries/index'); const h = await this.someEntry(/^\/entries\/(edit|add)\//); if (h) await p.go(h); }
    }
  }
  async removals() { // makes something new and deletes it again; then tries it on something in use
    const { d, p } = this, all = { tags: ['/tags/index', 1], groups: ['/accounts/show', 18], ledgers: ['/accounts/show', 1], entrytypes: ['/entrytypes/index', 1], wzusers: ['/wzusers/index', 5], wzaccounts: ['/wzaccounts/index', 3] };
    const kinds = Object.keys(all).filter(k => this.user === 'admin' || (!/^wz/.test(k) && !(this.user === 'alan' && k === 'entrytypes')));
    const ids = k => p.page.evaluate(k => [...document.querySelectorAll('form[name^=post_]')].map(f => f.getAttribute('action')).filter(a => a.startsWith(`/${k}/delete/`)).map(a => +a.split('/').pop()), k).catch(() => []);
    for (const k of d.some(kinds, d.int(2, 4))) {
      if (p.full()) return; const [list, used] = all[k]; await p.go(`/${k}/add`); if (!await p.has('#content form')) return;
      const set = k === 'wzaccounts' ? { 'Wzaccount.db_database': 'books2', 'Wzaccount.db_prefix': '' } : k === 'entrytypes' ? { 'Entrytype.label': `tmp${d.int(10, 99)}` } : k === 'groups' ? { 'Group.affects_gross': '0' } : {};
      await this.form({ set }); await p.submit(); await p.go(list); const l = await ids(k), newest = Math.max(...l);
      if (l.length) { await p.remove(`/${k}/delete/${newest}`); if (d.chance(.25)) { await p.back(); await p.remove(`/${k}/delete/${newest}`); } }
      if (d.chance(.7)) { await p.go(list); await p.remove(`/${k}/delete/${d.chance(.6) ? used : d.pick(l.length ? l : [used])}`); }
      if (d.chance(.3) && this.user !== 'alan') await p.go('/logs/index');
    }
  }
  async stale() { // old bookmarks, mistyped addresses, records that are gone
    const { d, p } = this, id = d.pick(['9999', '0', '-1', 'abc', '', '1e3', '99999999999999999999']), A = ['/entries/view/receipt/', '/entries/edit/payment/', '/entries/view/', '/entries/edit/nosuch/', '/entries/add/', '/entries/add/nosuch', '/entries/download/', '/entries/printpreview/', '/ledgers/edit/', '/groups/edit/', '/tags/edit/', '/entrytypes/edit/', '/reports/ledgerstatement/ledgerid:', '/reports/ledgerentries/ledgerid:', '/reports/reconciliation/ledgerid:', '/wzusers/edit/', '/wzaccounts/edit/', '/wzusers/resetpass/userid:', '/ledgers/cl?id=', '/entries/index/tag:', '/entries/index/show:'];
    for (const u of d.some(A, d.int(2, 4))) await p.type(/nosuch$/.test(u) ? u : u + id);
    if (d.chance(.6)) await p.type(d.pick(['/entries/delete/receipt/1', '/ledgers/delete/3', '/nosuch', '/entries/nosuch', '/reports/nosuch', '/entries/index/page:999', '/entries/index/page:abc', '/entries/index/sort:nosuch/direction:asc', '/entries/index/limit:500', '/entries/index/page:0', '/index.php', '/entries/email/3', '/wzusers/verify', '/wzusers/verify?u=mary&k=123', '/wzusers/tplogin', '/wzaccounts/update', '/wzusers/first', '/groups/edit/1', '/entries/view/payment/1', '/accounts/index', '/ledgers/index', '/groups/index', '/wzsettings/index', '/dashboard/index/x:1', '/reports/trialbalance/print:true', '/entries/addrow/3']));
    if (/login/.test(p.path())) await this.login(this.user, this.pass);
  }
  async wander() { const { p, d } = this; for (let i = d.int(2, 5); i-- && !p.full();) { const l = (await p.links(/^\//)).filter(h => !/logout|download|clear/.test(h)); if (!l.length) return p.go('/dashboard'); await p.go(d.pick(l)); if (d.chance(.1)) await p.reload(); } }
  async dashboard() { await this.p.go('/dashboard'); if (this.d.chance(.3)) await this.p.reload(); }
  async lunch() { await this.p.wait(this.d.pick([1900, 3600, 7200, 14500, 20000, 90000])); if (await this.p.has('#content form:not([name^=post_])') && this.d.chance(.5)) await this.p.submit(); else await this.wander(); if (/login/.test(this.p.path())) { await this.login(this.user, this.pass); if (this.book) await this.choose(this.book); } }
  async switchBooks() { const l = await (async () => { await this.p.go('/wzusers/account'); return (await this.p.fields())[0]?.options || []; })(); await this.choose(this.d.pick(l.length ? l : ['0'])); if (!this.book) { const o = l.filter(x => BOOKS[x]); if (this.d.chance(.4)) await this.p.type('/entries/index'); if (o.length) await this.choose(this.d.pick(o)); } }
}

// job: who does it (a admin, m manager, c accountant, e data entry, g guest, - nobody signed in), how often
const JOBS = {
  addEntry: ['amce', 14], editEntry: ['amce', 9], deleteEntry: ['amc', 7], viewEntries: ['amceg', 7], rowTools: ['amceg', 4], listEntries: ['amceg', 4], twoTabs: ['amc', 2], chart: ['amceg', 3], ledger: ['amce', 9], group: ['amc', 6], tags: ['amc', 6], entrytypes: ['am', 5], useNewType: ['am', 2],
  statement: ['amc', 7], trial: ['amc', 4], ledgerReport: ['amc', 6], reconcile: ['amc', 7], search: ['amce', 7], accountSettings: ['am', 6], mailSettings: ['am', 4], printer: ['am', 3], lock: ['am', 4], backup: ['am', 1], newYear: ['am', 6], logs: ['am', 4],
  users: ['a', 14], books: ['a', 15], site: ['a', 7], sysinfo: ['a', 2], setupAgain: ['amceg-', 1.6], profile: ['amceg', 3], changePassword: ['amceg', 2], register: ['-', 5], resend: ['-', 3], forgot: ['-', 4], wrongLogins: ['-', 4],
  trespass: ['amceg', 4], stale: ['amceg', 4], wander: ['amceg', 4], dashboard: ['amceg', 2], nameTaken: ['amc', 5], fieldByField: ['amceg-', 12], refusals: ['mceg', 9], longWay: ['amceg', 5], removals: ['amc', 8], lunch: ['amceg', 1.5], switchBooks: ['amcg', 2],
};
const WHO = { admin: ['a', 40, [1, 1, 2, 2, 3]], mary: ['m', 26, [1, 1, 1, 2, 3]], alan: ['c', 26, [1, 1, 2]], dora: ['e', 20, [1]], gus: ['g', 18, [1, 1, 3]], '': ['-', 12, []] };

// One visit: somebody signs in and gets on with it until they have done enough.
async function visit(p, dice, used = {}) {
  const user = dice.weighted(Object.keys(WHO).map(k => [k, WHO[k][1]])), [who, , books] = WHO[user], w = new Worker(p, dice, user), done = [];
  w.tags = () => w.listed('tags'); w.entrytypes = () => w.listed('entrytypes');
  await p.type(dice.pick(['/', '/wzusers/login', '/dashboard']));
  if (user) { await w.login(user); if (dice.chance(.93)) await w.choose(dice.pick(books)); }
  const mine = Object.keys(JOBS).filter(j => JOBS[j][0].includes(who)), themes = dice.some(mine, dice.int(4, 9)); if (who === 'a') themes.push(dice.pick(['users', 'users', 'books', 'site'])); if (who !== '-') themes.push(dice.pick(mine.filter(j => /ledger$|group|tags|entrytypes|Entr/.test(j)))); if (dice.chance(.3)) themes.splice(0, 9, ...['fieldByField', 'longWay', 'refusals', 'removals', 'wrongLogins', dice.pick(mine)].filter(j => mine.includes(j))); // a careful tester's sitting
  else if (dice.chance(.6)) themes.push(...['refusals', 'removals', 'setupAgain', 'fieldByField'].filter(j => mine.includes(j) && dice.chance(.7))); // people do a few kinds of thing in one sitting
  while (!p.full()) {
    const job = dice.weighted((dice.chance(.85) ? themes : mine).map(j => [j, JOBS[j][1] / (1 + (done.filter(x => x === j).length)) / Math.sqrt(1 + (used[j] || 0))]));
    const n = p.requests; done.push(job); try { await w[job](); } catch (e) { if (process.env.LOUD) console.error(job, e.message.split('\n')[0]); }
    if (p.requests === n) await p.go('/');
    if (user && !p.full() && dice.chance(.9)) await w.recover(); if (done.length > 40) break;
  }
  if (user && dice.chance(.75)) await w.logout();
  return { user: user || 'visitor', done };
}
module.exports = { visit, JOBS };
