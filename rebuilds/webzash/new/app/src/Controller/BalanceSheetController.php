<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountGroup;
use App\Books\AccountLedger;
use App\Books\BalanceSheet;
use App\Books\Money;
use App\Books\ReportPeriod;
use App\Books\Sheet;
use Cake\Http\Response;

/** The balance sheet: what the books own and what they owe on one day. */
final class BalanceSheetController extends AppController
{
    protected const array NEEDS = ['balancesheet' => 'access reports'];
    protected const array FREE_FIELDS = ['startdate', 'enddate', 'ledger_id'];

    public function balancesheet(): ?Response
    {
        $this->title('Balance Sheet');
        if ($this->getRequest()->is('post')) {
            return $this->go(ReportPeriod::address('/reports/balancesheet', (array)$this->sent('Balancesheet')));
        }
        $period = ReportPeriod::fromAddress($this->getRequest()->getParam('named'));
        $this->fill('Balancesheet', $period->fields() + (array)$this->sent('Balancesheet'));
        $report = BalanceSheet::of($period, $this->books->money);
        $subtitle = $this->subtitle($period);

        $form = $this->reportForm();
        if ($form === 'csv' || $form === 'xls') {
            return $this->download($this->sheet($report, $subtitle, $this->books->money->plain()), 'balancesheet', $form);
        }
        $this->set(compact('period', 'report', 'subtitle') + ['printing' => $form === 'print']);
        if ($form === 'print') {
            $this->viewBuilder()->setLayout('print');
        }

        return null;
    }

    private function subtitle(ReportPeriod $period): string
    {
        $dates = $this->books->dates;
        if (!$period->chosen) {
            return 'Closing Balance Sheet as on ' . $dates->fromSql($this->books->yearEnd);
        }
        if ($period->onlyOpening) {
            return 'Opening Balance Sheet as on ' . $dates->fromSql($this->books->yearStart);
        }
        $days = $period->days($this->books);

        return $days === null ? '' : "Balance Sheet from $days";
    }

    private function sheet(BalanceSheet $report, string $subtitle, Money $money): Sheet
    {
        $sheet = new Sheet("\n");
        if (!$money->isZero($report->openingDifference->amount)) {
            $sheet->row('There is a difference in opening balance of ' . $report->openingDifference->show($money));
        }
        if ($money->compare($report->credits, $report->debits) !== 0) {
            $sheet->row('There is a difference in Total Liabilities and Total Assets of ' . $money->show('X', $money->subtract($report->credits, $report->debits)));
        }
        $sheet->line($subtitle)->line();

        $this->side($sheet, 'Assets (Dr)', $report->assets, $money);
        $sheet->row('Total Assets', $money->show('D', $report->assetsTotal));
        if ($money->compare($report->profit, 0) < 0) {
            $sheet->row('Profit & Loss Account (Net Loss)', $money->show('D', $money->negate($report->profit)));
        }
        $this->openingDifference($sheet, $report, 'D', $money);
        $sheet->row('Total', $money->show('D', $report->debits))->line();

        $this->side($sheet, 'Liabilities and Owners Equity (Cr)', $report->liabilities, $money);
        $sheet->row('Total Liability and Owners Equity', $money->show('C', $report->liabilitiesTotal));
        if ($money->compare($report->profit, 0) >= 0) {
            $amount = $money->show('C', $report->profit);
            // Only this line of the Excel file has its & escaped; the loss above does not.
            $sheet->rowWrittenAs("\"Profit & Loss Account (Net Profit)\",\"$amount\"", 'Profit &amp; Loss Account (Net Profit)', $amount);
        }
        $this->openingDifference($sheet, $report, 'C', $money);

        return $sheet->row('Total', $money->show('C', $report->credits))->line();
    }

    private function side(Sheet $sheet, string $title, AccountGroup $accounts, Money $money): void
    {
        $sheet->row($title, "Amount ({$this->books->currency})");
        $add = function (AccountGroup $group, int $level) use (&$add, $sheet, $money): void {
            foreach ([...$group->groups, ...$group->ledgers] as $part) {
                if ($part instanceof AccountLedger || !$part->isMain) {
                    $sheet->rowInLine(Sheet::indent($level) . h($part->title), $part->closing->show($money));
                }
                if ($part instanceof AccountGroup) {
                    $add($part, $level + 1);
                }
            }
        };
        $add($accounts, 0);
        $sheet->line();
    }

    private function openingDifference(Sheet $sheet, BalanceSheet $report, string $side, Money $money): void
    {
        $difference = $report->openingDifference;
        if ($difference->dc === $side && !$money->isZero($difference->amount)) {
            $sheet->row('Diff in O/P Balance', $difference->show($money));
        }
    }
}
