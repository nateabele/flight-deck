<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\GroupsTable;
use App\Model\Table\LedgersTable;
use Cake\ORM\TableRegistry;

/**
 * Builds the chart of accounts, whole or from one group down: ledgers by name, then groups by
 * name; the main groups in the order they were made.
 */
final class AccountTree
{
    /** Balances to add up. */
    private const int NONE = 0;
    private const int OPENING = 1;
    private const int ALL = 2;

    /** @var array<string, array<string, ?string>> */
    private array $rows = [];

    /** @var array<string, list<array<string, ?string>>> groups by parent, sorted by name */
    private array $children = [];

    /** @var array<string, list<array<string, ?string>>> ledgers by group, sorted by name */
    private array $ledgers = [];

    /** @var array<string, ClosingBalance> */
    private array $closing = [];

    private function __construct(private readonly Money $money, private readonly int $balances, private readonly ?string $start, ?string $end)
    {
        $tables = TableRegistry::getTableLocator();
        foreach ($tables->get(GroupsTable::class)->find()->orderBy(['name']) as $group) {
            $this->rows[$group['id']] = $group;
            $this->children[(string)$group['parent_id']][] = $group;
        }
        $ledgers = $tables->get(LedgersTable::class)->find()->orderBy(['name'])->toArray();
        foreach ($ledgers as $ledger) {
            $this->ledgers[(string)$ledger['group_id']][] = $ledger;
        }
        if ($balances === self::ALL) {
            $this->closing = (new Balances($money))->closingOf($ledgers, $start, $end);
        }
    }

    /**
     * The tree with its balances. With a $start, balances count from nothing at that day.
     *
     * @param int $from the group at the top; 0 for all
     * @param ?bool $gross only the main group's parts that do (true) or do not (false) affect gross profit
     */
    public static function withBalances(Money $money, int $from = 0, ?string $start = null, ?string $end = null, ?bool $gross = null): AccountGroup
    {
        return new self($money, self::ALL, $start, $end)->build($from, $gross);
    }

    /** The same tree standing at the opening balances. */
    public static function withOpeningBalances(Money $money, int $from = 0, ?bool $gross = null): AccountGroup
    {
        return new self($money, self::OPENING, null, null)->build($from, $gross);
    }

    /**
     * Several trees from one reading of the database.
     *
     * @param list<int> $from
     * @param ?bool $gross as for withBalances()
     * @return array<int, AccountGroup> by the group at the top
     */
    public static function several(Money $money, array $from, ?string $start = null, ?string $end = null, bool $onlyOpening = false, ?bool $gross = null): array
    {
        $tree = $onlyOpening ? new self($money, self::OPENING, null, null) : new self($money, self::ALL, $start, $end);

        return array_combine($from, array_map(fn(int $id): AccountGroup => $tree->build($id, $gross), $from));
    }

    /**
     * All groups for a choice list, moved right by their level.
     *
     * @param ?int $without leaves out this group and all below it
     * @return array<string, string> id => text
     */
    public static function groupChoices(int|string|null $without = null): array
    {
        $tree = new self(new Money(), self::NONE, null, null)->build(0, null);
        $choices = [];
        $add = function (AccountGroup $group, int $level) use (&$add, &$choices, $without): void {
            foreach ($group->groups as $child) {
                if ($without === null || $child->id != $without) {
                    $choices[$child->id] = str_repeat("\u{a0}", 5 * $level) . $child->title;
                    $add($child, $level + 1);
                }
            }
        };
        $add($tree, 0);

        return $choices;
    }

    /**
     * All ledgers for a choice list under their groups. Groups have negative numbers: they are
     * shown but cannot be chosen, see closed().
     *
     * @param int $rule an entry type's restriction_bankcash: 4 only bank and cash, 5 all others
     * @return array<string, string> id => text
     */
    public static function ledgerChoices(int $rule = 1, string $first = 'Please select...'): array
    {
        $tree = new self(new Money(), self::NONE, null, null)->build(0, null);
        $choices = [0 => $first];
        $add = function (AccountGroup $group, int $level) use (&$add, &$choices, $rule): void {
            foreach ($group->ledgers as $ledger) {
                $shown = match ($rule) {
                    1, 2, 3 => true,
                    4 => $ledger->isBankOrCash,
                    5 => (int)$ledger->row['type'] === 0,
                    default => false,
                };
                if ($shown) {
                    $choices[$ledger->id] = str_repeat("\u{a0}", 3 * ($level + 1)) . $ledger->title;
                }
            }
            foreach ($group->groups as $child) {
                $choices[-$child->id] = str_repeat("\u{a0}", 3 * ($level + 1)) . $child->title;
                $add($child, $level + 1);
            }
        };
        $add($tree, -1);

        return $choices;
    }

    /** The lines of ledgerChoices() nobody can choose. @param array<int|string, string> $choices @return list<int> */
    public static function closed(array $choices): array
    {
        return array_values(array_filter(array_keys($choices), fn(int|string $id): bool => (int)$id < 0));
    }

    private function build(int $from, ?bool $gross): AccountGroup
    {
        // A group that is gone counts as the top: everything is shown.
        $row = $this->rows[$from] ?? null;
        $group = new AccountGroup($row === null ? null : (int)$row['id'], $row['code'] ?? null, $row['name'] ?? null);
        $key = $row === null ? '' : (string)$row['id'];

        if ($gross !== true) {
            foreach ($this->ledgers[$key] ?? [] as $ledger) {
                $group->include($this->ledger($ledger), $this->money);
            }
        }
        $children = $this->children[$key] ?? [];
        if ($row === null) {
            usort($children, fn(array $a, array $b): int => (int)$a['id'] <=> (int)$b['id']);
        }
        foreach ($children as $child) {
            if ($gross === null || (int)$child['affects_gross'] === (int)$gross) {
                $group->include($this->build((int)$child['id'], null), $this->money);
            }
        }

        return $group;
    }

    /** @param array<string, ?string> $row */
    private function ledger(array $row): AccountLedger
    {
        if ($this->balances === self::NONE) {
            return new AccountLedger($row);
        }
        $opening = $this->start === null ? new Balance((string)$row['op_balance_dc'], (string)$row['op_balance']) : new Balance((string)$row['op_balance_dc'], '0');
        if ($this->balances === self::OPENING) {
            return new AccountLedger($row, $opening, $opening);
        }
        $closing = $this->closing[$row['id']];

        return new AccountLedger($row, $opening, $closing->balance, $closing->debits, $closing->credits);
    }
}
