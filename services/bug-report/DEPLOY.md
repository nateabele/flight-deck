# Putting the bug-report Worker live

Run the steps in order, from this folder. Steps 1 and 2 need the person who owns the Cloudflare account,
once. Everything after them runs without questions.

Costs are for a few reports a day, at Cloudflare's prices on 2026-12-15.

```bash
cd services/bug-report
npm ci                                        # if this Mac installs through a package gate, use the gate
export CI=1                                   # wrangler takes defaults instead of asking
export FD_REPORT_TO='<who gets the emails>'   # never commit either address: this repo is public
export FD_REPORT_FROM='<any name>@flightdeckapp.dev'   # needs no mailbox
```

## What the account looked like on 2026-12-15

Checked without changing anything, with `npm run preflight`, `dig` and wrangler's list commands:

- **R2 is not turned on**, and there is no verified email address. Those are steps 1 and 2.
- `flightdeckapp.dev` is active in the account. It has no Worker routes, and the names of the bucket and
  the Worker are free.
- **The DNS records in step 5 clash with nothing.** The domain has no MX, SPF, DKIM or DMARC record, and
  nothing at `cf-bounce`.
- The zone is on the Free plan, which allows one rate-limiting rule. Whether it already has one could not be
  read with this login.
- The site answers every path with its front page, `/bug-report` included, so no page is hidden.
- Whether the account is on Workers Paid could not be read with this login.

## 1. Turn on R2, check the plan, add the rate-limiting rule (a person, in the dashboard)

- **R2:** dash.cloudflare.com → R2 object storage → turn it on. It asks for a payment method.
  Free up to 10 GB stored.
- **Plan:** Workers & Pages → Plans → **Workers Paid**, $5 a month for the whole account if it is not
  on already. Hashing a large report takes about ten times the CPU the Free plan allows.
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

  It stops a flood from one address before the Worker runs, so before it is billed. The app sends one
  request for each report, so a whole office behind one address stays far below it. If the zone's one
  rule is already in use, leave that rule alone: the Worker's own limits hold without this one.

  Check, after step 6: `for i in $(seq 15); do curl -s -o /dev/null -w '%{http_code} ' https://flightdeckapp.dev/bug-report; done`
  ends in 429s. Cloudflare's counts lag a little, so run it twice before deciding that it does not work.

Undo: cancel or delete each in the same place.

## 2. Verify the recipient (a person, in their inbox)

```bash
npx wrangler email routing addresses create "$FD_REPORT_TO"
```

Cloudflare emails that address a link, and **someone has to click it**. Cloudflare insists on this only on
the Free plan. It is a step here on both because email to a verified address is free and outside every
sending quota. Cost: none.

- Check: `npx wrangler email routing addresses list` shows it as verified.
- Undo: `npx wrangler email routing addresses delete <id from that list> --force`

## 3. Check that nothing is in the way

```bash
npm run preflight
```

Only reads. It lists everything the next steps create and ends with `PREFLIGHT PASS`, or with `STOP`, the
reasons, and exit code 1 if a bucket, Worker, route or DNS record is already there. **Do not go on after
a STOP.** After step 4 it stops by design, because the bucket then exists.

## 4. The bucket and its 90 days

```bash
npx wrangler r2 bucket create flight-deck-bug-reports --update-config=false
npx wrangler r2 bucket lifecycle set flight-deck-bug-reports --file lifecycle.json --force
```

Creates a private bucket and one rule: delete everything after 90 days, and unfinished uploads after 1.
Cost: none up to 10 GB, then $0.0185 per GB a month. The daily limits allow 90 GB at worst, about $1.50.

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
untouched: the Worker hands back any other path the wildcard catches, such as `/bug-reports`. Cost: none
beyond the plan.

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

`--large` sends 20 MB. Run it too: the small one can pass on a plan whose CPU limit breaks real reports.

"Accepted" means that Cloudflare took the email, not that it arrived. **Look for two emails titled
`SYNTHETIC LIVE TEST`**, in spam as well. Each test also leaves one line in the ledger, with no report text,
which counts towards that day's limits and is gone after 90 days.

## Later

- New version: `../../scripts/test-bug-report.sh`, then `npx wrangler deploy`, then step 8.
- Reports nobody was emailed about: `npm run fetch-report -- --unsent`.
- Logs: the dashboard, under the Worker's Logs, or `npx wrangler tail`.
- Spending: the Worker's own limits bound everything but Worker requests and CPU. At 100 hostile requests a
  second, day and night, those two come to 249.2 M × $0.30 + 410.6 M ms × $0.02 = about $83 a month, and
  the whole bill to about $85 plus the plan (the sums are in README.md). To cap that, set a Workers spending
  limit: Billing → Spend Management. It covers exactly requests and CPU, and takes a while to act. At the
  limit it stops **every** Worker in the account, not just this one.
