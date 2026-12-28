#!/usr/bin/env python3
"""The judge: sends the same recorded sessions to the old and the new program and compares
every answer. An answer is the status, the redirect, the page, the download, each stored row and
each mail sent. The old program is always right; a difference is explained only by an entry in
the app's explained.json.

  judge.py run    --app rebuilds/webzash --sessions DIR [--benches 0,1,2] [--out report.json]
  judge.py record --app ...  --bench 0 --port 8800 --out session.json [--id ID] [--start "2026-03-16 09:00"]

What two pages must share: title, visible words in order, links (text and target), tables cell by
cell, and forms (target, fields, values, choices). Markup, classes, scripts and styles may differ.
"""
import argparse, collections, concurrent.futures as cf, datetime as dt, difflib, glob, hashlib, http.client, http.server
import json, os, pathlib, re, struct, subprocess, sys, threading, time, urllib.parse as up
import email, email.policy, email.utils
import lxml.html, pymysql

LAB = pathlib.Path(os.environ.get("LAB", "/tmp/lab"))
HOST = "books.example"

def epoch(text): return int(dt.datetime.fromisoformat(text).replace(tzinfo=dt.timezone.utc).timestamp())

def address(project):
    out = subprocess.run(["docker", "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", project],
                         capture_output=True, text=True).stdout.strip()
    if not out: sys.exit(f"{project} is not running (lab.sh up)")
    return out

# ---------------------------------------------------------------- pages

SKIP = {"script", "style", "noscript", "template", "head"}
def words(s): return s.replace("\xa0", " ").split()

def local(url):
    """A link as the page's visitor means it: absolute links to the program itself become paths."""
    if url is None: return None
    u = re.sub(r"^https?://%s(?::\d+)?" % re.escape(HOST), "", url) or "/"
    return u

class Page:
    """What a visitor can read and do on a page, without how it is marked up."""
    def __init__(self, body, cfg):
        self.tokens = {}
        text = body.decode("utf-8", "replace")
        self.title, self.text, self.links, self.tables, self.forms, self.last_tokens = [], [], [], [], [], []
        self.asks, self.token_forms = [], []
        if not text.strip(): return
        doc = lxml.html.document_fromstring(text) if text.strip() else None
        t = doc.find(".//title"); self.title = words(t.text_content()) if t is not None else []
        root = doc.find("body"); root = doc if root is None else root
        self.walk(root)
        for a in root.iter("a"):
            h, click = a.get("href"), a.get("onclick") or ""
            pop = re.search(r"""window\.open\(\s*(['"])(.*?)\1""", click)
            if pop: h = pop[2]             # a print button: the window it opens is where it leads
            if h and h != "#" and not h.startswith("javascript"): self.links.append((" ".join(words(a.text_content())), local(h)))
        # "Are you sure ?" before something is deleted, wherever the markup keeps the question.
        for e in root.iter("a", "button", "form", "input"):
            q = e.get("data-confirm-message") or e.get("data-confirm")
            m = None if q else re.search(r"""confirm\(\s*(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)')""", (e.get("onclick") or "") + (e.get("onsubmit") or ""))
            if q or m: self.asks.append(q or re.sub(r"\\(.)", r"\1", m[1] if m[1] is not None else m[2]))
        for tb in root.iter("table"):
            self.tables.append([[" ".join(words(self.plain(c))) for c in tr if c.tag in ("td", "th")] for tr in tb.iter("tr")])
        for f in root.iter("form"): self.form(f, cfg)
        # Rows fetched by script arrive without their form; what they add to it still counts.
        loose = [e for e in root.iter("input", "select", "textarea") if not any(p.tag == "form" for p in e.iterancestors())]
        if loose: self.form(root, cfg, loose)

    def plain(self, el):
        parts = []
        def go(e):
            if not isinstance(e.tag, str) or e.tag in SKIP or e.tag in ("select", "textarea"): return
            parts.append(e.text or "")
            for c in e: go(c); parts.append(c.tail or "")
        go(el); return " ".join(parts)

    def walk(self, el):
        self.text = words(self.plain(el))

    def form(self, f, cfg, only=None):
        action, method, fields, tok = local(f.get("action") or ""), (f.get("method") or "get").lower(), [], []
        for e in only or f.iter("input", "select", "textarea", "button"):
            name, typ = e.get("name"), (e.get("type") or ("text" if e.tag == "input" else e.tag)).lower()
            if e.tag == "button": typ = (e.get("type") or "submit").lower()
            if name and re.match(cfg["token_fields"], name):
                tok.append((name, e.get("value") or "")); continue
            if name == "_method": method = (e.get("value") or method).lower(); continue
            if e.tag == "select":
                value = [((o.get("value") if o.get("value") is not None else o.text_content()), " ".join(words(o.text_content())), o.get("selected") is not None, o.get("disabled") is not None) for o in e.iter("option")]
            elif e.tag == "textarea": value = (e.text or "").replace("\r\n", "\n").removeprefix("\n")
            elif typ in ("submit", "button"): value = e.get("value") or " ".join(words(e.text_content()))
            elif typ in ("checkbox", "radio"): value = (e.get("value") or "on", e.get("checked") is not None)
            else: value = e.get("value") or ""
            fields.append((name, typ, value, e.get("disabled") is not None, e.get("readonly") is not None, e.get("maxlength") if typ not in ("hidden",) else None, e.get("multiple") is not None))
        if not only:
            self.tokens[action.split("?")[0]] = tok; self.last_tokens = tok
            if tok: self.token_forms.append((action.split("?")[0], tok))
        self.forms.append((action, method, fields))

# ---------------------------------------------------------------- one side of a bench

class Side:
    def __init__(self, bench, name, cfg, folder=None):
        self.cfg, self.name = cfg, name
        folder = folder or name
        project = f"{cfg['project']}{bench}{folder}"
        self.app, self.dbhost, self.box = address(project + "-app-1"), address(project + "-db-1"), project + "-app-1"
        self.mail, self.clock = LAB / str(bench) / folder / "mail", LAB / str(bench) / "clock/now"
        for _ in range(60):
            try: self.db = pymysql.connect(host=self.dbhost, user="root", password="root", autocommit=True, charset="utf8mb4", client_flag=pymysql.constants.CLIENT.MULTI_STATEMENTS); break
            except pymysql.err.OperationalError: time.sleep(1)
        else: sys.exit(f"{project}: the database never answered")
        self.conn = None

    def sql(self, q):
        with self.db.cursor() as c:
            c.execute(q); return c.fetchall()

    def reset(self, seed):
        keep = {"information_schema", "mysql", "performance_schema", "sys"}
        with self.db.cursor() as c:
            for (d,) in self.sql("show databases"):
                if d not in keep: c.execute(f"drop database `{d}`")
            # Rows the program leaves unordered (two entries of one day) come in the order of the
            # database's query plan, and the plan follows statistics refreshed in the background at any
            # moment. Counted once here and then left alone, the same questions get the same order. Sorting
            # a join in memory also breaks ties by memory address, another one in each server process;
            # with the scratch tables on disk (here: tmpfs) ties fall by position and are the same everywhere.
            c.execute("set global innodb_stats_auto_recalc=0, tmp_memory_table_size=0"); c.execute(seed)
            while c.nextset(): pass
            c.execute("analyze table " + ",".join(f"`{a}`.`{b}`" for a, b in self.sql("select table_schema, table_name from information_schema.tables where table_type='BASE TABLE' and table_schema not in ('" + "','".join(keep) + "') order by 1, 2")))
        for f in self.mail.glob("*"): f.unlink(missing_ok=True)
        # What a program remembers on its own disk (table lists, say) belongs to the last session too.
        if self.cfg.get("forget"): subprocess.run(["docker", "exec", self.box, "sh", "-c", self.cfg["forget"]], capture_output=True, check=True)
        self.jar, self.tokens, self.last, self.mails, self.cache = {}, {}, [], [], {}
        self.pages = []                    # the token of each form on each answer, in order
        self.state_cache = {}

    def cookies(self):
        """What a browser would send now. Cookies run out by the bench's clock, as logins do."""
        now = struct.unpack("<q", self.clock.read_bytes()[:8])[0]
        self.jar = {k: v for k, v in self.jar.items() if v[1] is None or v[1] > now}
        return "; ".join(f"{k}={v[0]}" for k, v in self.jar.items())

    def keep_cookies(self, headers):
        now = struct.unpack("<q", self.clock.read_bytes()[:8])[0]
        for k, v in headers:
            if k.lower() != "set-cookie": continue
            first, *rest = v.split(";"); n, _, val = first.partition("=")
            at = {x.partition("=")[0].strip().lower(): x.partition("=")[2].strip() for x in rest}; until = None
            try:
                if at.get("max-age"): until = now + int(at["max-age"])
                elif at.get("expires"): until = email.utils.parsedate_to_datetime(at["expires"].replace("-", " ")).timestamp()
            except (ValueError, TypeError): pass
            self.jar[n.strip()] = (val, until)

    def send(self, method, path, body=None, headers=None):
        for attempt in (0, 1):
            try:
                if self.conn is None: self.conn = http.client.HTTPConnection(self.app, 80, timeout=60)
                h = {"Host": HOST, "User-Agent": "Mozilla/5.0 (lab)", **(headers or {})}
                c = self.cookies()
                if c: h["Cookie"] = c
                self.conn.request(method, path, body=body, headers=h)
                r = self.conn.getresponse(); data = r.read(); break
            except (http.client.HTTPException, ConnectionError, OSError):
                self.conn = None
                if attempt: self.pages.append([]); return Answer(0, {}, b"no answer", self.cfg)
        self.keep_cookies(r.getheaders())
        a = Answer(r.status, {k.lower(): v for k, v in r.getheaders()}, data, self.cfg)
        self.pages.append(a.page.token_forms if a.page else [])
        if a.page:
            self.tokens.update(a.page.tokens)
            if a.page.forms: self.last = a.page.last_tokens
        return a

    def token(self, step, path):
        """The form token to send. A recording says which form of which earlier answer was submitted
        (token_from: [answer, form]), so an old tab or a second form on the page is replayed as it was."""
        path, how = path.split("?")[0], step.get("token", "ok")
        if how not in ("ok", "bad"): return []
        tok = None
        if how == "ok" and step.get("token_from"):
            n, k = step["token_from"]
            if n < len(self.pages) and k < len(self.pages[n]) and self.pages[n][k][0] == path: tok = self.pages[n][k][1]
        tok = tok or self.tokens.get(path) or self.last
        return tok if how == "ok" else [(k, "0" * len(v) if v else v) for k, v in tok]

    def play(self, step, fill):
        """One recorded request, with this side's own form tokens and mailed secrets put in."""
        path = fill(step["path"], self)
        h = dict(step.get("headers") or {})
        # Refused visitors are sent back to where they came from, so where they came from is part of the request.
        if step.get("referer"): h["Referer"] = f"http://{HOST}{fill(step['referer'], self)}"
        if step["method"] == "GET": return self.send("GET", path, None, h)
        if step.get("multipart"):
            b = "labboundary7d1f"; out = b""
            for k, v in step["form"] + [list(t) for t in self.token(step, path)]: out += f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{fill(v, self)}\r\n'.encode()
            # A file is bytes; the recording holds them one per letter.
            for f in step.get("files", []): out += f'--{b}\r\nContent-Disposition: form-data; name="{f["name"]}"; filename="{f["filename"]}"\r\nContent-Type: {f["type"]}\r\n\r\n'.encode() + f["data"].encode("latin1") + b"\r\n"
            return self.send(step["method"], path, out + f"--{b}--\r\n".encode(), {**h, "Content-Type": f"multipart/form-data; boundary={b}"})
        form = [(k, fill(v, self)) for k, v in step.get("form", [])] + self.token(step, path)
        return self.send(step["method"], path, up.urlencode(form).encode(), {**h, "Content-Type": "application/x-www-form-urlencoded"})

    def new_mails(self):
        out = []
        for f in sorted(self.mail.glob("*.eml")):
            if f.name in self.cache: continue
            self.cache[f.name] = 1; out.append(Mail(f.read_bytes(), self.cfg))
        self.mails += out; return out

    def state(self):
        """{database.table: {row key: row}} for tables whose content changed; the rest from the last look."""
        skip = "('information_schema','mysql','performance_schema','sys')"
        # From BASE TABLES in a fixed order: table creation order is an implementation detail.
        names = [f"{a}`.`{b}" for a, b in self.sql(f"select table_schema, table_name from information_schema.tables where table_schema not in {skip} order by 1, 2")]
        sums = dict(self.sql("checksum table " + ",".join(f"`{n}`" for n in names))) if names else {}
        out = {}
        for n in names:
            key = n.replace("`", ""); s = sums[key]
            if self.state_cache.get(key, (None,))[0] != s:
                with self.db.cursor(pymysql.cursors.DictCursor) as c:
                    c.execute(f"select * from `{n}`"); rows = c.fetchall()
                self.state_cache[key] = (s, {str(r.get("id", i)): {k: (str(v) if v is not None else None) for k, v in r.items()} for i, r in enumerate(rows)})
            out[key] = self.state_cache[key]
        return out

    def shape(self, table):
        db, t = table.split(".", 1)
        ddl = self.sql(f"show create table `{db}`.`{t}`")[0][1]
        return re.sub(r" AUTO_INCREMENT=\d+", "", ddl)

class Mail:
    def __init__(self, raw, cfg):
        m = email.message_from_bytes(raw, policy=email.policy.default)
        drop = {"date", "message-id", "x-mailer", "content-type", "content-transfer-encoding", "mime-version"}
        self.head = sorted((k.lower(), str(v)) for k, v in m.items() if k.lower() not in drop)
        self.parts = [(p.get_content_type(), p.get_content()) for p in m.walk() if not p.is_multipart()]
        plain = " ".join(w for t, c in self.parts if t == "text/plain" for w in words(c))
        self.randoms = [m.group(1) for rx in cfg["random_mail"] for m in re.finditer(rx, plain)]
        self.flat = []
        for t, c in self.parts:
            if t == "text/html":
                pg = Page(c.encode(), cfg); self.flat.append((t, pg.text, pg.links))
            else: self.flat.append((t, words(c if isinstance(c, str) else repr(c)), []))

class Answer:
    def __init__(self, status, headers, body, cfg):
        self.status, self.headers, self.body = status, headers, body
        self.type = headers.get("content-type", "").split(";")[0].strip().lower()
        self.page = Page(body, cfg) if self.type == "text/html" and status < 400 and not headers.get("content-disposition") and body.strip() else None

# ---------------------------------------------------------------- comparing

IPV4 = re.compile(r"\d{1,3}(\.\d{1,3}){3}")

class Pairs:
    """Random values (mailed keys, password hashes) can never be equal on two sides. Where the app's
    judge.json says a value is random, the two are paired once, one to one, and must then
    stay paired everywhere."""
    def __init__(self): self.ab, self.ba = {}, {}
    def same(self, a, b, may_bind=False):
        if a in self.ab or b in self.ba: return self.ab.get(a) == b and self.ba.get(b) == a
        if a == b: return True
        # Addresses are the one random value whose length says nothing: Docker hands each bench
        # whichever networks are free, so one side's may be 192.168.0.1 and the other's 192.168.16.1.
        if may_bind and a and b and (len(a) == len(b) or IPV4.fullmatch(a) and IPV4.fullmatch(b)): self.ab[a], self.ba[b] = b, a; return True
        return False
    def swap(self, s):
        """The old side's text as the new side would say it."""
        for a, b in self.ab.items():
            if len(a) >= 6 and a in s: s = s.replace(a, b)
        return s

def seq_diff(a, b, limit=6):
    out = []
    for op, i, j, k, l in difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes():
        if op != "equal": out.append({"old": a[max(0, i - 3):j + 2], "new": b[max(0, k - 3):l + 2]})
        if len(out) >= limit: break
    return out

class Compare:
    def __init__(self, cfg): self.cfg, self.pairs, self.known = cfg, Pairs(), set()

    def norm(self, x):
        if isinstance(x, str): return self.pairs.swap(x)
        if isinstance(x, (list, tuple)): return [self.norm(y) for y in x]
        return x

    def answers(self, old, new):
        d = []
        def add(kind, o, n): d.append({"kind": kind, "old": o, "new": n})
        if 0 in (old.status, new.status): add("no answer", old.status, new.status); return d   # two dead programs do not agree
        if old.status != new.status: add("status", old.status, new.status)
        lo, ln = local(old.headers.get("location")), local(new.headers.get("location"))
        if self.norm(lo) != ln: add("redirect", lo, ln)
        if old.status != new.status or 300 <= old.status < 400: return d
        if old.status >= 400: return d   # the framework's own error page: only its status is an answer
        if old.type != new.type: add("content-type", old.type, new.type); return d
        for h in ("content-disposition",):
            if old.headers.get(h) != new.headers.get(h): add(h, old.headers.get(h), new.headers.get(h))
        if old.page is None or new.page is None:
            if (old.page is None) != (new.page is None): add("page", "no page" if old.page is None else "page", "no page" if new.page is None else "page"); return d
            if self.pairs.swap(old.body.decode("latin1")) != new.body.decode("latin1"):
                add("download", *self.first(old.body.decode("utf8", "replace").split("\n"), new.body.decode("utf8", "replace").split("\n")))
            return d
        for part in ("title", "text", "links", "asks", "tables", "forms"):
            o, n = self.norm(getattr(old.page, part)), self.norm_new(getattr(new.page, part))
            o, n = self.random_rows(o), self.random_rows(n)
            if o != n:
                if part == "forms": add("forms", *self.form_diff(o, n))
                else: add("page " + part, *self.first(o, n))
        return d

    def random_rows(self, x):
        """Row keys the server draws at random on each page (judge.json random_names)."""
        pat = self.cfg.get("random_names")
        if not pat: return x
        seen = {}
        def go(y):
            if isinstance(y, str): return re.sub(pat, lambda m: "<row%d>" % seen.setdefault(m.group(0), len(seen)), y)
            return [go(z) for z in y] if isinstance(y, list) else y
        return go(x)

    def norm_new(self, x): return [self.norm_new(y) for y in x] if isinstance(x, (list, tuple)) else x

    def first(self, o, n):
        sm = seq_diff([json.dumps(x, ensure_ascii=False) for x in o], [json.dumps(x, ensure_ascii=False) for x in n])
        return [s["old"] for s in sm][:6], [s["new"] for s in sm][:6]

    def form_diff(self, o, n):
        if [f[0:2] for f in o] != [f[0:2] for f in n]: return [f[0:2] for f in o], [f[0:2] for f in n]
        a, b = [], []
        for x, y in zip(o, n):
            p, q = self.first(x[2], y[2])
            if p or q: a.append([x[0], p]); b.append([y[0], q])
        return a, b

    def mails(self, old, new):
        d = []
        if len(old) != len(new): d.append({"kind": "mail count", "old": len(old), "new": len(new)})
        for o, n in zip(old, new):
            salt = self.cfg.get("password_salt")
            for a, b in zip(o.randoms, n.randoms):
                self.pairs.same(a, b, True)
                if salt: self.pairs.same(*(hashlib.sha1((salt + x).encode()).hexdigest() for x in (a, b)), True)
            for (t, ow, ol), (t2, nw, nl) in zip(o.flat, n.flat):
                if t != t2 or self.norm(ow) != nw: d.append({"kind": "mail body", "old": " ".join(ow)[:600], "new": " ".join(nw)[:600]})
                if self.norm(ol) != self.norm_new(nl): d.append({"kind": "mail links", "old": ol, "new": nl})
            if [p[0] for p in o.flat] != [p[0] for p in n.flat]: d.append({"kind": "mail parts", "old": [p[0] for p in o.flat], "new": [p[0] for p in n.flat]})
            if self.norm(o.head) != self.norm_new(n.head): d.append({"kind": "mail header", "old": o.head, "new": n.head})
        return d

    def states(self, old, new, sides):
        d = []
        def add(key, **kw):
            sig = json.dumps([key, kw], sort_keys=True)
            if sig not in self.known: self.known.add(sig); d.append({"kind": "stored data", "where": key, **kw})
        for t in sorted(set(old) | set(new)):
            if t not in old or t not in new: add(t, old="table" if t in old else "no table", new="table" if t in new else "no table"); continue
            if t not in self.cfg["seed_tables"] and ("shape", t) not in self.known:
                self.known.add(("shape", t)); so, sn = sides[0].shape(t), sides[1].shape(t)
                if so != sn: add(t + " definition", old=so, new=sn)
            if old[t][0] == new[t][0]: continue
            ro, rn = old[t][1], new[t][1]; table = t.split(".")[1]
            for k in sorted(set(ro) | set(rn), key=lambda x: (len(x), x)):
                a, b = ro.get(k), rn.get(k)
                if a is None or b is None: add(f"{t} id {k}", old=a, new=b); continue
                for col in a:
                    may = f"{table}.{col}" in self.cfg["random_columns"]
                    if col not in b or not (self.pairs.same(a[col], b[col], may) if a[col] is not None and b[col] is not None else a[col] == b[col]):
                        if col in b and a[col] and b[col] and self.pairs.swap(a[col]) == b[col]: continue
                        add(f"{t} id {k} {col}", old=a[col], new=b.get(col))
        return d

# ---------------------------------------------------------------- running

def fill(text, side):
    """{{mail:i:w}} is the w-th random value (judge.json random_mail) in this side's i-th mail."""
    if not isinstance(text, str): return text
    def sub(m):
        i, w = int(m[1]), int(m[2])
        try: return side.mails[i].randoms[w]
        except IndexError: return "no-such-mail"
    return re.sub(r"\{\{mail:(\d+):(\d+)\}\}", sub, text)

class Bench:
    def __init__(self, n, cfg, seed, self_check=False):
        self.n, self.cfg, self.seed = n, cfg, seed
        self.sides = [Side(n, "old", cfg), Side(n, "new", cfg)]
        self.clock = open(LAB / str(n) / "clock/now", "r+b", buffering=0)
        self.pool = cf.ThreadPoolExecutor(2)

    def tick(self, t): self.clock.seek(0); self.clock.write(struct.pack("<q", t))

    def session(self, s, explained):
        both = lambda f: list(self.pool.map(f, self.sides))
        self.tick(epoch(s["start"])); # "before": rows no page can produce (an empty stored password, say), put into both sides alike.
        both(lambda x: x.reset(";\n".join([self.seed.rstrip().rstrip(";"), *s.get("before", [])])))
        cmp, now, out = Compare(self.cfg), epoch(s["start"]), []
        for i, step in enumerate(s["steps"]):
            now += step.get("dt", 5); self.tick(now)
            t0 = time.time(); old, new = both(lambda x: x.play(step, fill))
            mo, mn = both(lambda x: x.new_mails())
            diffs = cmp.mails(mo, mn)          # first: mails may introduce random values the page shows
            so, sn = both(lambda x: x.state())
            diffs += cmp.states(so, sn, self.sides) + cmp.answers(old, new)
            for d in diffs:
                blob = json.dumps(d, ensure_ascii=False)
                for e in explained:
                    if re.search(e["path"], step["path"]) and re.search(e["match"], blob): d["explained"] = e["id"]; break
            out.append({"n": i, "method": step["method"], "path": step["path"], "status": old.status, "mails": len(mo), "diffs": diffs})
        return {"id": s["id"], "kind": s.get("kind"), "user": s.get("user"), "steps": out}

def load(folder):
    files = [folder] if os.path.isfile(folder) else sorted(glob.glob(folder + "/**/*.json", recursive=True))
    out = []
    for f in files:
        d = json.load(open(f)); out += d if isinstance(d, list) else [d]
    return out

def config(app):
    cfg = json.load(open(f"{app}/judge.json")); cfg["seed_tables"] = set()
    seed = pathlib.Path(app, cfg["seed"]).read_text()
    db = None
    for m in re.finditer(r"USE `(\w+)`|CREATE TABLE `(\w+)`", seed):
        if m[1]: db = m[1]
        else: cfg["seed_tables"].add(f"{db}.{m[2]}")
    return cfg, seed

def run(a):
    cfg, seed = config(a.app); sessions = load(a.sessions)
    if a.only: sessions = [s for s in sessions if re.search(a.only, s["id"])]
    p = pathlib.Path(a.app, "explained.json"); explained = json.loads(p.read_text()) if p.exists() else []
    benches = [Bench(int(n), cfg, seed) for n in a.benches.split(",")]
    todo = collections.deque(sorted(sessions, key=lambda s: -len(s["steps"]))); results = []; lock = threading.Lock()
    def work(b):
        while True:
            with lock:
                if not todo or (a.first and any("explained" not in d for r in results for x in r["steps"] for d in x["diffs"])): return
                s = todo.popleft()
            r = b.session(s, explained)
            with lock: results.append(r)
    t = time.time()
    with cf.ThreadPoolExecutor(len(benches)) as ex:
        for f in [ex.submit(work, b) for b in benches]: f.result()
    results.sort(key=lambda r: r["id"])
    steps = [(r, s) for r in results for s in r["steps"]]
    bad = [(r, s) for r, s in steps if any("explained" not in d for d in s["diffs"])]
    n_un = sum(1 for _, s in steps for d in s["diffs"] if "explained" not in d); n_ex = sum(1 for _, s in steps for d in s["diffs"] if "explained" in d)
    summary = {"sessions": len(results), "requests": len(steps), "requests_matching": len(steps) - len(bad), "unexplained_differences": n_un, "explained_differences": n_ex,
               "mails_compared": sum(s["mails"] for _, s in steps), "seconds": round(time.time() - t, 1), "per_10k": round(10000 * len(bad) / max(1, len(steps)), 1)}
    if a.out: json.dump({"summary": summary, "sessions": results}, open(a.out, "w"), indent=1, ensure_ascii=False)
    if not a.quiet:
        shown = collections.Counter()
        for r, s in bad:
            for d in s["diffs"]:
                if "explained" in d: continue
                key = (re.sub(r"\d+", "N", s["path"].split("?")[0]), d["kind"]); shown[key] += 1
                if shown[key] <= a.show: print(f"\n{r['id']} #{s['n']} {s['method']} {s['path']}  [{d['kind']}] {d.get('where', '')}\n   old {json.dumps(d['old'], ensure_ascii=False)[:a.width]}\n   new {json.dumps(d['new'], ensure_ascii=False)[:a.width]}")
        if shown: print("\nby place:"); [print(f"  {c:5} {k[1]:16} {k[0]}") for k, c in shown.most_common(25)]
    print(json.dumps(summary)); return 0 if not n_un else 1

# ---------------------------------------------------------------- recording

def record(a):
    """A proxy in front of the old program. Whoever uses it in a browser is recorded; Ctrl-C saves."""
    cfg, seed = config(a.app); side = Side(a.bench, "old", cfg); side.reset(seed); side.new_mails()
    clock = open(LAB / str(a.bench) / "clock/now", "r+b", buffering=0); start = epoch(a.start); began = last = time.time()
    clock.write(struct.pack("<q", start)); steps, lock = [], threading.Lock()
    static = re.compile(cfg["static"])
    answers, wait = [], [0]
    def token_from(sent):
        """Which form of which earlier answer these token fields came from: [answer, form], or None."""
        keys = {v for k, v in sent if v and len(v) >= 32}
        for n in range(len(answers) - 1, -1, -1):
            for k, (path, tok) in enumerate(answers[n]):
                if keys and sorted(tok) == sorted(sent) : return [n, k]
        return None
    def templ(v):
        """A value that came out of a mail is written as its place in that mail, not as itself."""
        for i, m in enumerate(side.mails):
            for w, value in enumerate(m.randoms):
                if value in v: v = v.replace(value, "{{mail:%d:%d}}" % (i, w))
        return v
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *_): pass
        def go(self):
            nonlocal last
            body = self.rfile.read(int(self.headers.get("content-length") or 0))
            if static.search(self.path): return self.answer(*self.forward(body, False))
            m = re.match(r"/__wait/(\d+)$", self.path)      # the visitor thinks, or goes to lunch
            if m: wait[0] += int(m[1]); return self.answer(204, [], b"")
            with lock:
                now = time.time(); dt_ = max(1, round((now - last) * a.speed)) + wait[0]; last = now; wait[0] = 0
                t = struct.unpack("<q", open(LAB / str(a.bench) / "clock/now", "rb").read(8))[0] + dt_
                clock.seek(0); clock.write(struct.pack("<q", t))
                step = {"dt": dt_, "method": self.command, "path": templ(self.path)}
                if self.headers.get("x-requested-with"): step["headers"] = {"X-Requested-With": self.headers["x-requested-with"]}
                ref = self.headers.get("referer") or ""; me = f"http://{self.headers['host']}"
                if ref.startswith(me): step["referer"] = templ(ref[len(me):] or "/")
                if self.command != "GET":
                    ct = self.headers.get("content-type", "")
                    if "multipart" in ct:
                        m = email.message_from_bytes(b"Content-Type: " + ct.encode() + b"\r\n\r\n" + body, policy=email.policy.HTTP); step.update(multipart=True, form=[], files=[])
                        pairs = []
                        for p in m.iter_parts():
                            nm, fn = p.get_param("name", header="content-disposition"), p.get_filename()
                            if fn is None: pairs.append((nm, p.get_payload(decode=True).decode()))
                            else: step["files"].append({"name": nm, "filename": fn, "type": p.get_content_type(), "data": p.get_payload(decode=True).decode("latin1")})
                    else: pairs = up.parse_qsl(body.decode(), keep_blank_values=True)
                    step["form"] = [[k, templ(v)] for k, v in pairs if not re.match(cfg["token_fields"], k)]
                    sent = [(k, v) for k, v in pairs if re.match(cfg["token_fields"], k)]
                    src = token_from(sent)
                    step["token"] = "missing" if not sent else "ok" if src else "bad"
                    if src: step["token_from"] = src
                steps.append(step); got = self.forward(body); side.new_mails()
                pg = Answer(got[0], {k.lower(): v for k, v in got[1]}, got[2], cfg).page
                answers.append(pg.token_forms if pg else [])
                with open(a.out, "w") as f: json.dump({"id": a.id, "kind": a.kind, "user": a.user, "start": a.start, "steps": steps}, f, indent=1, ensure_ascii=False)
            self.answer(*got)              # after saving: an impatient visitor may have hung up
        def forward(self, body, page=True):
            # The recorder keeps the cookies itself, by the bench's clock: the browser's own clock is
            # another one, and a replay must be signed in exactly when the recording was.
            c = http.client.HTTPConnection(side.app, 80, timeout=60)
            h = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "connection", "cookie", "accept-encoding", "if-modified-since", "if-none-match")}; h["Host"] = HOST
            if "Referer" in h: h["Referer"] = h["Referer"].replace(f"http://{self.headers['host']}", f"http://{HOST}")
            if page and side.cookies(): h["Cookie"] = side.cookies()
            c.request(self.command, self.path, body or None, h); r = c.getresponse()
            if page: side.keep_cookies(r.getheaders())
            return r.status, r.getheaders(), r.read()
        def answer(self, status, headers, data):
            me = f"http://{self.headers['host']}"
            self.send_response(status)
            for k, v in headers:
                if k.lower() in ("transfer-encoding", "content-length", "connection", "keep-alive", "set-cookie"): continue
                self.send_header(k, v.replace(f"http://{HOST}", me))
            if "text/html" in dict((k.lower(), v) for k, v in headers).get("content-type", ""): data = data.replace(f"http://{HOST}".encode(), me.encode())
            self.send_header("Content-Length", str(len(data))); self.end_headers()
            try: self.wfile.write(data)
            except ConnectionError: pass
        do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = go
    s = http.server.ThreadingHTTPServer(("127.0.0.1", a.port), H); print(f"recording http://127.0.0.1:{a.port}/ into {a.out}", flush=True)
    try: s.serve_forever()
    except KeyboardInterrupt: pass

def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter); sp = p.add_subparsers(dest="cmd", required=True)
    r = sp.add_parser("run"); r.add_argument("--app", required=True); r.add_argument("--sessions", required=True); r.add_argument("--benches", default="0"); r.add_argument("--out"); r.add_argument("--only"); r.add_argument("--quiet", action="store_true"); r.add_argument("--first", action="store_true", help="stop after the first session with an unexplained difference"); r.add_argument("--show", type=int, default=2); r.add_argument("--width", type=int, default=500)
    c = sp.add_parser("record"); c.add_argument("--app", required=True); c.add_argument("--bench", type=int, default=0); c.add_argument("--port", type=int, default=8800); c.add_argument("--out", required=True); c.add_argument("--id", default="session"); c.add_argument("--kind", default="agent-played"); c.add_argument("--user", default=""); c.add_argument("--start", default="2026-03-16 09:00:00"); c.add_argument("--speed", type=float, default=1.0)
    a = p.parse_args(); sys.exit(run(a) if a.cmd == "run" else record(a))
if __name__ == "__main__": main()
