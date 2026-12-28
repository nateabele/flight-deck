# The recorded visits and the hidden exam

**What this is.** Visits to the old program, recorded through `factory/judge/judge.py record` with a real
browser (Chromium under Playwright). **They were played by an agent, not by people.** No customer traffic
was available. Each visit is one made-up person with the seed's users and books, 12 to about 50 requests.
The player is in `player/`; its dice are thrown anew for each visit from the system's random source, and
the seeds were not kept, so nobody can play a visit again from the code.

| | sessions | requests |
|---|---|---|
| open (`open/*.json`) | 222 | 6963 |
| hidden (`hidden.enc`) | 95 | 3028 |

SHA-256 of `hidden.enc`: `5e7d79248b7baa0c34c7f45b91a833b6a1f394d3df48a1fcf81395f3d4792882`

Every session here was replayed old against old and gave 0 differences before the split.

The judge when the set was locked: `factory/judge/judge.py` 7a9a71d16ba555673ac261bc84be4c98dac6b896866200718a0658b65b5741ad, `judge.json` c2ea77106c813a6ca3eaece7c6b48f58e673393f3022195800598db96e1f4164.
The keeper compares both with these before the exam and names every change since, and every rule in `explained.json`.
The open sessions catch all 18 faults that `planted.py` puts into a copy of the old program.

## Coverage by controller

A session counts for each controller it sent a request to. A request that was refused counts too.

| controller | open sessions | open requests | hidden sessions | hidden requests |
|---|---|---|---|---|
| accounts | 92 | 279 | 42 | 123 |
| admin | 86 | 141 | 41 | 70 |
| dashboard | 222 | 854 | 95 | 399 |
| entries | 148 | 1144 | 70 | 459 |
| entrytypes | 48 | 200 | 20 | 87 |
| groups | 48 | 139 | 24 | 86 |
| help | 9 | 13 | 6 | 6 |
| ledgers | 119 | 519 | 49 | 236 |
| logs | 24 | 37 | 15 | 27 |
| reports | 98 | 490 | 34 | 182 |
| search | 36 | 158 | 9 | 40 |
| settings | 73 | 305 | 30 | 119 |
| tags | 40 | 179 | 22 | 97 |
| wzaccounts | 52 | 219 | 22 | 97 |
| wzsettings | 19 | 52 | 12 | 34 |
| wzsetups | 6 | 6 | 6 | 7 |
| wzusers | 222 | 2226 | 95 | 958 |

Not covered: a fresh install (`wzsetups` is only visited when already installed), Postgres, third-party
login, and what happens inside a page's own scripts beyond the requests they send.

## The rules

1. The split is of whole sessions, at random, 30 % hidden, drawn from `/dev/urandom` and redrawn only until
   each controller is on both sides. Nobody chose a session by hand. The seed was not kept.
2. The keeper agent wrote the player and holds the passphrase. It is held by the keeper only: it is not in this
   repository, in any report or in any message. A lost passphrase cannot be recovered: a new hidden
   set must then be recorded.
3. The keeper does not build, and tells nobody (builders, coordinator, user) what a hidden session holds.
   Builders use `open/` only and do not try to open `hidden.enc`.
4. The exam: the keeper checks the SHA-256 above, plays the hidden set at old and new once, and gives back the
   score and the kinds of failure, never the requests. If the new program is changed because of an exam
   result, that result is no longer an independent one and the next needs new hidden sessions.
5. Bugs of the old program may be told (`../bugs-found.json`) even if a hidden session met them: the bug only.

`hidden.enc`: a tar, `openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt`.
The builders and the keeper work on one machine as one system user, so that the hidden set stayed
closed there rests on the rules above and on file permissions, not on a wall between machines.

## The exam

**28 December 2026, 23:13 UTC: 0 unexplained differences.** Played once, all 95 hidden sessions, on benches
5 to 8. The run did not break and was not repeated.

Tested: commit `cabe29eb03346bda4afb4bc56b8a8a11aaf3a38f`, image `webzash-new`
`sha256:5996459400cad2dc3988fba29a6df91b703f526c3aee688d1f386829f85ccecd`. No checkout was mounted, and all
252 files of the program inside the four running containers were the same as in that commit.

| | |
|---|---|
| sessions | 95 |
| requests | 3028 |
| requests with nothing unexplained | 3028 (3026 with no difference at all) |
| unexplained differences | 0 |
| explained differences | 2, both by `newer-versions` |
| mails compared | 47 |
| time | 55 seconds |

**Checked before.** `hidden.enc` has the SHA-256 above. `judge.json` is the one it was locked with. `judge.py`
(now `7af49a77b685a1401983a2244bf51c9e698d6dbb59dab6d8d2438a08f97290a3`) has one change since the lock: an
uploaded file is sent byte for byte. Both sides are sent the same bytes, so it hides nothing. The pairing of IP
addresses of different length and `--first` were already in the locked judge. That pairing applies only where
`judge.json` calls a value random, and stays one to one. `--first` was not used.

**The rules in `explained.json`.**

| rule | used | the keeper's view |
|---|---|---|
| `newer-versions` | 2 | Fair. It lets only the three version numbers on the system page differ. |
| `setup-open-with-capital` | 0 | Fair in purpose, a security repair. Written too widely: it would excuse any difference at that address, saved data too. |
| `bare-folders` | 0 | Fair. Status and redirect only, at a short list of the web server's folders. |
| `inner-functions` | 0 | Fair. Status and redirect only. |

**Did a builder read the hidden set?** No sign of it: no copy of the locked file besides the two known ones, no
session file or session name on disk or in the agents' logs that is not an open one, and no logged command that
opens the lock. This is not proof: all agents were one system user, and file access times are not kept here.

**What the result does not say.** The visits were played by an agent, not by people, and the same player made the
open and the hidden ones. What is listed above as not covered was not examined.
