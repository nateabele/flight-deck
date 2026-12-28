# The recorded visits and the hidden exam

**What this is.** Visits to the old program, recorded through `factory/judge/judge.py record` with a real
browser (Chromium under Playwright). **They were played by an agent, not by people.** No customer traffic
was available. Each visit is one made-up person with the seed's users and books, 12 to about 50 requests.
The player is in `player/`; its dice are thrown anew for each visit from the system's random source, and
the seeds were not kept, so nobody can play a visit again from the code.

| | sessions | requests |
|---|---|---|
| open (`open/*.json`) | 175 | 5470 |
| hidden (`hidden.enc`) | 75 | 2381 |

SHA-256 of `hidden.enc`: `5f982181be465c56417cf766892a4f83d4bddaff0f3c5b81ee4422086ebed90c`

Every session here was replayed old against old and gave 0 differences before the split.

## Coverage by controller

A session counts for each controller it sent a request to. A request that was refused counts too.

| controller | open sessions | open requests | hidden sessions | hidden requests |
|---|---|---|---|---|
| accounts | 65 | 174 | 30 | 84 |
| admin | 72 | 125 | 32 | 55 |
| dashboard | 175 | 632 | 75 | 294 |
| entries | 116 | 927 | 54 | 376 |
| entrytypes | 36 | 151 | 17 | 78 |
| groups | 28 | 84 | 16 | 53 |
| help | 7 | 11 | 5 | 5 |
| ledgers | 89 | 416 | 36 | 165 |
| logs | 14 | 26 | 14 | 26 |
| reports | 78 | 430 | 23 | 138 |
| search | 28 | 135 | 8 | 39 |
| settings | 61 | 277 | 27 | 108 |
| tags | 26 | 113 | 15 | 79 |
| wzaccounts | 33 | 131 | 15 | 81 |
| wzsettings | 13 | 44 | 9 | 24 |
| wzsetups | 5 | 5 | 6 | 7 |
| wzusers | 175 | 1788 | 75 | 768 |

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
