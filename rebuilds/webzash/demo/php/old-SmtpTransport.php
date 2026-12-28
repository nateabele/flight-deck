<?php
/* A page has no mail server to reach: mail is kept, and the page shows it. */
App::uses('AbstractTransport', 'Network/Email');

class SmtpTransport extends AbstractTransport {

	public function send(CakeEmail $email) {
		$body = implode("\n", (array)$email->message());
		$mail = array('to' => array_keys($email->to()), 'from' => array_keys($email->from()),
			'subject' => mb_decode_mimeheader($email->subject()), 'text' => implode("\n", (array)$email->message(CakeEmail::MESSAGE_TEXT)),
			'html' => implode("\n", (array)$email->message(CakeEmail::MESSAGE_HTML)));
		if (trim($mail['text']) === '' && trim($mail['html']) === '') {
			$mail['text'] = $body;
		}
		file_put_contents('/data/mail/' . sprintf('%04d', count(glob('/data/mail/*')) + 1) . '.json', json_encode($mail));
		return array('headers' => '', 'message' => $body);
	}
}
