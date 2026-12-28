<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Checks;
use App\Model\Rules\Rule;
use Cake\Database\Schema\TableSchemaInterface;
use Cake\Datasource\ConnectionManager;
use Cake\ORM\Query\SelectQuery;
use Cake\ORM\Table;
use Closure;

/**
 * What all tables share. Rows are plain arrays of strings, exactly as the database writes them
 * ('2026-04-05', '1250.00', null), so an amount never passes through a float. Writing goes
 * through add() and change(), which check the table's rules first and leave the reasons of a
 * refusal in $errors.
 */
abstract class RecordTable extends Table
{
    /** Name of the form these rows are edited with: data[<FORM>][field]. */
    public const string FORM = '';

    /** @var array<string, string> field => message, from the last add() or change() */
    public private(set) array $errors = [];

    /** @var array<string, array{type: string, length: ?int, null: bool, default: ?string}>|null */
    private ?array $columns = null;

    /** The table's name without the prefix that several books in one database are told apart by. */
    abstract protected function baseName(): string;

    /** @return array<string, list<Rule>> checked in this order */
    protected function rules(): array
    {
        return [];
    }

    public function initialize(array $config): void
    {
        // NewBooks gives a connection of its own.
        $connection = isset($config['connection']) ? $config['connection']->config() : ConnectionManager::getConfig(static::defaultConnectionName());
        $this->setTable(($connection['prefix'] ?? '') . $this->baseName());
        $this->setPrimaryKey('id');
    }

    /** Column types as the database declares them; forms read lengths from here. */
    public function columns(): array
    {
        $this->getSchema();

        return $this->columns;
    }

    public function getSchema(): TableSchemaInterface
    {
        $schema = parent::getSchema();
        if ($this->columns === null) {
            $this->columns = [];
            foreach ($schema->columns() as $name) {
                $column = $schema->getColumn($name);
                $this->columns[$name] = ['type' => $column['type'], 'length' => $column['length'], 'null' => (bool)$column['null'], 'default' => $column['default']];
                $schema->setColumnType($name, 'string');
            }
        }

        return $schema;
    }

    public function selectQuery(): SelectQuery
    {
        return parent::selectQuery()->disableHydration();
    }

    /** The row with this id; of several ids (an address may name more), the first there is. @return ?array<string, ?string> */
    public function row(mixed $id): ?array
    {
        $key = $this->getAlias() . '.id';
        if (is_array($id)) {
            $ids = array_values(array_filter($id, is_scalar(...)));

            return $ids === [] ? null : $this->find()->where([$key . ' IN' => array_map(strval(...), $ids)])->first();
        }

        return $this->find()->where($id === null ? [$key . ' IS' => null] : [$key => (string)$id])->first();
    }

    public function has(mixed $id): bool
    {
        return $id !== null && $id !== '' && $this->find()->where([$this->getAlias() . '.id' => (string)$id])->count() > 0;
    }

    /**
     * Adds a row. Columns that are not given get the database's default before the checks run.
     *
     * @return ?string the new id, null when refused (see $errors)
     */
    public function add(array $data, bool $checked = true): ?string
    {
        foreach ($this->columns() as $name => $column) {
            if ($name !== 'id' && (string)$column['default'] !== '') {
                $data += [$name => $column['default']];
            }
        }
        if ($checked && !$this->check($data)) {
            return null;
        }
        $values = $this->storable($data, []);
        // An id is only given for tables that do not number their rows themselves.
        if (empty($values['id'])) {
            unset($values['id']);
        }
        $connection = $this->getConnection();
        $connection->insertQuery($this->getTable(), $values, array_fill_keys(array_keys($values), 'string'))->execute();

        return isset($values['id']) ? $values['id'] : $connection->getDriver()->lastInsertId();
    }

    /**
     * Changes a row: only the columns given, and of those only the ones in $only when it is not empty.
     *
     * @param list<string> $only
     */
    public function change(string|int $id, array $data, array $only = [], bool $checked = true): bool
    {
        if ($checked && !$this->check($data, $id, $only)) {
            return false;
        }
        $values = $this->storable($data, $only);
        unset($values['id']);
        if ($values === []) {
            return false;
        }
        $this->getConnection()->updateQuery($this->getTable(), $values, ['id' => (string)$id], array_fill_keys([...array_keys($values), 'id'], 'string'))->execute();

        return true;
    }

    /** Sets one column without checks. */
    public function put(string|int $id, string $column, string|int|null $value): bool
    {
        return $this->change($id, [$column => $value], [$column], checked: false);
    }

    /** Removes a row; false when there is none. */
    public function remove(string|int $id): bool
    {
        return $this->getConnection()->deleteQuery($this->getTable(), ['id' => (string)$id], ['id' => 'string'])->execute()->rowCount() > 0;
    }

    /**
     * Runs the rules without writing.
     *
     * @param array<string, mixed> $data
     * @param list<string> $only
     */
    public function check(array $data, string|int|null $id = null, array $only = []): bool
    {
        $this->errors = [];
        foreach ($this->rules() as $field => $rules) {
            if ($only !== [] && !in_array($field, $only, true)) {
                continue;
            }
            $message = $this->firstFailure($field, $rules, $data, $id);
            if ($message !== null) {
                $this->errors[$field] = $message;
            }
        }

        return $this->errors === [];
    }

    /** @param list<Rule> $rules */
    private function firstFailure(string $field, array $rules, array $data, string|int|null $id): ?string
    {
        foreach ($rules as $rule) {
            if ($rule->onlyWhenChanging !== null && $rule->onlyWhenChanging !== ($id !== null)) {
                continue;
            }
            if (!array_key_exists($field, $data)) {
                if ($rule->required) {
                    return $rule->message;
                }
                continue;
            }
            $value = $data[$field];
            if (empty($value) && !is_numeric($value)) {
                if ($rule->mayBeEmpty) {
                    return null;
                }

                return $rule->message;
            }
            $passes = match (true) {
                $rule->check instanceof Closure => ($rule->check)($value, $data),
                $rule->check === 'isUnique' => $this->isUnique($field, $value, $id),
                default => [Checks::class, $rule->check](...)($value, ...$rule->args),
            };
            if (!$passes) {
                return $rule->message;
            }
        }

        return null;
    }

    public function isUnique(string $field, mixed $value, string|int|null $exceptId = null): bool
    {
        $query = $this->find()->where([$field => (string)$value]);
        if ($exceptId !== null) {
            $query->where(['id !=' => (string)$exceptId]);
        }

        return $query->count() === 0;
    }

    /**
     * What is written to the database: known columns only, and nothing typed in a number or date
     * column means NULL where the column allows it.
     */
    private function storable(array $data, array $only): array
    {
        $values = [];
        foreach ($data as $name => $value) {
            $column = $this->columns()[$name] ?? null;
            if ($column === null || ($only !== [] && !in_array($name, $only, true))) {
                continue;
            }
            $isText = in_array($column['type'], ['string', 'char', 'text'], true);
            $values[$name] = $value === '' && !$isText && $column['null'] ? null : (is_bool($value) ? (string)(int)$value : $value);
        }

        return $values;
    }
}
