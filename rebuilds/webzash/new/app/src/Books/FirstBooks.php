<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\SettingsTable;
use Cake\Core\Configure;

/**
 * Fills new books with what every set of books starts from: the main groups, four entry types and
 * the settings.
 *
 * Old behaviour kept: settings that are refused leave the tables behind, and the next attempt is
 * refused because of them (bugs-found.json: bad-year-leaves-tables).
 */
final class FirstBooks
{
    /** id => [parent, name, whether it counts for the gross profit] */
    private const array GROUPS = [
        1 => [null, 'Assets', '0'],
        2 => [null, 'Liabilities and Owners Equity', '0'],
        3 => [null, 'Incomes', '0'],
        4 => [null, 'Expenses', '0'],
        5 => ['1', 'Fixed Assets', '0'],
        6 => ['1', 'Current Assets', '0'],
        7 => ['1', 'Investments', '0'],
        8 => ['2', 'Capital Account', '0'],
        9 => ['2', 'Current Liabilities', '0'],
        10 => ['2', 'Loans (Liabilities)', '0'],
        11 => ['3', 'Direct Incomes', '1'],
        12 => ['4', 'Direct Expenses', '1'],
        13 => ['3', 'Indirect Incomes', '0'],
        14 => ['4', 'Indirect Expenses', '0'],
        15 => ['3', 'Sales', '1'],
        16 => ['4', 'Purchases', '1'],
    ];

    /** id => [label, name, description, which accounts it is for (App\View\Choices::BANK_CASH)] */
    private const array ENTRY_TYPES = [
        1 => ['receipt', 'Receipt', 'Received in Bank account or Cash account', '2'],
        2 => ['payment', 'Payment', 'Payment made from Bank account or Cash account', '3'],
        3 => ['contra', 'Contra', 'Transfer between Bank account and Cash account', '4'],
        4 => ['journal', 'Journal', 'Transaction that does not involve a Bank account or Cash account', '5'],
    ];

    private const array SETTINGS = [
        'timezone' => 'UTC', 'manage_inventory' => '0', 'account_locked' => '0',
        'email_use_default' => '1', 'email_protocol' => 'Smtp', 'email_host' => '', 'email_port' => '0', 'email_tls' => '0',
        'email_username' => '', 'email_password' => '', 'email_from' => '',
        'print_paper_height' => '0', 'print_paper_width' => '0', 'print_margin_top' => '0', 'print_margin_bottom' => '0',
        'print_margin_left' => '0', 'print_margin_right' => '0', 'print_orientation' => 'P', 'print_page_format' => 'H',
        'settings' => null,
    ];

    public function __construct(private readonly NewBooks $new)
    {
    }

    public function writeRows(): void
    {
        $groups = [];
        foreach (self::GROUPS as $id => [$parent, $name, $gross]) {
            $groups[] = ['id' => (string)$id, 'parent_id' => $parent, 'name' => $name, 'code' => null, 'affects_gross' => $gross];
        }
        $types = [];
        foreach (self::ENTRY_TYPES as $id => [$label, $name, $description, $accounts]) {
            $types[] = [
                'id' => (string)$id, 'label' => $label, 'name' => $name, 'description' => $description, 'base_type' => '1',
                'numbering' => '1', 'prefix' => '', 'suffix' => '', 'zero_padding' => '0', 'restriction_bankcash' => $accounts,
            ];
        }
        $this->new->write('groups', $groups);
        $this->new->write('entrytypes', $types);
    }

    /**
     * @param array<string, string> $form name, address, email, the year and how money and dates are written
     * @return ?string why they were refused
     */
    public function writeSettings(array $form): ?string
    {
        $own = array_flip(['name', 'address', 'email', 'currency_symbol', 'currency_format', 'decimal_places', 'date_format']);
        $settings = $this->new->table(SettingsTable::class);
        $settings->add([
            'id' => '1',
            'fy_start' => Dates::toSql($form['fy_start']),
            'fy_end' => Dates::toSql($form['fy_end']),
            'database_version' => (string)Configure::read('Webzash.databaseVersion'),
        ] + array_intersect_key($form, $own) + self::SETTINGS);

        return array_first($settings->errors);
    }
}
