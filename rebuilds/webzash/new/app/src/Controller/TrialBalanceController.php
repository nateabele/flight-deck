<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountGroup;
use App\Books\AccountTree;
use App\Books\Money;
use App\Books\Sheet;
use Cake\Http\Response;

/** The trial balance: every group and ledger with what moved on each side. */
final class TrialBalanceController extends AppController
{
    protected const array NEEDS = ['trialbalance' => 'access reports'];
    protected const array FREE_FIELDS = ['startdate', 'enddate', 'ledger_id'];

    public function trialbalance(): ?Response
    {
        $this->title('Trial Balance');
        $books = $this->books;
        $subtitle = sprintf('Trial Balance from %s to %s', $books->dates->fromSql($books->yearStart), $books->dates->fromSql($books->yearEnd));
        $chart = AccountTree::withBalances($books->money);
        $form = $this->reportForm();
        if ($form === 'csv' || $form === 'xls') {
            return $this->download($this->sheet($chart, $subtitle, $books->money->plain()), 'trialbalance', $form);
        }
        $this->set(compact('chart', 'subtitle') + ['printing' => $form === 'print']);
        if ($form === 'print') {
            $this->viewBuilder()->setLayout('print');
        }

        return null;
    }

    private function sheet(AccountGroup $chart, string $subtitle, Money $money): Sheet
    {
        $currency = " ({$this->books->currency})";
        $sheet = new Sheet()->line($subtitle)->line()->row(
            'Account Name', 'Type', "O/P Balance$currency", "Debit Total$currency", "Credit Total$currency", "C/L Balance$currency",
        );
        $add = function (AccountGroup $group, int $level) use (&$add, $sheet, $money): void {
            foreach ([...$group->ledgers, ...$group->groups] as $part) {
                $sheet->row(
                    Sheet::indent($level) . h($part->title),
                    $part instanceof AccountGroup ? 'Group' : 'Ledger',
                    $part->opening->show($money),
                    $money->show('D', $part->debits),
                    $money->show('C', $part->credits),
                    $part->closing->show($money),
                );
                if ($part instanceof AccountGroup) {
                    $add($part, $level + 1);
                }
            }
        };
        $add($chart, 0);

        $total = ['TOTAL', '', '', $money->show('D', $chart->debits), $money->show('C', $chart->credits)];

        // The Excel form has no cell under the last heading, the CSV form has an empty one.
        return $sheet->rowWrittenAs('"' . implode('","', $total) . '",""', ...$total);
    }
}
