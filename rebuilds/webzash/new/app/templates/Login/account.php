<?php
/**
 * @var \App\View\AppView $this
 * @var string $now the label of the open books
 * @var array<string, string> $choices
 * @var bool $anyBooks
 */

$isAdmin = $this->getRequest()->getSession()->read('person.role') === 'admin';

if (!$anyBooks || count($choices) < 2) {
    echo '<p>', match (true) {
        !$anyBooks && $isAdmin => 'Sorry, no accounts are available. Please create a new account <a href="/wzaccounts/create">here</a>.',
        !$anyBooks => 'Sorry, no accounts are available. Please contact your administrator.',
        $isAdmin => 'Sorry, you do not have access to any accounts. You can manage your accounts <a href="/wzaccounts/index">here</a>.',
        default => 'Sorry, you do not have access to any accounts. Please contact your administrator.',
    }, '</p>';

    return;
}

echo $this->Fields->open('Wzuser');
echo '<p>Currently active account : "', h($now), '"</p>';
echo $this->Fields->input('wzaccount_id', [
    'label' => 'Select account',
    'options' => $choices,
    'hint' => 'Note : If you wish to use multiple accounts simultaneously, please use different browsers for each. Also, please select (NONE) if you wish to deactivate all accounts.',
]);
echo $this->Fields->buttons('Activate', ['Cancel' => '/dashboard/index']);
echo $this->Fields->close();
