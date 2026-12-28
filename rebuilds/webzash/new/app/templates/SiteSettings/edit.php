<?php
/** @var \App\View\AppView $this */

use App\Model\Table\SiteSettingsTable;
use App\View\Choices;

echo $this->Fields->open(SiteSettingsTable::class);
echo $this->Fields->input('sitename', ['label' => 'Sitename', 'hint' => 'Note : Sitename to use in all user registration related emails.']);
echo $this->Fields->input('drcr_toby', ['label' => 'In entries use', 'options' => Choices::SIDE_WORDS, 'hint' => 'Note : Whether to use Dr/Cr or To/By in entries.']);
echo $this->Fields->input('enable_logging', ['label' => 'Enable logging', 'type' => 'checkbox', 'hint' => 'Note : Log changes to the accounts which can be seen in the account dashboard.']);
echo $this->Fields->input('row_count', ['label' => 'Row count', 'options' => Choices::ROWS_PER_PAGE, 'hint' => 'Note : Number of rows to show at a time.']);
echo $this->Fields->input('user_registration', ['label' => 'User can create accounts', 'type' => 'checkbox']);
echo $this->Fields->input('admin_verification', ['label' => 'Administrator approval is required for activating user accounts', 'type' => 'checkbox']);
echo $this->Fields->input('email_verification', ['label' => 'Email verification required for activating user accounts', 'type' => 'checkbox']);
echo '<fieldset><legend>Outgoing Email</legend>';
echo $this->Fields->input('email_protocol', ['label' => 'Protocol', 'options' => Choices::MAIL_PROTOCOLS]);
echo $this->Fields->input('email_host', ['label' => 'Hostname']);
echo $this->Fields->input('email_port', ['label' => 'Port']);
echo $this->Fields->input('email_tls', ['label' => 'Use TLS', 'type' => 'checkbox']);
echo $this->Fields->input('email_username', ['label' => 'Username']);
echo $this->Fields->input('email_password', ['label' => 'Password', 'type' => 'password', 'attributes' => ['autocomplete' => 'off']]);
echo $this->Fields->input('email_from', ['label' => 'From']);
echo '</fieldset>';
echo $this->Fields->buttons('Submit', ['Cancel' => '/admin/index']);
echo $this->Fields->close();
