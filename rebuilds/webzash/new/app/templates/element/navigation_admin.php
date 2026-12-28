<?php
/** @var \App\View\AppView $this */
if ($this->getRequest()->getSession()->read('person.role') !== 'admin') {
    return;
}
?>
<nav id="menu" class="menu-items">
    <ul>
        <li><a href="/admin/index">Administrator Dashboard</a></li>
    </ul>
    <ul>
        <li><a class="button light" href="/dashboard/index">Accounts</a></li>
        <li><?= $this->element('profile_menu') ?></li>
    </ul>
</nav>
