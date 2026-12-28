<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\Dates $dates
 * @var list<array<string, ?string>> $bankAndCash
 * @var array<string, \App\Books\ClosingBalance> $standings
 * @var array<string, \App\Books\Balance> $summary
 * @var list<array<string, ?string>> $events
 */
?>
<div class="panels">
    <div>
        <section class="panel">
            <h2>Account details</h2>
            <table>
                <tr>
                    <td>Name</td>
                    <td><?= h($books->name) ?><br><?= nl2br(h($books->settings['address'])) ?></td>
                </tr>
                <tr><td>Email</td><td><?= h($books->settings['email']) ?></td></tr>
                <tr><td>Role</td><td><?= h($this->getRequest()->getSession()->read('books.role')) ?></td></tr>
                <tr><td>Currency</td><td><?= h($books->currency) ?></td></tr>
                <tr>
                    <td>Financial Year</td>
                    <td><?= h($dates->fromSql($books->yearStart)) ?> to <?= h($dates->fromSql($books->yearEnd)) ?></td>
                </tr>
                <tr>
                    <td>Status</td>
                    <td<?= $books->locked ? ' class="wrong-value"' : '' ?>><?= $books->locked ? 'Locked' : 'Unlocked' ?></td>
                </tr>
            </table>
        </section>
        <section class="panel">
            <h2>Bank &amp; cash summary</h2>
            <table>
<?php foreach ($bankAndCash as $ledger): ?>
                <tr>
                    <td><?= h($this->Page->codeAndName($ledger['code'], $ledger['name'])) ?></td>
                    <td class="number"><?= h($standings[$ledger['id']]->balance->show($money)) ?></td>
                </tr>
<?php endforeach ?>
            </table>
        </section>
        <section class="panel">
            <h2>Account summary</h2>
            <table>
<?php foreach ($summary as $name => $balance): ?>
                <tr><td><?= h($name) ?></td><td class="number"><?= h($balance->show($money)) ?></td></tr>
<?php endforeach ?>
            </table>
        </section>
    </div>
    <section class="panel">
        <h2>Recent activity</h2>
<?php if ($events === []): ?>
        <p>Nothing here.</p>
<?php else: ?>
        <table>
<?php foreach ($events as $event): ?>
            <tr>
                <?php // Old behaviour kept: the day is always empty here (bugs-found.json: dashboard-log-dates). ?>
                <td><?= h($dates->fromSql($event['date'])) ?></td>
                <td><?= h($event['message']) ?></td>
            </tr>
<?php endforeach ?>
        </table>
        <p class="more"><a href="/logs/index">more</a></p>
<?php endif ?>
    </section>
</div>
