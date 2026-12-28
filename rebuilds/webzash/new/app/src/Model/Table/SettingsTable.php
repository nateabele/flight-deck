<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Books\Dates;
use App\Model\Rules\Rule;
use Cake\ORM\TableRegistry;

final class SettingsTable extends BooksTable
{
    public const string FORM = 'Setting';

    protected function baseName(): string
    {
        return 'settings';
    }

    protected function rules(): array
    {
        return [
            'id' => [
                Rule::must('notBlank', 'Settings id cannot be empty'),
                Rule::must('inList', 'Invalid value for settings id', ['1']),
            ],
            'name' => [
                Rule::must('notBlank', 'Company / Personal Name name cannot be empty'),
                Rule::must('maxLength', 'Company / Personal Name name cannot be more than 255 characters', 255),
            ],
            'address' => [
                Rule::may('maxLength', 'Account address cannot be more than 255 characters', 255)->whenSent(),
            ],
            'email' => [
                Rule::may('email', 'Invalid email address')->whenSent(),
            ],
            'fy_start' => [
                Rule::must('day', 'Invalid value for financial year start'),
            ],
            'fy_end' => [
                Rule::must('day', 'Invalid value for financial year end'),
                Rule::must($this->afterStart(...), 'Financial year end should be after financial year start'),
                Rule::must($this->coversAllEntries(...), 'Entries present beyond the financial year start and end dates')->whenChanging(),
            ],
            'currency_symbol' => [
                Rule::may('maxLength', 'Currency symbol cannot be more than 255 characters', 255),
            ],
            'currency_format' => [
                Rule::may('maxLength', 'Currency format cannot be more than 255 characters', 255),
            ],
            'decimal_places' => [
                Rule::may('inList', 'Invalid value for decimal places', ['2', '3']),
            ],
            'date_format' => [
                Rule::must('maxLength', 'Date format cannot be more than 13 characters', 13),
                Rule::must('inList', 'Invalid option for date format', ['d-M-Y|dd-M-yy', 'M-d-Y|M-dd-yy', 'Y-M-d|yy-M-dd']),
            ],
            'timezone' => [
                Rule::must('maxLength', 'Timezone cannot be more than 100 characters', 100),
                Rule::must('timezone', 'Invalid timezone format'),
            ],
            'manage_inventory' => [
                Rule::must('boolean', 'Invalid value for manage inventory'),
            ],
            'account_locked' => [
                Rule::must('boolean', 'Invalid value for lock'),
            ],
            'email_use_default' => [
                Rule::must('boolean', 'Invalid value for use default email settings'),
            ],
            'email_protocol' => [
                Rule::must('inList', 'Invalid value for email protocol', ['Smtp', 'Mail']),
            ],
            'email_host' => [
                Rule::may('maxLength', 'Hostname cannot be more than 255 characters', 255),
            ],
            'email_port' => [
                Rule::may('numeric', 'Port is not a valid number'),
                Rule::may('atLeast', 'Port should be greater than 0', 0),
                Rule::may('atMost', 'Port should be less than 65000', 65000),
                Rule::may('wholeNumber', 'Port cannot contain a decimal point'),
            ],
            'email_tls' => [
                Rule::must('boolean', 'Invalid value for Use TLS'),
            ],
            'email_username' => [
                Rule::may('maxLength', 'Username cannot be more than 255 characters', 255),
            ],
            'email_password' => [
                Rule::may('maxLength', 'Password cannot be more than 255 characters', 255),
            ],
            'email_from' => [
                Rule::may('maxLength', 'From cannot be more than 255 characters', 255),
            ],
            'print_paper_height' => [
                Rule::must('numeric', 'Height is not a valid number'),
                Rule::must('atLeast', 'Height should be more than 0', 0),
                Rule::must('atMost', 'Height should be less than 1000', 1000),
            ],
            'print_paper_width' => [
                Rule::must('numeric', 'Width is not a valid number'),
                Rule::must('atLeast', 'Width should be more than 0', 0),
                Rule::must('atMost', 'Width should be less than 1000', 1000),
            ],
            'print_margin_top' => [
                Rule::must('numeric', 'Top margin is not a valid number'),
                Rule::must('atLeast', 'Top margin should be more than 0', 0),
                Rule::must('atMost', 'Top margin should be less than 1000', 1000),
            ],
            'print_margin_bottom' => [
                Rule::must('numeric', 'Bottom margin is not a valid number'),
                Rule::must('atLeast', 'Bottom margin should be more than 0', 0),
                Rule::must('atMost', 'Bottom margin should be less than 1000', 1000),
            ],
            'print_margin_left' => [
                Rule::must('numeric', 'Left margin is not a valid number'),
                Rule::must('atLeast', 'Left margin should be more than 0', 0),
                Rule::must('atMost', 'Left margin should be less than 1000', 1000),
            ],
            'print_margin_right' => [
                Rule::must('numeric', 'Right margin is not a valid number'),
                Rule::must('atLeast', 'Right margin should be more than 0', 0),
                Rule::must('atMost', 'Right margin should be less than 1000', 1000),
            ],
            'print_orientation' => [
                Rule::must('inList', 'Invalid option for orientation', ['P', 'L']),
            ],
            'print_page_format' => [
                Rule::must('inList', 'Invalid option for page format', ['H', 'T']),
            ],
        ];
    }

    /** @param array<string, mixed> $settings */
    private function afterStart(mixed $end, array $settings): bool
    {
        return strtotime($settings['fy_start'] . ' 00:00:00') < strtotime($end . ' 00:00:00');
    }

    /** @param array<string, mixed> $settings */
    private function coversAllEntries(mixed $end, array $settings): bool
    {
        // A date nobody can read becomes an empty one, which no entry is before.
        $first = (string)Dates::toSql((string)$settings['fy_start']);
        $last = (string)Dates::toSql((string)$end);

        return TableRegistry::getTableLocator()->get(EntriesTable::class)->find()
            ->where(['OR' => ['date <' => $first, 'date >' => $last]])->count() === 0;
    }
}
