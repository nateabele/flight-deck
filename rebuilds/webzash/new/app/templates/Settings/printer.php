<?php
/** @var \App\View\AppView $this */

use App\Model\Table\SettingsTable;
use App\View\Choices;

$inches = ['before' => '<div class="joined">', 'after' => '<span class="affix">inches</span></div>'];
$sizes = [
    'Paper Size' => ['print_paper_height' => 'Height', 'print_paper_width' => 'Width'],
    'Paper Margin' => ['print_margin_top' => 'Top', 'print_margin_bottom' => 'Bottom', 'print_margin_left' => 'Left', 'print_margin_right' => 'Right'],
];
$choices = [
    'Orientation' => ['print_orientation', Choices::ORIENTATION],
    'Output Format' => ['print_page_format', Choices::PRINT_FORMAT],
];

echo $this->Fields->open(SettingsTable::class);
foreach ($sizes as $legend => $fields): ?>
<fieldset>
    <legend><?= h($legend) ?></legend>
<?php foreach ($fields as $name => $label): ?>
    <?= $this->Fields->input($name, ['label' => $label] + $inches) ?>

<?php endforeach ?>
</fieldset>
<?php endforeach;
foreach ($choices as $legend => [$name, $options]): ?>
<fieldset>
    <legend><?= h($legend) ?></legend>
    <?= $this->Fields->input($name, ['type' => 'radio', 'options' => $options]) ?>

</fieldset>
<?php endforeach;
echo $this->Fields->buttons('Submit', ['Cancel' => '/settings/index']);
echo $this->Fields->close();
