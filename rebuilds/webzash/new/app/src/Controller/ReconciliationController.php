<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\Balance;
use App\Books\Balances;
use App\Books\Dates;
use App\Books\OpenBooks;
use App\Model\Table\EntryitemsTable;
use App\Model\Table\LedgersTable;
use Cake\Http\Response;
use Cake\ORM\Query\SelectQuery;

/** Notes for the entries of a ledger on which day the bank had them. */
final class ReconciliationController extends LedgerReportController
{
    protected const array NEEDS = ['reconciliation' => 'access reports'];
    protected const string PAGE = '/reports/reconciliation';
    protected const string NAME = 'Reconciliation report';

    public function reconciliation(): ?Response
    {
        $this->title('Ledger Reconciliation');
        $answer = $this->chosen();
        if ($answer !== null || $this->ledger === []) {
            return $answer;
        }
        $showsAll = !empty($this->named('showall'));
        if ($showsAll && $this->period->chosen) {
            $this->fill('Report', ['showall' => '1'] + (array)$this->sent('Report'));
        }
        $list = $this->listing($showsAll ? $this->lines() : $this->pending(), ['Entry.date' => 'desc'], $this->perPage());

        $form = $this->reportForm();
        if ($form === 'csv' || $form === 'xls') {
            $sheet = $this->startSheet('Reconciliation Date');
            foreach ($list->rows as $entry) {
                $sheet->row(...$this->cells($entry), ...[$this->reconciledOn($entry)]);
            }

            return $this->download($sheet, 'reconciliation', $form);
        }
        $this->set(['printing' => $form === 'print', 'reconciledOn' => $this->reconciledOn(...)]);
        if ($form === 'print') {
            $this->viewBuilder()->setLayout('print');
        }

        return null;
    }

    /** Only the ledgers marked for it; any other can still be named in the address. */
    protected function ledgerChoices(): array
    {
        $choices = [0 => 'Please select...'];
        foreach ($this->table(LedgersTable::class)->find()->where(['reconciliation' => '1'])->orderBy(['name']) as $ledger) {
            $choices[$ledger['id']] = OpenBooks::codeAndName($ledger['code'], $ledger['name']);
        }

        return $choices;
    }

    /** The page has two forms, told apart by a hidden field. */
    protected function takeForm(): ?Response
    {
        $form = (array)$this->sent('Report');
        if (!empty($form['submitledger'])) {
            return $this->toReport($form, ['showall' => $form['showall'] ?? null]);
        }
        if (empty($this->sent('ReportRec.submitrec'))) {
            return $this->go(self::PAGE);
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::PAGE);
        }
        $this->reconcile(array_filter($this->sent('ReportRec'), is_array(...)));
        // The form then shows what is stored.
        $this->fill('ReportRec', []);

        return null;
    }

    /** @param array<array<string, mixed>> $lines */
    private function reconcile(array $lines): void
    {
        $items = $this->table(EntryitemsTable::class);
        foreach ($lines as $line) {
            if (empty($line['id'])) {
                continue;
            }
            $day = empty($line['recdate']) ? null : Dates::toSql($line['recdate']);
            if ($day === false) {
                $this->say('Invalid reconciliation date.', 'danger');
            } elseif ($items->has($line['id'])) {
                $items->put($line['id'], 'reconciliation_date', $day);
            }
        }
    }

    protected function heading(): string
    {
        return parent::heading() ?: self::NAME . " for {$this->ledger['name']} from " . $this->wholeYear();
    }

    protected function readBalances(): void
    {
        parent::readBalances();
        $pending = new Balances($this->books->money)->pending($this->ledger['id'], $this->period->start(), $this->period->end());
        $days = $this->period->days($this->books) ?? $this->wholeYear();
        $this->balances += [
            "Debit Reconciliation pending from $days" => new Balance('D', $pending['D']),
            "Credit Reconciliation pending from $days" => new Balance('C', $pending['C']),
        ];
    }

    private function pending(): SelectQuery
    {
        return $this->lines()->where(['Line.reconciliation_date IS' => null]);
    }

    /** @param array<string, ?string> $entry */
    private function reconciledOn(array $entry): string
    {
        return $entry['reconciliation_date'] === null ? '' : $this->books->dates->fromSql($entry['reconciliation_date']);
    }
}
