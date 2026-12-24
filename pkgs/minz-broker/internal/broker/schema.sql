CREATE TABLE generations (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  generation_hash BLOB NOT NULL UNIQUE,
  started_at INTEGER NOT NULL
) STRICT;

CREATE TABLE recoveries (
  recovery_id TEXT PRIMARY KEY,
  generation_hash BLOB NOT NULL REFERENCES generations(generation_hash),
  started_at INTEGER NOT NULL,
  resumed_at INTEGER
) STRICT;

CREATE UNIQUE INDEX one_open_recovery ON recoveries((resumed_at IS NULL)) WHERE resumed_at IS NULL;

CREATE TABLE agents (
  id TEXT PRIMARY KEY,
  frozen_at INTEGER,
  freeze_id TEXT UNIQUE,
  consecutive_denials INTEGER NOT NULL DEFAULT 0,
  consecutive_unapproved INTEGER NOT NULL DEFAULT 0,
  cooldown_until INTEGER NOT NULL DEFAULT 0
) STRICT;

CREATE TABLE manifests (
  sha256 TEXT PRIMARY KEY,
  release_seq INTEGER NOT NULL,
  host TEXT NOT NULL,
  commit_id TEXT NOT NULL,
  toplevel TEXT NOT NULL,
  received_at INTEGER NOT NULL,
  UNIQUE (release_seq, host)
) STRICT;

CREATE TABLE requests (
  id TEXT PRIMARY KEY,
  requester_id TEXT NOT NULL REFERENCES agents(id),
  action TEXT NOT NULL,
  params TEXT NOT NULL,
  target_hosts TEXT NOT NULL,
  reason TEXT NOT NULL,
  review TEXT NOT NULL,
  nonce BLOB NOT NULL UNIQUE,
  digest BLOB NOT NULL UNIQUE,
  state TEXT NOT NULL CHECK (state IN ('pending','approved','executed','expired','denied','frozen')),
  outcome TEXT CHECK (outcome IN ('running','ok','failed','rolled_back','unknown')),
  notified INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  approved_at INTEGER,
  executed_at INTEGER,
  finished_at INTEGER,
  credential_id TEXT,
  result TEXT,
  CHECK ((state = 'executed') = (outcome IS NOT NULL))
) STRICT;

CREATE UNIQUE INDEX one_open_request ON requests(requester_id) WHERE state IN ('pending','approved');

CREATE TABLE sessions (
  id_hash BLOB PRIMARY KEY,
  subject TEXT NOT NULL,
  csrf_hash BLOB NOT NULL,
  generation_hash BLOB NOT NULL REFERENCES generations(generation_hash),
  created_at INTEGER NOT NULL,
  last_seen_at INTEGER NOT NULL
) STRICT;

CREATE TABLE oidc_transactions (
  state_hash BLOB PRIMARY KEY,
  login_cookie_hash BLOB NOT NULL UNIQUE,
  nonce TEXT NOT NULL,
  pkce_verifier TEXT NOT NULL,
  return_path TEXT NOT NULL,
  generation_hash BLOB NOT NULL REFERENCES generations(generation_hash),
  expires_at INTEGER NOT NULL
) STRICT;

CREATE TABLE ceremonies (
  id TEXT PRIMARY KEY,
  session_id_hash BLOB NOT NULL REFERENCES sessions(id_hash) ON DELETE CASCADE,
  subject TEXT NOT NULL,
  decision TEXT NOT NULL CHECK (decision IN ('approve','unfreeze','resume','register')),
  subject_ref TEXT NOT NULL,
  subject_digest BLOB NOT NULL,
  ceremony_nonce BLOB NOT NULL UNIQUE CHECK (length(ceremony_nonce) = 32),
  generation_hash BLOB NOT NULL REFERENCES generations(generation_hash),
  expires_at INTEGER NOT NULL,
  UNIQUE (session_id_hash, decision, subject_ref)
) STRICT;

CREATE TABLE passkey_counters (
  credential_id TEXT PRIMARY KEY,
  sign_count INTEGER NOT NULL,
  last_used_at INTEGER NOT NULL
) STRICT;

CREATE TABLE certificates (
  serial TEXT PRIMARY KEY,
  request_id TEXT NOT NULL,
  principal TEXT NOT NULL,
  command TEXT NOT NULL,
  valid_before INTEGER NOT NULL
) STRICT;

CREATE TABLE pending_startup_anchor (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  request_id TEXT NOT NULL UNIQUE,
  chain BLOB NOT NULL REFERENCES audit(hash),
  minted_at INTEGER
) STRICT;

CREATE TABLE accepted_evidence (
  recovery_id TEXT PRIMARY KEY REFERENCES recoveries(recovery_id),
  seq INTEGER NOT NULL,
  entry_hash BLOB NOT NULL,
  accepted_at INTEGER NOT NULL
) STRICT;

CREATE TABLE accepted_target_requests (
  host TEXT,
  request_id TEXT,
  recovery_id TEXT NOT NULL REFERENCES recoveries(recovery_id),
  accepted_at INTEGER NOT NULL,
  PRIMARY KEY (host, request_id)
) STRICT;

CREATE TABLE audit (
  seq INTEGER PRIMARY KEY,
  at INTEGER NOT NULL,
  event TEXT NOT NULL,
  prev_hash BLOB NOT NULL,
  hash BLOB NOT NULL UNIQUE
) STRICT;
