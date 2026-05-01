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

// OrderPair returns the two user ids in lexicographic order so that a
// given unordered pair always maps to the same (user_a_id, user_b_id)
// tuple in direct_conversations.
func OrderPair(a, b string) (string, string) {
	if a < b {
		return a, b
	}
	return b, a
}

type DirectRepository interface {
	// FindOrCreateConversation returns an existing conversation for the
	// user pair or creates a new one. created indicates whether the row
	// was newly inserted.
	FindOrCreateConversation(ctx context.Context, id, userA, userB string) (conv entities.DirectConversation, created bool, err error)

	FindConversationById(ctx context.Context, userId, id string) (*entities.DirectConversation, error)

	// FindConversationByPair looks up an existing conversation for the
	// already-ordered (a,b) pair (see OrderPair). Returns nil with no
	// error when no conversation exists. Used by the direct-service
	// contact gate to distinguish "never had a DM" (block open) from
	// "had a DM, contacts pair dropped" (allow open for history).
	FindConversationByPair(ctx context.Context, userA, userB string) (*entities.DirectConversation, error)

	InsertMessage(ctx context.Context, msg entities.DirectMessage) error

	FindMessages(ctx context.Context, conversationId string, limit, offset int, before *time.Time) ([]entities.DirectMessage, error)

	// ListConversations returns all conversations that userId takes part
	// in, enriched with the other user's display info and unread count.
	ListConversations(ctx context.Context, userId string, limit, offset int, since *time.Time) ([]entities.DirectConversation, error)

	// MarkRead sets read_at=now() on every message where
	// recipient_user_id=userId and read_at IS NULL in the given
	// conversation. Returns the timestamp used and the number of rows
	// affected.
	MarkRead(ctx context.Context, conversationId, userId string) (time.Time, int64, error)
}

type directRepository struct {
	db  *gorm.DB
	pgx *pgxpool.Pool
}

func NewDirectRepository(db *gorm.DB, pgx *pgxpool.Pool) DirectRepository {
	return &directRepository{db: db, pgx: pgx}
}

func (r *directRepository) FindOrCreateConversation(ctx context.Context, id, userA, userB string) (entities.DirectConversation, bool, error) {
	a, b := OrderPair(userA, userB)

	var conv entities.DirectConversation
	created := false
	err := r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		err := tx.Table("direct_conversations").
			Where("user_a_id = ? AND user_b_id = ?", a, b).
			First(&conv).Error
		if err == nil {
			return nil
		}
		if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}

		now := time.Now()
		conv = entities.DirectConversation{
			Id:        id,
			UserAId:   a,
			UserBId:   b,
			CreatedAt: now,
			UpdatedAt: now,
		}
		if err := tx.Table("direct_conversations").Create(&conv).Error; err != nil {
			// Another connection may have inserted the row between our
			// SELECT and INSERT; re-fetch.
			var again entities.DirectConversation
			if err2 := tx.Table("direct_conversations").
				Where("user_a_id = ? AND user_b_id = ?", a, b).
				First(&again).Error; err2 == nil {
				conv = again
				return nil
			}
			return err
		}
		created = true
		return nil
	})
	return conv, created, err
}

func (r *directRepository) FindConversationByPair(ctx context.Context, userA, userB string) (*entities.DirectConversation, error) {
	a, b := OrderPair(userA, userB)
	var conv entities.DirectConversation
	err := r.db.WithContext(ctx).
		Table("direct_conversations").
		Where("user_a_id = ? AND user_b_id = ?", a, b).
		First(&conv).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return &conv, nil
}

func (r *directRepository) FindConversationById(ctx context.Context, userId, id string) (*entities.DirectConversation, error) {
	var conv entities.DirectConversation
	err := r.db.WithContext(ctx).
		Table("direct_conversations").
		Where("id = ? AND (user_a_id = ? OR user_b_id = ?)", id, userId, userId).
		First(&conv).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return &conv, nil
}

func (r *directRepository) InsertMessage(ctx context.Context, msg entities.DirectMessage) error {
	return r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Table("direct_messages").Create(&msg).Error; err != nil {
			return err
		}
		preview := msg.Message
		return tx.Table("direct_conversations").
			Where("id = ?", msg.ConversationId).
			Updates(map[string]interface{}{
				"updated_at":                  msg.CreatedAt,
				"last_message_at":             msg.CreatedAt,
				"last_message_preview":        preview,
				"last_message_author_user_id": msg.AuthorUserId,
			}).Error
	})
}

const findDirectMessagesOffsetSQL = `
SELECT id, conversation_id, author_user_id, recipient_user_id, message, created_at, read_at
FROM direct_messages
WHERE conversation_id = $1
ORDER BY created_at DESC
LIMIT $2 OFFSET $3`

const findDirectMessagesCursorSQL = `
SELECT id, conversation_id, author_user_id, recipient_user_id, message, created_at, read_at
FROM direct_messages
WHERE conversation_id = $1 AND created_at < $3
ORDER BY created_at DESC
LIMIT $2`

func (r *directRepository) FindMessages(ctx context.Context, conversationId string, limit, offset int, before *time.Time) ([]entities.DirectMessage, error) {
	var (
		rows pgx.Rows
		err  error
	)
	if before != nil {
		rows, err = r.pgx.Query(ctx, findDirectMessagesCursorSQL, conversationId, limit, *before)
	} else {
		rows, err = r.pgx.Query(ctx, findDirectMessagesOffsetSQL, conversationId, limit, offset)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	messages := make([]entities.DirectMessage, 0, limit)
	for rows.Next() {
		var m entities.DirectMessage
		if err := rows.Scan(
			&m.Id, &m.ConversationId, &m.AuthorUserId, &m.RecipientUserId,
			&m.Message, &m.CreatedAt, &m.ReadAt,
		); err != nil {
			return nil, err
		}
		messages = append(messages, m)
	}
	return messages, rows.Err()
}

// Base query; delta mode appends a time predicate via $4. Keeping two
// distinct SQL strings avoids a conditional filter at runtime and lets
// Postgres plan each path with its own stats.
const listConversationsBaseSQL = `
SELECT c.id, c.user_a_id, c.user_b_id, c.created_at, c.updated_at,
       c.last_message_at, c.last_message_preview, c.last_message_author_user_id,
       CASE WHEN c.user_a_id = $1 THEN c.user_b_id ELSE c.user_a_id END AS other_user_id,
       u.name, u.color,
       COALESCE((
           SELECT COUNT(*) FROM direct_messages m
           WHERE m.conversation_id = c.id
             AND m.recipient_user_id = $1
             AND m.read_at IS NULL
       ), 0) AS unread_count
FROM direct_conversations c
JOIN users u ON u.id = CASE WHEN c.user_a_id = $1 THEN c.user_b_id ELSE c.user_a_id END
WHERE (c.user_a_id = $1 OR c.user_b_id = $1)`

const listConversationsFullSQL = listConversationsBaseSQL + `
ORDER BY COALESCE(c.last_message_at, c.created_at) DESC
LIMIT $2 OFFSET $3`

const listConversationsDeltaSQL = listConversationsBaseSQL + `
  AND GREATEST(c.updated_at, COALESCE(c.last_message_at, c.updated_at)) > $4
ORDER BY COALESCE(c.last_message_at, c.created_at) DESC
LIMIT $2 OFFSET $3`

func (r *directRepository) ListConversations(ctx context.Context, userId string, limit, offset int, since *time.Time) ([]entities.DirectConversation, error) {
	var (
		rows pgx.Rows
		err  error
	)
	if since != nil {
		rows, err = r.pgx.Query(ctx, listConversationsDeltaSQL, userId, limit, offset, *since)
	} else {
		rows, err = r.pgx.Query(ctx, listConversationsFullSQL, userId, limit, offset)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	convs := make([]entities.DirectConversation, 0, limit)
	for rows.Next() {
		var c entities.DirectConversation
		if err := rows.Scan(
			&c.Id, &c.UserAId, &c.UserBId, &c.CreatedAt, &c.UpdatedAt,
			&c.LastMessageAt, &c.LastMessagePreview, &c.LastMessageAuthorUserId,
			&c.OtherUserId, &c.OtherUserName, &c.OtherUserColor, &c.UnreadCount,
		); err != nil {
			return nil, err
		}
		convs = append(convs, c)
	}
	return convs, rows.Err()
}

func (r *directRepository) MarkRead(ctx context.Context, conversationId, userId string) (time.Time, int64, error) {
	now := time.Now()
	res := r.db.WithContext(ctx).
		Table("direct_messages").
		Where("conversation_id = ? AND recipient_user_id = ? AND read_at IS NULL", conversationId, userId).
		Update("read_at", now)
	return now, res.RowsAffected, res.Error
}
