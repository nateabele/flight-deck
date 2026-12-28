#!/usr/bin/env python3
"""Is the judge any good? Plants one fault at a time in a second copy of the OLD program and
checks that the judge notices. A fault that no session reaches is reported as not caught too:
it means the sessions are too thin there.

  planted.py --benches 5,6 --sessions sessions/open     (each bench: old, and NEW_TAG=old as new)"""
import argparse, concurrent.futures as cf, json, os, pathlib, queue, subprocess, sys, tempfile
HERE = pathlib.Path(__file__).parent
SRC = pathlib.Path(os.environ.get("SRC", "/home/user")) / "prashants/webzash"
FAULTS = [  # (what, file, old text, new text)
 ("the next entry number skips one", "Model/Entry.php", "return $maxNumber + 1;", "return $maxNumber + 2;"),
 ("amounts are rounded to whole units on save", "Controller/EntriesController.php", "'amount' => $entryitem['dr_amount'],", "'amount' => round($entryitem['dr_amount']),"),
 ("the log line loses the entry number", "Controller/EntriesController.php", "' entry numbered ' . $entryNumber, 1);", "' entry', 1);"),
 ("thousands separator is a dot", "Config/currency.php", "number_format($num,$decimal_places,'.',',')", "number_format($num,$decimal_places,'.','.')"),
 ("a zero balance shows Dr", "Config/bootstrap.php", "return curreny_format(number_format(0, $decimal_places, '.', ''));", "return 'Dr ' . curreny_format(number_format(0, $decimal_places, '.', ''));"),
 ("the wrong button text on login", "View/Wzusers/login.ctp", "'Login'", "'Log in'"),
 ("passwords of 3 characters are accepted", "Controller/WzusersController.php", "< 4)", "< 3)"),
 ("a guest may add entries", "Controller/Component/PermissionComponent.php", "$permissions['guest'] = array(", "$permissions['guest'] = array('add entry',"),
 ("groups sort by id instead of name", "Lib/AccountList.php", "'order' => array('Group.name'),", "'order' => array('Group.id'),"),
 ("csv downloads lose their name", "Controller/ReportsController.php", "downloadcsv", "downloadcvs"),
 ("a mail has no text part", "Controller/Component/GenericComponent.php", "->emailFormat('both')", "->emailFormat('html')"),
 ("a mail goes out under another subject", "Controller/WzusersController.php", "'Your registraion details'", "'Your registration details'"),
 ("the registration form's email field has another name", "View/Wzusers/register.ctp", "'email'", "'e_mail'"),
 ("deleting a tag forgets the log", "Controller/TagsController.php", "$this->Log->add('Deleted Tag", "false && $this->Log->add('Deleted Tag"),
 ("balances ignore the opening balance", "Model/Ledger.php", "$op_total = $op['Ledger']['op_balance'];", "$op_total = 0;"),
 ("reconciliation date is one day late", "Controller/ReportsController.php", "saveField('reconciliation_date', $recdate)", "saveField('reconciliation_date', date('Y-m-d', strtotime($recdate) + 86400))"),
 ("dates print with a two digit year", "Config/bootstrap.php", "return date(Configure::read('Account.dateformatPHP'), $unixTimestamp);", "return date(str_replace('Y', 'y', Configure::read('Account.dateformatPHP')), $unixTimestamp);"),
 ("search ignores the narration", "Controller/SearchController.php", "'Entry.narration LIKE'", "'Entry.narration NOT LIKE'"),
]
def main():
    p = argparse.ArgumentParser(); p.add_argument("--benches", default="5"); p.add_argument("--sessions", default=str(HERE / "sessions/open")); p.add_argument("--out")
    a = p.parse_args(); free = queue.Queue(); [free.put(b) for b in a.benches.split(",")]
    def one(f):
        what, file, old, new = f; text = (SRC / file).read_text()
        if old not in text: return {"fault": what, "result": "not planted: the text is not in " + file}
        b = free.get()
        try:
            box = f"wz{b}new-app-1"; dest = f"{box}:/var/www/html/app/Plugin/Webzash/{file}"
            with tempfile.NamedTemporaryFile("w", suffix=".php") as t:
                t.write(text.replace(old, new)); t.flush(); os.chmod(t.name, 0o644)
                subprocess.run(["docker", "cp", "-q", t.name, dest], check=True)
            r = subprocess.run([sys.executable, HERE / "../../factory/judge/judge.py", "run", "--app", HERE, "--sessions", a.sessions, "--benches", b, "--quiet", "--first"], capture_output=True, text=True)
            subprocess.run(["docker", "cp", "-q", SRC / file, dest], check=True)
            s = json.loads(r.stdout.strip().splitlines()[-1]) if r.stdout.strip() else {"error": r.stderr[-300:] or "no answer"}
            return {"fault": what, "result": "caught" if s.get("unexplained_differences") else "JUDGE BROKE" if s.get("error") else "MISSED", "differences": s.get("unexplained_differences"), "error": s.get("error")}
        finally: free.put(b)
    with cf.ThreadPoolExecutor(free.qsize()) as ex: res = list(ex.map(one, FAULTS))
    for r in res: print(f"{r['result']:11} {r.get('differences') or '':>6}  {r['fault']}")
    if a.out: json.dump(res, open(a.out, "w"), indent=1)
    sys.exit(any(r["result"] != "caught" for r in res))
main()
