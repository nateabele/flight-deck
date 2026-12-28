<?php
/** Used for adding and for editing. @var \App\View\AppView $this */

use App\Model\Table\TagsTable;

echo $this->Fields->open(TagsTable::class);
echo $this->Fields->input('title', ['label' => 'Title']);
echo $this->Fields->input('color', ['label' => 'Color', 'class' => 'pick-color']);
echo $this->Fields->input('background', ['label' => 'Background', 'class' => 'pick-color']);
echo $this->Fields->buttons('Submit', ['Cancel' => '/tags/index']);
echo $this->Fields->close();
