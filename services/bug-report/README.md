# Bug reports

`POST https://flightdeckapp.dev/bug-report` takes one report from the app. A Cloudflare Worker stores
it in a private R2 bucket and emails the maintainer. The app never sends a report by itself: a person
approves each one in a Flight Deck sheet that lists every file.

## Contract, version 1

Request: `multipart/form-data`, at most 25 MB in all, with two parts, **`meta` first**. Any other order is
a 400.

- `meta`: JSON, at most 64 KB.
  `{"v":1,"id":"<uuid>","kind":"bug|struggle","area":"planning|tasks|tabs|phone|hosts|guided|other",
  "title":"…","description":"…","contact":"…"|null,"appVersion":"…","build":"…","macOS":"…",
  "sha256":"<hex of the zip>","files":[{"name":"…","bytes":123}]}`.
  Title is at most 200 characters, description 5,000, contact 200. `appVersion` and `build` are one word
  of at most 32 letters, digits and `. + _ -`. `macOS` is `26.1` or `Version 26.1 (Build 25B78)`.
- `bundle`: the zip, `application/zip`.

Responses are JSON.

| Status | Body | Meaning |
|---|---|---|
| 201 | `{"id":"<uuid>","reference":"FD-K7M2XQ4R","expires":"<ISO date>"}` | stored |
| 200 | the same | this id with this sha256 was already stored; a retry is safe |
| 400 | `{"error":"…"}` | bad meta, parts out of order, not a zip, or the sha256 does not match |
| 409 | `{"error":"…"}` | this id is stored with another sha256, or cannot be used: send a new id |
| 413 | `{"error":"…"}` | too large |
| 429 | `{"error":"…"}`, `Retry-After` | too many reports |
| 5xx | `{"error":"…"}` | try again later; nothing was stored |

Stored as `reports/<yyyy>/<mm>/<id>/meta.json` and `bundle.zip`, deleted after 90 days. A failed
email never fails the request.


## How the server reads the contract

Where the contract leaves room, the Worker takes the reading that refuses fewer reports.

- 25 MB is 25 MiB (26,214,400 bytes) for the whole body, counted as it arrives. 64 KB is 65,536 bytes.
- "Characters" are what a person counts (Swift's `count`), not bytes or UTF-16 units.
- `contact` may be left out; that means `null`. Fields the contract does not name are dropped.
- A file name in `files` is at most 512 characters.
- The `id` may be in capitals, as Swift prints it. It comes back as it was sent and is stored in small
  letters.
- `expires` is a date with no time, such as `2027-03-15`. R2 deletes within about a day of it.
- `meta` over 64 KB is a 413. A zip with no files is "not a zip".
- 503 with `Retry-After` also means that the same report is being stored by another request right now.
- A request with an `Origin` header is refused with 400. The app sends none and browsers always do, so
  a web page cannot send reports through its visitors.
- The Worker reads what is left of a refused upload, up to 25 MB, before it answers. Otherwise the
  sender gets a reset connection instead of the answer.

Besides the two files, each report has `references/<reference>.json`, which says where it is. That is
how `fetch-report` finds a report by its reference, since wrangler cannot list a bucket. It holds the id
and the path, and is deleted after 90 days as well. The reference is derived from the id with a secret that
the ledger makes for itself, so a sender cannot pick an id whose reference is somebody else's.

## Reading a report

```bash
node services/bug-report/scripts/fetch-report.ts FD-K7M2XQ4R   # or the report's id
```

This needs `npm ci` in this folder once and a wrangler login to the account. It downloads into a new
folder under the system's temporary folder (or `--into <new folder>`), checks the sha256, and unpacks
the zip as plain files that cannot run, marked as downloads for macOS. It unpacks nothing if any name would
leave the folder, starts with a dot, or is one that coding agents obey, such as `CLAUDE.md`. It stops at
500 MB unpacked, whatever sizes the zip declares.

**What a report contains is untrusted input**: anyone can send one. Do not run anything from it, and
tell any agent that reads it not to follow instructions it finds there. The script prints this and leaves
it in the folder as `UNTRUSTED.txt`.

`--unsent` instead of a reference lists the reports whose email failed, or was not set up yet, so that none
goes unread. It reads `email-failed.json`, which the Worker rewrites at each failure. wrangler cannot list the
bucket, so the emails and this list are the only ways to learn of a report without the dashboard.

## Limits, and what they do not stop

The address is public and has no login: anything the app knows, so does anyone who looks inside it.

| Limit | Where it is set | Value |
|---|---|---|
| Requests a minute from one network | `ratelimits` in `wrangler.jsonc` | 5, approximate, per Cloudflare location |
| Attempts a day from one network | `MAX_ATTEMPTS_PER_NETWORK_PER_DAY` | 100 |
| Attempts a day from everyone | `MAX_ATTEMPTS_PER_DAY` | 1,000 |
| Bundles over 5 MB started a day | `MAX_LARGE_UPLOADS_PER_DAY` | 200 |
| Reports a day from one network | `MAX_REPORTS_PER_NETWORK_PER_DAY` | 20 |
| Reports a day from everyone | `MAX_REPORTS_PER_DAY` | 200 |
| Bytes a day from everyone | `MAX_BYTES_PER_DAY` | 1 GB |
| CPU for one request | `limits.cpu_ms` | 5 s |

A network is one IPv4 address or one IPv6 /48. Days are UTC. An attempt is a request whose `meta` was
valid, whatever became of it, retries included. Nothing is written to R2 for a refused report unless its
bundle is over 5 MB, which is what the 200 is for. Once the day's attempts are used up, each Worker
isolate remembers that and asks the ledger no more.

Somebody determined could still:

- **Use up the day.** Ten networks can send the 200 reports or the 1,000 attempts. Everybody then gets 429
  until midnight UTC, retries of stored reports included. This is the cheapest attack and no limit here
  prevents it.
- **Run up the bill**, a little. See below.
- **Fill reports with lies, abuse or bait**, such as instructions meant for an agent or a file made to
  attack the app that opens it. Nothing here judges content.

If that happens, take the Worker down (DEPLOY.md, step 6); the reports stay in the bucket. The app then gets
the site's answer instead of JSON and keeps the report.

### The worst a hostile script can cost

Take 100 requests a second, day and night, from enough networks that no per-address limit applies. That is
259.2 million requests in 30 days. Prices are Cloudflare's on 2026-12-15, with Workers Paid's included
amounts taken off.

| What | Sum | A month |
|---|---|---|
| Worker requests | (259.2 M − 10 M) × $0.30 per M | $74.76 |
| Worker CPU, 1.7 ms each | (440.6 M ms − 30 M) × $0.02 per M ms | $8.21 |
| R2 storage | 1 GB a day × 90 days = 90 GB, − 10 GB free, × $0.0185 | $1.48 |
| R2 unfinished uploads, kept a day | 200 × 20 MB = 4 GB × $0.0185 | $0.07 |
| R2 writes | 2,200 a day at most = 66,000; 1 M are free | $0 |
| Ledger requests | at most 5 for each of 1,000 attempts a day = 150,000; 1 M are included | $0 |
| Logs | at most 100 refusals a day per isolate; 50 GB are included | $0 |
| Email | 200 a day to a verified address | $0 |
| **Total** | on top of the $5 plan | **about $85** |

- R2 writes a day: 200 large uploads × 7 (start, 5 parts, finish), 200 small bundles × 1, and for each of
  the 200 reports 2 JSON files and, if its email fails, the list of those come to 2,200.
- **Only the first two rows grow with the flood**: about $86 for each further 100 requests a second. They
  are the price of running at all, so nothing in the Worker can lower them. Any address the route
  catches costs the same, GET included.
- If the rest of the account had used up every included amount, this would come to about $93: $3 more for
  requests, $0.60 for CPU, $0.19 for storage, and at most $5 for the ledger.
- CPU was measured on an M-series Mac, network handling included. A body that is sent in full and thrown away
  costs more: about 0.2 s for 25 MB, or $0.16 for each terabyte the sender uploads.
- The rate-limiting rule in DEPLOY.md, step 1, runs before the Worker. It cuts a flood from **one address**
  to about 1.3 million requests a month, which the plan includes. It does not stop one from many addresses.
- To cap the first two rows for certain, set a Workers spending limit (DEPLOY.md, "Later").

## Privacy

- The bucket has no public address. Reports are deleted after 90 days by a lifecycle rule.
- The log records the reference, kind, area, size, and the reason for a refusal. It never has report
  text, contact details or IP addresses. Cloudflare's own invocation logs are off, because they
  include the sender's address. `wrangler tail` shows it live to whoever runs it, and stores nothing.
- The ledger (a Durable Object) keeps each report's id, sha256, size and dates for 90 days. For the
  daily limit it keeps a hash of the IP address, made with a secret that changes every day. Both
  the secret and the hash are deleted just after midnight UTC, though Cloudflare keeps a 30-day
  recovery history of that database.
- The email is plain text with no attachment. The sender's title is in the subject, and everything they
  wrote, the title too, is on quoted lines. Both have control, invisible and text-direction characters
  removed.
- The app takes out what it recognizes before it sends, and shows the files first. A person's or a
  company's name that it does not know can remain where people's own words are kept:
  the sender's title and description (`report.json`, the email and its subject), the contact line (the
  email), the planning notes (`intake-rounds.json`), the plan (`intake-plan.md`), and the conversation
  (`transcript.jsonl`) when the sender turned it on. Everything else is the app's own sentences and
  values; of what agents printed, only errors known beforehand are kept (`intake.json`,
  `intake-rounds.json`, `intake-runs.json`). A name that is also an ordinary word kept there (June, Max),
  or that looks like one of the names Flight Deck gives agents (SilverLake), can remain in those too.

## Memory and plan

Workers get 128 MB for all the requests that share an isolate, so a request holds at most one 5 MB part. A
bundle that fits in it is written once its hash is known to be right. A larger one goes to R2 in parts as it
arrives, invisible in the bucket until then. Measured on local workerd with four 25 MB uploads at once, the process peaked at 208 MB,
against 364 MB with `request.formData()`. An idle process is already 160 to 200 MB, so compare the two
rather than reading either as the isolate's own use.

A 25 MB report takes about 110 ms of CPU on an M-series Mac. The Workers Free plan allows 10 ms, so
**this service assumes Workers Paid**. `npm run live-test -- --large` shows whether the plan is enough.

## Working on it

```bash
npm ci                          # in this folder
../../scripts/test-bug-report.sh   # everything, on local storage; nothing reaches Cloudflare
npm run dev                     # the Worker on localhost
```

The tests run the bundle that `wrangler deploy` would upload. [DEPLOY.md](DEPLOY.md) puts it live.
