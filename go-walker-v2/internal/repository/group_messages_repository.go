package repository

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
	"gorm.io/gorm"
)

type GroupMessagesRepository interface {
	Insert(ctx context.Context, msg entities.GroupMessage) error
	FindAllByGroupId(ctx context.Context, groupId string, limit int, offset int, before *time.Time) ([]entities.GroupMessage, error)
}

type groupMessagesRepository struct {
	db  *gorm.DB
	pgx *pgxpool.Pool
}

func NewGroupMessagesRepository(db *gorm.DB, pgx *pgxpool.Pool) GroupMessagesRepository {
	return &groupMessagesRepository{db: db, pgx: pgx}
}

func (r *groupMessagesRepository) Insert(ctx context.Context, msg entities.GroupMessage) error {
	return r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Table("group_messages").Create(&msg).Error; err != nil {
			return err
		}
		// Denormalize the latest message onto the group row so the client's
		// list can render a preview + sort by recency without a per-group
		// subquery.
		return tx.Table("groups").
			Where("id = ?", msg.GroupId).
			Updates(map[string]interface{}{
				"updated_at":                  msg.CreatedAt,
				"last_message_at":             msg.CreatedAt,
				"last_message_preview":        msg.Message,
				"last_message_author_user_id": msg.AuthorUserId,
			}).Error
	})
}

const findGroupMessagesOffsetSQL = `
SELECT gm.group_id, gm.author_user_id, gm.message, gm.created_at, u.name
FROM group_messages gm
JOIN users u ON u.id = gm.author_user_id
WHERE gm.group_id = $1
ORDER BY gm.created_at DESC
LIMIT $2 OFFSET $3`

// Cursor variant — scans straight back from `before` via the
// (group_id, created_at DESC) index, avoiding the scan-and-discard cost
// of OFFSET on deep history.
const findGroupMessagesCursorSQL = `
SELECT gm.group_id, gm.author_user_id, gm.message, gm.created_at, u.name
FROM group_messages gm
JOIN users u ON u.id = gm.author_user_id
WHERE gm.group_id = $1 AND gm.created_at < $3
ORDER BY gm.created_at DESC
LIMIT $2`

func (r *groupMessagesRepository) FindAllByGroupId(ctx context.Context, groupId string, limit int, offset int, before *time.Time) ([]entities.GroupMessage, error) {
	var (
		rows pgx.Rows
		err  error
	)
	if before != nil {
		rows, err = r.pgx.Query(ctx, findGroupMessagesCursorSQL, groupId, limit, *before)
	} else {
		rows, err = r.pgx.Query(ctx, findGroupMessagesOffsetSQL, groupId, limit, offset)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	messages := make([]entities.GroupMessage, 0, limit)
	for rows.Next() {
		var m entities.GroupMessage
		if err := rows.Scan(&m.GroupId, &m.AuthorUserId, &m.Message, &m.CreatedAt, &m.AuthorName); err != nil {
			return nil, err
		}
		messages = append(messages, m)
	}
	return messages, rows.Err()
}
