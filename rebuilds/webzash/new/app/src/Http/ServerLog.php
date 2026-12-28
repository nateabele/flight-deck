<?php
declare(strict_types=1);

namespace App\Http;

use Cake\Log\Engine\BaseLog;
use Stringable;

/** Writes problems to the web server's own error log. */
final class ServerLog extends BaseLog
{
    public function log($level, string|Stringable $message, array $context = []): void
    {
        error_log("$level: " . $this->interpolate($message, $context));
    }
}
