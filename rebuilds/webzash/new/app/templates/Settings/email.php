<?php
/** @var \App\View\AppView $this */

use App\Model\Table\SettingsTable;
use App\View\Choices;

$others = 'SettingEmailProtocol SettingEmailHost SettingEmailPort SettingEmailTls SettingEmailUsername SettingEmailPassword SettingEmailFrom';

echo $this->Fields->open(SettingsTable::class);
echo $this->Fields->input('email_use_default', [
    'type' => 'checkbox',
    'label' => 'Use default email settings',
    'hint' => 'Note : If selected the default email settings in the Administer > General Settings will be used.',
    'attributes' => ['data-disables' => $others],
]);
echo $this->Fields->input('email_protocol', ['label' => 'Protocol', 'options' => Choices::MAIL_PROTOCOLS]);
echo $this->Fields->input('email_host', ['label' => 'Hostname']);
echo $this->Fields->input('email_port', ['label' => 'Port']);
echo $this->Fields->input('email_tls', ['type' => 'checkbox', 'label' => 'Use TLS']);
echo $this->Fields->input('email_username', ['label' => 'Username']);
// Old behaviour kept: the password is written in the page (bugs-found.json: mail-password-in-page).
echo $this->Fields->input('email_password', ['type' => 'password', 'label' => 'Password']);
echo $this->Fields->input('email_from', ['label' => 'From']);
echo $this->Fields->buttons('Submit', ['Cancel' => '/settings/index']);
echo $this->Fields->close();
