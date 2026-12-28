<?php
/**
 * The form that chooses a ledger and the days of a report on it; see App\Controller\LedgerReportController.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\ReportPeriod $period
 * @var array<int, string> $ledgers
 * @var string $page the report's address
 * @var ?bool $reconciles for the page with a second form, which also offers all entries
 */

use App\Books\AccountTree;

$this->Html->script(['dates', 'find-in-list'], ['block' => true, 'defer' => true]);
$picker = fn(string ...$other): array => $books->dates->picker($books->yearStart, $books->yearEnd, ...$other);
?>
<?= $this->Fields->open('Report') ?>
<?= $this->Fields->input('ledger_id', [
    'label' => 'Ledger account', 'options' => $ledgers, 'disabled' => AccountTree::closed($ledgers), 'class' => 'find-in-list',
]) ?>
<details class="options"<?= $period->chosen ? ' open' : '' ?>>
    <summary>Options</summary>
    <?= empty($reconciles) ? '' : $this->Fields->input('showall', ['type' => 'checkbox', 'label' => 'Show all entries']) ?>

    <div class="side-by-side">
        <?= $this->Fields->input('startdate', ['label' => 'Start date', 'attributes' => $picker(before: 'ReportEnddate')]) ?>
        <?= $this->Fields->input('enddate', ['label' => 'End date', 'attributes' => $picker(after: 'ReportStartdate')]) ?>
    </div>
</details>
<?= empty($reconciles) ? '' : $this->Fields->hidden('submitledger', '1') ?>
<?= $this->Fields->buttons('Submit', ['Clear' => $page]) ?>
<?= $this->Fields->close() ?>
