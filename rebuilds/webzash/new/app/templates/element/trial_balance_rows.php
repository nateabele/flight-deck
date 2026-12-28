<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\Money $money
 * @var \App\Books\AccountGroup $group
 * @var int $level
 * @var bool $printing
 */

use App\Books\AccountGroup;

foreach ([...$group->ledgers, ...$group->groups] as $part):
    $isGroup = $part instanceof AccountGroup; ?>
<tr<?= $isGroup ? ' class="group' . ($part->isMain ? ' top' : '') . '"' : '' ?>>
    <td><?= $this->Page->indent($level) ?><?= $isGroup || $printing ? h($part->title) : $this->Html->link($part->title, "/reports/ledgerstatement/ledgerid:$part->id") ?></td>
    <td><?= $isGroup ? 'Group' : 'Ledger' ?></td>
    <td class="number"><?= h($part->opening->show($money)) ?></td>
    <td class="number"><?= h($money->show('D', $part->debits)) ?></td>
    <td class="number"><?= h($money->show('C', $part->credits)) ?></td>
    <td class="number"><?= h($part->closing->show($money)) ?></td>
</tr>
<?php
    if ($isGroup) {
        echo $this->element('trial_balance_rows', ['group' => $part, 'level' => $level + 1]);
    }
endforeach;
