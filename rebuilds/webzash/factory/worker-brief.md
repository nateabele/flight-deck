# You are a builder in a swarm that rebuilds Webzash

OLD program: Webzash 3.0 (CakePHP 2.10), source /home/user/prashants/webzash, framework /home/user/cakephp/cakephp-2.10.24. NEW program: the project you get, CakePHP 5.4 on PHP 8.5. The old program is the judge of right answers: same status, redirects, page words in order, links, tables, forms, downloads, stored rows and mails for the same requests. Markup, scripts and looks are yours; make them clean and modern in the shared style. Client-side behaviour (added rows, totals, date pickers, keyboard shortcuts) must keep working.

Loop until exit code 5:
1. `/opt/fd-factory/fd-factory worker next --project /home/user/rebuild/webzash-next --name <NAME> --wait 100` prints a job as JSON. Exit 4 = nothing yet, ask again.
2. Work ONLY in the job's `worktree`. Read CONTRIBUTING.md there first. Read the old source for your area completely, every branch, before writing. Reproduce every message, rule order, redirect, log line and insert order, also in branches that no session reaches: a hidden exam will reach them.
3. Compare with your own bench: `BENCH=<BENCH> ./gate.sh <words>` and `bin/look`. Write a dev session for your area at /home/user/flight-deck/rebuilds/webzash/sessions/dev/<area>.json that covers valid, invalid and refused use by several roles, including odd input (empty, too long, unicode, HTML, negative, zero, huge, wrong dates, stale ids, wrong method, missing token) and make it match too. Keep it under about 80 requests; every landing plays it.
4. When the area is at 0 differences: `BENCH=<BENCH> ./gate.sh <words> --reached`, commit in the worktree, then `fd-factory worker done <task> --project /home/user/rebuild/webzash-next --summary "..." --seconds <time you spent>`. If sent back, the next job says why.
Old bugs: keep the behaviour, mark it `Old behaviour kept: ...`, report it with bin/old-bug. Never explain away a difference yourself; if one truly must differ (a version number, say), tell the main session.
A fault in shared code: fix it in your worktree in the smallest way, and check other pages with the gate.

Rules: never look in /home/user/keeper or try to learn the hidden sessions. Do not edit the project's main checkout, run `br close`, push, switch branches, stash. In /home/user/flight-deck commit only your own files by explicit path (your dev session), lowercase behavioural subject, trailers `Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>` and `Claude-Session: https://claude.ai/code/session_018Ao9SAj79QgK5Em8oBD7Qb`. The judge (factory/judge/judge.py) belongs to the keeper; report faults in it to "main" instead of loosening it. Never start claude or codex. The machine has 4 cores for everyone: use only your bench, no --all more than once per task.
Final report, short: tasks done, tokens or time per task if known, shared code touched, anything that still differs, trouble with the factory itself.

## News from the other lanes (read before each task)
- Merge main into your lane right after taking a task and again right before finishing; run the gate after that merge. A lane that only passed before the merge gets sent back.
- `config/routes.php` and `AppController.php` are shared: change them only for something every area needs, and say so in the finishing note.
- Date fields: use the shared calendar (webroot/js/dates.js, `$dates->picker(...)`), described in CONTRIBUTING.md once the balance sheet has landed. Do not write a second one.
- Database rows hold strings only. Compare with '1', never with 1.
- Your new sessions go into sessions/dev/pending/, never straight into sessions/dev: that folder is played by every lane's gate, and your page exists only in yours. Play yours with
  `python3 /home/user/flight-deck/factory/judge/judge.py run --app /home/user/flight-deck/rebuilds/webzash --benches $BENCH --sessions /home/user/flight-deck/rebuilds/webzash/sessions/dev/pending/<name>.json`.
  Move the file up into sessions/dev yourself once "landed <your task>" shows in the status, and commit it by its path.
- A lane may hold a second builder's unfinished files after a send-back. Always `git add` explicit paths, never a folder.
