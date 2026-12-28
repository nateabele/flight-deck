<?php
/**
 * One line of an entry's form.
 *
 * @var \App\View\AppView $this
 * @var int|string $row its number in the form
 * @var array{dc?: string, ledger_id?: string, dr_amount?: string, cr_amount?: string} $line
 * @var array<string, string> $sides
 * @var array<int, string> $ledgers
 * @var list<int> $closed the groups among the ledgers
 * @var ?bool $isNew asked for by the script, which opens the amounts once a ledger is chosen
 */
$path = "Entryitem.$row";
$amount = fn(string $name, string $label, string $side): string => $this->Fields->input("$path.$name", [
    'type' => 'text',
    'label' => false,
    'default' => $line[$name] ?? null,
    'disabled' => $isNew ?? false,
    'class' => 'number',
    'attributes' => ['data-amount' => $side, 'aria-label' => $label, 'inputmode' => 'decimal', 'autocomplete' => 'off'],
]);
?>
    <tr class="entry-item">
        <td><?= $this->Fields->input("$path.dc", [
            'options' => $sides,
            'default' => $line['dc'] ?? null,
            'label' => false,
            'attributes' => ['data-side' => true, 'aria-label' => 'Side'],
        ]) ?></td>
        <td><?= $this->Fields->input("$path.ledger_id", [
            'options' => $ledgers,
            'default' => $line['ledger_id'] ?? null,
            'disabled' => $closed,
            'label' => false,
            'class' => 'find-in-list',
            'attributes' => ['data-ledger' => true, 'aria-label' => 'Ledger'],
        ]) ?></td>
        <td><?= $amount('dr_amount', 'Dr Amount', 'D') ?></td>
        <td><?= $amount('cr_amount', 'Cr Amount', 'C') ?></td>
        <td class="row-actions"><span class="act" role="button" tabindex="0" data-add-line>Add</span> <span class="act danger" role="button" tabindex="0" data-remove-line>Delete</span></td>
        <td class="number" data-balance></td>
    </tr>
