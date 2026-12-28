<?php
declare(strict_types=1);

namespace App\Test\Http;

use App\Http\OldAddress;
use PHPUnit\Framework\Attributes\DataProvider;
use PHPUnit\Framework\TestCase;

final class OldAddressTest extends TestCase
{
    /** @return array<string, array{string, string, string}> */
    public static function addresses(): array
    {
        return [
            'the file alone' => ['/index.php', '/index.php?x=1', '/?x=1'],
            'an address behind it' => ['/index.php', '/index.php/accounts/show?x=/index.php', '/accounts/show?x=/index.php'],
            'only the first name goes' => ['/index.php', '/index.php/index.php', '/index.php'],
            'the old folder' => ['/index.php', '/any/webroot/index.php', '/'],
            'a plain address' => ['/index.php', '/accounts/index.php', '/accounts/index.php'],
            'a site in a folder' => ['/books/index.php', '/books/index.php/tags', '/books/tags'],
            'another folder' => ['/books/index.php', '/other/index.php', '/other/index.php'],
        ];
    }

    #[DataProvider('addresses')]
    public function testTheFileNameIsLeftOut(string $script, string $asked, string $plain): void
    {
        self::assertSame($plain, OldAddress::plain(['REQUEST_URI' => $asked, 'SCRIPT_NAME' => $script])['REQUEST_URI']);
    }
}
