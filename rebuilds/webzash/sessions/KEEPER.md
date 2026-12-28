# The recorded visits and the hidden exam

**What this is.** Visits to the old program, recorded through `factory/judge/judge.py record` with a real
browser (Chromium under Playwright). **They were played by an agent, not by people.** No customer traffic
was available. Each visit is one made-up person with the seed's users and books, 12 to about 50 requests.
The player is in `player/`; its dice are thrown anew for each visit from the system's random source, and
the seeds were not kept, so nobody can play a visit again from the code.

| | sessions | requests |
|---|---|---|
| open (`open/*.json`) | 148 | 4530 |
| hidden (`hidden.enc`) | 63 | 1984 |

SHA-256 of `hidden.enc`: `ed0fbd2956e0c69b607baeca7216545d8f109660479fb0cedb9eeb495204c678`

Every session here was replayed old against old and gave 0 differences before the split.

## Coverage by controller

A session counts for each controller it sent a request to. A request that was refused counts too.

| controller | open sessions | open requests | hidden sessions | hidden requests |
|---|---|---|---|---|
| accounts | 56 | 147 | 28 | 79 |
| admin | 60 | 103 | 27 | 44 |
| dashboard | 148 | 502 | 63 | 249 |
| entries | 98 | 793 | 46 | 308 |
| entrytypes | 30 | 127 | 13 | 47 |
| groups | 24 | 72 | 15 | 52 |
| help | 7 | 11 | 5 | 5 |
| ledgers | 73 | 328 | 30 | 137 |
| logs | 12 | 24 | 12 | 21 |
| reports | 69 | 395 | 20 | 105 |
| search | 24 | 118 | 7 | 38 |
| settings | 51 | 233 | 24 | 90 |
| tags | 21 | 85 | 13 | 69 |
| wzaccounts | 26 | 114 | 13 | 68 |
| wzsettings | 9 | 31 | 7 | 20 |
| wzsetups | 4 | 4 | 5 | 6 |
| wzusers | 148 | 1442 | 63 | 646 |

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
