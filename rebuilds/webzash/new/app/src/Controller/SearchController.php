<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountTree;
use App\Books\Dates;
use App\Http\Address;
use App\Model\Table\EntriesTable;
use App\Model\Table\EntryitemsTable;
use App\Model\Table\EntrytypesTable;
use App\Model\Table\TagsTable;
use Cake\Http\Response;
use Cake\ORM\Query\SelectQuery;

/**
 * Finds entries. The form leads to an address with every choice in it, so that a search can be
 * kept as a bookmark: /search/index/search:1/ledger_ids:3,7/.../narration:rent
 */
final class SearchController extends AppController
{
    protected const array NEEDS = ['index' => 'search'];
    protected const array FREE_FIELDS = ['ledger_ids'];

    /** The choices in the order the address has them. */
    private const array CHOICES = [
        'ledger_ids', 'entrytype_ids', 'entrynumber_restriction', 'entrynumber1', 'entrynumber2', 'amount_dc',
        'amount_restriction', 'amount1', 'amount2', 'fromdate', 'todate', 'tag_ids', 'narration',
    ];

    /** Choices of several: numbers with commas between them, 0 for all. */
    private const array SEVERAL = ['ledger_ids', 'entrytype_ids', 'tag_ids'];

    public function index(): ?Response
    {
        $this->title('Search');
        $tags = $this->table(TagsTable::class);
        $names = fn(SelectQuery $rows, string $column): array => ['0' => '(ALL)'] + $rows->all()->combine('id', $column)->toArray();
        $this->set([
            'ledgers' => AccountTree::ledgerChoices(first: '(ALL)'),
            'types' => $names($this->table(EntrytypesTable::class)->find()->orderBy(['id']), 'name'),
            'tagChoices' => $names($tags->find()->orderBy(['title']), 'title'),
        ]);

        if ($this->wasSent()) {
            return $this->go(Address::to('/search/index', ['search' => 1] + $this->choicesSent()));
        }
        if ((float)$this->given('search') !== 1.0) {
            return null;
        }

        $choices = [];
        foreach (self::CHOICES as $name) {
            $choices[$name] = match (true) {
                !in_array($name, self::SEVERAL, true) => $this->given($name),
                // Written ledger_ids[]:3 it is not understood: nothing is chosen, and nothing found.
                is_array($this->named($name)) => null,
                default => explode(',', $this->given($name)),
            };
        }
        // The form shows two values for one choice, which only an address written by hand has, as they are.
        $this->fill('Search', array_diff_key($this->getRequest()->getParam('named'), array_flip(self::SEVERAL)) + $choices);
        $this->listing($this->found($choices), ['Entry.date' => 'asc']);
        $this->set(['tags' => $tags->byId(), 'lines' => $this->entryLines()]);

        return null;
    }

    /** @return array<string, ?string> what the form sent, as the address writes it */
    private function choicesSent(): array
    {
        $sent = (array)$this->sent('Search');
        $choices = [];
        foreach (self::CHOICES as $name) {
            $value = $sent[$name] ?? null;
            if (in_array($name, self::SEVERAL, true)) {
                $value = match (true) {
                    empty($value) => '0',
                    !is_array($value) => null,
                    default => $this->isAll($value) ? '0' : implode(',', $value),
                };
            }
            $choices[$name] = $value;
        }

        return $choices;
    }

    /**
     * One row for each line that matches, with the entry it is part of.
     *
     * Old behaviour kept: an entry is found once for each of its lines (bugs-found.json: lines-counted-as-entries).
     *
     * @param array<string, string|list<string>|null> $choices
     */
    private function found(array $choices): SelectQuery
    {
        $entries = $this->table(EntriesTable::class);
        $entry = $entries->aliasField(...);
        $query = $entries->find()
            ->select(['id', 'tag_id', 'entrytype_id', 'number', 'date', 'dr_total', 'cr_total', 'narration'])
            ->select(['line_id' => 'Line.id', 'amount' => 'Line.amount', 'dc' => 'Line.dc'])
            ->innerJoin(['Line' => $this->table(EntryitemsTable::class)->getTable()], ["{$entry('id')} = Line.entry_id"]);

        foreach (['ledger_ids' => 'Line.ledger_id', 'entrytype_ids' => $entry('entrytype_id'), 'tag_ids' => $entry('tag_id')] as $name => $column) {
            if ($choices[$name] === null) {
                $query->where(["$column IS" => null]);
            } elseif (!empty($this->given($name)) && !$this->isAll($choices[$name])) {
                $query->where(["$column IN" => $choices[$name]]);
            }
        }
        $this->limitTo($query, $entry('number'), $choices, 'entrynumber');
        if (in_array($choices['amount_dc'], ['D', 'C'], true)) {
            $query->where(['Line.dc' => $choices['amount_dc']]);
        }
        $this->limitTo($query, 'Line.amount', $choices, 'amount');
        // Old behaviour kept: what is no date is not refused but compared as an empty one
        // (bugs-found.json: search-wrong-date).
        if (!empty($choices['fromdate'])) {
            $query->where([$entry('date') . ' >=' => (string)Dates::toSql($choices['fromdate'])]);
        }
        if (!empty($choices['todate'])) {
            $query->where([$entry('date') . ' <=' => (string)Dates::toSql($choices['todate'])]);
        }
        if (!empty($choices['narration'])) {
            $query->where([$entry('narration') . ' LIKE' => "%{$choices['narration']}%"]);
        }

        return $query;
    }

    /**
     * Equal to, at most, at least or between; see App\View\Choices::RANGES. Without a first number there is no limit.
     *
     * @param array<string, string|list<string>|null> $choices
     */
    private function limitTo(SelectQuery $query, string $column, array $choices, string $name): void
    {
        [$range, $first, $second] = [$choices["{$name}_restriction"], $choices["{$name}1"], $choices["{$name}2"]];
        if (empty($first)) {
            return;
        }
        $query->where(match ((float)$range) {
            1.0 => ["$column IN" => (array)$this->named("{$name}1")],
            2.0 => ["$column <=" => $first],
            3.0 => ["$column >=" => $first],
            4.0 => ["$column >=" => $first] + (empty($second) ? [] : ["$column <=" => $second]),
            default => [],
        });
    }

    /** @param list<string> $chosen */
    private function isAll(array $chosen): bool
    {
        return in_array('0', $chosen);
    }

    /** A choice from the address, '' when it is not there. */
    private function given(string $name): string
    {
        $value = $this->named($name, '');

        return is_array($value) ? 'Array' : (string)$value;
    }
}
