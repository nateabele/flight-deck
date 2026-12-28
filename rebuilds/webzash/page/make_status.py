#!/usr/bin/env python3
"""Writes dist/ for the published page: status.json from a judge report, the bug list and words.json.
  make_status.py /tmp/open.json"""
import collections, datetime, json, pathlib, shutil, sys
here = pathlib.Path(__file__).parent; w = json.loads((here / "words.json").read_text())
rep = json.load(open(sys.argv[1])); s = rep["summary"]
areas = {"wzusers": "Users and sign-in", "wzaccounts": "Books administration", "wzsettings": "Site settings", "wzsetups": "Installer pages", "admin": "Administration", "entries": "Entries", "entrytypes": "Entry types", "reports": "Reports and downloads", "ledgers": "Ledgers", "groups": "Groups", "tags": "Tags", "search": "Search", "settings": "Book settings", "accounts": "Chart of accounts", "dashboard": "Dashboard", "logs": "Activity log", "help": "Help"}
ok, of, kinds = collections.Counter(), collections.Counter(), 0
for r in rep["sessions"]:
    for x in r["steps"]:
        a = x["path"].strip("/").split("/")[0].split("?")[0] or "dashboard"; a = areas.get(a, "Other addresses")
        of[a] += 1; ok[a] += not any("explained" not in d for d in x["diffs"])
bugs = json.loads((here.parent / "bugs-found.json").read_text()) if (here.parent / "bugs-found.json").exists() else []
nums = [[f"{s['requests_matching']:,} of {s['requests']:,}", "requests that match"], [f"{s['unexplained_differences']:,}", "unexplained differences left"], [str(s["mails_compared"]), "mails compared"]] + w.get("nums", [])
w["score"] = {"title": w["score_title"].format(**s, pct=int(1000 * s["requests_matching"] / s["requests"]) / 10), "text": w["score_text"], "nums": nums, "areas": [{"name": a, "ok": ok[a], "of": of[a]} for a in sorted(of, key=lambda a: -of[a])]}
w["stamp"] = "Measured " + datetime.datetime.now(datetime.timezone.utc).strftime("%-d %B %Y, %H:%M UTC") + w.get("stamp_more", "")
now = json.loads((here.parent / "bugs-in-rebuild.json").read_text()); rank = {"high": 0, "medium": 1, "low": 2}
w["bugs"] = [{"now": now.get(b["id"], {}).get("how", "not checked yet"), "fixed": now.get(b["id"], {}).get("rebuild") == "different", "id": str(b["id"]), "title": b["title"], "what": " ".join(x for x in (b.get("what_happens", ""), "Expected: " + b["what_you_would_expect"] if b.get("what_you_would_expect") else "") if x), "severity": b.get("severity", "")} for b in sorted(bugs, key=lambda b: rank.get(b.get("severity"), 3))]
out = here / "dist"; out.mkdir(exist_ok=True)
(out / "status.json").write_text(json.dumps(w, indent=1, ensure_ascii=False))
for f in ("index.html", "old.jpg", "new.jpg"): shutil.copy(here / f, out)
