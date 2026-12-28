<?php
declare(strict_types=1);

namespace App\View;

use Cake\View\View;

/**
 * @property \App\View\Helper\FieldsHelper $Fields
 * @property \App\View\Helper\PageHelper $Page
 * @property \Cake\View\Helper\HtmlHelper $Html
 */
final class AppView extends View
{
    public function initialize(): void
    {
        $this->addHelper('Html');
        $this->addHelper('Fields');
        $this->addHelper('Page');
    }
}
