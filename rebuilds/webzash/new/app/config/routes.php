<?php
declare(strict_types=1);

/*
 * Every address of the program, one line per page: 'address' => [controller, action].
 * The addresses are the ones people have bookmarked for years. Anything behind the action,
 * such as /entries/view/12 or /entries/index/show:receipt/page:2, reaches the action as
 * arguments; the name:value parts are read with AppController::named().
 *
 * An area may start with a capital, as in /Accounts/show, and a page may have any, as in
 * /accounts/Show. AppController tells such addresses apart by 'capitalArea' and 'capital'.
 */

use Cake\Routing\Route\Route;
use Cake\Routing\RouteBuilder;

$pages = require __DIR__ . '/pages.php';

return function (RouteBuilder $routes) use ($pages): void {
    $routes->setRouteClass(Route::class);
    $routes->connect('/', ['controller' => 'Dashboard', 'action' => 'index', 'area' => 'dashboard', 'page' => 'index']);
    foreach ($pages as $area => $actions) {
        foreach ([$area => [], ucfirst($area) => ['capitalArea' => true]] as $written => $more) {
            foreach ($actions as $page => [$controller, $action]) {
                $to = compact('controller', 'action', 'area', 'page') + $more;
                $routes->connect("/$written/$page/*", $to);
                if ($page === 'index') {
                    $routes->connect("/$written", $to);
                }
                $routes->connect("/$written/{page}/*", ['capital' => true] + $more + compact('controller', 'action', 'area'), ['page' => "(?i:$page)"]);
            }
            // An address below a known area that names no page. The area's own checks still come
            // first, so somebody without open books is sent to choose some before seeing "not found".
            [$controller] = reset($actions);
            $routes->connect("/$written/*", ['controller' => $controller, 'action' => 'nothingHere', 'area' => $area, 'page' => 'nothingHere'] + $more);
        }
    }
};
