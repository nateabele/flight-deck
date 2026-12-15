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
