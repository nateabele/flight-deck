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
