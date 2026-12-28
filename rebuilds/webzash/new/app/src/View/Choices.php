<?php
declare(strict_types=1);

namespace App\View;

/** The fixed choices of the program's forms: stored value => what people read. */
final class Choices
{
    public const array USER_STATUS = ['0' => 'Disabled', '1' => 'Enabled'];

    public const array ROLES = [
        'admin' => 'Administrator', 'manager' => 'Manager', 'accountant' => 'Accountant',
        'dataentry' => 'Data entry operator', 'guest' => 'Guest',
    ];

    /** For choosing; DATABASES_KNOWN names all that may be stored. */
    public const array DATABASES = ['Database/Mysql' => 'MySQL', 'Database/Postgres' => 'Postgres SQL (UNSUPPORTED)'];
    public const array DATABASES_KNOWN = [
        'Database/Mysql' => 'MySQL', 'Database/Sqlserver' => 'MS SQL Server', 'Database/Postgres' => 'Postgres SQL (BETA)',
    ];

    public const array ROWS_PER_PAGE = ['10' => '10', '25' => '25', '50' => '50', '100' => '100'];
    public const array SIDE_WORDS = ['drcr' => 'Dr / Cr', 'toby' => 'To / By'];
    public const array PROFIT = ['1' => 'Gross Profit & Loss', '0' => 'Net Profit & Loss'];
    public const array NUMBERING = ['1' => 'Auto', '2' => 'Manual (required)', '3' => 'Manual (optional)'];

    public const array BANK_CASH = [
        '1' => 'Unrestricted',
        '2' => 'Atleast one Bank or Cash account must be present on Debit side',
        '3' => 'Atleast one Bank or Cash account must be present on Credit side',
        '4' => 'Only Bank or Cash account can be present on both Debit and Credit side',
        '5' => 'Only Non Bank or Non Cash account can be present on both Debit and Credit side',
    ];

    public const array RANGES = [
        '1' => 'Equal to', '2' => 'Less than or Equal to', '3' => 'Greater than or equal to', '4' => 'In between',
    ];

    // Old behaviour kept: "Potrait" is what the page has always said (bugs-found.json: potrait).
    public const array ORIENTATION = ['P' => 'Potrait', 'L' => 'Landscape'];
    public const array PRINT_FORMAT = ['H' => 'HTML', 'T' => 'Text'];
    public const array MAIL_PROTOCOLS = ['Smtp' => 'smtp', 'Mail' => 'mail'];

    /** PHP's way | the date picker's way of writing the format. */
    public const array DATE_FORMATS = [
        'd-M-Y|dd-M-yy' => 'Day-Month-Year', 'M-d-Y|M-dd-yy' => 'Month-Day-Year', 'Y-M-d|yy-M-dd' => 'Year-Month-Day',
    ];

    public const array DECIMAL_PLACES = ['2' => '2', '3' => '3'];
    public const array CURRENCY_FORMATS = ['none' => '(NONE)', '##,###.##' => '##,###.##', '##,##.##' => '##,##.##', '###,###.##' => '###,###.##'];

    /** What a stored value is called; 'ERROR' for one that should not be there. @param array<int|string, string> $choices */
    public static function name(array $choices, ?string $value): string
    {
        return $choices[(string)$value] ?? 'ERROR';
    }
}
