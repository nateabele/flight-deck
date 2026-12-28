# Working on webzash-next

This program replaces Webzash 3.0. For the same request it gives the same answer: status, redirect,
title, words in order, links, table cells, form fields, files, stored rows, mails. The old program
decides what is right. Markup, styles and scripts are ours and should be better than the old ones.

## Your area

`/home/user/rebuild/areas.json` lists the areas with the files each one owns, the old files to read
and the pages that must match. Work in your own checkout and on your own bench:

```bash
git -C /home/user/rebuild/webzash-next worktree add -b settings /home/user/rebuild/settings
cd /home/user/rebuild/settings
BENCH=1 ./gate.sh settings        # starts bench 1 with this checkout, then runs the gate
```

Files are mounted, so an edit is live on the next request. Only add files that your area owns. A shared
file (below) may be changed when it is wrong or lacks something every area needs: keep the change
small, in a commit of its own, and run `./gate.sh --all`. Never change it for one page only.

## Where things are

| What | Where |
|---|---|
| Address to controller | `config/pages.php`; addresses keep their old form, `/entries/edit/payment/12`, `/reports/ledgerentries/ledgerid:3/page:2` |
| One area | `src/Controller/<Area>Controller.php`, `templates/<Area>/<page>.php`, its logic in `src/Books/` (or a class of its own) |
| Request checks, messages, redirects | `src/Controller/AppController.php` |
| Signing out a session that turns up in another browser | `src/Http/SameBrowserMiddleware.php` |
| Who may do what | `src/Access/Roles.php`, named per page in the controller's `NEEDS` |
| Tables, rules and their messages | `src/Model/Table/*Table.php` |
| Money, dates, the chart of accounts, balances, spreadsheets | `src/Books/` |
| Lists in pages | `src/Listing/Listing.php`, `templates/element/pages.php` |
| Forms | `src/View/Helper/FieldsHelper.php`, choices in `src/View/Choices.php` |
| Messages, tags, sort links | `src/View/Helper/PageHelper.php` |
| Mails | `src/Mail/Post.php`, `templates/email/{html,text}/` |
| Style and script | `webroot/css/webzash.css`, `webroot/js/webzash.js`; for one area a file of its own, loaded from its template with `$this->Html->script('entry-form', ['block' => true, 'defer' => true])` or `$this->Html->css('entries', ['block' => true])` |

A calendar for a date field: load `webroot/js/dates.js` and give the field `'attributes' => $dates->picker($first, $last, after: 'IdOfTheStart')`;
`data-date-from="IdOfAChoice"` is for forms where the way dates are written is chosen too. A checkbox that switches fields off:
`'attributes' => ['data-disables' => 'IdOne IdTwo']`.
A long choice list gets a field to search in: load `webroot/js/find-in-list.js` and give the choice `'class' => 'find-in-list'`.

Read these first, they show every part in use: `TagsController` (list, add, edit, delete),
`TrialBalanceController` (report, spreadsheets, print), `RegistrationController::forgot` (mail),
`AccountsController` (chart of accounts), `LoginController`.

## A controller

```php
final class TagsController extends AppController
{
    protected const string HOME = '/tags/index';                       // where refusals lead
    protected const array CLOSED_WHEN_LOCKED = ['add', 'delete'];      // refused when the books are locked
    protected const array NEEDS = ['index' => 'view tag'];             // SIGNED_IN, ADMINISTRATOR or a deed
}
```

A page without an entry in `NEEDS` or `OPEN` is refused. Other constants: `USES_BOOKS`, `LAYOUT`,
`FREE_FIELDS` (fields that scripts add), `UNCHECKED` (forms without a token check). In an action:

- `$this->title()`, `$this->actions(['Add Tag' => '/tags/add'])`
- `$this->sent('Tag')` is what the form sent, `$this->wasSent()` whether it was sent; `$this->named('ledgerid')`
- `$this->fill('Tag', $row)` puts values in the form
- `$this->say($text, 'danger')` stays on the page; `$this->refuse($text, $to)` and `$this->done($text, $to)` go elsewhere
- `$this->together(fn() => ...)` is one transaction, undone when the work gives `false`
- `$this->logEvent('Added Tag : ' . $title)` writes the log when logging is on; keep it at the same place in the order
- `$this->listing($query, ['Tag.title' => 'asc'])` gives one page as `$list`; `Listing::ALL` for downloads and printing
- `$this->reportForm()`, `$this->download($sheet, 'trialbalance', $form)`, `$this->entryLines()`, `$this->mail(...)`
- a report over a choice of days: `App\Books\ReportPeriod` with the element `report_dates` (see `BalanceSheetController`)
- `$this->books` has the settings, `->money`, `->dates`, `->locked`, `->entryNumber()`

Rows are arrays of strings, as the database gives them. `$table->add($data)`, `->change($id, $data)`,
`->put()`, `->remove()`; after a refusal the messages are in `->errors` and the form shows them.

## Things that must be the same although nobody sees them

- the order of writes, because it decides the new ids and the order of the log;
- hidden and disabled fields, `maxlength`, and choices in their order;
- "Are you sure" questions: give the text to `postButton()`, or put it in `data-confirm`;
- header cells of a list outside any `tr` in the old page stay outside (`<thead><th>`), those inside a `tr` stay inside.

## Style

PHP 8.5, `declare(strict_types=1)`, plain English names, short methods. A comment says why. Escape with
`h()` in templates. No inline scripts or styles, no library, no build step. Amount columns have the class
`number`. Every field has a label. Do not carry over old code: write what the page needs.

## Looking at both

```bash
BENCH=1 bin/look mary 1 /reports/trialbalance/downloadcsv:true         # the difference
BENCH=1 bin/look mary 1 /settings/account --old                        # what the old one answers
docker logs --tail 20 wz1new-app-1                                     # what went wrong in the new one
```

People in the seed data (password `demo1234`): admin, mary (manager), alan (accountant), dora (data entry),
gus (guest), newbie, waiting, gone. Books: 1 usual, 2 with three decimals, 3 locked, 4 broken.
`bin/look` puts the bench back to the seed data first.

The full run, with every difference:

```bash
cd /home/user/flight-deck
python3 factory/judge/judge.py run --app rebuilds/webzash --sessions rebuilds/webzash/sessions/open --benches 1 --show 5
```

Write sessions for what the open ones leave out (wrong input, every role, locked books, empty lists)
in `rebuilds/webzash/sessions/dev/<area>.json`. The gate runs all of `dev`, so keep each under 80 requests.
There are more sessions than the open ones, held by somebody else; do not look for them. Read the old
code for every branch and try each one.

## The gate

`./gate.sh` before every commit: syntax of the changed files, unit tests, then old against new. With words
after it, it also runs the open sessions that mention them; `--all` runs everything. It fails when a
page in `matched.txt` is the first to differ in a session. What differs after another page already did is
counted but does not fail it, so read the total too. When your pages match, run
`./gate.sh <words> --reached` and commit `matched.txt`; conflicts there are solved by keeping both sides.

Money and dates are tested against recorded answers of the old functions; `bin/record-old` records again.

## Mistakes of the old program

Many are known already: read `/home/user/flight-deck/rebuilds/webzash/bugs-found.json` before you build your area.
Keep the old behaviour. At the place write `// Old behaviour kept: <what> (bugs-found.json: <id>).` and add
the mistake with `bin/old-bug` (how is written at the top of it). They are shown to the owner,
who decides what to correct. A mistake that opens the program to an attacker is kept too, with
severity `high`, unless the answers stay the same without it; then leave it out and record it all the same.

## Commits

One behaviour a commit, in lower case, what it does now: `ledger statement counts from the chosen day`.
The body has the evidence: which sessions, how many requests, how many differences.
