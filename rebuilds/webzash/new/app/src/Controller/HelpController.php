<?php
declare(strict_types=1);

namespace App\Controller;

/** Where to find help. */
final class HelpController extends AppController
{
    protected const array NEEDS = ['index' => self::SIGNED_IN];

    public function index(): void
    {
        $this->title('Help');
    }
}
