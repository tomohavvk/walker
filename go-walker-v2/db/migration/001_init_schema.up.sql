CREATE EXTENSION IF NOT EXISTS timescaledb;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS citext;

-- ==================================================================
-- Users (identity). Username is the human-facing login handle;
-- display "name" is what other users see in chats and on the map.
-- ==================================================================
CREATE TABLE IF NOT EXISTS users (
    id VARCHAR(21) PRIMARY KEY,
    username CITEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    name VARCHAR(64) NOT NULL DEFAULT '',
    color VARCHAR(7) NOT NULL DEFAULT '',
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_users_username ON users (username);

-- ==================================================================
-- Devices (physical). Each row is one logged-in client (iOS, web, bot)
-- bound to a user. Token lives here and is valid until row is deleted
-- (logout). Device name is user-provided and unique within a user.
-- ==================================================================
CREATE TABLE IF NOT EXISTS devices (
    id VARCHAR(64) NOT NULL PRIMARY KEY,
    user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    name VARCHAR(64) NOT NULL,
    token VARCHAR(128) NOT NULL UNIQUE,
    status VARCHAR(7) NOT NULL DEFAULT 'offline',
    remote_addr INET,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT devices_user_name_uniq UNIQUE (user_id, name)
);
CREATE INDEX IF NOT EXISTS idx_devices_token ON devices (token);
CREATE INDEX IF NOT EXISTS idx_devices_user_id ON devices (user_id);
CREATE INDEX IF NOT EXISTS idx_devices_id_status ON devices (id, status);

-- ==================================================================
-- Device locations (hypertable, month chunks). Locations stay bound
-- to a physical device — different devices on the same account may
-- be in different places.
-- ==================================================================
CREATE TABLE IF NOT EXISTS device_locations (
    device_id VARCHAR(64) NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    latitude NUMERIC NOT NULL,
    longitude NUMERIC NOT NULL,
    accuracy NUMERIC NOT NULL,
    altitude NUMERIC NOT NULL,
    speed NUMERIC NOT NULL,
    bearing NUMERIC NOT NULL,
    altitude_accuracy NUMERIC NOT NULL,
    time TIMESTAMPTZ NOT NULL
);
SELECT create_hypertable('device_locations', 'time', if_not_exists => TRUE);
SELECT set_chunk_time_interval('device_locations', INTERVAL '1 month');
CREATE UNIQUE INDEX IF NOT EXISTS idx_device_locations_device_id_time
    ON device_locations (device_id, time);

-- ==================================================================
-- Groups. Owned by a user (identity), not a device.
-- ==================================================================
CREATE TABLE IF NOT EXISTS groups (
    id VARCHAR(21) PRIMARY KEY,
    owner_user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    name VARCHAR(128) NOT NULL,
    is_public BOOLEAN NOT NULL DEFAULT FALSE,
    public_id VARCHAR(32),
    description VARCHAR(256),
    -- Per-group denormalized "last message" for list rendering + sort.
    last_message_at TIMESTAMPTZ,
    last_message_preview VARCHAR(512),
    last_message_author_user_id VARCHAR(21),
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_groups_public_id_uniq ON groups (public_id);
CREATE INDEX IF NOT EXISTS idx_groups_public_id_trgm ON groups USING gin (public_id gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_groups_name_trgm ON groups USING gin (name gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_groups_updated_at ON groups (updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_groups_last_message_at
    ON groups (last_message_at DESC NULLS LAST);

-- ==================================================================
-- Group membership (user <-> group).
-- ==================================================================
CREATE TABLE IF NOT EXISTS users_groups (
    user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    group_id VARCHAR(21) NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
    last_read_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_users_groups_user_group
    ON users_groups (user_id, group_id);
CREATE INDEX IF NOT EXISTS idx_users_groups_group_user
    ON users_groups (group_id, user_id);

-- ==================================================================
-- Group messages (hypertable). Authored by users, not devices.
-- ==================================================================
CREATE TABLE IF NOT EXISTS group_messages (
    group_id VARCHAR(21) NOT NULL REFERENCES groups (id) ON DELETE CASCADE,
    author_user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    message VARCHAR(512) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
SELECT create_hypertable('group_messages', 'created_at', if_not_exists => TRUE);
SELECT set_chunk_time_interval('group_messages', INTERVAL '1 month');
CREATE INDEX IF NOT EXISTS idx_group_messages_group_id
    ON group_messages (group_id, created_at DESC);

-- ==================================================================
-- Direct (1:1) conversations between users.
-- user_a_id / user_b_id are stored lexicographically ordered so a
-- pair always maps to a single row.
-- ==================================================================
CREATE TABLE IF NOT EXISTS direct_conversations (
    id VARCHAR(21) PRIMARY KEY,
    user_a_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    user_b_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_message_at TIMESTAMPTZ,
    last_message_preview VARCHAR(512),
    last_message_author_user_id VARCHAR(21),
    CONSTRAINT direct_conversations_ordered CHECK (user_a_id < user_b_id)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_direct_conversations_pair
    ON direct_conversations (user_a_id, user_b_id);
CREATE INDEX IF NOT EXISTS idx_direct_conversations_a_updated
    ON direct_conversations (user_a_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_direct_conversations_b_updated
    ON direct_conversations (user_b_id, updated_at DESC);

-- ==================================================================
-- Direct messages (hypertable on created_at). User-to-user.
-- ==================================================================
CREATE TABLE IF NOT EXISTS direct_messages (
    id VARCHAR(21) NOT NULL,
    conversation_id VARCHAR(21) NOT NULL,
    author_user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    recipient_user_id VARCHAR(21) NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    message VARCHAR(512) NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    read_at TIMESTAMPTZ
);
SELECT create_hypertable('direct_messages', 'created_at', if_not_exists => TRUE);
SELECT set_chunk_time_interval('direct_messages', INTERVAL '1 month');
CREATE UNIQUE INDEX IF NOT EXISTS idx_direct_messages_id_time
    ON direct_messages (id, created_at);
CREATE INDEX IF NOT EXISTS idx_direct_messages_conv_time
    ON direct_messages (conversation_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_direct_messages_unread
    ON direct_messages (recipient_user_id, read_at)
    WHERE read_at IS NULL;

-- ==================================================================
-- TimescaleDB native compression (columnar, ~90% size reduction).
-- Timescale requires every FK column to be in segmentby — enforcing
-- FK across compressed segments otherwise isn't possible.
-- ==================================================================
ALTER TABLE device_locations SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'device_id',
    timescaledb.compress_orderby = 'time DESC'
);
SELECT add_compression_policy('device_locations', INTERVAL '7 days');

ALTER TABLE group_messages SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'group_id, author_user_id',
    timescaledb.compress_orderby = 'created_at DESC'
);
SELECT add_compression_policy('group_messages', INTERVAL '30 days');

ALTER TABLE direct_messages SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'conversation_id, author_user_id, recipient_user_id',
    timescaledb.compress_orderby = 'created_at DESC'
);
SELECT add_compression_policy('direct_messages', INTERVAL '30 days');
