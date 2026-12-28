<?php
declare(strict_types=1);

namespace App\Controller;

use App\Http\UnreadableAddress;
use App\View\AppView;
use Cake\Controller\Controller;
use Cake\Event\EventInterface;

final class ErrorController extends Controller
{
    public function beforeRender(EventInterface $event): void
    {
        $this->viewBuilder()->setClassName(AppView::class)->setTemplatePath('Error')->setLayout('error');
        // The program never saw such an address: messages wait for the next page.
        $this->set('showsMessages', !$this->viewBuilder()->getVar('error') instanceof UnreadableAddress);
    }
}
