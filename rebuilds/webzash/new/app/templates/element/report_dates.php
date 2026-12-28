<?php
/**
 * The form over a report that chooses its days; see App\Books\ReportPeriod.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\ReportPeriod $period
 * @var string $form name of the form, such as 'Balancesheet'
 * @var string $page the report's address
 * @var string $opening what the choice of the opening balances is called
 * @var ?string $openingHint
 */
$start = $form . 'Startdate';
$end = $form . 'Enddate';
$this->Html->script('dates', ['block' => true, 'defer' => true]);
?>
<details class="options"<?= $period->chosen ? ' open' : '' ?>>
    <summary>Options</summary>
    <?= $this->Fields->open($form) ?>
    <?= $this->Fields->input('opening', [
        'type' => 'checkbox', 'label' => $opening, 'hint' => $openingHint ?? null, 'attributes' => ['data-disables' => "$start $end"],
    ]) ?>
    <?= $this->Fields->input('startdate', [
        'label' => 'Start date',
        'hint' => 'Note : Leave start date as empty if you want statement from the start of the financial year.',
        'attributes' => $books->dates->picker($books->yearStart, $books->yearEnd, before: $end),
    ]) ?>
    <?= $this->Fields->input('enddate', [
        'label' => 'End date',
        'hint' => 'Note : Leave end date as empty if you want statement till the end of the financial year.',
        'attributes' => $books->dates->picker($books->yearStart, $books->yearEnd, after: $start),
    ]) ?>
    <?= $this->Fields->buttons('Submit', ['Clear' => $page]) ?>
    <?= $this->Fields->close() ?>
</details>
