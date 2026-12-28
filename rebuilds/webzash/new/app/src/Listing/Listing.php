<?php
declare(strict_types=1);

namespace App\Listing;

use App\Http\Address;
use App\Model\Table\RecordTable;
use Cake\Http\Exception\NotFoundException;
use Cake\Http\ServerRequest;
use Cake\ORM\Query\SelectQuery;

/**
 * One page of a long list, in the order asked for by the address
 * (/tags/index/sort:title/direction:desc/page:2). The element 'pages' shows the page numbers.
 */
final class Listing
{
    /** The most rows a page may have, whatever the address asks for. */
    private const int MOST = 100;

    /** For downloads and printing: everything on one page. */
    public const int ALL = 100_000_000_000;

    /**
     * @param list<array<string, mixed>> $rows
     * @param array<string, mixed> $asked what the links to other pages must repeat
     * @param array<int|string, mixed> $address the parts of the present address
     * @param array<string, mixed> $query
     */
    private function __construct(
        public readonly array $rows,
        public readonly int $page,
        public readonly int $pages,
        private readonly string $form,
        private readonly string $here,
        private readonly array $asked,
        private readonly array $address,
        private readonly array $query,
        private readonly ?string $sortedBy,
        private readonly string $direction,
        private readonly ?string $chosenDirection,
    ) {
    }

    /** @param array<string, string> $order the usual order, such as ['Tag.title' => 'asc'] */
    public static function of(SelectQuery $query, array $order, ServerRequest $request, int $perPage): self
    {
        $table = $query->getRepository();
        assert($table instanceof RecordTable);
        $named = $request->getParam('named');
        $limit = min(max((int)($named['limit'] ?? $perPage), 1), max($perPage === self::ALL ? self::ALL : 0, self::MOST));
        $page = max((int)($named['page'] ?? 1), 1);

        $sorted = $order;
        if (isset($named['sort'])) {
            $direction = strtolower((string)($named['direction'] ?? ''));
            $sorted = [(string)$named['sort'] => in_array($direction, ['asc', 'desc'], true) ? $direction : 'asc'];
        }
        $form = $table::FORM;
        $usable = [];
        foreach ($sorted as $key => $direction) {
            [$of, $column] = str_contains($key, '.') ? explode('.', $key, 2) : [$form, $key];
            // A column nobody knows is ignored: the list then comes as the database has it.
            if ($of === $form && isset($table->columns()[$column])) {
                $usable["$form.$column"] = $direction;
                $query->orderBy([$table->aliasField($column) => $direction]);
            }
        }

        $count = (clone $query)->count();
        $pages = (int)ceil($count / $limit);
        if ($page > max($pages, 1)) {
            throw new NotFoundException();
        }
        // On the last page the database is asked for exactly the rows that are left: with equal
        // dates, MySQL otherwise picks other rows than it showed on the pages before.
        $query->limit($page === $pages ? $count - ($page - 1) * $limit : $limit)->offset(($page - 1) * $limit);
        $rows = $query->all()->toList();

        $asked = array_filter(['limit' => $limit !== $perPage ? $limit : null, 'page' => $page !== 1 ? $page : null]);
        foreach ($named as $name => $value) {
            if (in_array($name, ['sort', 'direction'], true) && !empty($value)) {
                $asked[$name] = $value;
            }
        }

        return new self(
            $rows, $page, $pages, $form,
            '/' . ($request->getParam('capitalArea') ? ucfirst($request->getParam('area')) : $request->getParam('area')) . '/' . $request->getParam('page'),
            $asked, [...$request->getParam('pass'), ...$named], $request->getQueryParams(),
            isset($named['sort']) ? ((string)$named['sort'] ?: null) : array_key_first($usable !== [] ? $usable : $order),
            strtolower((string)($named['direction'] ?? (current($usable) ?: 'asc'))) === 'desc' ? 'desc' : 'asc',
            $usable !== [] && $usable !== $order ? current($usable) : null,
        );
    }

    /** The address of this list sorted by a column, the other way round when it already is. */
    public function sortedBy(string $column): string
    {
        $direction = $this->isSortedBy($column) && $this->direction === 'asc' ? 'desc' : 'asc';

        return $this->link(['sort' => $column, 'direction' => $direction]);
    }

    /** 'asc' or 'desc' when the list is sorted by this column. */
    public function directionOf(string $column): ?string
    {
        return $this->isSortedBy($column) ? $this->direction : null;
    }

    public function atPage(int $page): string
    {
        return $this->link(['page' => $page] + ($this->chosenDirection === null ? [] : ['direction' => $this->chosenDirection]));
    }

    /**
     * The page numbers to show: up to nine around the present one, and the first page.
     *
     * @return list<int|string> numbers, and '...' where some are left out
     */
    public function numbers(): array
    {
        if ($this->pages <= 1) {
            return [];
        }
        if ($this->pages <= 8) {
            return range(1, $this->pages);
        }
        $last = min($this->page + 4, $this->pages);
        $first = $this->page - (8 - ($last - $this->page));
        if ($first <= 1) {
            return range(1, 9);
        }

        return [1, ...($first > 2 ? ['...'] : []), ...range($first, $last)];
    }

    private function isSortedBy(string $column): bool
    {
        $full = "$this->form.$column";

        return $this->sortedBy === $full || $this->sortedBy !== null && "$this->form.$this->sortedBy" === $full;
    }

    /** @param array<string, mixed> $changes */
    private function link(array $changes): string
    {
        $parts = array_merge($this->asked, $this->address, $changes);
        if (($parts['page'] ?? null) == 1) {
            unset($parts['page']);
        }
        // Plain arguments come before the name:value parts.
        uksort($parts, fn($a, $b): int => is_string($a) <=> is_string($b));

        return Address::to($this->here, $parts, $this->query);
    }
}
