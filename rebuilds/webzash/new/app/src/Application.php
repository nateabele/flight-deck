<?php
declare(strict_types=1);

namespace App;

use App\Http\FormDataMiddleware;
use App\Http\SameBrowserMiddleware;
use Cake\Error\Middleware\ErrorHandlerMiddleware;
use Cake\Http\BaseApplication;
use Cake\Http\MiddlewareQueue;
use Cake\Routing\Middleware\AssetMiddleware;
use Cake\Routing\Middleware\RoutingMiddleware;

final class Application extends BaseApplication
{
    public function middleware(MiddlewareQueue $middlewareQueue): MiddlewareQueue
    {
        return $middlewareQueue
            ->add(new ErrorHandlerMiddleware(\Cake\Core\Configure::read('Error'), $this))
            ->add(new AssetMiddleware())
            ->add(new SameBrowserMiddleware())
            ->add(new RoutingMiddleware($this))
            ->add(new FormDataMiddleware());
    }
}
