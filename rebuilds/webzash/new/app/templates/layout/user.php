<?php
/** Nobody is signed in yet. @var \App\View\AppView $this */
$this->assign('header', $this->element('navigation_visitor'));
$this->assign('bodyClass', 'narrow');
echo $this->element('frame');
