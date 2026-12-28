<?php /** @var \App\View\AppView $this */ ?>
<p>Please enter new MySQL database (should be empty) details for importing old application master data. Please note this will "NOT" affect any of the ACCOUNT data which was stored in MySQL.</p>
<?php
echo $this->Fields->open('Wzsetup', ['files' => true]);
echo $this->element('database_fields');
echo $this->Fields->input('old_sqlite', ['type' => 'file', 'label' => 'UPLOAD OLD VERSION 2.x MASTER DATA FILE named "webzash.sqlite". DEFAULT LOCATION OF THE FILE WAS "app/Plugin/Webzash/Database/webzash.sqlite"']);
echo $this->Fields->buttons('Upgrade', ['Cancel' => '/wzsetups/index']);
echo $this->Fields->close();
