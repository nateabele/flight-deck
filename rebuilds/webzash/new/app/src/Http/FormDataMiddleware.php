<?php
declare(strict_types=1);

namespace App\Http;

use Cake\Http\Exception\BadRequestException;
use Cake\Http\Exception\NotFoundException;
use Cake\Http\ServerRequest;
use Cake\Utility\Hash;
use Psr\Http\Message\ResponseInterface;
use Psr\Http\Message\ServerRequestInterface;
use Psr\Http\Server\MiddlewareInterface;
use Psr\Http\Server\RequestHandlerInterface;

/**
 * Reads the two things that are written in the program's own way:
 *
 * - Form fields are named data[Tag][title]; they are read as getData('Tag.title').
 * - Parts of the address written name:value (/entries/index/show:receipt/page:2) become the
 *   'named' request parameter; what is left stays in 'pass', the action's arguments.
 *   ids[]:1/ids[]:2 and tag:1/tag:2 make lists.
 */
final class FormDataMiddleware implements MiddlewareInterface
{
    public function process(ServerRequestInterface $request, RequestHandlerInterface $handler): ResponseInterface
    {
        assert($request instanceof ServerRequest);
        // A PATCH never had its fields read. Browsers do not send one.
        $body = $request->getEnv('ORIGINAL_REQUEST_METHOD') === 'PATCH' ? [] : $request->getParsedBody();
        if (is_array($body)) {
            unset($body['_method']);
            if (isset($body['data']) && is_array($body['data'])) {
                $data = $body['data'];
                unset($body['data']);
                $body = Hash::merge($body, $data);
            }
            $request = $request->withParsedBody($body);
        }

        self::refuseUnreadable($request->getUri()->getPath());

        // Two leading segments are the area and the page; '/tags' alone has neither arguments.
        $segments = array_slice(explode('/', trim(urldecode($request->getUri()->getPath()), '/')), 2);
        [$pass, $named] = self::split($segments);

        return $handler->handle($request->withParam('pass', $pass)->withParam('named', $named));
    }

    /**
     * @param list<string> $segments
     * @return array{list<string>, array<string, mixed>}
     */
    public static function split(array $segments): array
    {
        $pass = $named = [];
        foreach ($segments as $segment) {
            if ($segment === '') {
                continue;
            }
            if (str_contains($segment, ':')) {
                [$name, $value] = explode(':', $segment, 2);
                if (preg_match_all('/\[([A-Za-z0-9_-]+)?\]/', $name, $keys)) {
                    $name = strstr($name, '[', true);
                    foreach (array_reverse($keys[1]) as $key) {
                        $value = $key === '' ? [$value] : [$key => $value];
                    }
                }
                $named = array_merge_recursive($named, [$name => $value]);
            } else {
                $pass[] = $segment;
            }
        }

        return [$pass, $named];
    }

    /**
     * Old behaviour kept: an address with a slash or a percent sign inside one of its parts is not
     * answered, because the old web server decodes the address twice (bugs-found.json: search-slash-404).
     */
    private static function refuseUnreadable(string $path): void
    {
        $once = rawurldecode($path);
        if (preg_match('/%(?:2f|00)/i', $path . $once) === 1) {
            throw new NotFoundException();
        }
        if (preg_match('/%(?![0-9a-f]{2})/i', $once) === 1) {
            throw new BadRequestException();
        }
    }
}
