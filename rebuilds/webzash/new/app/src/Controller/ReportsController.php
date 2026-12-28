<?php
declare(strict_types=1);

namespace App\Controller;

/** The list of reports. */
final class ReportsController extends AppController
{
    protected const array NEEDS = ['index' => 'access reports'];

    public function index(): void
    {
        $this->title('Reports');
    }
}
