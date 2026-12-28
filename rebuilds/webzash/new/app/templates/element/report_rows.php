<?php
/**
 * The accounts below a group with what they stand at, two cells a row: groups first, then ledgers.
 * One that stands on the other side than it should is marked.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\Money $money
 * @var \App\Books\AccountGroup $group
 * @var string $side 'D' or 'C', where these accounts should stand
 * @var int $level
 * @var bool $printing without links
 */

use App\Books\AccountGroup;

foreach ([...$group->groups, ...$group->ledgers] as $part):
    $isGroup = $part instanceof AccountGroup;
    $isWrong = $part->closing->dc !== $side && !$money->isZero($part->closing->amount);
    // The main groups are shown by the report itself. One turns up here only when another is gone.
    if (!$isGroup || !$part->isMain):
        $class = trim(($isGroup ? 'group' : '') . ($isWrong ? ' wrong-side' : '')); ?>
<tr<?= $class === '' ? '' : " class=\"$class\"" ?>>
    <td><?= $this->Page->indent($level) ?><?= $isGroup || $printing ? h($part->title) : $this->Html->link($part->title, "/reports/ledgerstatement/ledgerid:$part->id") ?></td>
    <td class="number"><?= h($part->closing->show($money)) ?></td>
</tr>
<?php
    endif;
    if ($isGroup) {
        echo $this->element('report_rows', ['group' => $part, 'side' => $side, 'level' => $level + 1]);
    }
endforeach;
