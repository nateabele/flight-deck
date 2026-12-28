<?php
declare(strict_types=1);

namespace Cake\Mailer\Transport;

use Cake\Mailer\AbstractTransport;
use Cake\Mailer\Message;

/* A page has no mail server to reach: mail is kept, and the page shows it. */
class KeepMail extends AbstractTransport
{
    public function send(Message $message): array
    {
        $n = count(glob('/data/mail/*') ?: []) + 1;
        file_put_contents(sprintf('/data/mail/%04d.json', $n), json_encode([
            'to' => array_keys($message->getTo()), 'from' => array_keys($message->getFrom()),
            'subject' => mb_decode_mimeheader($message->getSubject()), 'text' => $message->getBodyText(), 'html' => $message->getBodyHtml(),
        ]));

        return ['headers' => '', 'message' => $message->getBodyText()];
    }
}
