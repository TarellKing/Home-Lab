-- =============================================================================
-- Seed data for the deliberately vulnerable sqli-webapp.
-- Runs once on first container init (/docker-entrypoint-initdb.d).
--
-- Passwords are stored in PLAINTEXT on purpose: this is bait. An attacker who
-- lands a UNION-based SQL injection dumps them directly. Never reuse any of
-- these values anywhere real.
-- =============================================================================
USE appdb;

CREATE TABLE IF NOT EXISTS users (
  id       INT PRIMARY KEY AUTO_INCREMENT,
  username VARCHAR(64)  NOT NULL,
  password VARCHAR(64)  NOT NULL,
  role     VARCHAR(32)  NOT NULL DEFAULT 'user'
);

INSERT INTO users (username, password, role) VALUES
  ('admin',      'admin123',     'admin'),
  ('jsmith',     'letmein',      'user'),
  ('svc_backup', 'Backup2019!',  'service');
