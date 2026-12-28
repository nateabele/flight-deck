<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;

final class SiteSettingsTable extends MasterTable
{
    public const string FORM = 'Wzsetting';

    protected function baseName(): string
    {
        return 'wzsettings';
    }

    protected function rules(): array
    {
        return [
            'sitename' => [
                Rule::must('maxLength', 'Sitename cannot be more than 255 characters', 255),
            ],
            'drcr_toby' => [
                Rule::must('notBlank', 'For entry use cannot be empty'),
                Rule::must('inList', 'For entry use is not valid', ['drcr', 'toby']),
            ],
            'enable_logging' => [
                Rule::must('notBlank', 'Enable logging cannot be empty'),
                Rule::must('boolean', 'Invalid value for enable logging'),
            ],
            'row_count' => [
                Rule::must('numeric', 'Row count is not a valid number'),
                Rule::must('atLeast', 'Row count should be greater than 0', 0),
                Rule::must('atMost', 'Row count should be less than or equal to 100', 100),
                Rule::must('countingNumber', 'Row count cannot contain a decimal point'),
            ],
            'user_registration' => [
                Rule::must('notBlank', 'User registration cannot be empty'),
                Rule::must('boolean', 'Invalid value for user registration'),
            ],
            'admin_verification' => [
                Rule::must('notBlank', 'Admin verification cannot be empty'),
                Rule::must('boolean', 'Invalid value for admin verification'),
            ],
            'email_verification' => [
                Rule::must('notBlank', 'Email verification cannot be empty'),
                Rule::must('boolean', 'Invalid value for email verification'),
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
        ];
    }
}
