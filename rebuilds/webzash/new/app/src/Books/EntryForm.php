<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\EntriesTable;
use App\Model\Table\EntryitemsTable;
use App\Model\Table\LedgersTable;
use Cake\Http\Exception\InternalErrorException;
use Cake\ORM\Table;
use Cake\ORM\TableRegistry;

/**
 * An entry as somebody typed it: check() says what is wrong with it, store() writes it. The first
 * problem is the one people read, so the order of the checks matters.
 */
final class EntryForm
{
    /** What an entry type may ask of its ledgers (restriction_bankcash). */
    private const int BANK_ON_DEBIT = 2;
    private const int BANK_ON_CREDIT = 3;
    private const int ONLY_BANK = 4;
    private const int NO_BANK = 5;

    /** How entries of a type get their number. */
    private const int NUMBERED = 1;
    private const int NUMBER_REQUIRED = 2;

    /** Why store() gave up. */
    public private(set) string $problem = '';

    /** The entry's number as people see it, after store(). Written for HTML already, see below. */
    public private(set) string $number = '';

    /** @var array<string, mixed> */
    private array $entry = [];

    /** @var list<array{dc: string, ledger_id: string, amount: mixed}> */
    private array $items = [];

    /** @param array<string, ?string> $type the row of the entry type */
    public function __construct(private readonly OpenBooks $books, private readonly array $type)
    {
    }

    /**
     * Reads the form. Rows without a ledger are left out.
     *
     * @param array<string, mixed> $sent the whole form: Entry and Entryitem, the latter a list of lines
     * @param bool $isNew whether the entry is added; an entry that exists keeps the number typed, whatever it is
     * @return ?string what is wrong, null when it can be stored
     */
    public function check(array $sent, bool $isNew): ?string
    {
        $entry = (array)($sent['Entry'] ?? []);
        $number = $entry['number'] ?? null;
        // Old behaviour kept: editing may empty a number the type requires (bugs-found.json: number-emptied-on-edit).
        if ($isNew && empty($number)) {
            // Old behaviour kept: 0 counts as no number (bugs-found.json: entry-number-zero).
            if ((int)$this->type['numbering'] === self::NUMBERED) {
                $number = $this->table(EntriesTable::class)->nextNumber($this->type['id']);
            } elseif ((int)$this->type['numbering'] === self::NUMBER_REQUIRED) {
                return 'Entry number cannot be empty.';
            }
        }
        $this->entry = [
            'number' => $number,
            // Old behaviour kept: the type comes from the address, so an entry opened under another
            // type changes to it (bugs-found.json: entry-changes-type).
            'entrytype_id' => $this->type['id'],
            'tag_id' => empty($entry['tag_id']) ? null : $entry['tag_id'],
            'narration' => $entry['narration'] ?? null,
            'date' => Dates::toSql($entry['date'] ?? null),
        ];
        $lines = array_filter(
            $sent['Entryitem'],
            fn(array $line): bool => is_array($line['ledger_id'] ?? null) || (float)self::text($line['ledger_id'] ?? null) > 0,
        );

        return $this->checkLedgers($lines) ?? $this->checkAmounts($lines);
    }

    /** Which ledgers this type of entry takes. @param array<int|string, array<string, mixed>> $lines */
    private function checkLedgers(array $lines): ?string
    {
        $rule = (int)$this->type['restriction_bankcash'];
        $bankWanted = match ($rule) {
            self::BANK_ON_DEBIT => 'D',
            self::BANK_ON_CREDIT => 'C',
            default => null,
        };
        $bankFound = false;
        foreach ($lines as $line) {
            $chosen = (array)$line['ledger_id'];
            if (array_any($chosen, fn(mixed $part): bool => is_array($part))) {
                throw new InternalErrorException('A list inside a list names no ledger.');
            }
            $ledger = $this->table(LedgersTable::class)->row($line['ledger_id']);
            if ($ledger === null) {
                return 'Invalid ledger selected.';
            }
            $isBank = (int)$ledger['type'] === 1;
            if ($rule === self::ONLY_BANK && !$isBank) {
                return 'Only bank or cash ledgers are allowed for this entry type.';
            }
            if ($rule === self::NO_BANK && $isBank) {
                return 'Bank or cash ledgers are not allowed for this entry type.';
            }
            $bankFound = $bankFound || ($isBank && ($line['dc'] ?? null) === $bankWanted);
        }

        return $bankWanted === null || $bankFound ? null : sprintf(
            'Atleast one bank or cash ledger has to be on %s side for this entry type.',
            $bankWanted === 'D' ? 'debit' : 'credit',
        );
    }

    /** Every amount counts and both sides are equal. @param array<int|string, array<string, mixed>> $lines */
    private function checkAmounts(array $lines): ?string
    {
        $money = $this->books->money;
        // Old behaviour kept: without any ledger both sides are zero and an empty entry is stored
        // (bugs-found.json: empty-entry).
        $totals = ['D' => '0', 'C' => '0'];
        $this->items = [];
        foreach ($lines as $line) {
            $side = self::text($line['dc'] ?? null);
            if ($side !== 'D' && $side !== 'C') {
                return 'Invalid Dr/Cr option selected.';
            }
            $typed = $line[$side === 'D' ? 'dr_amount' : 'cr_amount'] ?? null;
            if (is_array($typed)) {
                // Old behaviour kept: a list for an amount empties the total so far (bugs-found.json: amount-as-list).
                $totals[$side] = null;
                $this->items[] = ['dc' => $side, 'ledger_id' => self::text($line['ledger_id']), 'amount' => $typed];
                continue;
            }
            $amount = self::text($typed);
            if ((float)$amount <= 0) {
                return 'Invalid amount specified. Amount cannot be negative or zero.';
            }
            if (Money::typedPlaces($amount) > $money->places) {
                return "Invalid amount specified. Maximum $money->places decimal places allowed.";
            }
            $totals[$side] = $money->add($totals[$side], $amount);
            $this->items[] = ['dc' => $side, 'ledger_id' => self::text($line['ledger_id']), 'amount' => $amount];
        }
        if ($money->compare($totals['D'], $totals['C']) !== 0) {
            return 'Debit and Credit total do not match.';
        }
        $this->entry += ['dr_total' => $totals['D'], 'cr_total' => $totals['C']];

        return null;
    }

    /** Writes the entry and its lines; the caller undoes it when this gives false. @param ?string $id null for a new entry */
    public function store(?string $id = null): bool
    {
        $entries = $this->table(EntriesTable::class);
        $items = $this->table(EntryitemsTable::class);
        $verb = $id === null ? 'create' : 'update';
        if ($id === null) {
            $id = $entries->add($this->entry);
        } elseif ($entries->change($id, ['id' => $id] + $this->entry)) {
            if (!is_numeric($id)) {
                // '24abc' finds entry 24, but nothing can be stored under it.
                throw new InternalErrorException("'$id' is not the number of an entry.");
            }
            // Old behaviour kept: changed entries get new lines, and lose the day each line was
            // reconciled (bugs-found.json: edit-forgets-reconciliation).
            $items->deleteQuery()->where(['entry_id' => $id])->execute();
        } else {
            $id = null;
        }
        if ($id === null) {
            $this->problem = "Failed to $verb entry. Please, try again.";

            return false;
        }
        foreach ($this->items as $item) {
            if ($items->add($item + ['entry_id' => $id]) === null) {
                $this->problem = 'Failed to save entry ledgers. Error is : ' . array_values($items->errors)[0];

                return false;
            }
        }
        $stored = $entries->row($id);
        if ($stored === null) {
            $this->problem = "Oh snap ! Failed to $verb entry. Please, try again.";

            return false;
        }
        $this->number = $this->numberOf($stored);

        return true;
    }

    /**
     * An entry's number for messages and the log.
     *
     * Old behaviour kept: escaped here and again where it is shown (bugs-found.json: entry-number-escaped-twice).
     *
     * @param array<string, ?string> $entry
     */
    public function numberOf(array $entry): string
    {
        return h($this->books->entryNumber($entry['number'], $this->type['id']));
    }

    /** One value of a line; a list sent in its place counts as nothing. */
    private static function text(mixed $value): string
    {
        return is_scalar($value) ? (string)$value : '';
    }

    /**
     * @template T of Table
     * @param class-string<T> $class
     * @return T
     */
    private function table(string $class): Table
    {
        return TableRegistry::getTableLocator()->get($class);
    }
}
