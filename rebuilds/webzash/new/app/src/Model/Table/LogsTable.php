<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;
use Cake\Http\ServerRequest;

final class LogsTable extends BooksTable
{
    public const string FORM = 'Log';

    protected function baseName(): string
    {
        return 'logs';
    }

    protected function rules(): array
    {
        return [
            'level' => [
                Rule::must('notBlank', 'Level cannot be empty'),
                Rule::must('inList', 'Invalid value for level', [1, 2, 3]),
            ],
            'date' => [
                Rule::must('notBlank', 'Date cannot be empty'),
            ],
            'host_ip' => [
                Rule::must('ip', 'Invalid IP address'),
            ],
            'user' => [
                Rule::must('maxLength', 'Username cannot be more than 100 characters', 100),
            ],
            'url' => [
                Rule::must('url', 'Invalid URL'),
            ],
            'user_agent' => [
                Rule::must('maxLength', 'User agent cannot be more than 100 characters', 255),
            ],
            'message' => [
                Rule::must('maxLength', 'Message cannot be more than 255 characters', 255),
            ],
        ];
    }

    /** Notes what somebody did. $level: 1 done, 2 notice, 3 failure. Does nothing when the site keeps no log. */
    public function note(string $message, int $level, ServerRequest $request): bool
    {
        $session = $request->getSession();
        if ((int)$session->read('site.enable_logging') !== 1) {
            return true;
        }

        return $this->add([
            'level' => (string)$level,
            'date' => date('Y-m-d H:i:s'),
            'host_ip' => $request->getEnv('REMOTE_ADDR'),
            'user' => $session->read('person.username'),
            'url' => $request->scheme() . '://' . $request->host() . explode('?', (string)$request->getEnv('REQUEST_URI'))[0],
            'user_agent' => substr($request->getHeaderLine('User-Agent'), 0, 100),
            'message' => substr($message, 0, 255),
        ]) !== null;
    }
}
