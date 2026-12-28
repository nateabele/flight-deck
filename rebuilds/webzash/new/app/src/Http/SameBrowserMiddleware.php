<?php
declare(strict_types=1);

namespace App\Http;

use Cake\Http\ServerRequest;
use Psr\Http\Message\ResponseInterface;
use Psr\Http\Message\ServerRequestInterface;
use Psr\Http\Server\MiddlewareInterface;
use Psr\Http\Server\RequestHandlerInterface;

/**
 * Ties a session to the browser that began it, so a stolen cookie is of no use in another one.
 * When the browser's name (User-Agent) differs, the session is thrown away for everybody and the
 * request goes on as a stranger's. Every address is watched, also one that does not exist.
 */
final class SameBrowserMiddleware implements MiddlewareInterface
{
    private const string BEGAN_WITH = 'browser';

    public function process(ServerRequestInterface $request, RequestHandlerInterface $handler): ResponseInterface
    {
        assert($request instanceof ServerRequest);
        $session = $request->getSession();
        $session->start();
        $browser = self::mark($request->getHeaderLine('User-Agent'));
        $beganWith = $session->read(self::BEGAN_WITH);
        if ($beganWith !== null && $beganWith !== $browser) {
            $session->destroy();
            $session->start();
            $beganWith = null;
        }
        if ($beganWith === null) {
            $session->write(self::BEGAN_WITH, $browser);
        }

        return $handler->handle($request);
    }

    /** Browsers without a name count as one and the same; the old program takes "0" for no name too. */
    private static function mark(string $browser): string
    {
        return hash('sha256', $browser === '0' ? '' : $browser);
    }
}
