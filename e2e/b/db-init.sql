-- e2e：k3s 节点本机上的共用库 appdb。表分属不同服务，billing_invoices 不属于任何测试 repo
CREATE DATABASE IF NOT EXISTS appdb;
CREATE USER IF NOT EXISTS 'ops'@'127.0.0.1' IDENTIFIED BY 'ops-dev-pw';
CREATE USER IF NOT EXISTS 'app'@'%' IDENTIFIED BY 'app-dev-pw';
GRANT ALL ON appdb.* TO 'ops'@'127.0.0.1';
GRANT SELECT, INSERT, UPDATE, DELETE ON appdb.* TO 'app'@'%';
USE appdb;
CREATE TABLE IF NOT EXISTS myapp_items (id INT PRIMARY KEY AUTO_INCREMENT, name VARCHAR(64) NOT NULL, price_cents INT NOT NULL, active TINYINT NOT NULL DEFAULT 1);
CREATE TABLE IF NOT EXISTS myapp_orders (id INT PRIMARY KEY AUTO_INCREMENT, item_id INT NOT NULL, qty INT NOT NULL, created_at DATETIME DEFAULT CURRENT_TIMESTAMP, FOREIGN KEY (item_id) REFERENCES myapp_items(id));
CREATE TABLE IF NOT EXISTS pyapp_notes (id INT PRIMARY KEY AUTO_INCREMENT, body TEXT);
CREATE TABLE IF NOT EXISTS billing_invoices (id INT PRIMARY KEY AUTO_INCREMENT, order_id INT NOT NULL, amount_cents INT NOT NULL);
INSERT INTO pyapp_notes (body) VALUES ('hello'), ('world');
INSERT INTO billing_invoices (order_id, amount_cents) VALUES (1, 500), (2, 900);
