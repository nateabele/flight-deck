<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Listing\Listing $list
 * @var \App\Books\Dates $dates
 */
?>
<table class="wide">
    <tr>
        <th><?= $this->Page->sort($list, 'date', 'Date') ?></th>
        <th><?= $this->Page->sort($list, 'host_ip', 'Host IP') ?></th>
        <th><?= $this->Page->sort($list, 'user', 'Username') ?></th>
        <th><?= $this->Page->sort($list, 'url', 'URL') ?></th>
        <th><?= $this->Page->sort($list, 'message', 'Message') ?></th>
    </tr>
<?php foreach ($list->rows as $event): ?>
    <tr>
        <td><?= h($dates->fromSqlWithTime($event['date'])) ?></td>
        <td><?= h($event['host_ip']) ?></td>
        <td><?= h($event['user']) ?></td>
        <td><?= h($event['url']) ?></td>
        <td><?= h($event['message']) ?></td>
    </tr>
<?php endforeach ?>
</table>
<?= $this->element('pages') ?>
