<?php
declare(strict_types=1);

// 'area' => ['page' => [controller, action]]. Read by routes.php.
return [
    'dashboard' => ['index' => ['Dashboard', 'index']],
    'accounts' => ['index' => ['Accounts', 'index'], 'show' => ['Accounts', 'show']],
    'admin' => ['index' => ['Admin', 'index']],
    'wzusers' => [
        // People manage users (administrators).
        'index' => ['Users', 'index'], 'add' => ['Users', 'add'], 'edit' => ['Users', 'edit'],
        'delete' => ['Users', 'delete'], 'resetpass' => ['Users', 'resetpass'],
        // Signing in and out, and choosing the books to work on.
        'login' => ['Login', 'login'], 'tplogin' => ['Login', 'tplogin'], 'logout' => ['Login', 'logout'],
        'account' => ['Login', 'account'],
        // Making an account for oneself.
        'register' => ['Registration', 'register'], 'verify' => ['Registration', 'verify'],
        'resend' => ['Registration', 'resend'], 'forgot' => ['Registration', 'forgot'],
        // One's own details.
        'profile' => ['Profile', 'profile'], 'changepass' => ['Profile', 'changepass'], 'first' => ['Profile', 'first'],
    ],
    'wzaccounts' => [
        'index' => ['BooksAdmin', 'index'], 'create' => ['BooksAdmin', 'create'], 'add' => ['BooksAdmin', 'add'],
        'edit' => ['BooksAdmin', 'edit'], 'update' => ['BooksAdmin', 'update'], 'delete' => ['BooksAdmin', 'delete'],
    ],
    'wzsettings' => ['index' => ['SiteSettings', 'index'], 'edit' => ['SiteSettings', 'edit'], 'sysinfo' => ['SiteSettings', 'sysinfo']],
    'wzsetups' => [
        'index' => ['Setup', 'index'], 'install' => ['Setup', 'install'], 'upgrade' => ['Setup', 'upgrade'],
        'checkOkToInstall' => ['Setup', 'checkOkToInstall'],
    ],
    'entries' => [
        'index' => ['Entries', 'index'], 'view' => ['Entries', 'view'],
        'add' => ['EntryForms', 'add'], 'edit' => ['EntryForms', 'edit'], 'delete' => ['EntryForms', 'delete'], 'addrow' => ['EntryForms', 'addrow'],
        'printpreview' => ['EntryCopies', 'printpreview'], 'email' => ['EntryCopies', 'email'], 'download' => ['EntryCopies', 'file'],
    ],
    'groups' => ['index' => ['Groups', 'index'], 'add' => ['Groups', 'add'], 'edit' => ['Groups', 'edit'], 'delete' => ['Groups', 'delete']],
    'ledgers' => ['index' => ['Ledgers', 'index'], 'add' => ['Ledgers', 'add'], 'edit' => ['Ledgers', 'edit'], 'delete' => ['Ledgers', 'delete'], 'cl' => ['Ledgers', 'cl']],
    'tags' => ['index' => ['Tags', 'index'], 'add' => ['Tags', 'add'], 'edit' => ['Tags', 'edit'], 'delete' => ['Tags', 'delete']],
    'entrytypes' => ['index' => ['Entrytypes', 'index'], 'add' => ['Entrytypes', 'add'], 'edit' => ['Entrytypes', 'edit'], 'delete' => ['Entrytypes', 'delete']],
    'reports' => [
        'index' => ['Reports', 'index'],
        'balancesheet' => ['BalanceSheet', 'balancesheet'], 'profitloss' => ['ProfitLoss', 'profitloss'],
        'trialbalance' => ['TrialBalance', 'trialbalance'], 'ledgerstatement' => ['LedgerStatement', 'ledgerstatement'],
        'ledgerentries' => ['LedgerEntries', 'ledgerentries'], 'reconciliation' => ['Reconciliation', 'reconciliation'],
    ],
    'search' => ['index' => ['Search', 'index']],
    'settings' => [
        'index' => ['Settings', 'index'], 'account' => ['Settings', 'account'], 'cf' => ['CarryForward', 'cf'],
        'email' => ['Settings', 'email'], 'printer' => ['Settings', 'printer'], 'backup' => ['Settings', 'backup'], 'lock' => ['Settings', 'lock'],
    ],
    'logs' => ['index' => ['Logs', 'index'], 'clear' => ['Logs', 'clear']],
    'help' => ['index' => ['Help', 'index']],
];
