# The recorded visits and the hidden exam

**What this is.** Visits to the old program, recorded through `factory/judge/judge.py record` with a real
browser (Chromium under Playwright). **They were played by an agent, not by people.** No customer traffic
was available. Each visit is one made-up person with the seed's users and books, 12 to about 50 requests.
The player is in `player/`; its dice are thrown anew for each visit from the system's random source, and
the seeds were not kept, so nobody can play a visit again from the code.

| | sessions | requests |
|---|---|---|
| open (`open/*.json`) | 70 | 2053 |
| hidden (`hidden.enc`) | 29 | 844 |

SHA-256 of `hidden.enc`: `44f15bdb1a71d700eb4db455f642acad94db13ff1a78fcf3dc6efc71026a5c78`

Every session here was replayed old against old and gave 0 differences before the split.

## Coverage by controller

A session counts for each controller it sent a request to. A request that was refused counts too.

| controller | open sessions | open requests | hidden sessions | hidden requests |
|---|---|---|---|---|
| accounts | 21 | 49 | 8 | 21 |
| admin | 22 | 28 | 13 | 19 |
| dashboard | 70 | 237 | 29 | 108 |
| entries | 48 | 385 | 23 | 130 |
| entrytypes | 12 | 52 | 4 | 22 |
| groups | 8 | 24 | 5 | 12 |
| help | 3 | 5 | 3 | 3 |
| ledgers | 35 | 149 | 11 | 54 |
| logs | 4 | 10 | 5 | 10 |
| reports | 35 | 226 | 11 | 55 |
| search | 16 | 92 | 3 | 16 |
| settings | 24 | 110 | 13 | 60 |
| tags | 6 | 19 | 6 | 33 |
| wzaccounts | 7 | 33 | 6 | 18 |
| wzsettings | 1 | 1 | 3 | 6 |
| wzsetups | 2 | 2 | 3 | 4 |
| wzusers | 70 | 630 | 29 | 273 |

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
