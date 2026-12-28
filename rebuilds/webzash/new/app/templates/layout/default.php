<?php
/**
 * The pages that work on the open books.
 *
 * @var \App\View\AppView $this
 * @var string $title
 */
$this->assign('header', $this->element('navigation'));
$this->assign('aside', $this->element('open_books'));
$this->assign('footer', $this->element('shortcuts'));
echo $this->element('frame');
