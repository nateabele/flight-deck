<?php
declare(strict_types=1);

namespace App\Setup;

use Exception;

/** Why the setup stopped, in words for the person at the form. */
final class SetupRefused extends Exception
{
    /** @var list<string> */
    public readonly array $reasons;

    public function __construct(string ...$reasons)
    {
        $this->reasons = array_values($reasons);
        parent::__construct(implode(' ', $reasons));
    }
}
