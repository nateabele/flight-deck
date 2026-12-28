<?php
declare(strict_types=1);

namespace App\Mail;

use Cake\Mailer\AbstractTransport;
use Cake\Mailer\Mailer;
use Cake\Mailer\Transport\MailTransport;
use Cake\Mailer\Transport\SmtpTransport;
use Throwable;

/** Sends one mail, as text and as HTML, the way the site's or the books' mail settings say. */
final class Post
{
    /**
     * @param array<string, ?string> $settings a row with email_protocol, email_host, email_port, email_tls,
     *   email_username, email_password and email_from (site settings, or the settings of the books)
     * @param string $template name of the two files in templates/email/html and templates/email/text
     * @param array<string, mixed> $vars
     * @return bool false when it could not be sent
     */
    public static function send(array $settings, string $to, string $subject, string $template, array $vars): bool
    {
        try {
            $mailer = new Mailer();
            $mailer
                ->setTransport(self::transport($settings))
                // Old behaviour kept: the login of the mail server is the sender, whatever it is
                // (bugs-found.json: mail-sender-is-login).
                ->setFrom([(string)$settings['email_username'] => (string)$settings['email_from']])
                ->setTo($to)
                ->setSubject($subject)
                ->setEmailFormat('both');
            $mailer->viewBuilder()->setTemplate($template)->setLayout('mail')->setVars($vars);
            $mailer->deliver();
        } catch (Throwable) {
            return false;
        }

        return true;
    }

    /** @param array<string, ?string> $settings */
    private static function transport(array $settings): AbstractTransport
    {
        if ($settings['email_protocol'] === 'Mail') {
            return new MailTransport();
        }

        return new SmtpTransport([
            'host' => $settings['email_host'],
            'port' => (int)$settings['email_port'],
            'username' => $settings['email_username'],
            'password' => $settings['email_password'],
            'tls' => $settings['email_tls'] === '1',
        ]);
    }
}
