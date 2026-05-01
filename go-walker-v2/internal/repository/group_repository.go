package repository

import (
	"context"
	"time"

	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
	"gorm.io/gorm"
)

type GroupRepository interface {
	Insert(ctx context.Context, group entities.Group, userGroup entities.UserGroup) error
	Join(ctx context.Context, userGroup entities.UserGroup) error
	FindByPublicId(ctx context.Context, publicId string) (*entities.Group, error)
	FindAllByUserId(ctx context.Context, userId string, limit int, offset int, since *time.Time) ([]entities.Group, error)
	SearchGroups(ctx context.Context, userId string, filter string, limit int, offset int) ([]entities.Group, error)
	FindOnlineUserIdsByGroupId(ctx context.Context, groupId string) ([]string, error)
	FindGroupIdsByUserId(ctx context.Context, userId string) ([]string, error)
	IsMember(ctx context.Context, userId string, groupId string) (bool, error)
	SharesAnyGroup(ctx context.Context, userA string, userB string) (bool, error)
	MarkRead(ctx context.Context, userId string, groupId string, at time.Time) error
	Leave(ctx context.Context, userId string, groupId string) error
}

type groupRepository struct {
	db *gorm.DB
}

func NewGroupRepository(db *gorm.DB) GroupRepository {
	return &groupRepository{db: db}
}

func (r *groupRepository) Insert(ctx context.Context, group entities.Group, userGroup entities.UserGroup) error {
	return r.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		if err := tx.Table("groups").Create(&group).Error; err != nil {
			return err
		}
		return tx.Table("users_groups").Create(&userGroup).Error
	})
}

func (r *groupRepository) Join(ctx context.Context, userGroup entities.UserGroup) error {
	return r.db.WithContext(ctx).Table("users_groups").Create(&userGroup).Error
}

func (r *groupRepository) FindByPublicId(ctx context.Context, publicId string) (*entities.Group, error) {
	var group entities.Group
	err := r.db.WithContext(ctx).
		Table("groups").
		Where("public_id = ?", publicId).
		First(&group).Error
	if err != nil {
		return nil, err
	}
	return &group, nil
}

// Shared select list for "group row" — includes joined author name for the
// last message preview and an on-the-fly unread count (messages newer than
// the caller's last_read_at, excluding their own messages).
const groupRowSelect = `
g.*,
true AS is_joined,
COALESCE(la.name, '') AS last_message_author_name,
(
    SELECT COUNT(*) FROM group_messages gm
    WHERE gm.group_id = g.id
      AND gm.author_user_id <> ?
      AND (ug.last_read_at IS NULL OR gm.created_at > ug.last_read_at)
) AS unread_count
`

func (r *groupRepository) FindAllByUserId(ctx context.Context, userId string, limit int, offset int, since *time.Time) ([]entities.Group, error) {
	var groups []entities.Group
	q := r.db.WithContext(ctx).
		Table("groups g").
		Select(groupRowSelect, userId).
		Joins("JOIN users_groups ug ON ug.group_id = g.id AND ug.user_id = ?", userId).
		Joins("LEFT JOIN users la ON la.id = g.last_message_author_user_id")

	if since != nil {
		// Delta mode: include groups whose activity OR the caller's own
		// membership is newer than `since`. Covers normal edits, new
		// messages, and just-joined rows (where g.updated_at may predate
		// the join).
		q = q.Where("GREATEST(g.updated_at, COALESCE(g.last_message_at, g.updated_at), ug.created_at) > ?", *since)
	}

	err := q.
		Order("COALESCE(g.last_message_at, g.created_at) DESC").
		Limit(limit).
		Offset(offset).
		Find(&groups).Error
	return groups, err
}

func (r *groupRepository) SearchGroups(ctx context.Context, userId string, filter string, limit int, offset int) ([]entities.Group, error) {
	var groups []entities.Group

	query := r.db.WithContext(ctx).
		Table("groups g").
		Select(`
g.*,
CASE WHEN ug.user_id IS NOT NULL THEN true ELSE false END AS is_joined,
COALESCE(la.name, '') AS last_message_author_name,
0 AS unread_count
`).
		Joins("LEFT JOIN users_groups ug ON ug.group_id = g.id AND ug.user_id = ?", userId).
		Joins("LEFT JOIN users la ON la.id = g.last_message_author_user_id").
		Where("g.is_public = ?", true)

	if len(filter) < 3 {
		pattern := filter + "%"
		query = query.Where("g.name ILIKE ? OR g.public_id ILIKE ?", pattern, pattern)
	} else {
		pattern := "%" + filter + "%"
		query = query.Where("g.name ILIKE ? OR g.public_id ILIKE ?", pattern, pattern)
	}

	err := query.
		Order("g.updated_at DESC").
		Limit(limit).
		Offset(offset).
		Find(&groups).Error
	return groups, err
}

// FindOnlineUserIdsByGroupId returns users in groupId that have at least
// one online device. Online-ness is a user-level property derived from
// the devices table.
func (r *groupRepository) FindOnlineUserIdsByGroupId(ctx context.Context, groupId string) ([]string, error) {
	var userIds []string
	err := r.db.WithContext(ctx).
		Table("users_groups ug").
		Select("ug.user_id").
		Where("ug.group_id = ?", groupId).
		Where("EXISTS (SELECT 1 FROM devices d WHERE d.user_id = ug.user_id AND d.status = 'online')").
		Pluck("ug.user_id", &userIds).Error
	return userIds, err
}

func (r *groupRepository) FindGroupIdsByUserId(ctx context.Context, userId string) ([]string, error) {
	var groupIds []string
	err := r.db.WithContext(ctx).
		Table("users_groups").
		Where("user_id = ?", userId).
		Pluck("group_id", &groupIds).Error
	return groupIds, err
}

func (r *groupRepository) IsMember(ctx context.Context, userId string, groupId string) (bool, error) {
	var count int64
	err := r.db.WithContext(ctx).
		Table("users_groups").
		Where("user_id = ? AND group_id = ?", userId, groupId).
		Count(&count).Error
	return count > 0, err
}

// SharesAnyGroup returns true iff userA and userB are both members of
// at least one common group. EXISTS-gated so Postgres can short-circuit
// on the first hit rather than counting all shared rows.
func (r *groupRepository) SharesAnyGroup(ctx context.Context, userA string, userB string) (bool, error) {
	var exists bool
	err := r.db.WithContext(ctx).Raw(`
SELECT EXISTS (
    SELECT 1
    FROM users_groups a
    JOIN users_groups b ON a.group_id = b.group_id
    WHERE a.user_id = ? AND b.user_id = ?
)`, userA, userB).Scan(&exists).Error
	return exists, err
}

func (r *groupRepository) Leave(ctx context.Context, userId string, groupId string) error {
	return r.db.WithContext(ctx).
		Table("users_groups").
		Where("user_id = ? AND group_id = ?", userId, groupId).
		Delete(nil).Error
}

func (r *groupRepository) MarkRead(ctx context.Context, userId string, groupId string, at time.Time) error {
	return r.db.WithContext(ctx).
		Table("users_groups").
		Where("user_id = ? AND group_id = ?", userId, groupId).
		Update("last_read_at", at).Error
}
