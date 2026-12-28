<?php
declare(strict_types=1);

namespace Cake\Database\Driver;

use Cake\Database\StatementInterface;
use Cake\Database\Query;
use PDO;
use PDOException;

require_once '/www/demo/mysql-to-sqlite.php';
require_once '/www/demo/DecimalStatement.php';

/* Placed over CakePHP 5's MySQL driver in the browser copy: the rebuild asks for MySQL and gets
   SQLite that answers as MySQL would. */
class Mysql extends Sqlite
{
    protected const STATEMENT_CLASS = \Demo\DecimalStatement::class;

    private ?int $places = null;

    public function connect(): void
    {
        if ($this->pdo !== null) {
            return;
        }
        $name = (string)($this->_config['database'] ?? '');
        $file = str_starts_with($name, '/') ? $name : '/data/db/' . $name . '.sqlite';
        if (!is_file($file) || (!str_starts_with($name, '/') && !preg_match('/^\w+$/', $name))) {
            throw new \Cake\Database\Exception\MissingConnectionException(
                ['driver' => 'Mysql', 'reason' => "SQLSTATE[HY000] [1049] Unknown database '{$name}'"],
            );
        }
        $this->_config['database'] = $file;
        parent::connect();
    }

    public function exec(string $sql): int|false
    {
        $n = 0;
        foreach (demo_split_sql($sql) as $one) {
            foreach (demo_mysql_to_sqlite($one) as $s) {
                $n = parent::exec($s);
            }
        }

        return $n;
    }

    /* The programs' schema files hold many statements in one text. */
    public function prepare(Query|string $query): StatementInterface
    {
        if (is_string($query) && preg_match('/^\s*(CREATE|ALTER|SHOW|SET|DROP)\b|;\s*$/i', $query)) {
            $all = array_merge(...array_map('demo_mysql_to_sqlite', demo_split_sql($query)));
            $query = array_pop($all) ?? 'SELECT 1 WHERE 0';
            foreach ($all as $s) {
                parent::exec($s);
            }
        }

        return parent::prepare($query);
    }

    /** Decimal places of this database's amounts, for sums, whose type SQLite does not tell. */
    public function decimalPlaces(): int
    {
        if ($this->places === null) {
            $ddl = (string)$this->getPdo()->query("SELECT sql FROM sqlite_master WHERE name LIKE '%entryitems'")->fetchColumn();
            $this->places = preg_match('/decimal\(\d+,\s*(\d+)\)/i', $ddl, $d) ? (int)$d[1] : 2;
        }

        return $this->places;
    }
}
