/*
 * PostgreSQL's own temporal keys (WITHOUT OVERLAPS and PERIOD) work on tables
 * with SYSTEM VERSIONING.  Together they make a bitemporal table.
 */

/* For the scalar column in a WITHOUT OVERLAPS key */
CREATE EXTENSION btree_gist;

/* Run tests as unprivileged user */
SET ROLE TO periods_unprivileged_user;

CREATE TABLE product (
    id integer,
    valid daterange,
    price integer,
    PRIMARY KEY (id, valid WITHOUT OVERLAPS)
);
CREATE TABLE discount (
    id integer,
    valid daterange,
    product_id integer,
    percent integer,
    PRIMARY KEY (id, valid WITHOUT OVERLAPS),
    UNIQUE (product_id, valid WITHOUT OVERLAPS),
    CONSTRAINT discount_product_fkey FOREIGN KEY (product_id, PERIOD valid) REFERENCES product (id, PERIOD valid)
);
SELECT periods.add_system_time_period('product');
SELECT periods.add_system_versioning('product');
SELECT periods.add_system_time_period('discount');
SELECT periods.add_system_versioning('discount');

INSERT INTO product (id, valid, price) VALUES (1, '[2026-01-01,2027-01-01)', 10), (1, '[2027-01-01,2028-01-01)', 12);
/* This one needs both rows of the product */
INSERT INTO discount (id, valid, product_id, percent) VALUES (1, '[2026-12-01,2027-02-01)', 1, 20);

/* The keys still reject what they should */
INSERT INTO product (id, valid, price) VALUES (1, '[2026-06-01,2026-07-01)', 11); -- fails
INSERT INTO discount (id, valid, product_id, percent) VALUES (2, '[2027-12-01,2028-02-01)', 1, 20); -- fails
UPDATE product SET valid = '[2026-01-01,2026-12-15)' WHERE id = 1 AND lower(valid) = '2026-01-01'; -- fails
DELETE FROM product WHERE id = 1 AND lower(valid) = '2027-01-01'; -- fails
SELECT count(*) AS history_rows FROM product_history;

/* Split a row: the price changes for one month only */
SELECT now() AS before_split \gset
BEGIN;
DELETE FROM discount;
DELETE FROM product WHERE id = 1 AND lower(valid) = '2026-01-01';
INSERT INTO product (id, valid, price)
VALUES (1, '[2026-01-01,2026-06-01)', 10), (1, '[2026-06-01,2026-07-01)', 8), (1, '[2026-07-01,2027-01-01)', 10);
INSERT INTO discount (id, valid, product_id, percent) VALUES (1, '[2026-12-01,2027-02-01)', 1, 20);
COMMIT;
SELECT id, valid, price FROM product ORDER BY valid;
SELECT id, valid, price FROM product__as_of(:'before_split') ORDER BY valid;
SELECT id, valid, price FROM product_history ORDER BY valid;
SELECT id, valid, product_id, percent FROM discount_history ORDER BY valid;

/* The event triggers don't get in the way of DDL on the keys */
ALTER TABLE discount DROP CONSTRAINT discount_product_fkey;
BEGIN;
SELECT periods.drop_system_versioning('product');
ALTER TABLE product RENAME COLUMN valid TO validity;
ALTER TABLE product_history RENAME COLUMN valid TO validity;
SELECT periods.add_system_versioning('product');
COMMIT;
ALTER TABLE discount ADD FOREIGN KEY (product_id, PERIOD valid) REFERENCES product (id, PERIOD validity);
UPDATE product SET price = 9 WHERE price = 8;
SELECT id, validity, price FROM product_history ORDER BY validity;

SELECT periods.drop_system_versioning('discount', drop_behavior => 'CASCADE', purge => true);
SELECT periods.drop_system_versioning('product', drop_behavior => 'CASCADE', purge => true);
DROP TABLE discount;
DROP TABLE product;
TABLE periods.periods;

RESET ROLE;
DROP EXTENSION btree_gist;
