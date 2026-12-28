<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\EntrytypesTable;
use App\Model\Table\GroupsTable;
use App\Model\Table\LedgersTable;
use App\Model\Table\SettingsTable;
use App\Model\Table\TagsTable;
use Cake\ORM\TableRegistry;

/**
 * Fills new books with what goes on from the open ones: the chart of accounts, the entry types,
 * the tags and the settings. Assets and liabilities open with their closing balances, incomes and
 * expenses with nothing.
 *
 * Old behaviour kept: what was written before something fails stays, and the next attempt is
 * refused because of its tables (bugs-found.json: bad-year-leaves-tables).
 */
final class NextYear
{
    private const int ASSETS = 1;
    private const int LIABILITIES = 2;
    private const int INCOMES = 3;
    private const int EXPENSES = 4;

    public function __construct(private readonly OpenBooks $old, private readonly NewBooks $new)
    {
    }

    /** @return ?string what could not be copied, null when all was */
    public function copyRows(): ?string
    {
        $this->copyAccounts();
        if (!$this->copyAll(EntrytypesTable::class)) {
            return 'entrytypes';
        }

        return $this->copyAll(TagsTable::class) ? null : 'tags';
    }

    /**
     * The old settings with a name and year of their own. All are as somebody sent them; the rules say what is wrong.
     *
     * @return ?string why they were refused
     */
    public function writeSettings(mixed $name, mixed $start, mixed $end, mixed $dateFormat): ?string
    {
        $settings = $this->new->table(SettingsTable::class);
        $settings->add([
            'id' => '1',
            'name' => $name,
            'fy_start' => Dates::toSql($start),
            'fy_end' => Dates::toSql($end),
            'date_format' => $dateFormat,
            'timezone' => 'UTC',
            'manage_inventory' => '0',
            'account_locked' => '0',
        ] + $this->old->settings);

        return array_first($settings->errors);
    }

    /** All groups before all ledgers, each group before what is in it. */
    private function copyAccounts(): void
    {
        $rows = TableRegistry::getTableLocator()->get(GroupsTable::class)->find()->all()->indexBy('id')->toArray();
        $groups = [];
        $ledgers = [];
        $collect = function (AccountGroup $group, bool $goesOn) use (&$collect, &$groups, &$ledgers, $rows): void {
            if (!$group->isTop) {
                $groups[] = $rows[$group->id];
            }
            foreach ($group->ledgers as $ledger) {
                $opening = $goesOn ? $ledger->closing : new Balance('D', '0.00');
                $ledgers[] = ['op_balance' => $opening->amount, 'op_balance_dc' => $opening->dc] + $ledger->row;
            }
            foreach ($group->groups as $child) {
                $collect($child, $goesOn);
            }
        };
        $trees = AccountTree::several($this->old->money, [self::ASSETS, self::LIABILITIES, self::INCOMES, self::EXPENSES]);
        foreach ($trees as $id => $tree) {
            $collect($tree, $id === self::ASSETS || $id === self::LIABILITIES);
        }

        foreach ([GroupsTable::class => $groups, LedgersTable::class => $ledgers] as $class => $rows) {
            $table = $this->new->table($class);
            foreach ($rows as $row) {
                $table->add($row, checked: false);
            }
        }
    }

    /** @param class-string<\App\Model\Table\BooksTable> $class */
    private function copyAll(string $class): bool
    {
        $rows = TableRegistry::getTableLocator()->get($class)->find()->toArray();
        $table = $this->new->table($class);

        return array_all($rows, fn(array $row): bool => $table->add($row) !== null);
    }
}
