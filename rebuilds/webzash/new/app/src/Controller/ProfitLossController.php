<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountGroup;
use App\Books\AccountLedger;
use App\Books\Money;
use App\Books\ProfitAndLoss;
use App\Books\ProfitAndLossPart;
use App\Books\ReportPeriod;
use App\Books\Sheet;
use Cake\Http\Response;

/** The trading and profit and loss statement. */
final class ProfitLossController extends AppController
{
    protected const array NEEDS = ['profitloss' => 'access reports'];
    protected const array FREE_FIELDS = ['startdate', 'enddate', 'ledger_id'];

    public function profitloss(): ?Response
    {
        $this->title('Trading and Profit & Loss Statement');
        if ($this->getRequest()->is('post')) {
            return $this->go(ReportPeriod::address('/reports/profitloss', (array)$this->sent('Profitloss')));
        }
        $period = ReportPeriod::fromAddress($this->getRequest()->getParam('named'));
        $this->fill('Profitloss', $period->fields() + (array)$this->sent('Profitloss'));
        $report = ProfitAndLoss::of($period, $this->books->money);
        $subtitle = $this->subtitle($period);

        $form = $this->reportForm();
        if ($form === 'csv' || $form === 'xls') {
            $sheet = $this->sheet($report, $subtitle, $this->books->money->plain());

            return $this->download($form === 'xls' ? $sheet->line() : $sheet, 'profitloss', $form);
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
        if ($period->onlyOpening) {
            return 'Opening Trading and Profit & Loss Statement as on ' . $dates->fromSql($this->books->yearStart);
        }
        $year = $dates->fromSql($this->books->yearStart) . ' to ' . $dates->fromSql($this->books->yearEnd);
        $days = $period->chosen ? $period->days($this->books) : $year;

        return $days === null ? '' : "Trading and Profit & Loss Statement from $days";
    }

    private function sheet(ProfitAndLoss $report, string $subtitle, Money $money): Sheet
    {
        $sheet = (new Sheet("\n"))->line($subtitle);
        foreach ([$report->grossExpenses, $report->grossIncomes, $report->netExpenses, $report->netIncomes] as $part) {
            $this->part($sheet->line(), $part, $money);
        }

        return $sheet;
    }

    private function part(Sheet $sheet, ProfitAndLossPart $part, Money $money): void
    {
        $sheet->row($part->title, "({$part->sideName()}) Amount");
        $add = function (AccountGroup $group, int $level) use (&$add, $sheet, $money): void {
            foreach ([...$group->groups, ...$group->ledgers] as $account) {
                if ($account instanceof AccountLedger || !$account->isMain) {
                    $sheet->row(Sheet::indent($level) . h($account->title), $account->closing->show($money));
                }
                if ($account instanceof AccountGroup) {
                    $add($account, $level + 1);
                }
            }
        };
        $add($part->accounts, 0);
        $sheet->line()->row($part->totalTitle, $money->show($part->side, $part->total));
        foreach (array_filter($part->results, is_string(...)) as $name => $amount) {
            $sheet->row($name, $money->show('', $amount));
        }
        $sheet->row('Total', $money->show($part->side, $part->sum));
    }
}
