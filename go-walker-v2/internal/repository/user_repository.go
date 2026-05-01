package repository

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
	"gorm.io/gorm"
)

type UserLite struct {
	UserId   string
	Username string
	Name     string
	Color    string
}

type UserRepository interface {
	Create(ctx context.Context, user entities.User) error
	FindById(ctx context.Context, id string) (*entities.User, error)
	FindByUsername(ctx context.Context, username string) (*entities.User, error)
	UsernameExists(ctx context.Context, username string) (bool, error)
	UpdateName(ctx context.Context, userId string, name string) error
	UpdateColor(ctx context.Context, userId string, color string) error
	Search(ctx context.Context, query string, excludeUserId string, limit int, offset int) ([]UserLite, error)
}

type userRepository struct {
	db  *gorm.DB
	pgx *pgxpool.Pool
}

func NewUserRepository(db *gorm.DB, pgx *pgxpool.Pool) UserRepository {
	return &userRepository{db: db, pgx: pgx}
}

func (r *userRepository) Create(ctx context.Context, user entities.User) error {
	return r.db.WithContext(ctx).Table("users").Create(&user).Error
}

func (r *userRepository) FindById(ctx context.Context, id string) (*entities.User, error) {
	var u entities.User
	err := r.db.WithContext(ctx).Table("users").Where("id = ?", id).First(&u).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return &u, nil
}

func (r *userRepository) FindByUsername(ctx context.Context, username string) (*entities.User, error) {
	var u entities.User
	// CITEXT makes the comparison case-insensitive.
	err := r.db.WithContext(ctx).Table("users").Where("username = ?", username).First(&u).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return &u, nil
}

func (r *userRepository) UsernameExists(ctx context.Context, username string) (bool, error) {
	var count int64
	err := r.db.WithContext(ctx).Table("users").Where("username = ?", username).Count(&count).Error
	return count > 0, err
}

func (r *userRepository) UpdateName(ctx context.Context, userId string, name string) error {
	return r.db.WithContext(ctx).Table("users").
		Where("id = ?", userId).
		Updates(map[string]interface{}{"name": name, "updated_at": time.Now()}).Error
}

func (r *userRepository) UpdateColor(ctx context.Context, userId string, color string) error {
	return r.db.WithContext(ctx).Table("users").
		Where("id = ?", userId).
		Updates(map[string]interface{}{"color": color, "updated_at": time.Now()}).Error
}

// Search returns users whose username OR name matches the query via ILIKE.
// Results exclude excludeUserId and are ordered by relevance:
//  1. exact username match
//  2. username starts-with
//  3. name starts-with
//  4. alphabetical username
func (r *userRepository) Search(ctx context.Context, query string, excludeUserId string, limit int, offset int) ([]UserLite, error) {
	const sql = `
SELECT id, username, name, color
FROM users
WHERE id <> $1
  AND (username ILIKE $2 OR name ILIKE $2)
ORDER BY
  CASE
    WHEN LOWER(username) = LOWER($3) THEN 0
    WHEN username ILIKE $4 THEN 1
    WHEN name ILIKE $4 THEN 2
    ELSE 3
  END,
  username ASC
LIMIT $5 OFFSET $6`

	like := "%" + query + "%"
	prefix := query + "%"
	rows, err := r.pgx.Query(ctx, sql, excludeUserId, like, query, prefix, limit, offset)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]UserLite, 0, limit)
	for rows.Next() {
		var u UserLite
		if err := rows.Scan(&u.UserId, &u.Username, &u.Name, &u.Color); err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}
