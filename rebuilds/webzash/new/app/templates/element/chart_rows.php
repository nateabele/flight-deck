<?php
/**
 * What is below one group of the chart of accounts: its ledgers, then its groups.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\Money $money
 * @var \App\Books\AccountGroup $group
 * @var int $level
 */

foreach ($group->ledgers as $ledger): ?>
<tr>
    <td><?= $this->Page->indent($level) ?><a href="/reports/ledgerstatement/ledgerid:<?= h($ledger->id) ?>"><?= h($ledger->title) ?></a></td>
    <td>Ledger</td>
    <td class="number"><?= h($ledger->opening->show($money)) ?></td>
    <td class="number"><?= h($ledger->closing->show($money)) ?></td>
    <td class="row-actions">
        <a href="/ledgers/edit/<?= h($ledger->id) ?>">Edit</a>
        <?= $this->Fields->postButton('Delete', "/ledgers/delete/$ledger->id", 'Are you sure you want to delete the ledger ?') ?>

    </td>
</tr>
<?php endforeach;

foreach ($group->groups as $child): ?>
<tr class="group<?= $child->isMain ? ' top' : '' ?>">
    <td><?= $this->Page->indent($level) ?><?= h($child->title) ?></td>
    <td>Group</td>
    <td class="number"><?= h($child->opening->show($money)) ?></td>
    <td class="number"><?= h($child->closing->show($money)) ?></td>
    <td class="row-actions">
<?php if (!$child->isMain): ?>
        <a href="/groups/edit/<?= $child->id ?>">Edit</a>
        <?= $this->Fields->postButton('Delete', "/groups/delete/$child->id", 'Are you sure you want to delete the group ?') ?>

<?php endif ?>
    </td>
</tr>
<?php
    echo $this->element('chart_rows', ['group' => $child, 'level' => $level + 1]);
endforeach;
