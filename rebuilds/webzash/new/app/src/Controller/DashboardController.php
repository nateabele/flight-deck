<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountTree;
use App\Books\Balances;
use App\Books\BookKeeper;
use App\Model\Table\EntriesTable;
use App\Model\Table\EntryitemsTable;
use App\Model\Table\GroupsTable;
use App\Model\Table\LedgersTable;
use App\Model\Table\LogsTable;
use App\Model\Table\TagsTable;
use Cake\Http\Response;
use Throwable;

/** The first page of the open books: how they stand, and what happened lately. */
final class DashboardController extends AppController
{
    protected const array NEEDS = ['index' => self::SIGNED_IN];

    private const array TABLES = [
        'Groups' => GroupsTable::class, 'Ledgers' => LedgersTable::class, 'Entries' => EntriesTable::class,
        'Entryitems' => EntryitemsTable::class, 'Tags' => TagsTable::class, 'Logs' => LogsTable::class,
    ];

    public function index(): ?Response
    {
        $this->title('Account Dashboard');
        foreach (self::TABLES as $name => $class) {
            try {
                $this->table($class)->find()->first();
            } catch (Throwable) {
                new BookKeeper($this->session())->close();

                return $this->refuse("$name table is missing. Please check whether this is a valid account database.", '/wzusers/account');
            }
        }

        $money = $this->books->money;
        $bankAndCash = $this->table(LedgersTable::class)->find()->where(['type' => '1'])->orderBy(['name'])->toArray();
        [1 => $assets, 2 => $liabilities, 3 => $income, 4 => $expense] = AccountTree::several($money, [1, 2, 3, 4]);
        $this->set([
            'bankAndCash' => $bankAndCash,
            'standings' => new Balances($money)->closingOf($bankAndCash),
            'summary' => [
                'Assets' => $assets->closing,
                'Liabilities and Owners Equity' => $liabilities->closing,
                'Income' => $income->closing,
                'Expense' => $expense->closing,
            ],
            'events' => $this->table(LogsTable::class)->find()->orderBy(['date' => 'DESC'])->limit(17)->toArray(),
        ]);

        return null;
    }
}
