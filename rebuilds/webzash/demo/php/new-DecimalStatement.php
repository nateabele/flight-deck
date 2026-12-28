<?php
declare(strict_types=1);

namespace Demo;

use Cake\Database\Statement\SqliteStatement;
use Generator;
use PDO;

/* MySQL returns a DECIMAL(25,2), and a SUM of one, as text with its places: 25000.00. */
final class DecimalStatement extends SqliteStatement
{
    /** @var array<int, array{string, int}>|null column number => name, places */
    private ?array $decimals = null;

    private function dress(mixed $row): mixed
    {
        if (!is_array($row)) {
            return $row;
        }
        if ($this->decimals === null) {
            $this->decimals = [];
            for ($i = 0; $i < $this->statement->columnCount(); $i++) {
                $meta = $this->statement->getColumnMeta($i) ?: [];
                $type = $meta['sqlite:decl_type'] ?? '';
                if (preg_match('/decimal\(\d+,\s*(\d+)\)/i', $type, $d)) {
                    $this->decimals[$i] = [$meta['name'], (int)$d[1]];
                } elseif ($type === '' && stripos($this->statement->queryString, 'SUM(') !== false) {
                    $this->decimals[$i] = [$meta['name'], $this->_driver->decimalPlaces()];
                }
            }
        }
        foreach ($this->decimals as $i => [$name, $places]) {
            foreach ([$i, $name] as $key) {
                if (isset($row[$key]) && is_numeric($row[$key])) {
                    $row[$key] = number_format((float)$row[$key], $places, '.', '');
                }
            }
        }

        return $row;
    }

    private function decorated(mixed $row): mixed
    {
        $row = $this->dress($row);
        foreach ($this->resultDecorators as $decorator) {
            $row = $decorator($row);
        }

        return $row;
    }

    public function fetch(string|int $mode = PDO::FETCH_NUM): mixed
    {
        $row = $this->statement->fetch($this->convertMode($mode));

        return $row === false ? false : $this->decorated($row);
    }

    public function fetchAll(string|int $mode = PDO::FETCH_NUM): array
    {
        return array_map($this->decorated(...), $this->statement->fetchAll($this->convertMode($mode)));
    }

    public function getIterator(): Generator
    {
        $this->statement->setFetchMode(PDO::FETCH_ASSOC);
        foreach ($this->statement as $row) {
            yield $this->decorated($row);
        }
        $this->closeCursor();
    }
}
