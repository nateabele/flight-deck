<?php
declare(strict_types=1);

namespace App\Books;

/** A ledger in the chart of accounts. */
final class AccountLedger
{
    /** @param array<string, ?string> $row the ledger's row in the database */
    public function __construct(
        public readonly array $row,
        public readonly Balance $opening = new Balance(),
        public readonly Balance $closing = new Balance(),
        public readonly string $debits = '0',
        public readonly string $credits = '0',
    ) {
    }

    public string $id { get => (string)$this->row['id']; }
    public string $title { get => OpenBooks::codeAndName($this->row['code'], $this->row['name']); }
    public bool $isBankOrCash { get => (int)$this->row['type'] === 1; }
}
