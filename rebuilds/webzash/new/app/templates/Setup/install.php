<?php /** @var \App\View\AppView $this */ ?>
<p>Please enter database details for installation</p>
<p class="hint">Note : If you have a existing setup, you can enter the database details manually.</p>
<?php
echo $this->Fields->open('Wzsetup');
echo $this->element('database_fields');
echo $this->Fields->buttons('Install', ['Cancel' => '/wzsetups/index']);
echo $this->Fields->close();
