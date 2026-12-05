-- 一批下架商品，用来测 /items 只返回上架的
INSERT INTO myapp_items (name, price_cents, active) VALUES ("durian", 3000, 0), ("elderberry", 900, 0);
