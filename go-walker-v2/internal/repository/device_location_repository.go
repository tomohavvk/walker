package repository

import (
	"context"
	"strconv"
	"strings"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
	"gorm.io/gorm"
)

type DeviceLocationRepository interface {
	UpsertBatch(ctx context.Context, locations []entities.DeviceLocation) error
	GetLatestByGroupId(ctx context.Context, userId string, groupId string) ([]entities.DeviceLocation, error)
	GetHistoryByDeviceId(ctx context.Context, deviceId string, limit int) ([]entities.DeviceLocation, error)
	// GetLatestByDeviceId returns the freshest point for one device
	// with the owner's user_id / name / color and online flag attached.
	// Returns nil if the device has no points yet.
	GetLatestByDeviceId(ctx context.Context, deviceId string) (*entities.DeviceLocation, error)
}

type deviceLocationRepository struct {
	db *gorm.DB
	// pgx is used for the hot read path (history + latest-by-group).
	// It sidesteps GORM's reflective row scanning, which dominates CPU
	// when a large group opens the map and fans a fresh
	// group_devices_locations to every viewer.
	pgx *pgxpool.Pool
}

func NewDeviceLocationRepository(db *gorm.DB, pgx *pgxpool.Pool) DeviceLocationRepository {
	return &deviceLocationRepository{db: db, pgx: pgx}
}

// Column count per VALUES tuple in the UpsertBatch INSERT. Must stay in
// sync with the column list below.
const deviceLocationInsertCols = 9

// UpsertBatch inserts many locations in a single round-trip via a raw
// multi-VALUES statement. We bypass GORM's reflective batch path because
// it's the hottest write path in the system (persist_location fires on
// every foreground GPS tick from every device) and GORM's per-row
// reflection dominates CPU at scale.
func (r *deviceLocationRepository) UpsertBatch(ctx context.Context, locations []entities.DeviceLocation) error {
	if len(locations) == 0 {
		return nil
	}

	var sb strings.Builder
	sb.WriteString(`INSERT INTO device_locations (device_id, latitude, longitude, accuracy, altitude, speed, bearing, altitude_accuracy, time) VALUES `)

	args := make([]interface{}, 0, len(locations)*deviceLocationInsertCols)
	for i, loc := range locations {
		if i > 0 {
			sb.WriteByte(',')
		}
		sb.WriteByte('(')
		base := i * deviceLocationInsertCols
		for j := 0; j < deviceLocationInsertCols; j++ {
			if j > 0 {
				sb.WriteByte(',')
			}
			sb.WriteByte('$')
			sb.WriteString(strconv.Itoa(base + j + 1))
		}
		sb.WriteByte(')')
		args = append(args,
			loc.DeviceId, loc.Latitude, loc.Longitude, loc.Accuracy,
			loc.Altitude, loc.Speed, loc.Bearing, loc.AltitudeAccuracy, loc.Time,
		)
	}
	sb.WriteString(` ON CONFLICT (device_id, time) DO NOTHING`)

	return r.db.WithContext(ctx).Exec(sb.String(), args...).Error
}

const getHistorySQL = `
SELECT device_id, latitude, longitude, accuracy, altitude, speed, bearing, altitude_accuracy, time
FROM device_locations
WHERE device_id = $1
ORDER BY time DESC
LIMIT $2`

func (r *deviceLocationRepository) GetHistoryByDeviceId(ctx context.Context, deviceId string, limit int) ([]entities.DeviceLocation, error) {
	rows, err := r.pgx.Query(ctx, getHistorySQL, deviceId, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	locations := make([]entities.DeviceLocation, 0, limit)
	for rows.Next() {
		var l entities.DeviceLocation
		if err := rows.Scan(
			&l.DeviceId, &l.Latitude, &l.Longitude, &l.Accuracy,
			&l.Altitude, &l.Speed, &l.Bearing, &l.AltitudeAccuracy, &l.Time,
		); err != nil {
			return nil, err
		}
		locations = append(locations, l)
	}
	return locations, rows.Err()
}

// TODO(contacts): respect contacts.location_hidden when fanning
// group_devices_locations. If a group member has hidden their location
// from the caller via a contacts row (owner=member, contact=caller,
// location_hidden=true), strip their lat/lng from this result while
// keeping the row present (so the user still appears in the roster).
// Deferred to a follow-up; plumbing exists in ContactService
// (IsLocationHidden) but the group-broadcast path does not query it yet.
//
// getLatestByGroupSQL picks the freshest row per device among devices
// whose owning user is a member of the group (and is not the caller).
// Name/color come from the owning user since identity lives at the user
// level.
const getLatestByGroupSQL = `
SELECT dl.device_id, d.user_id, dl.latitude, dl.longitude, dl.accuracy, dl.altitude,
       dl.speed, dl.bearing, dl.altitude_accuracy, dl.time,
       (d.status = 'online') AS is_online, u.name, u.color
FROM device_locations dl
JOIN (
    SELECT dl2.device_id, MAX(dl2.time) AS max_time
    FROM device_locations dl2
    JOIN devices d2 ON d2.id = dl2.device_id
    JOIN users_groups ug ON ug.user_id = d2.user_id
    WHERE ug.group_id = $1 AND d2.user_id <> $2
    GROUP BY dl2.device_id
) latest ON dl.device_id = latest.device_id AND dl.time = latest.max_time
JOIN devices d ON d.id = dl.device_id
JOIN users u ON u.id = d.user_id`

// getLatestByDeviceSQL picks the single newest row for deviceId and
// enriches it with the owning user's identity + the device online
// status. Mirrors the column list of getLatestByGroupSQL so the scan
// is identical.
const getLatestByDeviceSQL = `
SELECT dl.device_id, d.user_id, dl.latitude, dl.longitude, dl.accuracy, dl.altitude,
       dl.speed, dl.bearing, dl.altitude_accuracy, dl.time,
       (d.status = 'online') AS is_online, u.name, u.color
FROM device_locations dl
JOIN devices d ON d.id = dl.device_id
JOIN users u ON u.id = d.user_id
WHERE dl.device_id = $1
ORDER BY dl.time DESC
LIMIT 1`

func (r *deviceLocationRepository) GetLatestByDeviceId(ctx context.Context, deviceId string) (*entities.DeviceLocation, error) {
	rows, err := r.pgx.Query(ctx, getLatestByDeviceSQL, deviceId)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	if !rows.Next() {
		return nil, rows.Err()
	}
	var l entities.DeviceLocation
	if err := rows.Scan(
		&l.DeviceId, &l.UserId, &l.Latitude, &l.Longitude, &l.Accuracy, &l.Altitude,
		&l.Speed, &l.Bearing, &l.AltitudeAccuracy, &l.Time,
		&l.IsOnline, &l.DeviceName, &l.DeviceColor,
	); err != nil {
		return nil, err
	}
	return &l, nil
}

func (r *deviceLocationRepository) GetLatestByGroupId(ctx context.Context, userId string, groupId string) ([]entities.DeviceLocation, error) {
	rows, err := r.pgx.Query(ctx, getLatestByGroupSQL, groupId, userId)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var locations []entities.DeviceLocation
	for rows.Next() {
		var l entities.DeviceLocation
		if err := rows.Scan(
			&l.DeviceId, &l.UserId, &l.Latitude, &l.Longitude, &l.Accuracy, &l.Altitude,
			&l.Speed, &l.Bearing, &l.AltitudeAccuracy, &l.Time,
			&l.IsOnline, &l.DeviceName, &l.DeviceColor,
		); err != nil {
			return nil, err
		}
		locations = append(locations, l)
	}
	return locations, rows.Err()
}
