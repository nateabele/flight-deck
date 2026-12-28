<?php
declare(strict_types=1);

namespace App\Http;

use Cake\Http\Exception\HttpException;

/** An address the old web server turned away itself, before the program saw it. */
final class UnreadableAddress extends HttpException
{
}
