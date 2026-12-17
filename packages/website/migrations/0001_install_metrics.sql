-- Install metrics for the curl installer. No raw IP addresses or user agents
-- are stored: devices are a hash keyed by a random per-UTC-day salt that is
-- deleted after the next day, so hashes cannot be linked across days or
-- reversed later.
CREATE TABLE install_daily_salts (
  day TEXT PRIMARY KEY,
  salt TEXT NOT NULL
);

-- One row per GET /install.sh.
CREATE TABLE install_script_requests (
  id INTEGER PRIMARY KEY,
  ts INTEGER NOT NULL,
  day TEXT NOT NULL,
  device TEXT NOT NULL,
  client TEXT NOT NULL,
  os TEXT NOT NULL,
  arch TEXT NOT NULL,
  country TEXT NOT NULL,
  region TEXT NOT NULL,
  city TEXT NOT NULL
);
CREATE INDEX install_script_requests_ts ON install_script_requests (ts);

-- One row per completion ping sent by a successful install.
CREATE TABLE install_completions (
  id INTEGER PRIMARY KEY,
  ts INTEGER NOT NULL,
  install_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  os TEXT NOT NULL,
  arch TEXT NOT NULL,
  version TEXT NOT NULL,
  country TEXT NOT NULL,
  region TEXT NOT NULL,
  city TEXT NOT NULL
);
CREATE INDEX install_completions_ts ON install_completions (ts);
CREATE INDEX install_completions_install_id ON install_completions (install_id, ts);
