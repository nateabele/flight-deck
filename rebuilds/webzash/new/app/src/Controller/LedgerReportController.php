<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountTree;
use App\Books\Balance;
use App\Books\Balances;
use App\Books\OpenBooks;
use App\Books\ReportPeriod;
use App\Books\Sheet;
use App\Http\Address;
use App\Listing\Listing;
use App\Model\Table\EntriesTable;
use App\Model\Table\EntryitemsTable;
use App\Model\Table\LedgersTable;
use App\Model\Table\TagsTable;
use Cake\Http\Response;
use Cake\ORM\Query\SelectQuery;

/**
 * What the reports on one ledger share: it is chosen, with the days, in a form that leads to an
 * address such as /reports/ledgerstatement/ledgerid:3/options:1/startdate:05-Apr-2025/enddate:
 */
abstract class LedgerReportController extends AppController
{
    protected const array FREE_FIELDS = ['startdate', 'enddate', 'ledger_id'];

    /** The report's address, and what its heading starts with. */
    protected const string PAGE = '';
    protected const string NAME = '';

    /** @var array<string, ?string> the chosen ledger's row */
    protected array $ledger = [];
    protected ReportPeriod $period;
    protected Balance $opening;

    /** The heading as people read it; h() for the files. */
    protected string $subtitle = '';

    /** The ledgers whose lines count: this one. Only an address written by hand names more. @var list<string> */
    protected array $ledgerIds = [];

    /** Opening and closing balance: what they are called => the balance. @var array<string, Balance> */
    protected array $balances = [];

    /**
     * Reads the form or the address. Nothing is chosen when $this->ledger stays empty.
     *
     * @return ?Response where to go instead of showing the page
     */
    protected function chosen(): ?Response
    {
        $named = $this->getRequest()->getParam('named');
        // These reports know no choice of opening balances only.
        $this->period = ReportPeriod::fromAddress(array_diff_key($named, ['opening' => true]));
        $this->set(['ledgers' => $this->ledgerChoices(), 'period' => $this->period, 'page' => static::PAGE, 'ledger' => null]);

        if ($this->getRequest()->is('post')) {
            $answer = $this->takeForm();
            if ($answer !== null) {
                return $answer;
            }
        }
        $id = $named['ledgerid'] ?? null;
        if (empty($id)) {
            return null;
        }
        $ledger = $this->table(LedgersTable::class)->row($id);
        if ($ledger === null) {
            return $this->refuse('Ledger not found.', static::PAGE);
        }
        $this->ledger = $ledger;
        $this->ledgerIds = is_array($id) ? array_values(array_map(strval(...), array_filter($id, is_scalar(...)))) : [$ledger['id']];
        $this->fill('Report', ['ledger_id' => $id] + $this->period->fields() + (array)$this->sent('Report'));
        $this->readBalances();
        $this->set([
            'ledger' => $ledger,
            'subtitle' => $this->subtitle = $this->heading(),
            'balances' => $this->balances,
            'tags' => $this->table(TagsTable::class)->byId(),
            'lines' => $this->entryLines(),
        ]);

        return null;
    }

    /** @return array<int|string, string> */
    protected function ledgerChoices(): array
    {
        return AccountTree::ledgerChoices();
    }

    /** What a sent form leads to; null when the page is shown after all. */
    protected function takeForm(): ?Response
    {
        return $this->toReport((array)$this->sent('Report'));
    }

    /**
     * @param array<string, mixed> $form
     * @param array<string, mixed> $more other options for the address
     */
    protected function toReport(array $form, array $more = []): Response
    {
        if (empty($form['ledger_id'])) {
            return $this->refuse('Invalid ledger.', static::PAGE);
        }
        $start = $form['startdate'] ?? null;
        $end = $form['enddate'] ?? null;

        return $this->go(Address::to(static::PAGE, ['ledgerid' => $form['ledger_id']]
            + (array_filter([$start, $end, ...$more]) === [] ? [] : ['options' => 1, ...$more, 'startdate' => $start, 'enddate' => $end])));
    }

    protected function heading(): string
    {
        if ($this->period->chosen) {
            // Old behaviour kept: with days chosen the code is left out (bugs-found.json: ledger-code-left-out).
            $days = $this->period->days($this->books);

            return $days === null ? '' : static::NAME . " for {$this->ledger['name']} from $days";
        }

        return static::NAME . ' for ' . OpenBooks::codeAndName($this->ledger['code'], $this->ledger['name'])
            . ' from ' . $this->wholeYear();
    }

    protected function wholeYear(): string
    {
        return $this->books->dates->fromSql($this->books->yearStart) . ' to ' . $this->books->dates->fromSql($this->books->yearEnd);
    }

    protected function readBalances(): void
    {
        $balances = new Balances($this->books->money);
        [$first, $last] = explode(' to ', $this->period->days($this->books) ?? $this->wholeYear());
        $this->opening = $balances->opening($this->ledgerIds, $this->period->start());
        $this->balances = [
            "Opening balance as on $first" => $this->opening,
            "Closing balance as on $last" => $balances->closing($this->ledgerIds, null, $this->period->end())->balance,
        ];
    }

    /** The ledger's lines in the chosen days, each with its entry. */
    protected function lines(): SelectQuery
    {
        $entries = $this->table(EntriesTable::class);
        $entry = $entries->aliasField(...);
        $query = $entries->find()
            ->select(['id', 'tag_id', 'entrytype_id', 'number', 'date', 'dr_total', 'cr_total', 'narration'])
            ->select(['line_id' => 'Line.id', 'amount' => 'Line.amount', 'dc' => 'Line.dc', 'reconciliation_date' => 'Line.reconciliation_date'])
            ->innerJoin(['Line' => $this->table(EntryitemsTable::class)->getTable()], ["{$entry('id')} = Line.entry_id"])
            ->where(['Line.ledger_id IN' => $this->ledgerIds]);
        if ($this->period->start() !== null) {
            $query->where([$entry('date') . ' >=' => $this->period->start()]);
        }
        if ($this->period->end() !== null) {
            $query->where([$entry('date') . ' <=' => $this->period->end()]);
        }

        return $query;
    }

    /**
     * Rows on a page; null for as many as the site says.
     *
     * Old behaviour kept: the CSV file has only the first page, because the word looked for is
     * "download" (bugs-found.json: csv-first-page-only).
     */
    protected function perPage(): ?int
    {
        $named = $this->getRequest()->getParam('named');

        return isset($named['download']) || isset($named['downloadxls']) || isset($named['print']) ? Listing::ALL : null;
    }

    /** The heading, the balances and the names of the columns. */
    protected function startSheet(string ...$moreColumns): Sheet
    {
        $sheet = new Sheet("\n")->line(h($this->subtitle))->line();
        foreach ($this->balances as $name => $balance) {
            $sheet->row($name, $balance->show($this->books->money->plain()));
        }
        $currency = " ({$this->books->currency})";

        return $sheet->line()->row(
            'Date', 'Number', 'Ledger', 'Type', "Debit Amount$currency", "Credit Amount$currency",
            ...$moreColumns,
        );
    }

    /** One line of the ledger for the files. @param array<string, ?string> $entry @return list<string> */
    protected function cells(array $entry): array
    {
        $books = $this->books;
        $amount = $books->money->plain()->show($entry['dc'], $entry['amount']);

        return [
            $books->dates->fromSql($entry['date']),
            h($books->entryNumber($entry['number'], $entry['entrytype_id'])),
            // Old behaviour kept: the names are escaped twice (bugs-found.json: report-names-escaped-twice).
            h($this->entryLines()->text($entry['id'])),
            h($books->entryTypes[$entry['entrytype_id']]['name'] ?? ''),
            ...match ($entry['dc']) {
                'D' => [$amount, ''],
                'C' => ['', $amount],
                default => ['ERROR', 'ERROR'],
            },
        ];
    }
}
