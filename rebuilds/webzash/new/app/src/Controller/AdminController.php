<?php
declare(strict_types=1);

namespace App\Controller;

use App\Model\Table\SiteSettingsTable;
use Cake\Http\Response;

/** The first page of the administration. */
final class AdminController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const string LAYOUT = 'admin';
    protected const array NEEDS = ['index' => self::ADMINISTRATOR];

    public function index(): ?Response
    {
        $this->title('Administrator Dashboard');
        if ($this->table(SiteSettingsTable::class)->row(1) === null) {
            return $this->refuse('Please update your setting first.', '/wzsettings/edit');
        }

        return null;
    }
}
