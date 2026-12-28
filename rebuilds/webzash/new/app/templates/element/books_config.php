<?php
/** The form for books on the list: what they are called and where their database is. @var \App\View\AppView $this */

use App\Model\Table\AccountsTable;

echo $this->Fields->open(AccountsTable::class);
echo $this->Fields->input('label', ['label' => 'Label', 'hint' => 'Note : It is recommended to use a descriptive label like "sample20142105" which includes both a short name and the accounting year.']);
echo $this->element('database_fields');
echo $this->Fields->input('db_settings', ['label' => 'Database settings', 'hint' => 'Note : Any additional settings to pass on to the database connection.']);
echo $this->Fields->buttons('Submit', ['Cancel' => '/wzaccounts/index']);
echo $this->Fields->close();
