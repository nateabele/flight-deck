# Putting the bug-report Worker live

Run the steps in order, from this folder. Steps 1 and 2 need the person who owns the Cloudflare account,
once, and so does one setting at the end of step 6. Every command runs without questions.

The service runs on **Workers Free**. Costs are for a few reports a day, at Cloudflare's prices on 2026-12-15.

```bash
cd services/bug-report
npm ci                                        # if this Mac installs through a package gate, use the gate
export CI=1                                   # wrangler takes defaults instead of asking
export FD_REPORT_TO='<who gets the emails>'   # never commit either address: this repo is public
export FD_REPORT_FROM='<any name>@flightdeckapp.dev'   # needs no mailbox
```

## What the account looked like on 2026-12-15

Checked without changing anything, with `npm run preflight`, after steps 1 to 5:

- The bucket is there, private, with exactly the rule of step 4. The email records are there and are exactly those
  of step 5. They clashed with nothing: the domain had no mail records before.
- The Worker's name is free and the zone has no Worker routes, so go on from step 6.
- Three other Workers in the account share its 100,000 requests a day.
- The site answers every path with its front page, `/bug-report` included, so no page is hidden.
- The zone is on the Free plan, which allows one rate-limiting rule. Whether it has one could not be read with this
  login, so **check that the rule of step 1 is there**.

What the Worker uses, against Cloudflare's docs for the Free plan:

| Part | On Free |
|---|---|
| Durable Object with SQLite storage | allowed; it is the only kind that is |
| Rate-limit binding | the docs name no plan for it, and no price; the deploy will tell |
| `send_email` | allowed, to verified addresses only |
| Route on an existing site | allowed |
| `limits.cpu_ms` | **refused** (100328), and removed |

## 1. Turn on R2, add the rate-limiting rule (a person, in the dashboard)

- **R2:** dash.cloudflare.com → R2 object storage → turn it on. It asks for a payment method.
  Free up to 10 GB stored.
- **Rate-limiting rule:** flightdeckapp.dev → Security → Security rules → Create rule → Rate limiting rules.
  wrangler has no command for this, and Cloudflare refuses this login's token for it, so a person has to do it.
  Free.

  | Field | Value |
  |---|---|
  | Rule name | `bug-report flood` |
  | When incoming requests match (Edit expression) | `starts_with(http.request.uri.path, "/bug-report")` |
  | With the same characteristics | IP |
  | When rate exceeds | 10 requests per 10 seconds |
  | Then take action | Block, for 10 seconds |

  **This is the main defence, so do not go live without it.** The Free plan gives the whole account 100,000 Worker
  requests a day, and past that every Worker in it stops until midnight UTC. Nothing inside the Worker can prevent
  that, because a request it refuses has already been counted. This rule runs first, and what it blocks is not
  counted. Without it one address sending twice a second is enough; with it, that takes three addresses. The app
  sends one request for each report, so a whole office behind one address stays far below it. If the zone's one
  rule is already in use, widen that rule to cover this path too.

  Check, after step 6: `for i in $(seq 15); do curl -s -o /dev/null -w '%{http_code} ' https://flightdeckapp.dev/bug-report; done`
  ends in 429s. Cloudflare's counts lag a little, so run it twice before deciding that it does not work.

Undo: cancel or delete each in the same place.

## 2. Verify the recipient (a person, in their inbox)

```bash
npx wrangler email routing addresses create "$FD_REPORT_TO"
```

Cloudflare emails that address a link, and **someone has to click it**. On the Free plan, email can go only to
verified addresses. It is free and outside every sending quota. Cost: none.

- Check: `npx wrangler email routing addresses list` shows it as verified.
- Undo: `npx wrangler email routing addresses delete <id from that list> --force`

## 3. Check that nothing is in the way

```bash
npm run preflight
```

Only reads. It lists everything the next steps create and ends with `PREFLIGHT PASS` and the step to go on from, or
with `STOP`, the reasons, and exit code 1. **Do not go on after a STOP.** The bucket and the email records may be
there already if they are exactly what steps 4 and 5 make; anything different is a STOP. So is a Worker or a
route of ours, which means that step 6 is done: go to step 7.

## 4. The bucket and its 90 days

```bash
npx wrangler r2 bucket create flight-deck-bug-reports --update-config=false
npx wrangler r2 bucket lifecycle set flight-deck-bug-reports --file lifecycle.json --force
```

Creates a private bucket and one rule: delete everything after 90 days, and unfinished uploads after 1.
Cost: none up to 10 GB, then $0.0185 per GB a month. The daily limits allow 37.7 GB at worst, about $0.51.

- Check: `npx wrangler r2 bucket lifecycle list flight-deck-bug-reports` shows `delete-reports`, and
  `npx wrangler r2 bucket dev-url get flight-deck-bug-reports` says public access is off.
- Undo: `npx wrangler r2 bucket delete flight-deck-bug-reports`. It must be empty; the dashboard can empty
  it. **This deletes every report.**

## 5. Sending email from the domain

```bash
npx wrangler email sending enable flightdeckapp.dev
```

Cloudflare adds these DNS records to flightdeckapp.dev:

| Type | Name | Value |
|---|---|---|
| MX ×3 | `cf-bounce` | `route1`, `route2` and `route3.mx.cloudflare.net` |
| TXT | `cf-bounce` | `v=spf1 include:_spf.mx.cloudflare.net ~all` |
| TXT | `cf-bounce._domainkey` | the DKIM key |
| TXT | `_dmarc` | `v=DMARC1; p=reject;` |

The last one covers the whole domain: mail that claims to be from flightdeckapp.dev and is not signed for it
gets rejected. Nothing sends such mail today. If another service ever does, set up its DKIM first. Cost: none.

- Check: `npx wrangler email sending list flightdeckapp.dev`, and
  `dig +short TXT cf-bounce.flightdeckapp.dev`. It can take 15 minutes.
- Undo: `npx wrangler email sending disable flightdeckapp.dev --force` (without `--force` and with `CI` set, it
  does nothing). That leaves `_dmarc`; delete it under DNS →
  Records.

## 6. The Worker and its route

```bash
npx wrangler deploy
```

Creates the Worker `flight-deck-bug-report`, its ledger (a Durable Object), its rate limit, and the route
`flightdeckapp.dev/bug-report*`. **This is the moment the address becomes public.** The rest of the site is
untouched: the Worker hands back any other path the wildcard catches, such as `/bug-reports`. Cost: none.

If Cloudflare refuses the deploy with 100328, something has set `limits.cpu_ms` again; the Free plan does not
allow it.

Then, **once, a person** sets what this route does when the account's 100,000 requests are used up: Workers & Pages →
`flight-deck-bug-report` → Settings → Domains & Routes → the route → **Fail closed**. wrangler has no setting for it,
and the docs do not say what a new route gets. With *fail open* the website would answer reports with its front
page and 200.

- Check: `curl https://flightdeckapp.dev/bug-report` says what the address is for, and
  `curl -s https://flightdeckapp.dev/ | head -5` is still the site.
- Undo: `npx wrangler delete --force`. It removes the route, the ledger and the secrets. The bucket and its
  reports stay. `npx wrangler rollback --yes` goes back one version instead.

## 7. The addresses

```bash
printf %s "$FD_REPORT_TO" | npx wrangler secret put MAIL_TO
printf %s "$FD_REPORT_FROM" | npx wrangler secret put MAIL_FROM
```

Until both are set, reports are stored and the log says `email-not-configured`. Cost: none.

- Check: `npx wrangler secret list` names both. It cannot show their values.
- Undo: `npx wrangler secret delete MAIL_TO`, and the same for `MAIL_FROM`.

## 8. The live test

```bash
npm run live-test
npm run live-test -- --large
```

Each sends one made-up report and checks the 201, the 200 for a retry, that the site still answers, both
objects in R2 through `fetch-report`, and that Cloudflare accepted the email. Then it deletes what it
stored and ends with `LIVE TEST PASS`. If anything could not be deleted, it fails and names the object.

Both print the CPU time that Cloudflare measured for each request and each ledger call. The first sends 400 KB, like a
real report, and fails if a request took more than the Free plan's 10 ms; it took 7 on 2026-12-15. `--large` sends
1.9 MB, near the hard cap of 2 MB, and took 17. That only prints a warning, because the app trims its reports to
750 KB and Cloudflare tolerates rare overruns. Ledger calls have 30 s; storing took them 6 and 14 ms.

"Accepted" means that Cloudflare took the email, not that it arrived. **Look for two emails titled
`SYNTHETIC LIVE TEST`**, in spam as well. Each test also leaves one line in the ledger, with no report text,
which counts towards that day's limits and is gone after 90 days.

## Later

- New version: `../../scripts/test-bug-report.sh`, then `npx wrangler deploy`, then step 8.
- Reports nobody was emailed about: `npm run fetch-report -- --unsent`. Look now and then: an email that fails
  cannot announce itself.
- Logs: the dashboard, under the Worker's Logs, or `npx wrangler tail`.
- Limits: if every Worker in the account stops at once and Cloudflare shows error 1027, the day's 100,000 requests
  are used up. They come back at midnight UTC. Workers & Pages shows which Worker took them. If it was this one,
  undo step 6 until the flood is over. README.md has the sums.
