<?php
/** How to reach a database: for setup, new books and the next year. Needs an open form. @var \App\View\AppView $this */

use App\View\Choices;

$this->Html->script('database-fields', ['block' => true, 'defer' => true]);

echo $this->Fields->input('db_datasource', ['label' => 'Database type', 'options' => Choices::DATABASES]);
echo $this->Fields->input('db_database', ['label' => 'Database name']);
echo $this->Fields->input('db_schema', ['label' => 'Database schema', 'hint' => 'Note : Database schema is required for Postgres database connection. Leave it blank for MySQL connections.']);
echo $this->Fields->input('db_host', ['label' => 'Database host', 'default' => $host ?? null]);
echo $this->Fields->input('db_port', ['label' => 'Database port', 'default' => $port ?? null]);
echo $this->Fields->input('db_login', ['label' => 'Database login', 'attributes' => ['autocomplete' => 'off']]);
echo $this->Fields->input('db_password', ['label' => 'Database password', 'type' => 'password', 'attributes' => ['autocomplete' => 'off']]);
echo $this->Fields->input('db_prefix', ['label' => 'Database table prefix', 'hint' => 'Note : Database table prefix to use (optional). All tables for this account will be created with this prefix, useful if you have only one database available and want to use multiple accounts.']);
echo $this->Fields->input('db_persistent', ['label' => 'Use persistent connection', 'type' => 'checkbox']);
