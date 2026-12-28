<?php
declare(strict_types=1);

namespace App\Access;

/** What each role may do with the books that are open. An administrator may do everything. */
final class Roles
{
    public const array ALL = ['admin', 'manager', 'accountant', 'dataentry', 'guest'];

    private const array GUEST = [
        'view accounts chart', 'view entry', 'print entry', 'email entry', 'download entry',
    ];
    private const array DATA_ENTRY = [
        ...self::GUEST, 'add entry', 'edit entry', 'search', 'add ledger', 'edit ledger',
    ];
    private const array ACCOUNTANT = [
        ...self::DATA_ENTRY, 'delete entry', 'delete ledger', 'add group', 'edit group', 'delete group',
        'view tag', 'add tag', 'edit tag', 'delete tag', 'access reports',
    ];
    private const array MANAGER = [
        ...self::ACCOUNTANT, 'view entrytype', 'add entrytype', 'edit entrytype', 'delete entrytype',
        'view log', 'clear log', 'change account settings', 'cf account', 'backup account',
    ];

    public static function may(?string $role, string $deed): bool
    {
        return match ($role) {
            'admin' => true,
            'manager' => in_array($deed, self::MANAGER, true),
            'accountant' => in_array($deed, self::ACCOUNTANT, true),
            'dataentry' => in_array($deed, self::DATA_ENTRY, true),
            'guest' => in_array($deed, self::GUEST, true),
            default => false,
        };
    }
}
