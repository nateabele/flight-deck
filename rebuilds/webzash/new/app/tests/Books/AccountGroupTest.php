<?php
declare(strict_types=1);

namespace App\Test\Books;

use App\Books\AccountGroup;
use App\Books\AccountLedger;
use App\Books\Balance;
use App\Books\Money;
use PHPUnit\Framework\TestCase;

final class AccountGroupTest extends TestCase
{
    public function testAGroupAddsUpWhatIsBelowIt(): void
    {
        $money = new Money(2, 'none');
        $assets = new AccountGroup(1, null, 'Assets');
        $current = new AccountGroup(5, 'CA', 'Current Assets');
        $current->include($this->ledger('Bank', new Balance('D', '100.00'), new Balance('C', '20.50'), '30.00', '150.50'), $money);
        $current->include($this->ledger('Cash', new Balance('D', '10.00'), new Balance('D', '5.25'), '0', '4.75'), $money);
        $assets->include($current, $money);
        $assets->include($this->ledger('Land', new Balance('C', '1.00'), new Balance('C', '1.00'), '0', '0'), $money);

        self::assertSame('[CA] Current Assets', $current->title);
        self::assertSame('Cr 15.25', $current->closing->show($money));
        self::assertSame('Dr 109.00', $assets->opening->show($money));
        self::assertSame('Cr 16.25', $assets->closing->show($money));
        self::assertSame(['30.00', '155.25'], [$assets->debits, $assets->credits]);
        self::assertSame([true, false], [$assets->isMain, $current->isMain]);
    }

    private function ledger(string $name, Balance $opening, Balance $closing, string $debits, string $credits): AccountLedger
    {
        return new AccountLedger(['id' => '9', 'code' => null, 'name' => $name, 'type' => '0'], $opening, $closing, $debits, $credits);
    }
}
