<?php
declare(strict_types=1);

namespace App\Books;

use RuntimeException;

/** The chosen books cannot be used. The message is shown to the person, who is sent to $goTo. */
final class BooksRefused extends RuntimeException
{
    public function __construct(string $message, public readonly string $goTo = '/wzusers/account', public readonly bool $close = true)
    {
        parent::__construct($message);
    }
}
