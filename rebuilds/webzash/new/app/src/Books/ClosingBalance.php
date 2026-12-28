<?php
declare(strict_types=1);

namespace App\Books;

/** Where a ledger stands at the end of a period, and what moved on each side during it. */
final readonly class ClosingBalance
{
    public function __construct(public Balance $balance, public string $debits = '0', public string $credits = '0')
    {
    }
}
