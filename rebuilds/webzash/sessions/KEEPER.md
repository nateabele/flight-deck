# The recorded visits and the hidden exam

**What this is.** Visits to the old program, recorded through `factory/judge/judge.py record` with a real
browser (Chromium under Playwright). **They were played by an agent, not by people.** No customer traffic
was available. Each visit is one made-up person with the seed's users and books, 12 to about 50 requests.
The player is in `player/`; its dice are thrown anew for each visit from the system's random source, and
the seeds were not kept, so nobody can play a visit again from the code.

| | sessions | requests |
|---|---|---|
| open (`open/*.json`) | 111 | 3387 |
| hidden (`hidden.enc`) | 47 | 1442 |

SHA-256 of `hidden.enc`: `48eec32af0c3e37d78071fec55f51ef3178e64a64d02dbddf91b63b96e1b0106`

Every session here was replayed old against old and gave 0 differences before the split.

## Coverage by controller

A session counts for each controller it sent a request to. A request that was refused counts too.

| controller | open sessions | open requests | hidden sessions | hidden requests |
|---|---|---|---|---|
| accounts | 40 | 86 | 20 | 45 |
| admin | 41 | 77 | 19 | 28 |
| dashboard | 111 | 365 | 47 | 171 |
| entries | 76 | 625 | 37 | 259 |
| entrytypes | 21 | 87 | 8 | 30 |
| groups | 14 | 43 | 11 | 39 |
| help | 7 | 11 | 4 | 4 |
| ledgers | 54 | 245 | 21 | 93 |
| logs | 7 | 16 | 6 | 11 |
| reports | 55 | 321 | 18 | 97 |
| search | 20 | 96 | 5 | 29 |
| settings | 39 | 187 | 18 | 79 |
| tags | 15 | 59 | 10 | 45 |
| wzaccounts | 12 | 58 | 8 | 42 |
| wzsettings | 6 | 28 | 4 | 8 |
| wzsetups | 2 | 2 | 3 | 4 |
| wzusers | 111 | 1080 | 47 | 458 |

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
