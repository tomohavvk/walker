package repository

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
	"gorm.io/gorm"
)

// Contact status values. Keep in sync with the CHECK constraint in
// db/migration/002_contacts.up.sql.
const (
	ContactStatusPendingOut = "pending_out"
	ContactStatusPendingIn  = "pending_in"
	ContactStatusAccepted   = "accepted"
)

type ContactRepository interface {
	// AddPair inserts the two-row symmetric pending pair atomically.
	// If a pair already exists (any status) it's a no-op — the caller
	// should re-read via FindEnrichedOne to return the current view.
	AddPair(ctx context.Context, requesterUserId, targetUserId string) error
	// AcceptPair flips both rows of the (requester,target) pair to
	// 'accepted'. It is expected to be called on the acceptor side
	// (owner = target, contact_user = requester), with status currently
	// 'pending_in'. Returns number of rows updated across both sides
	// (0 when nothing was in pending state for this pair).
	AcceptPair(ctx context.Context, acceptorUserId, requesterUserId string) (int64, error)
	// DeclinePair deletes both rows of the (requester,target) pair.
	// Expected to be called with acceptorUserId as the owner whose row
	// is 'pending_in'. Returns number of rows deleted (0 or 2 on
	// success; 0 on no-op).
	DeclinePair(ctx context.Context, acceptorUserId, requesterUserId string) (int64, error)
	// RemovePair symmetrically deletes both rows. Works for
	// cancel-pending-out, decline (equivalent), or remove-accepted.
	RemovePair(ctx context.Context, ownerUserId, contactUserId string) error
	SetLocationHidden(ctx context.Context, ownerUserId, contactUserId string, hidden bool) error
	FindOne(ctx context.Context, ownerUserId, contactUserId string) (*entities.Contact, error)
	ListEnriched(ctx context.Context, ownerUserId string, since *time.Time, limit, offset int) ([]entities.Contact, error)
	// FindEnrichedOne returns the same shape as ListEnriched but for a
	// single (owner,contact) pair — used after Add/Accept/etc. to
	// return the fresh view to the caller.
	FindEnrichedOne(ctx context.Context, ownerUserId, contactUserId string) (*entities.Contact, error)
	// IsLocationHidden reports whether ownerUserId has set
	// location_hidden=true for contactUserId. Used to filter outbound
	// coordinates to the contact side.
	IsLocationHidden(ctx context.Context, ownerUserId, contactUserId string) (bool, error)
	// AreAccepted checks whether both rows of the (a,b) pair exist with
	// status='accepted'. Used by the direct-message gate.
	AreAccepted(ctx context.Context, userA, userB string) (bool, error)
	// FindWatchers returns the owner user ids of every contact row where
	// contact_user_id = targetUserId AND status='accepted' — i.e.
	// "accepted contacts who should see presence". Used by the hub to
	// fan out presence deltas on connect/disconnect edges.
	FindWatchers(ctx context.Context, targetUserId string) ([]string, error)
}

type contactRepository struct {
	db  *gorm.DB
	pgx *pgxpool.Pool
}

func NewContactRepository(db *gorm.DB, pgx *pgxpool.Pool) ContactRepository {
	return &contactRepository{db: db, pgx: pgx}
}

func (r *contactRepository) AddPair(ctx context.Context, requesterUserId, targetUserId string) error {
	now := time.Now()
	// Two INSERTs in one transaction. ON CONFLICT DO NOTHING keeps the
	// call idempotent so re-sending a request while a pair already
	// exists is not an error — the caller re-reads the enriched view to
	// surface whatever state the pair is actually in.
	return r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Exec(
			`INSERT INTO contacts (owner_user_id, contact_user_id, created_at, updated_at, location_hidden, status)
			 VALUES (?, ?, ?, ?, false, 'pending_out')
			 ON CONFLICT (owner_user_id, contact_user_id) DO NOTHING`,
			requesterUserId, targetUserId, now, now,
		).Error; err != nil {
			return err
		}
		if err := tx.Exec(
			`INSERT INTO contacts (owner_user_id, contact_user_id, created_at, updated_at, location_hidden, status)
			 VALUES (?, ?, ?, ?, false, 'pending_in')
			 ON CONFLICT (owner_user_id, contact_user_id) DO NOTHING`,
			targetUserId, requesterUserId, now, now,
		).Error; err != nil {
			return err
		}
		return nil
	})
}

func (r *contactRepository) AcceptPair(ctx context.Context, acceptorUserId, requesterUserId string) (int64, error) {
	var total int64
	err := r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		// Acceptor side: flip pending_in -> accepted.
		res := tx.Exec(
			`UPDATE contacts SET status='accepted', updated_at=NOW()
			 WHERE owner_user_id = ? AND contact_user_id = ? AND status = 'pending_in'`,
			acceptorUserId, requesterUserId,
		)
		if res.Error != nil {
			return res.Error
		}
		total += res.RowsAffected
		// Requester side: flip pending_out -> accepted.
		res = tx.Exec(
			`UPDATE contacts SET status='accepted', updated_at=NOW()
			 WHERE owner_user_id = ? AND contact_user_id = ? AND status = 'pending_out'`,
			requesterUserId, acceptorUserId,
		)
		if res.Error != nil {
			return res.Error
		}
		total += res.RowsAffected
		return nil
	})
	return total, err
}

func (r *contactRepository) DeclinePair(ctx context.Context, acceptorUserId, requesterUserId string) (int64, error) {
	var total int64
	err := r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		res := tx.Exec(
			`DELETE FROM contacts
			 WHERE owner_user_id = ? AND contact_user_id = ? AND status = 'pending_in'`,
			acceptorUserId, requesterUserId,
		)
		if res.Error != nil {
			return res.Error
		}
		// Only delete the opposite side if the acceptor's row was in
		// pending_in (guards against deleting an already-accepted pair
		// through the decline path).
		if res.RowsAffected == 0 {
			return nil
		}
		total += res.RowsAffected
		res = tx.Exec(
			`DELETE FROM contacts
			 WHERE owner_user_id = ? AND contact_user_id = ? AND status = 'pending_out'`,
			requesterUserId, acceptorUserId,
		)
		if res.Error != nil {
			return res.Error
		}
		total += res.RowsAffected
		return nil
	})
	return total, err
}

func (r *contactRepository) RemovePair(ctx context.Context, ownerUserId, contactUserId string) error {
	return r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Exec(
			`DELETE FROM contacts WHERE owner_user_id = ? AND contact_user_id = ?`,
			ownerUserId, contactUserId,
		).Error; err != nil {
			return err
		}
		if err := tx.Exec(
			`DELETE FROM contacts WHERE owner_user_id = ? AND contact_user_id = ?`,
			contactUserId, ownerUserId,
		).Error; err != nil {
			return err
		}
		return nil
	})
}

func (r *contactRepository) SetLocationHidden(ctx context.Context, ownerUserId, contactUserId string, hidden bool) error {
	return r.db.WithContext(ctx).Exec(
		`UPDATE contacts SET location_hidden = ?, updated_at = NOW()
		 WHERE owner_user_id = ? AND contact_user_id = ?`,
		hidden, ownerUserId, contactUserId,
	).Error
}

func (r *contactRepository) FindOne(ctx context.Context, ownerUserId, contactUserId string) (*entities.Contact, error) {
	var c entities.Contact
	err := r.db.WithContext(ctx).Table("contacts").
		Where("owner_user_id = ? AND contact_user_id = ?", ownerUserId, contactUserId).
		First(&c).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return &c, nil
}

func (r *contactRepository) IsLocationHidden(ctx context.Context, ownerUserId, contactUserId string) (bool, error) {
	var hidden bool
	err := r.pgx.QueryRow(ctx,
		`SELECT location_hidden FROM contacts
		 WHERE owner_user_id = $1 AND contact_user_id = $2`,
		ownerUserId, contactUserId,
	).Scan(&hidden)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	return hidden, nil
}

func (r *contactRepository) AreAccepted(ctx context.Context, userA, userB string) (bool, error) {
	// Both sides must be 'accepted'. The two-row invariant means one
	// COUNT=2 query is enough — no need to check each row separately.
	var count int
	err := r.pgx.QueryRow(ctx,
		`SELECT COUNT(*) FROM contacts
		 WHERE status = 'accepted'
		   AND ((owner_user_id = $1 AND contact_user_id = $2)
		        OR (owner_user_id = $2 AND contact_user_id = $1))`,
		userA, userB,
	).Scan(&count)
	if err != nil {
		return false, err
	}
	return count == 2, nil
}

// listEnrichedBaseSQL joins contacts to the contact user's identity row
// and laterally pulls the most-recent device for that user plus that
// device's freshest location. All columns nullable because the user may
// not have any device or any location yet.
//
// Privacy gate — latest_device_id / latest_lat / latest_lng / latest_time
// are intentionally masked (set to NULL) when:
//   - the relationship is not accepted yet (pending_in / pending_out) —
//     otherwise the UI would offer "View on map" / "last seen" for a
//     user who hasn't agreed to share, or
//   - the target user has hidden their location from us (reverse-side
//     row's location_hidden=true) — mirrors the live-push gate in
//     subscribe_device_location.
//
// Joined c_rev = the contact row from the OTHER side of the pair. Its
// location_hidden column represents "target has hidden their location
// from owner", which is the setting that governs inbound visibility.
// The owner-side c.location_hidden column is the owner's outbound flag
// (hiding owner's own location from the target) and must NOT gate what
// the owner sees.
const listEnrichedBaseSQL = `
SELECT c.contact_user_id, u.username, u.name, u.color,
       c.location_hidden, c.updated_at, c.status,
       COALESCE(d.status = 'online', false) AS is_online,
       CASE WHEN c.status = 'accepted' AND COALESCE(c_rev.location_hidden, false) = false
            THEN d.id END AS latest_device_id,
       CASE WHEN c.status = 'accepted' AND COALESCE(c_rev.location_hidden, false) = false
            THEN dl.latitude END AS latest_lat,
       CASE WHEN c.status = 'accepted' AND COALESCE(c_rev.location_hidden, false) = false
            THEN dl.longitude END AS latest_lng,
       CASE WHEN c.status = 'accepted' AND COALESCE(c_rev.location_hidden, false) = false
            THEN dl.time END AS latest_time
FROM contacts c
JOIN users u ON u.id = c.contact_user_id
LEFT JOIN contacts c_rev
    ON c_rev.owner_user_id   = c.contact_user_id
   AND c_rev.contact_user_id = c.owner_user_id
LEFT JOIN LATERAL (
    SELECT d1.id, d1.status
    FROM devices d1
    WHERE d1.user_id = c.contact_user_id
    ORDER BY d1.updated_at DESC
    LIMIT 1
) d ON TRUE
LEFT JOIN LATERAL (
    SELECT dl1.latitude, dl1.longitude, dl1.time
    FROM device_locations dl1
    WHERE dl1.device_id = d.id
    ORDER BY dl1.time DESC
    LIMIT 1
) dl ON TRUE
WHERE c.owner_user_id = $1`

const listEnrichedFullSQL = listEnrichedBaseSQL + `
ORDER BY c.updated_at DESC
LIMIT $2 OFFSET $3`

const listEnrichedDeltaSQL = listEnrichedBaseSQL + `
  AND c.updated_at > $4
ORDER BY c.updated_at DESC
LIMIT $2 OFFSET $3`

const findEnrichedOneSQL = listEnrichedBaseSQL + `
  AND c.contact_user_id = $2
LIMIT 1`

func (r *contactRepository) ListEnriched(ctx context.Context, ownerUserId string, since *time.Time, limit, offset int) ([]entities.Contact, error) {
	var (
		rows pgx.Rows
		err  error
	)
	if since != nil {
		rows, err = r.pgx.Query(ctx, listEnrichedDeltaSQL, ownerUserId, limit, offset, *since)
	} else {
		rows, err = r.pgx.Query(ctx, listEnrichedFullSQL, ownerUserId, limit, offset)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]entities.Contact, 0, limit)
	for rows.Next() {
		c, err := scanEnrichedContact(rows, ownerUserId)
		if err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func (r *contactRepository) FindEnrichedOne(ctx context.Context, ownerUserId, contactUserId string) (*entities.Contact, error) {
	rows, err := r.pgx.Query(ctx, findEnrichedOneSQL, ownerUserId, contactUserId)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	if !rows.Next() {
		return nil, rows.Err()
	}
	c, err := scanEnrichedContact(rows, ownerUserId)
	if err != nil {
		return nil, err
	}
	return &c, nil
}

func (r *contactRepository) FindWatchers(ctx context.Context, targetUserId string) ([]string, error) {
	// Only accepted contacts receive presence deltas — pending-side
	// owners don't get a live presence view of a user they haven't
	// actually connected with yet.
	rows, err := r.pgx.Query(ctx,
		`SELECT owner_user_id FROM contacts
		 WHERE contact_user_id = $1 AND status = 'accepted'`,
		targetUserId,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]string, 0, 8)
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

func scanEnrichedContact(rows pgx.Rows, ownerUserId string) (entities.Contact, error) {
	var c entities.Contact
	c.OwnerUserId = ownerUserId
	if err := rows.Scan(
		&c.ContactUserId, &c.Username, &c.Name, &c.Color,
		&c.LocationHidden, &c.UpdatedAt, &c.Status,
		&c.IsOnline,
		&c.LatestDeviceId,
		&c.LatestLatitude, &c.LatestLongitude, &c.LatestLocationAt,
	); err != nil {
		return c, err
	}
	return c, nil
}
