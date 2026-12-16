# Bug reports

`POST https://flightdeckapp.dev/bug-report` takes one report from the app. A Cloudflare Worker stores
it in a private R2 bucket and emails the maintainer. The app never sends a report by itself: a person
approves each one in a Flight Deck sheet that lists every file.

## Contract, version 1

Request: `multipart/form-data`, at most 2 MB in all, with two parts, **`meta` first**. Any other order is
a 400.

- `meta`: JSON, at most 64 KB.
  `{"v":1,"id":"<uuid>","kind":"bug|struggle","area":"planning|tasks|tabs|phone|hosts|guided|other",
  "title":"…","description":"…","contact":"…"|null,"appVersion":"…","build":"…","macOS":"…",
  "sha256":"<hex of the zip>","files":[{"name":"…","bytes":123}]}`.
  Title is at most 200 characters, description 5,000, contact 200. `appVersion` and `build` are one word
  of at most 32 letters, digits and `. + _ -`. `macOS` is `26.1` or `Version 26.1 (Build 25B78)`.
- `bundle`: the zip, `application/zip`.

Responses are JSON. **An answer without this JSON means that the report is not known to be stored, whatever its
status**: keep it and try again with the same id. When the Worker cannot run, the website or Cloudflare may answer
instead, and the website says 200 to everything.

| Status | Body | Meaning |
|---|---|---|
| 201 | `{"id":"<uuid>","reference":"FD-K7M2XQ4R","expires":"<ISO date>"}` | stored |
| 200 | the same | this id with this sha256 was already stored; a retry is safe |
| 400 | `{"error":"…"}` | bad meta, parts out of order, not a zip, or the sha256 does not match |
| 409 | `{"error":"…"}` | this id is stored with another sha256, or cannot be used: send a new id |
| 413 | `{"error":"…"}` | the request is over 2 MB, or `meta` over 64 KB |
| 429 | `{"error":"…"}`, `Retry-After` | too many reports |
| 5xx | `{"error":"…"}` | not known to be stored: try again later **with the same id**, which is safe either way |

Stored as `reports/<yyyy>/<mm>/<id>/meta.json` and `bundle.zip`, deleted after 90 days. A failed
email never fails the request.


## How the server reads the contract

Where the contract leaves room, the Worker takes the reading that refuses fewer reports.

- 2 MB is 2 MiB (2,097,152 bytes) for the whole body: the zip, `meta` and the multipart framing. 64 KB is
  65,536 bytes. This is the hard cap; the app trims its reports to 750 KB. Send a `Content-Length`: without one the Worker uses several times the CPU to read the body.
- "Characters" are what a person counts (Swift's `count`), not bytes or UTF-16 units.
- `contact` may be left out; that means `null`. Fields the contract does not name are dropped.
- A file name in `files` is at most 512 characters.
- The `id` may be in capitals, as Swift prints it. It comes back as it was sent and is stored in small
  letters.
- `expires` is a date with no time, such as `2027-03-15`. R2 deletes within about a day of it.
- `meta` over 64 KB is a 413. A zip with no files is "not a zip".
- 503 with `Retry-After` also means that the same report is being stored by another request right now, or that
  16 others are. A 5xx normally leaves nothing behind. The exception is a process killed at the last moment, and
  a retry then gets 200.
- A request with an `Origin` header is refused with 400. The app sends none and browsers always do, so
  a web page cannot send reports through its visitors.
- The Worker reads what is left of a refused upload, up to 2 MB, before it answers. Otherwise the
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
goes unread. A report is marked as not emailed in the same step that claims it, and the mark goes when Cloudflare
accepts the email. If the process is killed in between, an alarm finds the mark about five minutes later and puts
the report on the list, or clears it away if it was not stored whole. A report killed just as its email was
accepted can be listed although the email arrived. The list is `email-failed.json`, rewritten each time it grows. wrangler cannot list the
bucket, so the emails and this list are the only ways to learn of a report without the dashboard.

## Limits, and what they do not stop

The address is public and has no login: anything the app knows, so does anyone who looks inside it.

| Limit | Where it is set | Value |
|---|---|---|
| Requests a minute from one network | `ratelimits` in `wrangler.jsonc` | 5, approximate, per Cloudflare location |
| Attempts a day from one network | `MAX_ATTEMPTS_PER_NETWORK_PER_DAY` | 100 |
| Attempts a day from everyone | `MAX_ATTEMPTS_PER_DAY` | 1,000 |
| Reports a day from one network | `MAX_REPORTS_PER_NETWORK_PER_DAY` | 20 |
| Reports a day from everyone | `MAX_REPORTS_PER_DAY` | 200 |
| Bytes a day from everyone | `MAX_BYTES_PER_DAY` | 1 GB, which 200 reports of 2 MB cannot reach |
| Size of a request | `MAX_BODY_BYTES` in `src/index.ts` | 2 MB |

A network is one IPv4 address or one IPv6 /48. Days are UTC. An attempt is a request whose `meta` was
valid, whatever became of it, retries included. Nothing is written to R2 for a refused report. Once the day's attempts are used up, each Worker
isolate remembers that and asks the ledger no more.

Somebody determined could still:

- **Use up the day.** Ten networks can send the 200 reports or the 1,000 attempts. Everybody then gets 429
  until midnight UTC, retries of stored reports included. This is the cheapest attack and no limit here
  prevents it.
- **Stop every Worker in the Cloudflare account until midnight UTC**, with 100,000 requests in a day. See below.
- **Fill reports with lies, abuse or bait**, such as instructions meant for an agent or a file made to
  attack the app that opens it. Nothing here judges content.

If that happens, take the Worker down (DEPLOY.md, step 6); the reports stay in the bucket. The app then gets
the site's answer instead of JSON and keeps the report.

### The worst a hostile script can do

The service runs on Workers **Free**, so a flood cannot run up a Workers bill. It runs into limits instead, and
those are shared by the whole account. Figures are from Cloudflare's docs on 2026-12-15.

**100,000 Worker requests a day, for all Workers in the account together.** That is 1.2 a second. Every request
to an address the route catches counts, GET and refused ones included, so nothing in this Worker can prevent it.
Past it, **every Worker in the account stops until midnight UTC**, not just this one. On this route one of two
things then happens, as set on the route (DEPLOY.md, step 6):

- *Fail open*: the request goes to the website as if there were no Worker. The website answers any path with its
  front page and 200.
- *Fail closed*: Cloudflare answers with its error page 1027.

Either way the report is not stored and the answer is not the contract's JSON. The rest of flightdeckapp.dev is
not affected, because no Worker serves it. Cloudflare's docs do not say which of the two a new route gets, so set
it: fail closed is better here, because it cannot be mistaken for success.

**The main defence is the zone's rate-limiting rule** (DEPLOY.md, step 1). It runs before the Worker, so what it
blocks is not counted. It lets one address through 10 times in about 20 seconds, or some 43,000 times a day.
Without it, one address sending twice a second stops the account within 14 hours. With it, that takes three
addresses. It does not stop a flood from many.

The other limits are out of reach, because at most 1,000 attempts a day get as far as the ledger:

| What | Most this service can use | Free allowance | Past it |
|---|---|---|---|
| Ledger requests | 2 for each attempt = 2,000 a day, an alarm for each of 200 reports, and one or two for each isolate | 100,000 a day | the ledger fails, so reports get 503, until midnight UTC |
| Ledger time | awake all day: 0.128 GB × 86,400 s = 11,059 GB-s | 13,000 GB-s a day | the same |
| Ledger rows read | 2 × 200 for each attempt = 0.4 million a day | 5 million a day | the same |
| Ledger rows written | under 10,000 a day | 100,000 a day | the same |
| R2 writes | 4 for each of 200 reports = 800 a day, 24,000 a month | 1 million a month | $4.50 a million |
| R2 storage | 200 × 2 MiB a day for 90 days = 37.7 GB | 10 GB | $0.0185 per GB a month |
| Logs | 100 refusals a day for each isolate | 0.5 GB a day | not kept |
| Email | 200 a day | unlimited to a verified address | |

**So the most it can cost is about $0.51 a month**: (37.7 − 10) GB × $0.0185, after 90 days of the largest
reports allowed, every day. R2 has no free-plan stop; it bills what is over. These allowances are the account's,
so whatever else uses them comes off first. `MAX_BYTES_PER_DAY` at 100 MB would make the $0.51 nothing, but then
50 large reports, from three networks, would use up everybody's day.

## Privacy

- The bucket has no public address. Reports are deleted after 90 days by a lifecycle rule.
- The log records the reference, kind, area, size, and the reason for a refusal. It never has report
  text, contact details or IP addresses. Cloudflare's own invocation logs are off, because they
  include the sender's address. `wrangler tail` shows it live to whoever runs it, and stores nothing.
- The ledger (a Durable Object) passes the report on to R2 and the email, and keeps only its id, sha256, size,
  reference and dates, for 90 days. For the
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

## Who does what, and why

The Worker refuses, reads the body, checks `meta`, and asks the ledger whether there is room. Only then does it hand
over the bundle, and **the ledger does the rest**: the hash, the claim, R2 and the email.

That is because of CPU. On Workers Free a request may use 10 ms; a Durable Object may use 30 s:

- [Workers limits, "CPU time"](https://developers.cloudflare.com/workers/platform/limits/#cpu-time): "CPU time per HTTP
  request | 10 ms" on Free. Overruns are tolerated now and then: "Each isolate has some built-in flexibility to allow
  for cases where your Worker infrequently runs over the configured limit. If your Worker starts hitting the limit
  consistently, its execution will be terminated". There is no number for "infrequently". The same page advises to
  "move expensive computation to Durable Objects".
- [Durable Objects limits](https://developers.cloudflare.com/durable-objects/platform/limits/): "CPU per request | 30
  seconds (default)". Other rows of that table give Free and Paid different values; this one does not.

Cloudflare measured this on the live service on 2026-12-15, with `npm run live-test`:

| Zip | First report | Its retry | `ledger.keep` |
|---|---|---|---|
| 0.4 MB, like a real one | 7 ms | 2 ms | 6 ms |
| 1.9 MB, near the hard cap | **17 ms** | 5 ms | 14 ms |

The first column is the one to watch. Reports are rare, so nearly every real one is the first of its process. It grows
by about 7 ms for each MB, so **the app trims its reports to 750 KB**, which should take about 9 ms. 2 MB stays the
hard cap: a report between the two still goes through as long as it is rare.

What this asks of the ledger:

- **Its single thread**: a slow sender never holds it, because it gets only complete bundles. While one report waits
  for R2 or the email, others go on.
- **Memory**: at most 16 reports at once, 32 MB of its 128 MB. More get a 503 and can try again.
- **Its free duration**: a report keeps it awake for a few seconds. Awake all day it would use 11,059 of the 13,000
  GB-s, however many reports share that time.
- **Floods**: a request whose `meta` is not valid never reaches it, and a refused one costs one small call.

The body is read by one native call, not a loop over its chunks, which took 4.5 ms for 2 MB in place of 0.4. Its
parts are views of it, not copies.

## Working on it

```bash
npm ci                          # in this folder
../../scripts/test-bug-report.sh   # everything, on local storage; nothing reaches Cloudflare
npm run dev                     # the Worker on localhost
```

The tests run the bundle that `wrangler deploy` would upload. [DEPLOY.md](DEPLOY.md) puts it live.
