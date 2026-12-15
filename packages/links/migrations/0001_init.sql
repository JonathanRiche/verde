CREATE TABLE devices (
  id               TEXT PRIMARY KEY,        -- dev_<32 hex>, sha256 of the device secret
  created_at       INTEGER NOT NULL,        -- unix ms
  created_ip_hash  TEXT NOT NULL,
  last_seen_at     INTEGER NOT NULL,
  status           TEXT NOT NULL DEFAULT 'active',  -- active | blocked
  status_reason    TEXT
);

CREATE TABLE links (
  slug             TEXT PRIMARY KEY,
  kind             TEXT NOT NULL,           -- site | file
  title            TEXT,
  owner_type       TEXT NOT NULL DEFAULT 'device',  -- device | account (reserved)
  device_id        TEXT NOT NULL REFERENCES devices(id),
  account_id       TEXT,                    -- reserved for the account tier
  plan             TEXT NOT NULL DEFAULT 'free',
  status           TEXT NOT NULL,           -- pending | active | disabled | deleted | expired
  status_reason    TEXT,                    -- e.g. 'auto:reports', 'admin:phishing'
  storage_prefix   TEXT NOT NULL,           -- 'free/<slug>/' (account: 'acct/<slug>/')
  primary_path     TEXT,                    -- kind=file: the file; kind=site: resolved root HTML
  file_count       INTEGER NOT NULL,
  total_bytes      INTEGER NOT NULL,
  created_at       INTEGER NOT NULL,
  activated_at     INTEGER,
  expires_at       INTEGER,                 -- NULL = no expiry (account tier only)
  created_ip_hash  TEXT NOT NULL,
  report_count     INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX links_device_created ON links(device_id, created_at);
CREATE INDEX links_ip_created     ON links(created_ip_hash, created_at);
CREATE INDEX links_status_expires ON links(status, expires_at);

CREATE TABLE files (
  slug          TEXT NOT NULL REFERENCES links(slug),
  path          TEXT NOT NULL,
  size          INTEGER NOT NULL,
  sha256        TEXT NOT NULL,
  content_type  TEXT NOT NULL,              -- server-derived
  uploaded_at   INTEGER,
  PRIMARY KEY (slug, path)
);

CREATE TABLE reports (
  id                TEXT PRIMARY KEY,
  slug              TEXT NOT NULL,
  reason            TEXT NOT NULL,
  details           TEXT,
  contact           TEXT,
  reporter_ip_hash  TEXT NOT NULL,
  created_at        INTEGER NOT NULL,
  status            TEXT NOT NULL DEFAULT 'open',   -- open | actioned | dismissed
  UNIQUE (slug, reporter_ip_hash)
);

CREATE TABLE audit_log (
  id      INTEGER PRIMARY KEY AUTOINCREMENT,
  at      INTEGER NOT NULL,
  actor   TEXT NOT NULL,        -- 'admin', 'system:cron', 'system:reports', device id
  action  TEXT NOT NULL,        -- create, finalize, delete, disable, enable, block_device, expire
  target  TEXT NOT NULL,
  detail  TEXT
);
