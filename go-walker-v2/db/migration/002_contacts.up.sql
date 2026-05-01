-- ==================================================================
-- Contacts. Bidirectional request/accept: when A sends a request to B,
-- two rows are inserted atomically in a transaction —
--   (owner=A, contact=B, status='pending_out')
--   (owner=B, contact=A, status='pending_in')
-- Accept flips both to 'accepted'; decline/remove drops both. The
-- symmetric model keeps per-owner settings (location_hidden) independent
-- while guaranteeing the pair is either fully present or fully absent.
-- Direct messaging is gated on status='accepted' on both rows.
-- Note: user ids are VARCHAR(21), matching the users.id column in
-- 001_init_schema.up.sql.
-- ==================================================================
CREATE TABLE IF NOT EXISTS contacts (
    owner_user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    contact_user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    location_hidden BOOLEAN NOT NULL DEFAULT FALSE,
    status VARCHAR(16) NOT NULL DEFAULT 'pending_out'
        CHECK (status IN ('pending_out', 'pending_in', 'accepted')),
    PRIMARY KEY (owner_user_id, contact_user_id),
    CONSTRAINT contacts_not_self CHECK (owner_user_id <> contact_user_id)
);
CREATE INDEX IF NOT EXISTS idx_contacts_owner_updated
    ON contacts (owner_user_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_contacts_contact
    ON contacts (contact_user_id);
CREATE INDEX IF NOT EXISTS idx_contacts_owner_status
    ON contacts (owner_user_id, status);
