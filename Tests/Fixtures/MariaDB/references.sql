-- Foreign keys that leave the current database. `customers` exists in two databases
-- with different rows, so a statement without its database qualifier is caught.
CREATE DATABASE refs_crm;
CREATE DATABASE refs_private;
CREATE DATABASE refs_shop;

CREATE TABLE refs_crm.customers (
    id INT NOT NULL PRIMARY KEY,
    name VARCHAR(80) NOT NULL,
    segment VARCHAR(20) NOT NULL DEFAULT 'retail',
    KEY ix_crm_segment (segment)
) ENGINE=InnoDB;
CREATE TABLE refs_crm.regions (
    country CHAR(2) NOT NULL,
    code VARCHAR(8) NOT NULL,
    name VARCHAR(80) NOT NULL,
    PRIMARY KEY (country, code)
) ENGINE=InnoDB;
CREATE TABLE refs_crm.contacts (
    id INT NOT NULL PRIMARY KEY,
    customer_id INT NOT NULL,
    CONSTRAINT fk_contact_customer FOREIGN KEY (customer_id) REFERENCES refs_crm.customers (id)
) ENGINE=InnoDB;
CREATE TABLE refs_private.ledgers (id INT NOT NULL PRIMARY KEY, secret VARCHAR(80)) ENGINE=InnoDB;
CREATE TABLE refs_shop.customers (id INT NOT NULL PRIMARY KEY, name VARCHAR(80) NOT NULL) ENGINE=InnoDB;
CREATE TABLE refs_shop.orders (
    id INT NOT NULL PRIMARY KEY,
    customer_id INT NULL,
    local_customer_id INT NULL,
    region_country CHAR(2) NULL,
    region_code VARCHAR(8) NULL,
    ledger_id INT NULL,
    parent_id INT NULL,
    CONSTRAINT fk_order_customer FOREIGN KEY (customer_id) REFERENCES refs_crm.customers (id),
    CONSTRAINT fk_order_ledger FOREIGN KEY (ledger_id) REFERENCES refs_private.ledgers (id),
    CONSTRAINT fk_order_local FOREIGN KEY (local_customer_id) REFERENCES refs_shop.customers (id),
    CONSTRAINT fk_order_parent FOREIGN KEY (parent_id) REFERENCES refs_shop.orders (id),
    CONSTRAINT fk_order_region FOREIGN KEY (region_country, region_code) REFERENCES refs_crm.regions (country, code)
) ENGINE=InnoDB;
CREATE TRIGGER refs_crm.customers_guard BEFORE UPDATE ON refs_crm.customers FOR EACH ROW SET NEW.name = TRIM(NEW.name);

INSERT INTO refs_crm.customers (id, name) VALUES (1, 'CRM Alice'), (5, 'CRM Bob'), (7, 'CRM Carol');
INSERT INTO refs_crm.regions VALUES ('CZ', 'JM', 'South Moravia'), ('CZ', 'PR', 'Prague'), ('SK', 'PR', 'Presov'), ('AT', 'W', 'Vienna');
INSERT INTO refs_crm.contacts VALUES (1, 5);
INSERT INTO refs_private.ledgers VALUES (1, 'not for browser');
INSERT INTO refs_shop.customers VALUES (1, 'Shop Alice'), (5, 'Shop Bob');
INSERT INTO refs_shop.orders VALUES
    (1, 5, 1, 'CZ', 'PR', 1, NULL),
    (2, 7, 5, 'SK', 'PR', NULL, 1),
    (3, NULL, NULL, 'CZ', NULL, NULL, 1);
ANALYZE TABLE refs_crm.regions;

GRANT ALL PRIVILEGES ON `refs\_shop`.* TO 'browser'@'%';
GRANT SELECT ON `refs\_crm`.* TO 'browser'@'%';
GRANT INSERT, UPDATE, DELETE, TRIGGER ON refs_crm.customers TO 'browser'@'%';
