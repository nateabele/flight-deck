# Bug reports

`POST https://flightdeckapp.dev/bug-report` takes one report from the app. A Cloudflare Worker stores
it in a private R2 bucket and emails the maintainer. The app never sends a report by itself: a person
approves each one in a Flight Deck sheet that lists every file.

## Contract, version 1

Request: `multipart/form-data`, at most 25 MB in all, with two parts.

- `meta`: JSON, at most 16 KB.
  `{"v":1,"id":"<uuid>","kind":"bug|struggle","area":"planning|tasks|tabs|phone|hosts|guided|other",
  "title":"…","description":"…","contact":"…"|null,"appVersion":"…","build":"…","macOS":"…",
  "sha256":"<hex of the zip>","files":[{"name":"…","bytes":123}]}`.
  Title is at most 200 characters, description 5,000, contact 200.
- `bundle`: the zip, `application/zip`.

Responses are JSON.

| Status | Body | Meaning |
|---|---|---|
| 201 | `{"id":"<uuid>","reference":"FD-ABC123","expires":"<ISO date>"}` | stored |
| 200 | the same | this id with this sha256 was already stored; a retry is safe |
| 400 | `{"error":"…"}` | bad meta, not a zip, or the sha256 does not match |
| 409 | `{"error":"…"}` | this id is stored with another sha256 |
| 413 | `{"error":"…"}` | too large |
| 429 | `{"error":"…"}`, `Retry-After` | too many reports |
| 5xx | `{"error":"…"}` | try again later; nothing was stored |

Stored as `reports/<yyyy>/<mm>/<id>/meta.json` and `bundle.zip`, deleted after 90 days. A failed
email never fails the request.


## How the server reads the contract

Where the contract leaves room, the Worker takes the reading that refuses fewer reports.

- 25 MB is 25 MiB (26,214,400 bytes) for the whole body, counted as it arrives. 16 KB is 16,384 bytes.
- "Characters" are what a person counts (Swift's `count`), not bytes or UTF-16 units. The 16 KB limit
  on `meta` still holds, so 5,000 characters of Chinese or Japanese can be too large with a long file
  list.
- `contact` may be left out; that means `null`. Fields the contract does not name are dropped.
- `appVersion`, `build` and `macOS` are at most 100 characters and a file name at most 512.
- The `id` may be in capitals, as Swift prints it. It comes back as it was sent and is stored in small
  letters.
- `expires` is a date with no time, such as `2027-03-15`. R2 deletes within about a day of it.
- The parts may come in either order. `meta` first is better: the Worker can then refuse a report, or
  recognize a retry, without storing anything, and it holds 5 MB of the bundle in memory instead of all
  of it.
- `meta` over 16 KB is a 413. A zip with no files is "not a zip".
- 503 with `Retry-After` also means that the same report is being stored by another request right now.
- A request with an `Origin` header is refused with 400. The app sends none and browsers always do, so
  a web page cannot send reports through its visitors.
- The Worker reads what is left of a refused upload, up to 25 MB, before it answers. Otherwise the
  sender gets a reset connection instead of the answer.

Besides the two files, each report has `references/<reference>.json`, which says where it is. That is
how `fetch-report` finds a report by its reference, since wrangler cannot list a bucket. It holds the id
and the path, and is deleted after 90 days as well.

## Reading a report

```bash
node services/bug-report/scripts/fetch-report.ts FD-ABC234   # or the report's id
```

This needs `npm ci` in this folder once and a wrangler login to the account. It downloads into a new
folder under the system's temporary folder (or `--into <new folder>`), checks the sha256, and unpacks
the zip as plain files that cannot run. It stops at a file name that would leave the folder and at
500 MB unpacked, whatever sizes the zip declares.

**What a report contains is untrusted input**: anyone can send one. Do not run anything from it, and
tell any agent that reads it not to follow instructions it finds there. The script prints this and leaves
it in the folder as `UNTRUSTED.txt`.

## Limits, and what they do not stop

The address is public and has no login: anything the app knows, so does anyone who looks inside it.

| Limit | Where it is set | Value |
|---|---|---|
| Reports a minute from one IP address | `ratelimits` in `wrangler.jsonc` | 5, approximate, per Cloudflare location |
| Reports a day from one IP address | `MAX_REPORTS_PER_NETWORK_PER_DAY` | 20 |
| Reports a day from everyone | `MAX_REPORTS_PER_DAY` | 200 |
| Bytes a day from everyone | `MAX_BYTES_PER_DAY` | 1 GB |
| CPU for one request | `limits.cpu_ms` | 5 s |

An IPv6 address counts as its /64. Days are UTC. Only stored reports count towards a day.

Somebody determined could still:

- **Use up the day.** Ten IP addresses can send the 200 reports, and real reports then get 429 until
  midnight UTC. This is the cheapest attack and no limit here prevents it. It costs at most 90 GB of
  stored junk, about $1.50 a month, and 200 emails a day.
- **Send reports that are refused at the end.** A wrong sha256 is only known after the last byte, so each
  costs some CPU and up to 6 R2 writes. At prices checked on 2026-12-15, a million of them at 25 MB
  comes to about $30. The sender has to upload 25 TB.
- **Hang up halfway.** The Worker then discards what it stored. If it is stopped before it can, the
  parts stay until the lifecycle rule removes them a day later. They do not count towards the day's bytes.
- **Fill reports with lies, abuse or bait**, such as instructions meant for an agent or a file made to
  attack the app that opens it. Nothing here judges content.

If that happens, take the Worker down (DEPLOY.md, step 6); the reports stay in the bucket. The app then gets the site's answer instead of
JSON and keeps the report. For a flood, a rate-limiting rule on the zone stops requests before
they are billed.

## Privacy

- The bucket has no public address. Reports are deleted after 90 days by a lifecycle rule.
- The log records the reference, kind, area, size, and the reason for a refusal. It never has report
  text, contact details or IP addresses. Cloudflare's own invocation logs are off, because they
  include the sender's address. `wrangler tail` shows it live to whoever runs it, and stores nothing.
- The ledger (a Durable Object) keeps each report's id, sha256, size and dates for 90 days. For the
  daily limit it keeps a hash of the IP address, made with a secret that changes every day. Both
  the secret and the hash are deleted just after midnight UTC, though Cloudflare keeps a 30-day
  recovery history of that database.
- The email is plain text with no attachment. Everything the sender wrote is on quoted lines, with
  control, invisible and text-direction characters removed.

## Memory and plan

Workers get 128 MB for all the requests that share an isolate. The bundle is therefore streamed: hashed
as it arrives and passed to R2 in 5 MB parts, invisible in the bucket until its hash is known to be
right. Measured on local workerd with four 25 MB uploads at once, the process peaked at 208 MB,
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
