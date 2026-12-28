<?php
declare(strict_types=1);

namespace App\Model\Rules;

use Closure;

/**
 * One check on one field of a row, with the message shown when it fails. A table lists them in
 * the order they are tried; the first failure of a field is the one people see.
 */
final readonly class Rule
{
    /**
     * @param string|Closure(mixed, array<string, mixed>): bool $check a method of Checks, 'isUnique', or a function of (value, row)
     * @param list<mixed> $args
     * @param bool $mayBeEmpty an empty value passes and ends the checks of this field
     * @param bool $required the field must be in the row at all
     * @param ?bool $onlyWhenChanging true: only for rows that exist; false: only for new ones
     */
    private function __construct(
        public string|Closure $check,
        public string $message,
        public array $args = [],
        public bool $mayBeEmpty = false,
        public bool $required = true,
        public ?bool $onlyWhenChanging = null,
    ) {
    }

    /** The field must be filled in and pass. */
    public static function must(string|Closure $check, string $message, mixed ...$args): self
    {
        return new self($check, $message, array_values($args));
    }

    /** The field must be sent, may be empty, and must pass when it is not. */
    public static function may(string|Closure $check, string $message, mixed ...$args): self
    {
        return new self($check, $message, array_values($args), mayBeEmpty: true);
    }

    /** The same rule, for rows that already exist only. */
    public function whenChanging(): self
    {
        return new self($this->check, $this->message, $this->args, $this->mayBeEmpty, $this->required, true);
    }

    /** The same rule, passing when the field was not sent. */
    public function whenSent(): self
    {
        return new self($this->check, $this->message, $this->args, $this->mayBeEmpty, false, $this->onlyWhenChanging);
    }
}
