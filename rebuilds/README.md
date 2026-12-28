# Rebuilds: a modern version of an old program, held to its answers

One folder per program. Each holds the old program in a container, its rebuild, recorded visits, and
what the comparison found. `webzash/` is the first: an accounting program on CakePHP 2 and PHP 7.4,
rebuilt on CakePHP 5 and PHP 8.5.

**Result, 28 December 2026:** 0 unexplained differences on 3,028 locked requests, played once by a separate
keeper (`webzash/sessions/KEEPER.md`, "The exam"). The visits were played by an agent, not by people.

## The parts

| Path | What |
|---|---|
| `../factory/judge/judge.py` | Records visits, plays them at both programs, compares pages, redirects, downloads, stored rows and mails |
| `clock/` | One clock for both sides, so that dates and time limits agree |
| `webzash/lab.sh` | Test benches: old and new side by side, each with its own database and mail |
| `webzash/old/`, `webzash/new/` | How each side is built. `new/app` is the rebuild, copied from its own repository by `new/take-app.sh` |
| `webzash/sessions/` | `open/` (recorded visits), `dev/` (builders' own, `dev/long/` too slow for every landing), `hidden.enc` (the locked exam) |
| `webzash/explained.json` | The differences that are meant, each with its reason. Keep the patterns narrow: a wide one hides faults |
| `webzash/bugs-found.json`, `bugs-in-rebuild.json` | Old mistakes for the owner, and what the rebuild does with each |
| `webzash/planted.py` | Puts 18 faults into a copy of the old program and checks that the judge sees each |
| `webzash/demo/`, `webzash/page/` | Both programs running inside a web page, and the page the owner reads |
| `webzash/factory/` | What the swarm was given (areas, tasks, builder's brief, landing test) and its log |

## Doing it again

The old program's sources are not kept here. `lab.sh` looks for them under `SRC` (default `/home/user`):

| Folder | Source | Commit |
|---|---|---|
| `prashants/webzash` | github.com/prashants/webzash, v3.0 | `cdab4f5c584e887a5e3b9310f84c55e890d7b27d` |
| `cakephp/cakephp-2.10.24` | github.com/cakephp/cakephp, 2.10.24 | `cf14e6546ec44e3369e3531add11fdb946656280` |
| `slywalker/boost_cake` | github.com/slywalker/cakephp-plugin-boost_cake, 1.0.6 | `bb1fa0d96b2c2c8fad7b0ccfab2ca2f231f66c3e` |

```bash
cd rebuilds/webzash
./lab.sh build-old && ./lab.sh build-new        # needs Docker
for n in 1 2 3; do ./lab.sh up $n; done
python3 ../../factory/judge/judge.py run --app . --sessions sessions/open --benches 1,2,3 --quiet
NEW_TAG=old ./lab.sh up 5 && python3 planted.py --benches 5   # does the judge still notice faults?
```

To work on the rebuild, make `new/app` a git repository of its own somewhere else, `fd-factory swarm` in it
(see "Flight Control on Linux" in `docs/ARCHITECTURE.md`), and bring the result back with `new/take-app.sh`.

## What the first one taught

- **Matching visits are not enough.** 13,457 requests agreed while the rebuild let anybody sign in when the
  administrator's password was empty. Going through every known old mistake on both programs found it. Do that,
  and a security review, before the exam.
  Rows that no page can produce, such as that password, go into a visit's `before` list
  (`webzash/sessions/dev/stored-states.json`).
- **A forged form often proves nothing.** Without a valid form code both programs refuse it, and that counts as
  a match. Check that a test reaches the code it is meant for.
- **The keeper should finish before the first builder starts.** Here the last batches were locked while building
  was under way, and all agents shared one system user.
- **After the exam the locked set is spent.** If the rebuild changes because of a result, record a new one.
- **Not covered here:** real people's traffic, PostgreSQL, Microsoft SQL Server, Joomla sign-in, a first
  installation (tested by the builders, not in the exam), and how the screens look.
