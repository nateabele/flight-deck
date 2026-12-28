<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\EntryitemsTable;
use App\Model\Table\LedgersTable;
use Cake\Http\Exception\InternalErrorException;
use Cake\ORM\TableRegistry;

/**
 * Works out what ledgers stand at. Dates are Y-m-d; null means no limit. Where a ledger's id is
 * asked for, several stand for the first of them with what moved in all.
 */
final class Balances
{
    private readonly LedgersTable $ledgers;
    private readonly EntryitemsTable $items;

    public function __construct(private readonly Money $money)
    {
        $tables = TableRegistry::getTableLocator();
        $this->ledgers = $tables->get(LedgersTable::class);
        $this->items = $tables->get(EntryitemsTable::class);
    }

    /** What a ledger stood at when $start began. */
    public function opening(mixed $ledgerId, ?string $start = null): Balance
    {
        $ledger = $this->ledger($ledgerId, 'opening');
        $opening = self::openingOf($ledger);
        if ($start === null) {
            return $opening;
        }
        $moved = $this->movedIn((array)$ledgerId, ['Entries.date <' => $start]);

        return $this->settle($opening, $moved);
    }

    /**
     * What a ledger stands at when $end is over. With a $start, only what moved since then counts.
     */
    public function closing(mixed $ledgerId, ?string $start = null, ?string $end = null): ClosingBalance
    {
        $ledger = $this->ledger($ledgerId, 'closing');

        return $this->close($ledger, $this->movedIn((array)$ledgerId, self::between($start, $end)), $start);
    }

    /**
     * closing() for many ledgers with one question to the database.
     *
     * @param iterable<array<string, ?string>> $ledgers rows
     * @return array<string, ClosingBalance> by ledger id
     */
    public function closingOf(iterable $ledgers, ?string $start = null, ?string $end = null): array
    {
        $moved = $this->moved(self::between($start, $end));
        $all = [];
        foreach ($ledgers as $ledger) {
            $all[$ledger['id']] = $this->close($ledger, $moved[$ledger['id']] ?? null, $start);
        }

        return $all;
    }

    /**
     * What is not yet reconciled with the bank.
     *
     * @return array{D: string, C: string}
     */
    public function pending(mixed $ledgerId, ?string $start = null, ?string $end = null): array
    {
        if (empty($ledgerId)) {
            throw new InternalErrorException('Ledger not specified. Failed to calculate closing balance.');
        }

        return $this->movedIn((array)$ledgerId, ['Entryitems.reconciliation_date IS' => null] + self::between($start, $end));
    }

    /** What the opening balances are out by; it should be zero. The side is the one that is missing. */
    public function openingDifference(): Balance
    {
        $sum = '0';
        foreach ($this->ledgers->find()->select(['op_balance', 'op_balance_dc']) as $ledger) {
            $sum = $ledger['op_balance_dc'] === 'D'
                ? $this->money->add($sum, $ledger['op_balance'])
                : $this->money->subtract($sum, $ledger['op_balance']);
        }

        return $this->money->compare($sum, 0) >= 0 ? new Balance('C', $sum) : new Balance('D', $this->money->negate($sum));
    }

    /** @param array<string, ?string> $ledger */
    public static function openingOf(array $ledger): Balance
    {
        return new Balance((string)$ledger['op_balance_dc'], empty($ledger['op_balance']) ? '0' : $ledger['op_balance']);
    }

    /** @param ?array{D: string, C: string} $moved */
    private function close(array $ledger, ?array $moved, ?string $start): ClosingBalance
    {
        $moved ??= ['D' => '0', 'C' => '0'];
        $opening = $start === null ? self::openingOf($ledger) : new Balance((string)$ledger['op_balance_dc'], '0');

        return new ClosingBalance($this->settle($opening, $moved), $moved['D'], $moved['C']);
    }

    /** @param array{D: string, C: string} $moved */
    private function settle(Balance $opening, array $moved): Balance
    {
        $debits = $opening->dc === 'D' ? $this->money->add($opening->amount, $moved['D']) : $moved['D'];
        $credits = $opening->dc === 'D' ? $moved['C'] : $this->money->add($opening->amount, $moved['C']);

        return match ($this->money->compare($debits, $credits)) {
            1 => new Balance('D', $this->money->subtract($debits, $credits)),
            0 => new Balance($opening->dc, '0'),
            default => new Balance('C', $this->money->subtract($credits, $debits)),
        };
    }

    /**
     * @param list<mixed> $ledgerIds
     * @param array<string, mixed> $conditions
     * @return array{D: string, C: string}
     */
    private function movedIn(array $ledgerIds, array $conditions): array
    {
        $all = ['D' => '0', 'C' => '0'];
        foreach ($this->moved(['Entryitems.ledger_id IN' => array_map(strval(...), $ledgerIds)] + $conditions) as $moved) {
            $all = ['D' => $this->money->add($all['D'], $moved['D']), 'C' => $this->money->add($all['C'], $moved['C'])];
        }

        return $all;
    }

    /**
     * @param array<string, mixed> $conditions
     * @return array<string, array{D: string, C: string}> by ledger id
     */
    private function moved(array $conditions): array
    {
        $query = $this->items->find();
        $query->select(['ledger' => 'Entryitems.ledger_id', 'dc' => 'Entryitems.dc', 'total' => $query->func()->sum('Entryitems.amount')])
            ->leftJoin(['Entries' => TableRegistry::getTableLocator()->get(\App\Model\Table\EntriesTable::class)->getTable()], 'Entries.id = Entryitems.entry_id')
            ->where($conditions)
            ->groupBy(['Entryitems.ledger_id', 'Entryitems.dc'])
            ->disableAutoFields();
        $query->getSelectTypeMap()->addDefaults(['total' => 'string', 'ledger' => 'string', 'dc' => 'string']);
        $moved = [];
        foreach ($query as $row) {
            $moved[$row['ledger']] ??= ['D' => '0', 'C' => '0'];
            $moved[$row['ledger']][$row['dc']] = empty($row['total']) ? '0' : (string)$row['total'];
        }

        return $moved;
    }

    /** @return array<string, string> */
    private static function between(?string $start, ?string $end): array
    {
        return ($start === null ? [] : ['Entries.date >=' => $start]) + ($end === null ? [] : ['Entries.date <=' => $end]);
    }

    /** @return array<string, ?string> */
    private function ledger(mixed $id, string $what): array
    {
        if (empty($id)) {
            throw new InternalErrorException("Ledger not specified. Failed to calculate $what balance.");
        }

        return $this->ledgers->row($id) ?? throw new InternalErrorException("Ledger not found. Failed to calculate $what balance.");
    }
}
