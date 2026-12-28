#!/usr/bin/env python3
"""Builds the starting data both programs begin every session with: seed.sql.
Made-up companies, but a full year of plausible bookkeeping, from a fixed random seed.
The table definitions come from the old program's own schema files."""
import datetime as dt, hashlib, os, pathlib, random, sys

SRC = pathlib.Path(os.environ.get("SRC", "/home/user")) / "prashants/webzash/Config"
SALT = "lab-salt-3f9a7c1e5b2d8046lab-salt-3f9a7c"
rnd = random.Random(20260316)
out = []

def q(v):
    if v is None: return "NULL"
    if isinstance(v, (int,)): return str(v)
    return "'" + str(v).replace("\\", "\\\\").replace("'", "''") + "'"

def insert(table, rows):
    for r in rows:
        out.append(f"INSERT INTO `{table}` ({','.join(f'`{k}`' for k in r)}) VALUES ({','.join(q(v) for v in r.values())});")

def schema(name, decimals=2, prefix=""):
    return (SRC / name).read_text().replace("%_PREFIX_%", prefix).replace("%_DECIMAL_%", str(decimals))

def database(name):
    out.append(f"DROP DATABASE IF EXISTS `{name}`; CREATE DATABASE `{name}` CHARACTER SET utf8 COLLATE utf8_unicode_ci; GRANT ALL ON `{name}`.* TO 'webzash'@'%'; USE `{name}`;")

def books(db, *, title, decimals, date_format, currency, symbol, start, end, locked, n, big, mail_own):
    database(db)
    out.append(schema("Schema.Mysql.sql", decimals)); out.append((SRC / "InitialData.Mysql.sql").read_text().replace("%_PREFIX_%", ""))
    insert("groups", [dict(id=17, parent_id=6, name="Bank Accounts", code="BANK", affects_gross=0),
                      dict(id=18, parent_id=6, name="Receivables & Customers", code="RCV", affects_gross=0),
                      dict(id=19, parent_id=9, name="Suppliers", code=None, affects_gross=0),
                      dict(id=20, parent_id=14, name="Office", code="OFF", affects_gross=0),
                      dict(id=21, parent_id=20, name="Empty Group", code=None, affects_gross=0)])
    L = [(17, "First National Bank", "1010", "25000", "D", 1, 1), (17, "Savings Bank", "1020", "8000.5", "D", 1, 1), (6, "Petty Cash", "1000", "350.25", "D", 1, 0),
         (18, "O'Brien & Sons", "C001", "1200", "D", 0, 1), (18, "Zoë Café", "C002", "0", "D", 0, 0), (18, "Northwind <Traders>", None, "450.75", "D", 0, 1),
         (19, "Paper Mill Ltd", "S001", "900", "C", 0, 1), (19, "City Power", None, "0", "C", 0, 0),
         (5, "Delivery Van", "1500", "14000", "D", 0, 0), (7, "Bonds", None, "5000", "D", 0, 0), (8, "Owner Capital", "3000", None, "C", 0, 0), (10, "Van Loan", "2500", "9000", "C", 0, 0),
         (15, "Product Sales", "4000", "0", "C", 0, 0), (11, "Installation Income", "4100", "0", "C", 0, 0), (13, "Interest Received", None, "0", "C", 0, 0),
         (16, "Goods Purchased", "5000", "0", "D", 0, 0), (12, "Freight In", None, "0", "D", 0, 0), (20, "Rent", "6000", "0", "D", 0, 0), (20, "Stationery", None, "0", "D", 0, 0),
         (14, "Bank Charges", "6100", "0", "D", 0, 0), (14, "Unused Expense", None, "0", "D", 0, 0)]
    # Owner Capital balances the opening trial balance, except in the locked books, whose
    # opening difference is left in so the reports' "difference in opening balance" line shows.
    dr = sum(float(x[3]) for x in L if x[3] and x[4] == "D"); cr = sum(float(x[3]) for x in L if x[3] and x[4] == "C")
    L = [(g, nm, c, b if b is not None else f"{dr - cr - (100 if locked else 0):.{decimals}f}", d, t, r) for g, nm, c, b, d, t, r in L]
    insert("ledgers", [dict(id=i, group_id=g, name=nm, code=c, op_balance=b, op_balance_dc=d, type=t, reconciliation=r, notes="Imported from paper books" if i == 4 else "")
                       for i, (g, nm, c, b, d, t, r) in enumerate(L, 1)])
    insert("entrytypes", [dict(id=5, label="salesinv", name="Sales Invoice", description="Customer invoices", base_type=1, numbering=2, prefix="INV-", suffix="/26", zero_padding=5, restriction_bankcash=1),
                          dict(id=6, label="memo", name="Memo", description="Optional number", base_type=1, numbering=3, prefix="", suffix="", zero_padding=0, restriction_bankcash=1)])
    insert("tags", [dict(id=1, title="Audited", color="ffffff", background="2e7d32"), dict(id=2, title="Query", color="000000", background="ffeb3b"), dict(id=3, title="Q&A", color="ffffff", background="c62828")])
    insert("settings", [dict(id=1, name=title, address="12 Harbour St, Springfield", email="books@example.com", fy_start=start, fy_end=end, currency_symbol=symbol, currency_format=currency,
        decimal_places=decimals, date_format=date_format, timezone="UTC", manage_inventory=0, account_locked=int(locked), email_use_default=0 if mail_own else 1, email_protocol="Smtp", email_host="mail", email_port=25, email_tls=0,
        email_username="books@example.com", email_password="secret", email_from="Books", print_paper_height="0", print_paper_width="0", print_margin_top="0", print_margin_bottom="0", print_margin_left="0", print_margin_right="0",
        print_orientation="P", print_page_format="H", database_version=6, settings=None)])
    s, e = dt.date.fromisoformat(start), min(dt.date.fromisoformat(end), dt.date(2026, 3, 14))
    no = {i: 0 for i in range(1, 7)}; entries, items = [], []
    dates = sorted(s + dt.timedelta(days=rnd.randrange((e - s).days + 1)) for _ in range(n))
    for i, d in enumerate(dates, 1):
        t = rnd.choices([1, 2, 3, 4, 5, 6], [24, 28, 5, 15, 22, 6])[0]; no[t] += 1
        unit = 10 ** decimals; amt = rnd.randrange(5 * unit, big * unit)
        bank = rnd.choice([1, 1, 1, 2, 3])
        split = lambda k: [amt] if k == 1 or amt < 3 * unit else [amt - amt // 3, amt // 3]
        if t == 1: rows = [(bank, amt, "D")] + [(l, a, "C") for l, a in zip(rnd.sample([4, 5, 6, 13, 14, 15], 2), split(rnd.choice([1, 2])))]
        elif t == 2: rows = [(l, a, "D") for l, a in zip(rnd.sample([7, 8, 16, 17, 18, 19, 20, 12], 2), split(rnd.choice([1, 2])))] + [(bank, amt, "C")]
        elif t == 3: rows = [(3, amt, "D"), (1, amt, "C")]
        elif t == 4: rows = [(rnd.choice([16, 17, 18]), amt, "D"), (rnd.choice([7, 8]), amt, "C")]
        elif t == 5: rows = [(rnd.choice([4, 5, 6]), amt, "D")] + [(l, a, "C") for l, a in zip([13, 14], split(rnd.choice([1, 2])))]
        else: rows = [(rnd.choice([19, 20]), amt, "D"), (rnd.choice([7, 8]), amt, "C")]
        total = f"{amt / unit:.{decimals}f}"
        entries.append(dict(id=i, tag_id=rnd.choice([None, None, None, 1, 2, 3]), entrytype_id=t, number=no[t] if t != 6 or rnd.random() < .6 else None, date=d.isoformat(), dr_total=total, cr_total=total,
                            narration=rnd.choice(["", "", "Monthly order", "Cheque 10" + str(i), "O'Brien \"rush\" order", "Paid at counter <cash>", "Façade repair", "Ref " + "X" * 60])))
        for l, a, dc in rows:
            rec = (d + dt.timedelta(days=rnd.randrange(1, 9))).isoformat() if l in (1, 2, 4) and rnd.random() < .5 else None
            items.append(dict(id=len(items) + 1, entry_id=i, ledger_id=l, amount=f"{a / unit:.{decimals}f}", dc=dc, reconciliation_date=rec))
    insert("entries", entries); insert("entryitems", items)
    insert("logs", [dict(id=i, date=f"2026-03-{i % 13 + 1:02d} 0{i % 9}:15:00", level=1, host_ip="10.0.0.5", user="admin", url="http://books.example/webzash/entries", user_agent="Mozilla", message=f"Added Journal entry numbered {i}") for i in range(1, 28)])

database("wzmaster"); out.append(schema("MasterSchema.MySQL.sql"))
acc = lambda i, label, db, hidden=0: dict(id=i, label=label, db_datasource="Database/Mysql", db_database=db, db_host="db", db_port=3306, db_login="webzash", db_password="webzash", db_prefix="", db_persistent=0, db_schema="", db_unixsocket="", db_settings="", ssl_key="", ssl_cert="", ssl_ca="", hidden=hidden, others="")
insert("wzaccounts", [acc(1, "acme2026", "books1"), acc(2, "gulf2026", "books2"), acc(3, "closed2025", "books3"), acc(4, "brokenlink", "nosuchdb")])
usr = lambda i, name, role, all_=1, status=1, ev=1, av=1, default=0: dict(id=i, username=name, password=hashlib.sha1((SALT + "demo1234").encode()).hexdigest(), fullname=name.title() + " Person", email=f"{name}@example.com", timezone="UTC", role=role, status=status, verification_key=hashlib.sha1(name.encode()).hexdigest(), email_verified=ev, admin_verified=av, retry_count=0, all_accounts=all_, default_account=default, others="")
insert("wzusers", [usr(1, "admin", "admin"), usr(2, "mary", "manager", default=1), usr(3, "alan", "accountant", all_=0), usr(4, "dora", "dataentry", all_=0), usr(5, "gus", "guest", all_=0),
                   usr(6, "newbie", "guest", all_=0, ev=0), usr(7, "waiting", "accountant", all_=0, av=0), usr(8, "gone", "manager", status=0)])
insert("wzuseraccounts", [dict(id=1, wzuser_id=3, wzaccount_id=1, role=""), dict(id=2, wzuser_id=3, wzaccount_id=2, role=""), dict(id=3, wzuser_id=4, wzaccount_id=1, role=""), dict(id=4, wzuser_id=5, wzaccount_id=1, role=""), dict(id=5, wzuser_id=5, wzaccount_id=3, role="")])
insert("wzsettings", [dict(id=1, sitename="Webzash Demo", drcr_toby="drcr", enable_logging=1, row_count=10, user_registration=1, admin_verification=0, email_verification=1, email_protocol="Smtp", email_host="mail", email_port=25, email_tls=0, email_username="site@example.com", email_password="secret", email_from="Webzash Site", others="")])
books("books1", title="Acme & Co", decimals=2, date_format="d-M-Y|dd-M-yy", currency="###,###.##", symbol="$", start="2025-04-01", end="2026-03-31", locked=False, n=160, big=4000, mail_own=False)
books("books2", title="Gulf Trading", decimals=3, date_format="M-d-Y|M-dd-yy", currency="##,###.##", symbol="KD", start="2026-01-01", end="2026-12-31", locked=False, n=45, big=250000, mail_own=True)
books("books3", title="Old Year", decimals=2, date_format="Y-M-d|yy-M-dd", currency="##,##.##", symbol="", start="2024-04-01", end="2025-03-31", locked=True, n=30, big=90000, mail_own=False)
for e in ("fresh1", "fresh2"): database(e)
pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).with_name("seed.sql")).write_text("SET NAMES utf8;\n" + "\n".join(out) + "\n")
