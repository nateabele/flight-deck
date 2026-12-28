SET NAMES utf8;
DROP DATABASE IF EXISTS `wzmaster`; CREATE DATABASE `wzmaster` CHARACTER SET utf8 COLLATE utf8_unicode_ci; GRANT ALL ON `wzmaster`.* TO 'webzash'@'%'; USE `wzmaster`;
CREATE TABLE `wzaccounts` (
        `id` int(11) NOT NULL AUTO_INCREMENT,
        `label` varchar(255) NOT NULL,
        `db_datasource` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_database` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_host` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_port` int(11) DEFAULT NULL,
        `db_login` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_password` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_prefix` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_persistent` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_schema` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_unixsocket` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `db_settings` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `ssl_key` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `ssl_cert` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `ssl_ca` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `hidden` int(1) NOT NULL DEFAULT '0',
        `others` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        PRIMARY KEY (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `wzusers` (
        `id` int(11) NOT NULL AUTO_INCREMENT,
        `username` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
        `password` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
        `fullname` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `email` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `timezone` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `role` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `status` int(1) NOT NULL DEFAULT '0',
        `verification_key` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `email_verified` int(1) NOT NULL DEFAULT '0',
        `admin_verified` int(1) NOT NULL DEFAULT '0',
        `retry_count` int(1) NOT NULL DEFAULT '0',
        `all_accounts` int(1) NOT NULL DEFAULT '0',
        `default_account` int(11) NOT NULL DEFAULT '0',
        `others` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        PRIMARY KEY (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `wzsettings` (
        `id` int(11) NOT NULL AUTO_INCREMENT,
        `sitename` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `drcr_toby` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `enable_logging` int(1) NOT NULL DEFAULT '0',
        `row_count` int(11) NOT NULL DEFAULT '10',
        `user_registration` int(1) NOT NULL DEFAULT '0',
        `admin_verification` int(1) NOT NULL DEFAULT '0',
        `email_verification` int(1) NOT NULL DEFAULT '0',
        `email_protocol` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `email_host` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `email_port` int(11) DEFAULT '0',
        `email_tls` int(1) DEFAULT '0',
        `email_username` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `email_password` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `email_from` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        `others` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        PRIMARY KEY (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `wzuseraccounts` (
        `id` int(11) NOT NULL AUTO_INCREMENT,
        `wzuser_id` int(11) NOT NULL,
        `wzaccount_id` int(11) NOT NULL,
        `role` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci DEFAULT NULL,
        PRIMARY KEY (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

ALTER TABLE `wzuseraccounts`
        ADD CONSTRAINT `wzuseraccounts_fk_check_wzuser_id` FOREIGN KEY (`wzuser_id`) REFERENCES `wzusers` (`id`);

ALTER TABLE `wzuseraccounts`
        ADD CONSTRAINT `wzuseraccounts_fk_check_wzaccount_id` FOREIGN KEY (`wzaccount_id`) REFERENCES `wzaccounts` (`id`);
INSERT INTO `wzaccounts` (`id`,`label`,`db_datasource`,`db_database`,`db_host`,`db_port`,`db_login`,`db_password`,`db_prefix`,`db_persistent`,`db_schema`,`db_unixsocket`,`db_settings`,`ssl_key`,`ssl_cert`,`ssl_ca`,`hidden`,`others`) VALUES (1,'acme2026','Database/Mysql','books1','db',3306,'webzash','webzash','',0,'','','','','','',0,'');
INSERT INTO `wzaccounts` (`id`,`label`,`db_datasource`,`db_database`,`db_host`,`db_port`,`db_login`,`db_password`,`db_prefix`,`db_persistent`,`db_schema`,`db_unixsocket`,`db_settings`,`ssl_key`,`ssl_cert`,`ssl_ca`,`hidden`,`others`) VALUES (2,'gulf2026','Database/Mysql','books2','db',3306,'webzash','webzash','',0,'','','','','','',0,'');
INSERT INTO `wzaccounts` (`id`,`label`,`db_datasource`,`db_database`,`db_host`,`db_port`,`db_login`,`db_password`,`db_prefix`,`db_persistent`,`db_schema`,`db_unixsocket`,`db_settings`,`ssl_key`,`ssl_cert`,`ssl_ca`,`hidden`,`others`) VALUES (3,'closed2025','Database/Mysql','books3','db',3306,'webzash','webzash','',0,'','','','','','',0,'');
INSERT INTO `wzaccounts` (`id`,`label`,`db_datasource`,`db_database`,`db_host`,`db_port`,`db_login`,`db_password`,`db_prefix`,`db_persistent`,`db_schema`,`db_unixsocket`,`db_settings`,`ssl_key`,`ssl_cert`,`ssl_ca`,`hidden`,`others`) VALUES (4,'brokenlink','Database/Mysql','nosuchdb','db',3306,'webzash','webzash','',0,'','','','','','',0,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (1,'admin','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Admin Person','admin@example.com','UTC','admin',1,'d033e22ae348aeb5660fc2140aec35850c4da997',1,1,0,1,0,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (2,'mary','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Mary Person','mary@example.com','UTC','manager',1,'5665331b9b819ac358165f8c38970dc8c7ddb47d',1,1,0,1,1,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (3,'alan','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Alan Person','alan@example.com','UTC','accountant',1,'91e38e63b890fbb214c8914809fde03c73e7f24d',1,1,0,0,0,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (4,'dora','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Dora Person','dora@example.com','UTC','dataentry',1,'7ec4fa89d0c005d7b155848254f5e7ef0897d95b',1,1,0,0,0,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (5,'gus','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Gus Person','gus@example.com','UTC','guest',1,'22b4468ae6dcf46c36c9622e292c7a3506bb0db4',1,1,0,0,0,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (6,'newbie','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Newbie Person','newbie@example.com','UTC','guest',1,'8332978fd314bd2512bc035b51109e9972cd9e1d',0,1,0,0,0,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (7,'waiting','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Waiting Person','waiting@example.com','UTC','accountant',1,'12625ba3c14eddfc43fddb76cbc069528cec8b7f',1,0,0,0,0,'');
INSERT INTO `wzusers` (`id`,`username`,`password`,`fullname`,`email`,`timezone`,`role`,`status`,`verification_key`,`email_verified`,`admin_verified`,`retry_count`,`all_accounts`,`default_account`,`others`) VALUES (8,'gone','6cbf31fd7f4862cdf26068aa25106f2d17bd7e04','Gone Person','gone@example.com','UTC','manager',0,'a6dfdeaa3a44a4c52d44284847d7160892b4017e',1,1,0,1,0,'');
INSERT INTO `wzuseraccounts` (`id`,`wzuser_id`,`wzaccount_id`,`role`) VALUES (1,3,1,'');
INSERT INTO `wzuseraccounts` (`id`,`wzuser_id`,`wzaccount_id`,`role`) VALUES (2,3,2,'');
INSERT INTO `wzuseraccounts` (`id`,`wzuser_id`,`wzaccount_id`,`role`) VALUES (3,4,1,'');
INSERT INTO `wzuseraccounts` (`id`,`wzuser_id`,`wzaccount_id`,`role`) VALUES (4,5,1,'');
INSERT INTO `wzuseraccounts` (`id`,`wzuser_id`,`wzaccount_id`,`role`) VALUES (5,5,3,'');
INSERT INTO `wzsettings` (`id`,`sitename`,`drcr_toby`,`enable_logging`,`row_count`,`user_registration`,`admin_verification`,`email_verification`,`email_protocol`,`email_host`,`email_port`,`email_tls`,`email_username`,`email_password`,`email_from`,`others`) VALUES (1,'Webzash Demo','drcr',1,10,1,0,1,'Smtp','mail',25,0,'site@example.com','secret','Webzash Site','');
DROP DATABASE IF EXISTS `books1`; CREATE DATABASE `books1` CHARACTER SET utf8 COLLATE utf8_unicode_ci; GRANT ALL ON `books1`.* TO 'webzash'@'%'; USE `books1`;
CREATE TABLE `groups` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`parent_id` bigint(18) DEFAULT '0',
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`code` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	`affects_gross` int(1) NOT NULL DEFAULT '0',
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `name` (`name`),
	UNIQUE KEY `code` (`code`),
	KEY `id` (`id`),
	KEY `parent_id` (`parent_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `ledgers` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`group_id` bigint(18) NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`code` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	`op_balance` decimal(25,2) NOT NULL DEFAULT '0.00',
	`op_balance_dc` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`type` int(2) NOT NULL DEFAULT '0',
	`reconciliation` int(1) NOT NULL DEFAULT '0',
	`notes` varchar(500) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `name` (`name`),
	UNIQUE KEY `code` (`code`),
	KEY `id` (`id`),
	KEY `group_id` (`group_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entrytypes` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`label` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`description` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`base_type` int(2) NOT NULL DEFAULT '0',
	`numbering` int(2) NOT NULL DEFAULT '1',
	`prefix` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`suffix` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`zero_padding` int(2) NOT NULL DEFAULT '0',
	`restriction_bankcash` int(2) NOT NULL DEFAULT '1',
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `label` (`label`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `tags` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`title` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`color` char(6) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`background` char(6) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `title` (`title`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entries` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`tag_id` bigint(18) DEFAULT NULL,
	`entrytype_id` bigint(18) NOT NULL,
	`number` bigint(18) DEFAULT NULL,
	`date` date NOT NULL,
	`dr_total` decimal(25,2) NOT NULL DEFAULT '0.00',
	`cr_total` decimal(25,2) NOT NULL DEFAULT '0.00',
	`narration` varchar(500) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`),
	KEY `tag_id` (`tag_id`),
	KEY `entrytype_id` (`entrytype_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entryitems` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`entry_id` bigint(18) NOT NULL,
	`ledger_id` bigint(18) NOT NULL,
	`amount` decimal(25,2) NOT NULL DEFAULT '0.00',
	`dc` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`reconciliation_date` date DEFAULT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`),
	KEY `entry_id` (`entry_id`),
	KEY `ledger_id` (`ledger_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `settings` (
	`id` int(1) NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`address` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`fy_start` date NOT NULL,
	`fy_end` date NOT NULL,
	`currency_symbol` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`currency_format` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`decimal_places` int(2) NOT NULL DEFAULT '2',
	`date_format` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`timezone` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`manage_inventory` int(1) NOT NULL DEFAULT '0',
	`account_locked` int(1) NOT NULL DEFAULT '0',
	`email_use_default` int(1) NOT NULL DEFAULT '0',
	`email_protocol` varchar(10) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_host` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_port` int(5) NOT NULL,
	`email_tls` int(1) NOT NULL DEFAULT '0',
	`email_username` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_password` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_from` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`print_paper_height` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_paper_width` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_top` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_bottom` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_left` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_right` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_orientation` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`print_page_format` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`database_version` int(10) NOT NULL,
	`settings` varchar(2048) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
ENGINE=InnoDB;

CREATE TABLE `logs` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`date` datetime NOT NULL,
	`level` int(1) NOT NULL,
	`host_ip` varchar(25) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`user` varchar(25) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`url` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`user_agent` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`message` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

ALTER TABLE `groups`
	ADD CONSTRAINT `groups_fk_check_parent_id` FOREIGN KEY (`parent_id`) REFERENCES `groups` (`id`);

ALTER TABLE `ledgers`
	ADD CONSTRAINT `ledgers_fk_check_group_id` FOREIGN KEY (`group_id`) REFERENCES `groups` (`id`);

ALTER TABLE `entries`
	ADD CONSTRAINT `entries_fk_check_entrytype_id` FOREIGN KEY (`entrytype_id`) REFERENCES `entrytypes` (`id`),
	ADD CONSTRAINT `entries_fk_check_tag_id` FOREIGN KEY (`tag_id`) REFERENCES `tags` (`id`);

ALTER TABLE `entryitems`
	ADD CONSTRAINT `entryitems_fk_check_ledger_id` FOREIGN KEY (`ledger_id`) REFERENCES `ledgers` (`id`),
	ADD CONSTRAINT `entryitems_fk_check_entry_id` FOREIGN KEY (`entry_id`) REFERENCES `entries` (`id`);

INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (1, NULL, 'Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (2, NULL, 'Liabilities and Owners Equity', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (3, NULL, 'Incomes', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (4, NULL, 'Expenses', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (5, 1, 'Fixed Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (6, 1, 'Current Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (7, 1, 'Investments', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (8, 2, 'Capital Account', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (9, 2, 'Current Liabilities', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (10, 2, 'Loans (Liabilities)', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (11, 3, 'Direct Incomes', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (12, 4, 'Direct Expenses', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (13, 3, 'Indirect Incomes', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (14, 4, 'Indirect Expenses', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (15, 3, 'Sales', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (16, 4, 'Purchases', NULL, 1);

INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (1, 'receipt', 'Receipt', 'Received in Bank account or Cash account', 1, 1, '', '', 0, 2);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (2, 'payment', 'Payment', 'Payment made from Bank account or Cash account', 1, 1, '', '', 0, 3);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (3, 'contra', 'Contra', 'Transfer between Bank account and Cash account', 1, 1, '', '', 0, 4);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (4, 'journal', 'Journal', 'Transaction that does not involve a Bank account or Cash account', 1, 1, '', '', 0, 5);

INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (17,6,'Bank Accounts','BANK',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (18,6,'Receivables & Customers','RCV',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (19,9,'Suppliers',NULL,0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (20,14,'Office','OFF',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (21,20,'Empty Group',NULL,0);
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (1,17,'First National Bank','1010','25000','D',1,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (2,17,'Savings Bank','1020','8000.5','D',1,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (3,6,'Petty Cash','1000','350.25','D',1,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (4,18,'O''Brien & Sons','C001','1200','D',0,1,'Imported from paper books');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (5,18,'Zoë Café','C002','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (6,18,'Northwind <Traders>',NULL,'450.75','D',0,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (7,19,'Paper Mill Ltd','S001','900','C',0,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (8,19,'City Power',NULL,'0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (9,5,'Delivery Van','1500','14000','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (10,7,'Bonds',NULL,'5000','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (11,8,'Owner Capital','3000','44101.50','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (12,10,'Van Loan','2500','9000','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (13,15,'Product Sales','4000','0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (14,11,'Installation Income','4100','0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (15,13,'Interest Received',NULL,'0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (16,16,'Goods Purchased','5000','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (17,12,'Freight In',NULL,'0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (18,20,'Rent','6000','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (19,20,'Stationery',NULL,'0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (20,14,'Bank Charges','6100','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (21,14,'Unused Expense',NULL,'0','D',0,0,'');
INSERT INTO `entrytypes` (`id`,`label`,`name`,`description`,`base_type`,`numbering`,`prefix`,`suffix`,`zero_padding`,`restriction_bankcash`) VALUES (5,'salesinv','Sales Invoice','Customer invoices',1,2,'INV-','/26',5,1);
INSERT INTO `entrytypes` (`id`,`label`,`name`,`description`,`base_type`,`numbering`,`prefix`,`suffix`,`zero_padding`,`restriction_bankcash`) VALUES (6,'memo','Memo','Optional number',1,3,'','',0,1);
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (1,'Audited','ffffff','2e7d32');
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (2,'Query','000000','ffeb3b');
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (3,'Q&A','ffffff','c62828');
INSERT INTO `settings` (`id`,`name`,`address`,`email`,`fy_start`,`fy_end`,`currency_symbol`,`currency_format`,`decimal_places`,`date_format`,`timezone`,`manage_inventory`,`account_locked`,`email_use_default`,`email_protocol`,`email_host`,`email_port`,`email_tls`,`email_username`,`email_password`,`email_from`,`print_paper_height`,`print_paper_width`,`print_margin_top`,`print_margin_bottom`,`print_margin_left`,`print_margin_right`,`print_orientation`,`print_page_format`,`database_version`,`settings`) VALUES (1,'Acme & Co','12 Harbour St, Springfield','books@example.com','2025-04-01','2026-03-31','$','###,###.##',2,'d-M-Y|dd-M-yy','UTC',0,0,1,'Smtp','mail',25,0,'books@example.com','secret','Books','0','0','0','0','0','0','P','H',6,NULL);
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (1,NULL,5,1,'2025-04-01','2244.33','2244.33','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (2,2,2,1,'2025-04-05','1045.51','1045.51','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (3,1,6,1,'2025-04-10','400.57','400.57','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (4,2,5,2,'2025-04-18','226.63','226.63','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (5,3,2,2,'2025-04-19','1538.80','1538.80','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (6,NULL,5,3,'2025-04-25','3393.51','3393.51','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (7,3,1,1,'2025-04-25','3747.40','3747.40','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (8,NULL,2,3,'2025-05-02','12.99','12.99','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (9,NULL,2,4,'2025-05-02','3818.60','3818.60','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (10,1,2,5,'2025-05-02','3790.51','3790.51','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (11,NULL,5,4,'2025-05-04','306.92','306.92','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (12,1,1,2,'2025-05-06','2992.86','2992.86','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (13,NULL,1,3,'2025-05-10','2845.18','2845.18','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (14,2,1,4,'2025-05-11','3842.24','3842.24','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (15,NULL,4,1,'2025-05-12','1077.68','1077.68','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (16,NULL,1,5,'2025-05-13','1883.04','1883.04','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (17,NULL,6,NULL,'2025-05-13','3483.50','3483.50','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (18,2,1,6,'2025-05-15','53.03','53.03','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (19,2,5,5,'2025-05-19','3118.38','3118.38','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (20,3,1,7,'2025-05-26','2921.39','2921.39','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (21,2,2,6,'2025-05-26','1927.97','1927.97','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (22,1,2,7,'2025-05-28','1512.02','1512.02','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (23,NULL,4,2,'2025-05-29','206.92','206.92','Cheque 1023');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (24,NULL,2,8,'2025-05-31','2922.09','2922.09','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (25,NULL,4,3,'2025-06-01','2576.18','2576.18','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (26,NULL,1,8,'2025-06-01','2557.00','2557.00','Cheque 1026');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (27,1,5,6,'2025-06-02','3641.79','3641.79','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (28,NULL,4,4,'2025-06-03','1734.94','1734.94','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (29,NULL,5,7,'2025-06-06','1502.66','1502.66','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (30,NULL,4,5,'2025-06-12','3364.81','3364.81','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (31,3,4,6,'2025-06-13','3519.63','3519.63','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (32,2,5,8,'2025-06-13','3428.29','3428.29','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (33,NULL,2,9,'2025-06-14','754.02','754.02','Cheque 1033');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (34,2,1,9,'2025-06-15','2304.70','2304.70','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (35,1,5,9,'2025-06-18','2365.50','2365.50','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (36,2,5,10,'2025-06-19','3037.31','3037.31','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (37,NULL,4,7,'2025-06-24','3315.63','3315.63','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (38,NULL,2,10,'2025-06-24','1190.89','1190.89','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (39,NULL,2,11,'2025-06-25','3131.34','3131.34','Cheque 1039');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (40,NULL,5,11,'2025-06-26','1972.75','1972.75','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (41,NULL,4,8,'2025-06-29','3056.52','3056.52','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (42,1,4,9,'2025-06-29','16.89','16.89','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (43,1,1,10,'2025-07-01','3033.06','3033.06','Cheque 1043');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (44,2,5,12,'2025-07-02','1521.63','1521.63','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (45,NULL,5,13,'2025-07-03','3578.46','3578.46','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (46,1,1,11,'2025-07-04','1411.02','1411.02','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (47,NULL,5,14,'2025-07-09','2006.28','2006.28','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (48,NULL,5,15,'2025-07-14','3989.14','3989.14','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (49,NULL,4,10,'2025-07-15','2440.64','2440.64','Cheque 1049');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (50,3,1,12,'2025-07-20','715.98','715.98','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (51,1,4,11,'2025-07-23','119.04','119.04','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (52,1,2,12,'2025-07-24','1180.62','1180.62','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (53,1,2,13,'2025-07-25','251.05','251.05','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (54,3,5,16,'2025-07-30','1558.36','1558.36','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (55,1,4,12,'2025-07-31','3606.83','3606.83','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (56,1,5,17,'2025-08-01','314.84','314.84','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (57,NULL,2,14,'2025-08-02','3078.23','3078.23','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (58,NULL,5,18,'2025-08-05','347.70','347.70','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (59,NULL,4,13,'2025-08-07','976.89','976.89','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (60,NULL,6,NULL,'2025-08-07','1296.48','1296.48','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (61,3,4,14,'2025-08-09','5.42','5.42','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (62,1,4,15,'2025-08-10','2317.72','2317.72','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (63,NULL,1,13,'2025-08-10','2265.59','2265.59','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (64,NULL,3,1,'2025-08-10','2766.00','2766.00','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (65,1,2,15,'2025-08-11','3829.56','3829.56','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (66,NULL,4,16,'2025-08-13','2327.04','2327.04','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (67,NULL,4,17,'2025-08-15','1396.75','1396.75','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (68,NULL,4,18,'2025-08-15','3670.98','3670.98','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (69,NULL,1,14,'2025-08-18','89.09','89.09','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (70,3,1,15,'2025-08-18','759.64','759.64','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (71,2,5,19,'2025-08-19','1783.35','1783.35','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (72,1,2,16,'2025-08-20','1986.56','1986.56','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (73,1,2,17,'2025-08-20','2795.53','2795.53','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (74,2,4,19,'2025-08-24','1808.40','1808.40','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (75,NULL,1,16,'2025-08-25','485.89','485.89','Cheque 1075');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (76,NULL,1,17,'2025-08-25','3569.81','3569.81','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (77,NULL,4,20,'2025-08-26','1135.65','1135.65','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (78,NULL,1,18,'2025-08-27','2774.91','2774.91','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (79,NULL,2,18,'2025-08-28','1506.28','1506.28','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (80,2,5,20,'2025-08-29','3367.54','3367.54','Cheque 1080');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (81,2,2,19,'2025-09-03','354.95','354.95','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (82,1,2,20,'2025-09-05','551.54','551.54','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (83,NULL,5,21,'2025-09-06','714.45','714.45','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (84,NULL,1,19,'2025-09-07','244.94','244.94','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (85,1,2,21,'2025-09-09','483.47','483.47','Cheque 1085');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (86,NULL,2,22,'2025-09-12','209.33','209.33','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (87,NULL,6,NULL,'2025-09-16','532.45','532.45','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (88,3,5,22,'2025-09-18','2578.61','2578.61','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (89,1,1,20,'2025-09-19','2886.76','2886.76','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (90,NULL,2,23,'2025-09-21','2770.31','2770.31','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (91,NULL,6,NULL,'2025-09-23','2468.42','2468.42','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (92,NULL,3,2,'2025-09-27','1108.14','1108.14','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (93,NULL,5,23,'2025-09-28','2687.23','2687.23','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (94,3,2,24,'2025-09-30','2264.43','2264.43','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (95,3,3,3,'2025-10-03','2405.38','2405.38','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (96,NULL,5,24,'2025-10-03','1170.10','1170.10','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (97,2,5,25,'2025-10-04','2976.52','2976.52','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (98,NULL,1,21,'2025-10-13','3597.96','3597.96','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (99,NULL,4,21,'2025-10-22','314.08','314.08','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (100,NULL,2,25,'2025-10-28','1358.92','1358.92','Cheque 10100');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (101,NULL,2,26,'2025-10-28','3966.36','3966.36','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (102,NULL,2,27,'2025-10-29','2682.79','2682.79','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (103,2,1,22,'2025-10-31','1511.80','1511.80','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (104,NULL,4,22,'2025-11-03','600.51','600.51','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (105,NULL,1,23,'2025-11-05','3145.81','3145.81','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (106,NULL,2,28,'2025-11-09','2250.32','2250.32','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (107,NULL,5,26,'2025-11-11','818.46','818.46','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (108,NULL,5,27,'2025-11-16','2410.71','2410.71','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (109,NULL,5,28,'2025-11-16','2602.07','2602.07','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (110,2,4,23,'2025-11-17','1439.20','1439.20','Cheque 10110');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (111,1,4,24,'2025-11-18','1236.32','1236.32','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (112,1,2,29,'2025-11-21','833.59','833.59','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (113,NULL,5,29,'2025-11-25','2416.45','2416.45','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (114,NULL,3,4,'2025-11-28','1866.33','1866.33','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (115,3,1,24,'2025-11-30','2910.52','2910.52','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (116,1,1,25,'2025-12-02','3876.85','3876.85','Cheque 10116');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (117,2,2,30,'2025-12-05','2384.87','2384.87','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (118,3,5,30,'2025-12-19','2787.71','2787.71','Cheque 10118');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (119,1,2,31,'2025-12-23','2521.08','2521.08','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (120,1,4,25,'2025-12-24','2530.55','2530.55','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (121,2,4,26,'2025-12-26','1507.68','1507.68','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (122,1,2,32,'2025-12-30','2477.50','2477.50','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (123,1,5,31,'2025-12-31','2267.14','2267.14','Cheque 10123');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (124,3,2,33,'2026-01-01','2064.93','2064.93','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (125,NULL,5,32,'2026-01-02','2867.74','2867.74','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (126,NULL,1,26,'2026-01-03','115.46','115.46','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (127,NULL,2,34,'2026-01-05','1357.36','1357.36','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (128,3,1,27,'2026-01-06','1559.49','1559.49','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (129,NULL,2,35,'2026-01-06','3103.35','3103.35','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (130,NULL,2,36,'2026-01-07','1130.12','1130.12','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (131,NULL,1,28,'2026-01-07','2271.87','2271.87','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (132,NULL,1,29,'2026-01-11','448.41','448.41','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (133,NULL,2,37,'2026-01-13','1090.53','1090.53','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (134,3,2,38,'2026-01-14','1192.85','1192.85','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (135,1,6,6,'2026-01-15','2491.07','2491.07','Cheque 10135');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (136,NULL,2,39,'2026-01-15','2025.70','2025.70','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (137,1,1,30,'2026-01-17','1506.93','1506.93','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (138,NULL,5,33,'2026-01-18','2757.79','2757.79','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (139,1,2,40,'2026-01-19','925.46','925.46','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (140,NULL,2,41,'2026-01-25','3566.01','3566.01','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (141,NULL,4,27,'2026-01-26','1303.25','1303.25','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (142,NULL,5,34,'2026-01-26','2754.78','2754.78','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (143,2,4,28,'2026-01-26','2976.30','2976.30','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (144,3,1,31,'2026-01-29','1032.48','1032.48','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (145,NULL,5,35,'2026-01-29','2112.27','2112.27','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (146,NULL,2,42,'2026-02-02','1343.73','1343.73','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (147,2,1,32,'2026-02-02','901.17','901.17','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (148,3,1,33,'2026-02-03','1124.67','1124.67','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (149,NULL,6,NULL,'2026-02-04','3061.72','3061.72','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (150,2,4,29,'2026-02-07','575.39','575.39','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (151,NULL,1,34,'2026-02-09','529.16','529.16','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (152,1,5,36,'2026-02-16','1753.09','1753.09','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (153,2,1,35,'2026-02-19','1778.39','1778.39','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (154,NULL,3,5,'2026-02-23','3973.24','3973.24','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (155,3,2,43,'2026-02-28','702.51','702.51','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (156,1,1,36,'2026-02-28','2568.12','2568.12','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (157,NULL,5,37,'2026-03-02','983.18','983.18','Cheque 10157');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (158,NULL,6,8,'2026-03-03','2514.46','2514.46','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (159,NULL,4,30,'2026-03-10','2383.21','2383.21','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (160,3,2,44,'2026-03-11','2129.96','2129.96','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (1,1,6,'2244.33','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (2,1,13,'2244.33','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (3,2,8,'1045.51','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (4,2,1,'1045.51','C','2025-04-13');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (5,3,20,'400.57','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (6,3,8,'400.57','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (7,4,4,'226.63','D','2025-04-22');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (8,4,13,'226.63','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (9,5,12,'1025.87','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (10,5,20,'512.93','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (11,5,1,'1538.80','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (12,6,6,'3393.51','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (13,6,13,'3393.51','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (14,7,1,'3747.40','D','2025-04-28');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (15,7,15,'2498.27','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (16,7,6,'1249.13','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (17,8,20,'8.66','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (18,8,18,'4.33','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (19,8,1,'12.99','C','2025-05-09');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (20,9,12,'3818.60','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (21,9,1,'3818.60','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (22,10,8,'3790.51','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (23,10,1,'3790.51','C','2025-05-04');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (24,11,5,'306.92','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (25,11,13,'306.92','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (26,12,3,'2992.86','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (27,12,5,'2992.86','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (28,13,1,'2845.18','D','2025-05-14');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (29,13,14,'1896.79','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (30,13,13,'948.39','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (31,14,2,'3842.24','D','2025-05-16');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (32,14,6,'2561.50','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (33,14,4,'1280.74','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (34,15,16,'1077.68','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (35,15,8,'1077.68','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (36,16,2,'1883.04','D','2025-05-16');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (37,16,4,'1883.04','C','2025-05-16');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (38,17,19,'3483.50','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (39,17,7,'3483.50','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (40,18,1,'53.03','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (41,18,13,'35.36','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (42,18,15,'17.67','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (43,19,6,'3118.38','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (44,19,13,'2078.92','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (45,19,14,'1039.46','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (46,20,2,'2921.39','D','2025-05-27');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (47,20,5,'2921.39','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (48,21,17,'1285.32','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (49,21,18,'642.65','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (50,21,1,'1927.97','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (51,22,19,'1512.02','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (52,22,3,'1512.02','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (53,23,18,'206.92','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (54,23,8,'206.92','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (55,24,16,'2922.09','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (56,24,1,'2922.09','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (57,25,16,'2576.18','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (58,25,8,'2576.18','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (59,26,3,'2557.00','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (60,26,5,'2557.00','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (61,27,5,'3641.79','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (62,27,13,'3641.79','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (63,28,18,'1734.94','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (64,28,8,'1734.94','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (65,29,5,'1502.66','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (66,29,13,'1502.66','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (67,30,16,'3364.81','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (68,30,7,'3364.81','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (69,31,17,'3519.63','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (70,31,8,'3519.63','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (71,32,6,'3428.29','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (72,32,13,'3428.29','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (73,33,18,'754.02','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (74,33,1,'754.02','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (75,34,1,'2304.70','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (76,34,5,'1536.47','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (77,34,4,'768.23','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (78,35,5,'2365.50','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (79,35,13,'2365.50','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (80,36,4,'3037.31','D','2025-06-23');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (81,36,13,'2024.88','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (82,36,14,'1012.43','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (83,37,17,'3315.63','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (84,37,8,'3315.63','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (85,38,8,'1190.89','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (86,38,1,'1190.89','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (87,39,18,'2087.56','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (88,39,19,'1043.78','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (89,39,2,'3131.34','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (90,40,6,'1972.75','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (91,40,13,'1972.75','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (92,41,17,'3056.52','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (93,41,8,'3056.52','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (94,42,16,'16.89','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (95,42,7,'16.89','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (96,43,2,'3033.06','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (97,43,14,'3033.06','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (98,44,5,'1521.63','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (99,44,13,'1521.63','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (100,45,6,'3578.46','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (101,45,13,'3578.46','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (102,46,1,'1411.02','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (103,46,4,'1411.02','C','2025-07-11');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (104,47,4,'2006.28','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (105,47,13,'2006.28','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (106,48,5,'3989.14','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (107,48,13,'3989.14','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (108,49,18,'2440.64','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (109,49,7,'2440.64','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (110,50,1,'715.98','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (111,50,4,'477.32','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (112,50,14,'238.66','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (113,51,16,'119.04','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (114,51,8,'119.04','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (115,52,18,'1180.62','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (116,52,1,'1180.62','C','2025-08-01');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (117,53,19,'251.05','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (118,53,1,'251.05','C','2025-07-30');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (119,54,6,'1558.36','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (120,54,13,'1558.36','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (121,55,16,'3606.83','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (122,55,8,'3606.83','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (123,56,6,'314.84','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (124,56,13,'209.90','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (125,56,14,'104.94','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (126,57,19,'3078.23','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (127,57,1,'3078.23','C','2025-08-03');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (128,58,5,'347.70','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (129,58,13,'231.80','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (130,58,14,'115.90','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (131,59,16,'976.89','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (132,59,7,'976.89','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (133,60,20,'1296.48','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (134,60,7,'1296.48','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (135,61,17,'5.42','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (136,61,7,'5.42','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (137,62,16,'2317.72','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (138,62,7,'2317.72','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (139,63,3,'2265.59','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (140,63,4,'1510.40','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (141,63,15,'755.19','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (142,64,3,'2766.00','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (143,64,1,'2766.00','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (144,65,16,'2553.04','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (145,65,17,'1276.52','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (146,65,1,'3829.56','C','2025-08-19');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (147,66,18,'2327.04','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (148,66,8,'2327.04','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (149,67,18,'1396.75','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (150,67,7,'1396.75','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (151,68,17,'3670.98','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (152,68,8,'3670.98','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (153,69,2,'89.09','D','2025-08-20');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (154,69,5,'89.09','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (155,70,2,'759.64','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (156,70,14,'759.64','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (157,71,6,'1783.35','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (158,71,13,'1188.90','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (159,71,14,'594.45','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (160,72,20,'1986.56','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (161,72,3,'1986.56','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (162,73,12,'1863.69','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (163,73,20,'931.84','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (164,73,3,'2795.53','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (165,74,17,'1808.40','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (166,74,7,'1808.40','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (167,75,1,'485.89','D','2025-09-02');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (168,75,4,'323.93','C','2025-08-28');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (169,75,15,'161.96','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (170,76,1,'3569.81','D','2025-09-02');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (171,76,13,'3569.81','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (172,77,16,'1135.65','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (173,77,7,'1135.65','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (174,78,1,'2774.91','D','2025-08-28');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (175,78,14,'1849.94','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (176,78,6,'924.97','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (177,79,19,'1004.19','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (178,79,18,'502.09','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (179,79,1,'1506.28','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (180,80,4,'3367.54','D','2025-09-03');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (181,80,13,'2245.03','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (182,80,14,'1122.51','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (183,81,8,'354.95','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (184,81,1,'354.95','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (185,82,7,'551.54','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (186,82,1,'551.54','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (187,83,5,'714.45','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (188,83,13,'714.45','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (189,84,1,'244.94','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (190,84,13,'163.30','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (191,84,6,'81.64','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (192,85,8,'483.47','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (193,85,1,'483.47','C','2025-09-10');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (194,86,12,'139.56','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (195,86,8,'69.77','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (196,86,1,'209.33','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (197,87,20,'532.45','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (198,87,8,'532.45','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (199,88,6,'2578.61','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (200,88,13,'2578.61','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (201,89,1,'2886.76','D','2025-09-24');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (202,89,5,'2886.76','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (203,90,18,'2770.31','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (204,90,1,'2770.31','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (205,91,20,'2468.42','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (206,91,7,'2468.42','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (207,92,3,'1108.14','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (208,92,1,'1108.14','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (209,93,5,'2687.23','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (210,93,13,'1791.49','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (211,93,14,'895.74','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (212,94,17,'1509.62','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (213,94,12,'754.81','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (214,94,2,'2264.43','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (215,95,3,'2405.38','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (216,95,1,'2405.38','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (217,96,5,'1170.10','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (218,96,13,'1170.10','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (219,97,4,'2976.52','D','2025-10-07');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (220,97,13,'1984.35','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (221,97,14,'992.17','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (222,98,1,'3597.96','D','2025-10-16');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (223,98,4,'2398.64','C','2025-10-16');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (224,98,15,'1199.32','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (225,99,16,'314.08','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (226,99,8,'314.08','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (227,100,7,'1358.92','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (228,100,1,'1358.92','C','2025-11-04');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (229,101,20,'3966.36','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (230,101,2,'3966.36','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (231,102,20,'2682.79','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (232,102,1,'2682.79','C','2025-11-01');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (233,103,1,'1511.80','D','2025-11-03');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (234,103,14,'1511.80','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (235,104,18,'600.51','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (236,104,7,'600.51','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (237,105,2,'3145.81','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (238,105,13,'3145.81','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (239,106,16,'2250.32','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (240,106,2,'2250.32','C','2025-11-13');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (241,107,4,'818.46','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (242,107,13,'545.64','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (243,107,14,'272.82','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (244,108,6,'2410.71','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (245,108,13,'1607.14','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (246,108,14,'803.57','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (247,109,5,'2602.07','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (248,109,13,'1734.72','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (249,109,14,'867.35','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (250,110,17,'1439.20','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (251,110,7,'1439.20','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (252,111,18,'1236.32','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (253,111,8,'1236.32','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (254,112,18,'833.59','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (255,112,1,'833.59','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (256,113,4,'2416.45','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (257,113,13,'1610.97','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (258,113,14,'805.48','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (259,114,3,'1866.33','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (260,114,1,'1866.33','C','2025-11-29');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (261,115,2,'2910.52','D','2025-12-04');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (262,115,14,'1940.35','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (263,115,15,'970.17','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (264,116,1,'3876.85','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (265,116,14,'2584.57','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (266,116,4,'1292.28','C','2025-12-07');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (267,117,16,'2384.87','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (268,117,1,'2384.87','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (269,118,6,'2787.71','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (270,118,13,'1858.48','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (271,118,14,'929.23','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (272,119,18,'2521.08','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (273,119,2,'2521.08','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (274,120,17,'2530.55','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (275,120,8,'2530.55','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (276,121,17,'1507.68','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (277,121,7,'1507.68','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (278,122,19,'2477.50','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (279,122,2,'2477.50','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (280,123,4,'2267.14','D','2026-01-06');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (281,123,13,'1511.43','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (282,123,14,'755.71','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (283,124,17,'1376.62','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (284,124,7,'688.31','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (285,124,2,'2064.93','C','2026-01-09');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (286,125,5,'2867.74','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (287,125,13,'2867.74','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (288,126,3,'115.46','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (289,126,5,'115.46','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (290,127,19,'1357.36','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (291,127,1,'1357.36','C','2026-01-08');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (292,128,3,'1559.49','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (293,128,13,'1039.66','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (294,128,14,'519.83','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (295,129,20,'2068.90','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (296,129,7,'1034.45','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (297,129,1,'3103.35','C','2026-01-12');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (298,130,7,'1130.12','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (299,130,2,'1130.12','C','2026-01-12');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (300,131,1,'2271.87','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (301,131,6,'2271.87','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (302,132,1,'448.41','D','2026-01-12');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (303,132,15,'298.94','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (304,132,6,'149.47','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (305,133,16,'727.02','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (306,133,8,'363.51','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (307,133,1,'1090.53','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (308,134,7,'795.24','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (309,134,12,'397.61','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (310,134,1,'1192.85','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (311,135,20,'2491.07','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (312,135,7,'2491.07','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (313,136,12,'1350.47','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (314,136,8,'675.23','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (315,136,1,'2025.70','C','2026-01-21');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (316,137,1,'1506.93','D','2026-01-24');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (317,137,13,'1004.62','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (318,137,6,'502.31','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (319,138,5,'2757.79','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (320,138,13,'1838.53','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (321,138,14,'919.26','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (322,139,17,'925.46','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (323,139,1,'925.46','C','2026-01-25');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (324,140,12,'3566.01','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (325,140,1,'3566.01','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (326,141,16,'1303.25','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (327,141,7,'1303.25','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (328,142,4,'2754.78','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (329,142,13,'2754.78','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (330,143,18,'2976.30','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (331,143,7,'2976.30','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (332,144,1,'1032.48','D','2026-02-04');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (333,144,4,'1032.48','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (334,145,4,'2112.27','D','2026-02-03');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (335,145,13,'1408.18','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (336,145,14,'704.09','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (337,146,20,'1343.73','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (338,146,2,'1343.73','C','2026-02-04');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (339,147,3,'901.17','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (340,147,6,'901.17','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (341,148,1,'1124.67','D','2026-02-07');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (342,148,15,'749.78','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (343,148,5,'374.89','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (344,149,20,'3061.72','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (345,149,7,'3061.72','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (346,150,16,'575.39','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (347,150,7,'575.39','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (348,151,1,'529.16','D','2026-02-10');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (349,151,5,'529.16','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (350,152,6,'1753.09','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (351,152,13,'1168.73','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (352,152,14,'584.36','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (353,153,3,'1778.39','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (354,153,5,'1778.39','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (355,154,3,'3973.24','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (356,154,1,'3973.24','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (357,155,8,'468.34','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (358,155,19,'234.17','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (359,155,1,'702.51','C','2026-03-03');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (360,156,1,'2568.12','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (361,156,6,'2568.12','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (362,157,4,'983.18','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (363,157,13,'983.18','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (364,158,20,'2514.46','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (365,158,8,'2514.46','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (366,159,18,'2383.21','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (367,159,8,'2383.21','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (368,160,17,'1419.98','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (369,160,12,'709.98','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (370,160,2,'2129.96','C',NULL);
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (1,'2026-03-02 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 1');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (2,'2026-03-03 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 2');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (3,'2026-03-04 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 3');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (4,'2026-03-05 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 4');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (5,'2026-03-06 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 5');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (6,'2026-03-07 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 6');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (7,'2026-03-08 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 7');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (8,'2026-03-09 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 8');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (9,'2026-03-10 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 9');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (10,'2026-03-11 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 10');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (11,'2026-03-12 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 11');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (12,'2026-03-13 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 12');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (13,'2026-03-01 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 13');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (14,'2026-03-02 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 14');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (15,'2026-03-03 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 15');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (16,'2026-03-04 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 16');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (17,'2026-03-05 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 17');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (18,'2026-03-06 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 18');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (19,'2026-03-07 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 19');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (20,'2026-03-08 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 20');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (21,'2026-03-09 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 21');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (22,'2026-03-10 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 22');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (23,'2026-03-11 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 23');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (24,'2026-03-12 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 24');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (25,'2026-03-13 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 25');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (26,'2026-03-01 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 26');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (27,'2026-03-02 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 27');
DROP DATABASE IF EXISTS `books2`; CREATE DATABASE `books2` CHARACTER SET utf8 COLLATE utf8_unicode_ci; GRANT ALL ON `books2`.* TO 'webzash'@'%'; USE `books2`;
CREATE TABLE `groups` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`parent_id` bigint(18) DEFAULT '0',
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`code` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	`affects_gross` int(1) NOT NULL DEFAULT '0',
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `name` (`name`),
	UNIQUE KEY `code` (`code`),
	KEY `id` (`id`),
	KEY `parent_id` (`parent_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `ledgers` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`group_id` bigint(18) NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`code` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	`op_balance` decimal(25,3) NOT NULL DEFAULT '0.00',
	`op_balance_dc` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`type` int(2) NOT NULL DEFAULT '0',
	`reconciliation` int(1) NOT NULL DEFAULT '0',
	`notes` varchar(500) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `name` (`name`),
	UNIQUE KEY `code` (`code`),
	KEY `id` (`id`),
	KEY `group_id` (`group_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entrytypes` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`label` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`description` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`base_type` int(2) NOT NULL DEFAULT '0',
	`numbering` int(2) NOT NULL DEFAULT '1',
	`prefix` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`suffix` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`zero_padding` int(2) NOT NULL DEFAULT '0',
	`restriction_bankcash` int(2) NOT NULL DEFAULT '1',
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `label` (`label`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `tags` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`title` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`color` char(6) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`background` char(6) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `title` (`title`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entries` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`tag_id` bigint(18) DEFAULT NULL,
	`entrytype_id` bigint(18) NOT NULL,
	`number` bigint(18) DEFAULT NULL,
	`date` date NOT NULL,
	`dr_total` decimal(25,3) NOT NULL DEFAULT '0.00',
	`cr_total` decimal(25,3) NOT NULL DEFAULT '0.00',
	`narration` varchar(500) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`),
	KEY `tag_id` (`tag_id`),
	KEY `entrytype_id` (`entrytype_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entryitems` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`entry_id` bigint(18) NOT NULL,
	`ledger_id` bigint(18) NOT NULL,
	`amount` decimal(25,3) NOT NULL DEFAULT '0.00',
	`dc` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`reconciliation_date` date DEFAULT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`),
	KEY `entry_id` (`entry_id`),
	KEY `ledger_id` (`ledger_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `settings` (
	`id` int(1) NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`address` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`fy_start` date NOT NULL,
	`fy_end` date NOT NULL,
	`currency_symbol` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`currency_format` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`decimal_places` int(2) NOT NULL DEFAULT '2',
	`date_format` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`timezone` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`manage_inventory` int(1) NOT NULL DEFAULT '0',
	`account_locked` int(1) NOT NULL DEFAULT '0',
	`email_use_default` int(1) NOT NULL DEFAULT '0',
	`email_protocol` varchar(10) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_host` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_port` int(5) NOT NULL,
	`email_tls` int(1) NOT NULL DEFAULT '0',
	`email_username` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_password` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_from` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`print_paper_height` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_paper_width` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_top` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_bottom` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_left` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_right` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_orientation` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`print_page_format` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`database_version` int(10) NOT NULL,
	`settings` varchar(2048) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
ENGINE=InnoDB;

CREATE TABLE `logs` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`date` datetime NOT NULL,
	`level` int(1) NOT NULL,
	`host_ip` varchar(25) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`user` varchar(25) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`url` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`user_agent` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`message` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

ALTER TABLE `groups`
	ADD CONSTRAINT `groups_fk_check_parent_id` FOREIGN KEY (`parent_id`) REFERENCES `groups` (`id`);

ALTER TABLE `ledgers`
	ADD CONSTRAINT `ledgers_fk_check_group_id` FOREIGN KEY (`group_id`) REFERENCES `groups` (`id`);

ALTER TABLE `entries`
	ADD CONSTRAINT `entries_fk_check_entrytype_id` FOREIGN KEY (`entrytype_id`) REFERENCES `entrytypes` (`id`),
	ADD CONSTRAINT `entries_fk_check_tag_id` FOREIGN KEY (`tag_id`) REFERENCES `tags` (`id`);

ALTER TABLE `entryitems`
	ADD CONSTRAINT `entryitems_fk_check_ledger_id` FOREIGN KEY (`ledger_id`) REFERENCES `ledgers` (`id`),
	ADD CONSTRAINT `entryitems_fk_check_entry_id` FOREIGN KEY (`entry_id`) REFERENCES `entries` (`id`);

INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (1, NULL, 'Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (2, NULL, 'Liabilities and Owners Equity', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (3, NULL, 'Incomes', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (4, NULL, 'Expenses', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (5, 1, 'Fixed Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (6, 1, 'Current Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (7, 1, 'Investments', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (8, 2, 'Capital Account', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (9, 2, 'Current Liabilities', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (10, 2, 'Loans (Liabilities)', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (11, 3, 'Direct Incomes', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (12, 4, 'Direct Expenses', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (13, 3, 'Indirect Incomes', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (14, 4, 'Indirect Expenses', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (15, 3, 'Sales', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (16, 4, 'Purchases', NULL, 1);

INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (1, 'receipt', 'Receipt', 'Received in Bank account or Cash account', 1, 1, '', '', 0, 2);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (2, 'payment', 'Payment', 'Payment made from Bank account or Cash account', 1, 1, '', '', 0, 3);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (3, 'contra', 'Contra', 'Transfer between Bank account and Cash account', 1, 1, '', '', 0, 4);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (4, 'journal', 'Journal', 'Transaction that does not involve a Bank account or Cash account', 1, 1, '', '', 0, 5);

INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (17,6,'Bank Accounts','BANK',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (18,6,'Receivables & Customers','RCV',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (19,9,'Suppliers',NULL,0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (20,14,'Office','OFF',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (21,20,'Empty Group',NULL,0);
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (1,17,'First National Bank','1010','25000','D',1,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (2,17,'Savings Bank','1020','8000.5','D',1,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (3,6,'Petty Cash','1000','350.25','D',1,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (4,18,'O''Brien & Sons','C001','1200','D',0,1,'Imported from paper books');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (5,18,'Zoë Café','C002','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (6,18,'Northwind <Traders>',NULL,'450.75','D',0,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (7,19,'Paper Mill Ltd','S001','900','C',0,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (8,19,'City Power',NULL,'0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (9,5,'Delivery Van','1500','14000','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (10,7,'Bonds',NULL,'5000','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (11,8,'Owner Capital','3000','44101.500','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (12,10,'Van Loan','2500','9000','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (13,15,'Product Sales','4000','0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (14,11,'Installation Income','4100','0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (15,13,'Interest Received',NULL,'0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (16,16,'Goods Purchased','5000','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (17,12,'Freight In',NULL,'0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (18,20,'Rent','6000','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (19,20,'Stationery',NULL,'0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (20,14,'Bank Charges','6100','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (21,14,'Unused Expense',NULL,'0','D',0,0,'');
INSERT INTO `entrytypes` (`id`,`label`,`name`,`description`,`base_type`,`numbering`,`prefix`,`suffix`,`zero_padding`,`restriction_bankcash`) VALUES (5,'salesinv','Sales Invoice','Customer invoices',1,2,'INV-','/26',5,1);
INSERT INTO `entrytypes` (`id`,`label`,`name`,`description`,`base_type`,`numbering`,`prefix`,`suffix`,`zero_padding`,`restriction_bankcash`) VALUES (6,'memo','Memo','Optional number',1,3,'','',0,1);
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (1,'Audited','ffffff','2e7d32');
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (2,'Query','000000','ffeb3b');
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (3,'Q&A','ffffff','c62828');
INSERT INTO `settings` (`id`,`name`,`address`,`email`,`fy_start`,`fy_end`,`currency_symbol`,`currency_format`,`decimal_places`,`date_format`,`timezone`,`manage_inventory`,`account_locked`,`email_use_default`,`email_protocol`,`email_host`,`email_port`,`email_tls`,`email_username`,`email_password`,`email_from`,`print_paper_height`,`print_paper_width`,`print_margin_top`,`print_margin_bottom`,`print_margin_left`,`print_margin_right`,`print_orientation`,`print_page_format`,`database_version`,`settings`) VALUES (1,'Gulf Trading','12 Harbour St, Springfield','books@example.com','2026-01-01','2026-12-31','KD','##,###.##',3,'M-d-Y|M-dd-yy','UTC',0,0,0,'Smtp','mail',25,0,'books@example.com','secret','Books','0','0','0','0','0','0','P','H',6,NULL);
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (1,NULL,6,1,'2026-01-03','88418.655','88418.655','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (2,2,1,1,'2026-01-04','67583.000','67583.000','Cheque 102');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (3,1,3,1,'2026-01-07','109683.043','109683.043','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (4,NULL,5,1,'2026-01-08','243083.899','243083.899','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (5,3,4,1,'2026-01-09','171329.588','171329.588','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (6,NULL,2,1,'2026-01-11','92733.364','92733.364','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (7,NULL,6,2,'2026-01-11','124806.921','124806.921','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (8,3,4,2,'2026-01-13','97229.103','97229.103','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (9,3,1,2,'2026-01-17','172619.822','172619.822','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (10,2,3,2,'2026-01-17','183700.985','183700.985','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (11,NULL,2,2,'2026-01-18','8718.665','8718.665','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (12,NULL,1,3,'2026-01-22','81650.847','81650.847','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (13,NULL,2,3,'2026-01-22','23107.942','23107.942','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (14,NULL,1,4,'2026-01-23','134063.651','134063.651','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (15,2,4,3,'2026-01-23','76288.077','76288.077','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (16,NULL,6,3,'2026-01-25','182020.602','182020.602','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (17,NULL,4,4,'2026-01-27','112899.306','112899.306','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (18,2,5,2,'2026-01-29','34310.733','34310.733','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (19,NULL,5,3,'2026-02-01','125250.149','125250.149','Cheque 1019');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (20,NULL,1,5,'2026-02-05','11791.963','11791.963','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (21,3,5,4,'2026-02-07','198518.520','198518.520','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (22,NULL,6,4,'2026-02-07','61039.889','61039.889','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (23,3,1,6,'2026-02-08','145347.977','145347.977','Cheque 1023');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (24,3,4,5,'2026-02-09','148736.885','148736.885','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (25,1,5,5,'2026-02-12','213654.115','213654.115','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (26,NULL,5,6,'2026-02-12','159840.106','159840.106','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (27,NULL,2,4,'2026-02-12','60762.421','60762.421','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (28,NULL,5,7,'2026-02-13','222687.980','222687.980','Cheque 1028');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (29,3,5,8,'2026-02-15','113338.068','113338.068','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (30,2,1,7,'2026-02-16','143561.834','143561.834','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (31,NULL,1,8,'2026-02-16','145622.662','145622.662','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (32,2,5,9,'2026-02-18','95329.211','95329.211','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (33,1,2,5,'2026-02-20','69152.774','69152.774','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (34,NULL,4,6,'2026-02-20','168389.401','168389.401','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (35,NULL,2,6,'2026-02-23','127632.974','127632.974','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (36,NULL,4,7,'2026-02-24','206676.953','206676.953','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (37,1,2,7,'2026-02-26','131293.489','131293.489','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (38,3,2,8,'2026-02-28','26818.545','26818.545','Cheque 1038');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (39,NULL,4,8,'2026-03-06','236737.285','236737.285','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (40,NULL,2,9,'2026-03-06','79054.798','79054.798','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (41,1,5,10,'2026-03-06','218244.118','218244.118','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (42,2,4,9,'2026-03-06','60534.876','60534.876','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (43,2,5,11,'2026-03-07','80287.369','80287.369','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (44,1,2,10,'2026-03-10','101359.675','101359.675','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (45,1,5,12,'2026-03-11','202201.120','202201.120','O''Brien "rush" order');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (1,1,20,'88418.655','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (2,1,7,'88418.655','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (3,2,1,'67583.000','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (4,2,14,'67583.000','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (5,3,3,'109683.043','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (6,3,1,'109683.043','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (7,4,4,'243083.899','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (8,4,13,'162055.933','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (9,4,14,'81027.966','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (10,5,18,'171329.588','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (11,5,7,'171329.588','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (12,6,19,'92733.364','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (13,6,2,'92733.364','C','2026-01-18');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (14,7,19,'124806.921','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (15,7,8,'124806.921','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (16,8,16,'97229.103','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (17,8,8,'97229.103','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (18,9,1,'172619.822','D','2026-01-22');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (19,9,14,'172619.822','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (20,10,3,'183700.985','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (21,10,1,'183700.985','C','2026-01-24');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (22,11,19,'8718.665','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (23,11,1,'8718.665','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (24,12,2,'81650.847','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (25,12,13,'54433.898','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (26,12,15,'27216.949','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (27,13,16,'23107.942','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (28,13,3,'23107.942','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (29,14,1,'134063.651','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (30,14,6,'134063.651','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (31,15,18,'76288.077','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (32,15,7,'76288.077','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (33,16,19,'182020.602','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (34,16,7,'182020.602','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (35,17,16,'112899.306','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (36,17,7,'112899.306','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (37,18,5,'34310.733','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (38,18,13,'34310.733','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (39,19,4,'125250.149','D','2026-02-03');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (40,19,13,'83500.100','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (41,19,14,'41750.049','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (42,20,3,'11791.963','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (43,20,4,'11791.963','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (44,21,5,'198518.520','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (45,21,13,'132345.680','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (46,21,14,'66172.840','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (47,22,19,'61039.889','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (48,22,8,'61039.889','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (49,23,1,'145347.977','D','2026-02-11');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (50,23,15,'96898.652','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (51,23,14,'48449.325','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (52,24,18,'148736.885','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (53,24,8,'148736.885','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (54,25,5,'213654.115','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (55,25,13,'213654.115','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (56,26,6,'159840.106','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (57,26,13,'159840.106','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (58,27,12,'40508.281','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (59,27,8,'20254.140','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (60,27,1,'60762.421','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (61,28,4,'222687.980','D','2026-02-20');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (62,28,13,'222687.980','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (63,29,5,'113338.068','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (64,29,13,'113338.068','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (65,30,2,'143561.834','D','2026-02-21');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (66,30,15,'95707.890','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (67,30,13,'47853.944','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (68,31,1,'145622.662','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (69,31,15,'145622.662','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (70,32,4,'95329.211','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (71,32,13,'95329.211','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (72,33,17,'46101.850','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (73,33,8,'23050.924','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (74,33,1,'69152.774','C','2026-02-22');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (75,34,16,'168389.401','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (76,34,7,'168389.401','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (77,35,12,'127632.974','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (78,35,1,'127632.974','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (79,36,16,'206676.953','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (80,36,8,'206676.953','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (81,37,8,'131293.489','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (82,37,3,'131293.489','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (83,38,12,'17879.030','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (84,38,20,'8939.515','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (85,38,2,'26818.545','C','2026-03-07');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (86,39,16,'236737.285','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (87,39,8,'236737.285','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (88,40,16,'79054.798','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (89,40,1,'79054.798','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (90,41,6,'218244.118','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (91,41,13,'145496.079','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (92,41,14,'72748.039','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (93,42,16,'60534.876','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (94,42,7,'60534.876','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (95,43,6,'80287.369','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (96,43,13,'53524.913','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (97,43,14,'26762.456','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (98,44,12,'101359.675','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (99,44,3,'101359.675','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (100,45,6,'202201.120','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (101,45,13,'202201.120','C',NULL);
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (1,'2026-03-02 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 1');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (2,'2026-03-03 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 2');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (3,'2026-03-04 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 3');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (4,'2026-03-05 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 4');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (5,'2026-03-06 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 5');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (6,'2026-03-07 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 6');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (7,'2026-03-08 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 7');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (8,'2026-03-09 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 8');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (9,'2026-03-10 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 9');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (10,'2026-03-11 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 10');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (11,'2026-03-12 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 11');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (12,'2026-03-13 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 12');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (13,'2026-03-01 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 13');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (14,'2026-03-02 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 14');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (15,'2026-03-03 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 15');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (16,'2026-03-04 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 16');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (17,'2026-03-05 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 17');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (18,'2026-03-06 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 18');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (19,'2026-03-07 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 19');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (20,'2026-03-08 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 20');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (21,'2026-03-09 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 21');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (22,'2026-03-10 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 22');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (23,'2026-03-11 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 23');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (24,'2026-03-12 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 24');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (25,'2026-03-13 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 25');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (26,'2026-03-01 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 26');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (27,'2026-03-02 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 27');
DROP DATABASE IF EXISTS `books3`; CREATE DATABASE `books3` CHARACTER SET utf8 COLLATE utf8_unicode_ci; GRANT ALL ON `books3`.* TO 'webzash'@'%'; USE `books3`;
CREATE TABLE `groups` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`parent_id` bigint(18) DEFAULT '0',
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`code` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	`affects_gross` int(1) NOT NULL DEFAULT '0',
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `name` (`name`),
	UNIQUE KEY `code` (`code`),
	KEY `id` (`id`),
	KEY `parent_id` (`parent_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `ledgers` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`group_id` bigint(18) NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`code` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	`op_balance` decimal(25,2) NOT NULL DEFAULT '0.00',
	`op_balance_dc` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`type` int(2) NOT NULL DEFAULT '0',
	`reconciliation` int(1) NOT NULL DEFAULT '0',
	`notes` varchar(500) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `name` (`name`),
	UNIQUE KEY `code` (`code`),
	KEY `id` (`id`),
	KEY `group_id` (`group_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entrytypes` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`label` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`description` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`base_type` int(2) NOT NULL DEFAULT '0',
	`numbering` int(2) NOT NULL DEFAULT '1',
	`prefix` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`suffix` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`zero_padding` int(2) NOT NULL DEFAULT '0',
	`restriction_bankcash` int(2) NOT NULL DEFAULT '1',
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `label` (`label`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `tags` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`title` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`color` char(6) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`background` char(6) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	UNIQUE KEY `title` (`title`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entries` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`tag_id` bigint(18) DEFAULT NULL,
	`entrytype_id` bigint(18) NOT NULL,
	`number` bigint(18) DEFAULT NULL,
	`date` date NOT NULL,
	`dr_total` decimal(25,2) NOT NULL DEFAULT '0.00',
	`cr_total` decimal(25,2) NOT NULL DEFAULT '0.00',
	`narration` varchar(500) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`),
	KEY `tag_id` (`tag_id`),
	KEY `entrytype_id` (`entrytype_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `entryitems` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`entry_id` bigint(18) NOT NULL,
	`ledger_id` bigint(18) NOT NULL,
	`amount` decimal(25,2) NOT NULL DEFAULT '0.00',
	`dc` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`reconciliation_date` date DEFAULT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`),
	KEY `entry_id` (`entry_id`),
	KEY `ledger_id` (`ledger_id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

CREATE TABLE `settings` (
	`id` int(1) NOT NULL,
	`name` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`address` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`fy_start` date NOT NULL,
	`fy_end` date NOT NULL,
	`currency_symbol` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`currency_format` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`decimal_places` int(2) NOT NULL DEFAULT '2',
	`date_format` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`timezone` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`manage_inventory` int(1) NOT NULL DEFAULT '0',
	`account_locked` int(1) NOT NULL DEFAULT '0',
	`email_use_default` int(1) NOT NULL DEFAULT '0',
	`email_protocol` varchar(10) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_host` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_port` int(5) NOT NULL,
	`email_tls` int(1) NOT NULL DEFAULT '0',
	`email_username` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_password` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`email_from` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`print_paper_height` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_paper_width` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_top` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_bottom` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_left` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_margin_right` decimal(10,3) NOT NULL DEFAULT '0.0',
	`print_orientation` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`print_page_format` char(1) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`database_version` int(10) NOT NULL,
	`settings` varchar(2048) CHARACTER SET utf8 COLLATE utf8_unicode_ci NULL DEFAULT NULL,
	PRIMARY KEY(`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
ENGINE=InnoDB;

CREATE TABLE `logs` (
	`id` bigint(18) NOT NULL AUTO_INCREMENT,
	`date` datetime NOT NULL,
	`level` int(1) NOT NULL,
	`host_ip` varchar(25) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`user` varchar(25) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`url` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`user_agent` varchar(100) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	`message` varchar(255) CHARACTER SET utf8 COLLATE utf8_unicode_ci NOT NULL,
	PRIMARY KEY (`id`),
	UNIQUE KEY `unique_id` (`id`),
	KEY `id` (`id`)
) DEFAULT CHARSET=utf8,
COLLATE=utf8_unicode_ci,
AUTO_INCREMENT=1,
ENGINE=InnoDB;

ALTER TABLE `groups`
	ADD CONSTRAINT `groups_fk_check_parent_id` FOREIGN KEY (`parent_id`) REFERENCES `groups` (`id`);

ALTER TABLE `ledgers`
	ADD CONSTRAINT `ledgers_fk_check_group_id` FOREIGN KEY (`group_id`) REFERENCES `groups` (`id`);

ALTER TABLE `entries`
	ADD CONSTRAINT `entries_fk_check_entrytype_id` FOREIGN KEY (`entrytype_id`) REFERENCES `entrytypes` (`id`),
	ADD CONSTRAINT `entries_fk_check_tag_id` FOREIGN KEY (`tag_id`) REFERENCES `tags` (`id`);

ALTER TABLE `entryitems`
	ADD CONSTRAINT `entryitems_fk_check_ledger_id` FOREIGN KEY (`ledger_id`) REFERENCES `ledgers` (`id`),
	ADD CONSTRAINT `entryitems_fk_check_entry_id` FOREIGN KEY (`entry_id`) REFERENCES `entries` (`id`);

INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (1, NULL, 'Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (2, NULL, 'Liabilities and Owners Equity', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (3, NULL, 'Incomes', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (4, NULL, 'Expenses', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (5, 1, 'Fixed Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (6, 1, 'Current Assets', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (7, 1, 'Investments', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (8, 2, 'Capital Account', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (9, 2, 'Current Liabilities', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (10, 2, 'Loans (Liabilities)', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (11, 3, 'Direct Incomes', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (12, 4, 'Direct Expenses', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (13, 3, 'Indirect Incomes', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (14, 4, 'Indirect Expenses', NULL, 0);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (15, 3, 'Sales', NULL, 1);
INSERT INTO `groups` (`id`, `parent_id`, `name`, `code`, `affects_gross`) VALUES (16, 4, 'Purchases', NULL, 1);

INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (1, 'receipt', 'Receipt', 'Received in Bank account or Cash account', 1, 1, '', '', 0, 2);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (2, 'payment', 'Payment', 'Payment made from Bank account or Cash account', 1, 1, '', '', 0, 3);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (3, 'contra', 'Contra', 'Transfer between Bank account and Cash account', 1, 1, '', '', 0, 4);
INSERT INTO `entrytypes` (`id`, `label`, `name`, `description`, `base_type`, `numbering`, `prefix`, `suffix`, `zero_padding`, `restriction_bankcash`) VALUES (4, 'journal', 'Journal', 'Transaction that does not involve a Bank account or Cash account', 1, 1, '', '', 0, 5);

INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (17,6,'Bank Accounts','BANK',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (18,6,'Receivables & Customers','RCV',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (19,9,'Suppliers',NULL,0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (20,14,'Office','OFF',0);
INSERT INTO `groups` (`id`,`parent_id`,`name`,`code`,`affects_gross`) VALUES (21,20,'Empty Group',NULL,0);
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (1,17,'First National Bank','1010','25000','D',1,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (2,17,'Savings Bank','1020','8000.5','D',1,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (3,6,'Petty Cash','1000','350.25','D',1,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (4,18,'O''Brien & Sons','C001','1200','D',0,1,'Imported from paper books');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (5,18,'Zoë Café','C002','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (6,18,'Northwind <Traders>',NULL,'450.75','D',0,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (7,19,'Paper Mill Ltd','S001','900','C',0,1,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (8,19,'City Power',NULL,'0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (9,5,'Delivery Van','1500','14000','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (10,7,'Bonds',NULL,'5000','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (11,8,'Owner Capital','3000','44001.50','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (12,10,'Van Loan','2500','9000','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (13,15,'Product Sales','4000','0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (14,11,'Installation Income','4100','0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (15,13,'Interest Received',NULL,'0','C',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (16,16,'Goods Purchased','5000','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (17,12,'Freight In',NULL,'0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (18,20,'Rent','6000','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (19,20,'Stationery',NULL,'0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (20,14,'Bank Charges','6100','0','D',0,0,'');
INSERT INTO `ledgers` (`id`,`group_id`,`name`,`code`,`op_balance`,`op_balance_dc`,`type`,`reconciliation`,`notes`) VALUES (21,14,'Unused Expense',NULL,'0','D',0,0,'');
INSERT INTO `entrytypes` (`id`,`label`,`name`,`description`,`base_type`,`numbering`,`prefix`,`suffix`,`zero_padding`,`restriction_bankcash`) VALUES (5,'salesinv','Sales Invoice','Customer invoices',1,2,'INV-','/26',5,1);
INSERT INTO `entrytypes` (`id`,`label`,`name`,`description`,`base_type`,`numbering`,`prefix`,`suffix`,`zero_padding`,`restriction_bankcash`) VALUES (6,'memo','Memo','Optional number',1,3,'','',0,1);
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (1,'Audited','ffffff','2e7d32');
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (2,'Query','000000','ffeb3b');
INSERT INTO `tags` (`id`,`title`,`color`,`background`) VALUES (3,'Q&A','ffffff','c62828');
INSERT INTO `settings` (`id`,`name`,`address`,`email`,`fy_start`,`fy_end`,`currency_symbol`,`currency_format`,`decimal_places`,`date_format`,`timezone`,`manage_inventory`,`account_locked`,`email_use_default`,`email_protocol`,`email_host`,`email_port`,`email_tls`,`email_username`,`email_password`,`email_from`,`print_paper_height`,`print_paper_width`,`print_margin_top`,`print_margin_bottom`,`print_margin_left`,`print_margin_right`,`print_orientation`,`print_page_format`,`database_version`,`settings`) VALUES (1,'Old Year','12 Harbour St, Springfield','books@example.com','2024-04-01','2025-03-31','','##,##.##',2,'Y-M-d|yy-M-dd','UTC',0,1,1,'Smtp','mail',25,0,'books@example.com','secret','Books','0','0','0','0','0','0','P','H',6,NULL);
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (1,3,4,1,'2024-04-03','28.27','28.27','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (2,1,2,1,'2024-04-24','25362.00','25362.00','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (3,1,2,2,'2024-05-15','36463.30','36463.30','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (4,NULL,2,3,'2024-05-22','33229.87','33229.87','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (5,3,5,1,'2024-05-24','47146.03','47146.03','Cheque 105');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (6,3,5,2,'2024-05-28','31158.73','31158.73','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (7,NULL,1,1,'2024-06-12','28259.62','28259.62','Cheque 107');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (8,3,1,2,'2024-06-14','19399.10','19399.10','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (9,2,2,4,'2024-06-19','9646.56','9646.56','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (10,1,4,2,'2024-07-04','87402.46','87402.46','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (11,NULL,1,3,'2024-07-24','62424.99','62424.99','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (12,2,5,3,'2024-07-31','44127.28','44127.28','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (13,2,5,4,'2024-08-18','48160.76','48160.76','Cheque 1013');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (14,NULL,5,5,'2024-08-26','5068.11','5068.11','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (15,3,5,6,'2024-09-07','40862.25','40862.25','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (16,NULL,5,7,'2024-09-24','62785.71','62785.71','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (17,NULL,6,NULL,'2024-10-01','590.86','590.86','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (18,NULL,4,3,'2024-11-07','58452.03','58452.03','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (19,NULL,5,8,'2024-11-13','16093.45','16093.45','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (20,2,5,9,'2024-12-07','54448.06','54448.06','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (21,3,2,5,'2024-12-07','53114.67','53114.67','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (22,2,2,6,'2024-12-09','7028.62','7028.62','Monthly order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (23,NULL,2,7,'2024-12-24','13606.76','13606.76','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (24,NULL,6,NULL,'2025-01-07','57509.45','57509.45','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (25,2,4,4,'2025-01-13','72692.89','72692.89','Ref XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (26,2,1,4,'2025-01-17','15608.00','15608.00','');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (27,NULL,5,10,'2025-02-21','14758.67','14758.67','Paid at counter <cash>');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (28,NULL,4,5,'2025-02-24','8312.84','8312.84','Façade repair');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (29,1,4,6,'2025-03-03','30420.44','30420.44','O''Brien "rush" order');
INSERT INTO `entries` (`id`,`tag_id`,`entrytype_id`,`number`,`date`,`dr_total`,`cr_total`,`narration`) VALUES (30,1,5,11,'2025-03-26','74539.19','74539.19','');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (1,1,18,'28.27','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (2,1,8,'28.27','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (3,2,12,'16908.00','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (4,2,7,'8454.00','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (5,2,1,'25362.00','C','2024-04-25');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (6,3,20,'24308.87','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (7,3,19,'12154.43','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (8,3,3,'36463.30','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (9,4,18,'33229.87','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (10,4,1,'33229.87','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (11,5,5,'47146.03','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (12,5,13,'47146.03','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (13,6,4,'31158.73','D','2024-05-29');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (14,6,13,'20772.49','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (15,6,14,'10386.24','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (16,7,1,'28259.62','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (17,7,15,'18839.75','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (18,7,6,'9419.87','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (19,8,1,'19399.10','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (20,8,15,'12932.74','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (21,8,5,'6466.36','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (22,9,18,'9646.56','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (23,9,1,'9646.56','C','2024-06-27');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (24,10,17,'87402.46','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (25,10,8,'87402.46','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (26,11,3,'62424.99','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (27,11,14,'41616.66','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (28,11,13,'20808.33','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (29,12,6,'44127.28','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (30,12,13,'29418.19','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (31,12,14,'14709.09','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (32,13,4,'48160.76','D','2024-08-26');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (33,13,13,'48160.76','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (34,14,6,'5068.11','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (35,14,13,'5068.11','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (36,15,4,'40862.25','D','2024-09-10');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (37,15,13,'40862.25','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (38,16,4,'62785.71','D','2024-09-27');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (39,16,13,'62785.71','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (40,17,20,'590.86','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (41,17,7,'590.86','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (42,18,16,'58452.03','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (43,18,7,'58452.03','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (44,19,5,'16093.45','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (45,19,13,'16093.45','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (46,20,6,'54448.06','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (47,20,13,'54448.06','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (48,21,19,'35409.78','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (49,21,8,'17704.89','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (50,21,1,'53114.67','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (51,22,16,'7028.62','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (52,22,2,'7028.62','C','2024-12-15');
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (53,23,18,'13606.76','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (54,23,3,'13606.76','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (55,24,20,'57509.45','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (56,24,8,'57509.45','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (57,25,17,'72692.89','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (58,25,8,'72692.89','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (59,26,3,'15608.00','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (60,26,6,'10405.34','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (61,26,13,'5202.66','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (62,27,5,'14758.67','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (63,27,13,'9839.12','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (64,27,14,'4919.55','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (65,28,17,'8312.84','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (66,28,7,'8312.84','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (67,29,18,'30420.44','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (68,29,7,'30420.44','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (69,30,6,'74539.19','D',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (70,30,13,'49692.80','C',NULL);
INSERT INTO `entryitems` (`id`,`entry_id`,`ledger_id`,`amount`,`dc`,`reconciliation_date`) VALUES (71,30,14,'24846.39','C',NULL);
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (1,'2026-03-02 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 1');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (2,'2026-03-03 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 2');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (3,'2026-03-04 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 3');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (4,'2026-03-05 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 4');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (5,'2026-03-06 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 5');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (6,'2026-03-07 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 6');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (7,'2026-03-08 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 7');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (8,'2026-03-09 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 8');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (9,'2026-03-10 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 9');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (10,'2026-03-11 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 10');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (11,'2026-03-12 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 11');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (12,'2026-03-13 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 12');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (13,'2026-03-01 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 13');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (14,'2026-03-02 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 14');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (15,'2026-03-03 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 15');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (16,'2026-03-04 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 16');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (17,'2026-03-05 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 17');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (18,'2026-03-06 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 18');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (19,'2026-03-07 01:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 19');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (20,'2026-03-08 02:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 20');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (21,'2026-03-09 03:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 21');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (22,'2026-03-10 04:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 22');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (23,'2026-03-11 05:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 23');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (24,'2026-03-12 06:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 24');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (25,'2026-03-13 07:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 25');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (26,'2026-03-01 08:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 26');
INSERT INTO `logs` (`id`,`date`,`level`,`host_ip`,`user`,`url`,`user_agent`,`message`) VALUES (27,'2026-03-02 00:15:00',1,'10.0.0.5','admin','http://books.example/webzash/entries','Mozilla','Added Journal entry numbered 27');
DROP DATABASE IF EXISTS `fresh1`; CREATE DATABASE `fresh1` CHARACTER SET utf8 COLLATE utf8_unicode_ci; GRANT ALL ON `fresh1`.* TO 'webzash'@'%'; USE `fresh1`;
DROP DATABASE IF EXISTS `fresh2`; CREATE DATABASE `fresh2` CHARACTER SET utf8 COLLATE utf8_unicode_ci; GRANT ALL ON `fresh2`.* TO 'webzash'@'%'; USE `fresh2`;
