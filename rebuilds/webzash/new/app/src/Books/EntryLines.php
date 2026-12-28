<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\EntryitemsTable;
use App\Model\Table\LedgersTable;
use Cake\ORM\TableRegistry;

/** The ledgers of an entry written in one table cell of a list of entries. */
final class EntryLines
{
    /** @var array<string, string> ledger names already asked for */
    private array $names = [];

    /** @param bool $toBy whether the site writes "By/To" in place of "Dr/Cr" */
    public function __construct(private readonly bool $toBy)
    {
    }

    /** 'Dr' or 'Cr', or 'By' or 'To' when the site says so. */
    public function side(string $side): string
    {
        return $side === 'D' ? ($this->toBy ? 'By' : 'Dr') : ($this->toBy ? 'To' : 'Cr');
    }

    /** Both sides, for a choice list. @return array<string, string> */
    public function choices(): array
    {
        return ['D' => $this->side('D'), 'C' => $this->side('C')];
    }

    /** The heading of a column with side(). */
    public function sides(): string
    {
        return $this->toBy ? 'To/By' : 'Dr/Cr';
    }

    /** One line for each ledger with its amount, as HTML; the line with the id $marked stands out. */
    public function html(string|int $entryId, string|int|null $marked = null): string
    {
        $html = '';
        foreach ($this->itemsOf($entryId) as $item) {
            $sign = $item['dc'] === 'D' ? 'Dr' : 'Cr';
            $class = 'entry-line' . ((string)$item['id'] === (string)$marked ? ' marked' : '');
            $html .= "<div class=\"$class\">" . $this->side($item['dc']) . ' ' . h($this->name($item['ledger_id']))
                . " <small>($sign {$item['amount']})</small></div>";
        }

        return $html;
    }

    /**
     * "Dr Rent / Cr Bank", for spreadsheets.
     *
     * Old behaviour kept: the names are escaped here, and the spreadsheets escape the whole text once
     * more (bugs-found.json: report-names-escaped-twice).
     */
    public function text(string|int $entryId): string
    {
        return implode(' / ', array_map(
            fn(array $item): string => $this->side($item['dc']) . ' ' . h($this->name($item['ledger_id'])),
            $this->itemsOf($entryId),
        ));
    }

    /** @return list<array<string, ?string>> the rows of an entry in the order they were stored */
    public function itemsOf(string|int $entryId): array
    {
        return TableRegistry::getTableLocator()->get(EntryitemsTable::class)
            ->find()->where(['entry_id' => (string)$entryId])->all()->toList();
    }

    /** "[1200] Bank", or "ERROR" when the ledger is gone. */
    public function name(string $ledgerId): string
    {
        return $this->names[$ledgerId] ??= TableRegistry::getTableLocator()->get(LedgersTable::class)->nameOf($ledgerId);
    }
}
