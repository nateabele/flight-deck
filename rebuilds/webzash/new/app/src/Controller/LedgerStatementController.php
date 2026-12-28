<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\Balance;
use App\Books\Sheet;
use App\Listing\Listing;
use App\Model\Table\EntriesTable;
use Cake\Http\Response;

/** The entries of one ledger in the order of their days, with its balance after each. */
final class LedgerStatementController extends LedgerReportController
{
    protected const array NEEDS = ['ledgerstatement' => 'access reports'];
    protected const string PAGE = '/reports/ledgerstatement';
    protected const string NAME = 'Ledger statement';

    public function ledgerstatement(): ?Response
    {
        $this->title('Ledger Statement');
        $answer = $this->chosen();
        if ($answer !== null || $this->ledger === []) {
            return $answer;
        }
        $form = $this->reportForm();
        $before = $this->beforeThisPage();
        $rows = [];
        $balance = $before;
        foreach ($this->listing($this->lines(), ['Entry.date' => 'asc'], $form === null ? null : Listing::ALL)->rows as $entry) {
            $balance = $balance->plus(new Balance((string)$entry['dc'], (string)$entry['amount']), $this->books->money);
            $rows[] = ['entry' => $entry, 'balance' => $balance];
        }

        if ($form === 'csv' || $form === 'xls') {
            return $this->download($this->sheet($before, $rows, $balance), 'ledgerstatement', $form);
        }
        $this->set(compact('before', 'rows') + ['after' => $balance, 'printing' => $form === 'print']);
        if ($form === 'print') {
            $this->viewBuilder()->setLayout('print');
        }

        return null;
    }

    /** What the ledger stood at when this page of the statement begins. */
    private function beforeThisPage(): Balance
    {
        $page = $this->named('page', '1');
        if ((float)$page <= 1) {
            return $this->opening;
        }
        // Old behaviour kept: pages are counted as long as the site says, also when the address
        // asks for another length (bugs-found.json: statement-limit-in-address).
        $length = (int)$this->session()->read('site.row_count');
        $balance = $this->opening;
        $earlier = $this->lines()->orderBy([$this->table(EntriesTable::class)->aliasField('date') => 'asc']);
        // A stored length below zero means no end: every entry counts.
        if ($length > 0) {
            $earlier->limit((int)(((float)$page - 1) * $length));
        }
        foreach ($earlier as $entry) {
            $balance = $balance->plus(new Balance((string)$entry['dc'], (string)$entry['amount']), $this->books->money);
        }

        return $balance;
    }

    /** @param list<array{entry: array<string, ?string>, balance: Balance}> $rows */
    private function sheet(Balance $before, array $rows, Balance $after): Sheet
    {
        $money = $this->books->money->plain();
        $sheet = $this->startSheet("Balance ({$this->books->currency})");
        // These two lines have always had a space after the first comma.
        $balance = fn(string $name, string $amount): Sheet => $sheet->rowWrittenAs("\"\", \"\",\"$name\",\"\",\"\",\"\",\"$amount\"", '', '', $name, '', '', '', $amount);
        $balance('Current opening balance', $before->show($money));
        foreach ($rows as ['entry' => $entry, 'balance' => $stands]) {
            $sheet->row(...$this->cells($entry), ...[$stands->show($money)]);
        }

        return $balance('Current closing balance', $after->show($money));
    }
}
