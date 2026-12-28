<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\BooksTable;
use Cake\Cache\Cache;
use Cake\Database\Connection;
use Cake\Datasource\ConnectionManager;
use Cake\Http\Exception\InternalErrorException;
use RuntimeException;
use Throwable;

/**
 * A database that is to hold a new set of books, beside the one that is open:
 *
 *     $new = new NewBooks($account);         // the fields db_... of a row for the list of books
 *     $problems = $new->prepare($decimals);  // connects and makes the empty tables
 *     $new->table(TagsTable::class)->add($tag);
 *     $new->numberOn();
 */
final class NewBooks
{
    private const string CONNECTION = 'new-books';
    private const array TABLES = ['entries', 'entryitems', 'entrytypes', 'groups', 'ledgers', 'logs', 'settings', 'tags'];

    private readonly string $database;
    private readonly string $prefix;
    private readonly bool $isPostgres;

    /** @param array<string, mixed> $account as somebody sent it */
    public function __construct(private readonly array $account)
    {
        $this->database = (string)$account['db_database'];
        $this->prefix = (string)$account['db_prefix'];
        $this->isPostgres = $account['db_datasource'] === 'Database/Postgres';
    }

    /**
     * Connects and makes the empty tables.
     *
     * @return list<string> why that is not possible, in words for the person at the form
     */
    public function prepare(string $decimals): array
    {
        if (!$this->connect()) {
            return ['Cound not connect to database. Please, check your database settings.'];
        }
        $taken = $this->takenNames();
        if ($taken !== []) {
            return array_map(fn(string $table): string => "Table with the same name as \"$table\" already existsin the \"$this->database\" database. Please, use another database or use a different prefix.", $taken);
        }

        return $this->makeTables($decimals) ? []
            : ['Oh Snap ! Something went wrong while creating the database tables. Please check your settings and try again.'];
    }

    private function connect(): bool
    {
        if (is_array($this->account['db_login'] ?? null) || is_array($this->account['db_password'] ?? null)) {
            throw new InternalErrorException('The login and the password of a database are plain text.');
        }
        if (is_array($this->account['db_settings'] ?? null)) {
            // The old program sent a list as settings of the connection; a form never has one.
            return false;
        }
        try {
            BookKeeper::connect(BookKeeper::connectionConfig($this->account), self::CONNECTION);
            $this->connection()->getDriver()->connect();
        } catch (Throwable) {
            return false;
        }

        return true;
    }

    /**
     * Tables that are already there under a name the new books need. Only MySQL is asked; elsewhere
     * makeTables() fails.
     *
     * Old behaviour kept: with a prefix that has capitals none is ever found, and makeTables() fails
     * here too (bugs-found.json: setup-prefix-capitals).
     *
     * @return list<string>
     */
    private function takenNames(): array
    {
        if ($this->isPostgres) {
            return [];
        }
        $new = array_map(fn(string $table): string => $this->prefix . $table, self::TABLES);

        return array_values(array_filter($this->tablesNow(), fn(string $table): bool => in_array(strtolower($table), $new, true)));
    }

    /**
     * Makes the empty tables.
     *
     * Old behaviour kept: when one cannot be made, the ones before it stay, and the next attempt is
     * refused because of them (bugs-found.json: setup-leaves-tables).
     */
    private function makeTables(string $decimals): bool
    {
        $sql = file_get_contents(CONFIG . 'schema/' . ($this->isPostgres ? 'books.postgres.sql' : 'books.sql'));
        $schema = (string)$this->account['db_schema'];
        $sql = str_replace(['%_PREFIX_%', '%_SCHEMA_%', '%_DECIMAL_%'], [$this->prefix, $schema === '' ? '' : "$schema.", $decimals], $sql);
        try {
            foreach (array_filter(array_map(trim(...), explode(';', $sql))) as $statement) {
                $this->connection()->execute($statement);
            }
        } catch (Throwable) {
            return false;
        }

        return true;
    }

    /**
     * Writes rows without looking at rules or at the list of known tables.
     *
     * @param list<array<string, ?string>> $rows
     */
    public function write(string $table, array $rows): void
    {
        foreach ($rows as $row) {
            $this->connection()->insertQuery($this->prefix . $table, $row, array_fill_keys(array_keys($row), 'string'))->execute();
        }
    }

    /**
     * One of the tables that prepare() made.
     *
     * @template T of BooksTable
     * @param class-string<T> $class
     * @return T
     */
    public function table(string $class): BooksTable
    {
        $table = new $class(['connection' => $this->connection()]);
        if (!$this->isPostgres && !in_array(strtolower($table->getTable()), array_map(strtolower(...), $this->tablesKnown()), true)) {
            throw new RuntimeException("The table {$table->getTable()} is not known in the database {$this->database}.");
        }

        return $table;
    }

    /** After rows were added with their ids: lets Postgres number the next ones from there. */
    public function numberOn(): void
    {
        if (!$this->isPostgres) {
            return;
        }
        foreach (self::TABLES as $table) {
            $this->connection()->execute("SELECT setval((SELECT pg_get_serial_sequence('$this->prefix$table', 'id')), (SELECT MAX(id) FROM $this->prefix$table))");
        }
    }

    /**
     * Old behaviour kept: the tables of a database are looked up once, when the first books are made
     * in it, and never again. Other books made there later, told apart by their prefix, get their
     * tables but nothing in them, and an error (bugs-found.json: second-books-same-database).
     *
     * @return list<string>
     */
    private function tablesKnown(): array
    {
        $key = 'tables-of-' . hash('xxh128', $this->database);
        $now = $this->tablesNow();
        $known = Cache::read($key, '_cake_model_');
        // Tables that are gone show that this is another database than the one looked at then.
        if (!is_array($known) || array_diff($known, $now) !== []) {
            Cache::write($key, $known = $now, '_cake_model_');
        }

        return $known;
    }

    /** @return list<string> */
    private function tablesNow(): array
    {
        return array_column($this->connection()->execute('SHOW TABLES')->fetchAll('num'), 0);
    }

    private function connection(): Connection
    {
        $connection = ConnectionManager::get(self::CONNECTION);
        assert($connection instanceof Connection);

        return $connection;
    }
}
