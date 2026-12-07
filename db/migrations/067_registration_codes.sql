CREATE TABLE registration_code (
  id INTEGER PRIMARY KEY,
  code TEXT NOT NULL UNIQUE,
  mnemonic TEXT NOT NULL DEFAULT '',
  created_by_user_id INTEGER REFERENCES "user"(id) ON DELETE SET NULL,
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  expires_at TEXT NOT NULL DEFAULT (datetime('now', '+7 days')),
  redeemed_at TEXT,
  redeemed_by_user_id INTEGER REFERENCES "user"(id) ON DELETE SET NULL,
  revoked_at TEXT
);

CREATE TABLE registration_email_verification (
  id INTEGER PRIMARY KEY,
  registration_code_id INTEGER NOT NULL REFERENCES registration_code(id) ON DELETE CASCADE,
  browser_hash TEXT NOT NULL,
  email TEXT NOT NULL,
  token_hash TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT (datetime('now')),
  expires_at TEXT NOT NULL DEFAULT (datetime('now', '+30 minutes'))
);

CREATE INDEX registration_verification_browser ON registration_email_verification (browser_hash, id);
CREATE INDEX registration_verification_code ON registration_email_verification (registration_code_id, created_at);

ALTER TABLE email_outbox ADD COLUMN registration_verification_id INTEGER
  REFERENCES registration_email_verification(id) ON DELETE SET NULL;
