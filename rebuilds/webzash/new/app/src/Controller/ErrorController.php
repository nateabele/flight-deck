<?php
declare(strict_types=1);

namespace App\Controller;

use App\View\AppView;
use Cake\Controller\Controller;
use Cake\Event\EventInterface;

final class ErrorController extends Controller
{
    public function beforeRender(EventInterface $event): void
    {
        $this->viewBuilder()->setClassName(AppView::class)->setTemplatePath('Error')->setLayout('error');
    }
}
