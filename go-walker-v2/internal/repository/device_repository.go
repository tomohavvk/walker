package repository

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"time"

	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
	"gorm.io/gorm"
)

type DeviceRepository interface {
	Register(ctx context.Context, device entities.Device) error
	Unregister(ctx context.Context, deviceId string) error
	FindById(ctx context.Context, deviceId string) (*entities.Device, error)
	FindByToken(ctx context.Context, token string) (*entities.Device, error)
	UpdateName(ctx context.Context, deviceId string, name string) error

	// CreateForUser inserts a new device row bound to userId. Returns an
	// error wrapping gorm's unique-constraint violation when (user_id, name)
	// already exists so callers can map to a clean 409.
	CreateForUser(ctx context.Context, userId, deviceId, deviceName, remoteAddr string) (entities.Device, error)
	// RotateToken generates a new token for deviceId and persists it.
	RotateToken(ctx context.Context, deviceId string) (string, error)
	// UpdateNameForUser renames a device scoped to userId. Respects UNIQUE
	// (user_id, name).
	UpdateNameForUser(ctx context.Context, userId, deviceId, newName string) error
	// Delete hard-deletes the device row — used by logout.
	Delete(ctx context.Context, deviceId string) error
	ListByUser(ctx context.Context, userId string) ([]entities.Device, error)
}

type deviceRepository struct {
	db *gorm.DB
}

func NewDeviceRepository(db *gorm.DB) DeviceRepository {
	return &deviceRepository{db: db}
}

func (r *deviceRepository) Register(ctx context.Context, device entities.Device) error {
	return r.db.WithContext(ctx).
		Table("devices").
		Where("id = ?", device.Id).
		Updates(map[string]interface{}{
			"status":      "online",
			"remote_addr": device.RemoteAddr,
			"updated_at":  time.Now(),
		}).Error
}

func (r *deviceRepository) Unregister(ctx context.Context, deviceId string) error {
	return r.db.WithContext(ctx).
		Table("devices").
		Where("id = ?", deviceId).
		Updates(map[string]interface{}{
			"status":     "offline",
			"updated_at": time.Now(),
		}).Error
}

func (r *deviceRepository) FindById(ctx context.Context, deviceId string) (*entities.Device, error) {
	var device entities.Device
	err := r.db.WithContext(ctx).
		Table("devices").
		Where("id = ?", deviceId).
		First(&device).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return &device, nil
}

func (r *deviceRepository) FindByToken(ctx context.Context, token string) (*entities.Device, error) {
	var device entities.Device
	err := r.db.WithContext(ctx).
		Table("devices").
		Where("token = ?", token).
		First(&device).Error
	if err != nil {
		return nil, err
	}
	return &device, nil
}

func (r *deviceRepository) UpdateName(ctx context.Context, deviceId string, name string) error {
	return r.db.WithContext(ctx).
		Table("devices").
		Where("id = ?", deviceId).
		Updates(map[string]interface{}{
			"name":       name,
			"updated_at": time.Now(),
		}).Error
}

func (r *deviceRepository) CreateForUser(ctx context.Context, userId, deviceId, deviceName, remoteAddr string) (entities.Device, error) {
	token, err := generateToken()
	if err != nil {
		return entities.Device{}, err
	}

	now := time.Now()
	device := entities.Device{
		Id:         deviceId,
		UserId:     userId,
		Token:      token,
		Name:       deviceName,
		Status:     "offline",
		RemoteAddr: remoteAddr,
		CreatedAt:  now,
		UpdatedAt:  now,
	}

	if err := r.db.WithContext(ctx).Table("devices").Create(&device).Error; err != nil {
		return entities.Device{}, err
	}
	return device, nil
}

func (r *deviceRepository) RotateToken(ctx context.Context, deviceId string) (string, error) {
	token, err := generateToken()
	if err != nil {
		return "", err
	}
	err = r.db.WithContext(ctx).
		Table("devices").
		Where("id = ?", deviceId).
		Updates(map[string]interface{}{
			"token":      token,
			"updated_at": time.Now(),
		}).Error
	if err != nil {
		return "", err
	}
	return token, nil
}

func (r *deviceRepository) UpdateNameForUser(ctx context.Context, userId, deviceId, newName string) error {
	return r.db.WithContext(ctx).
		Table("devices").
		Where("id = ? AND user_id = ?", deviceId, userId).
		Updates(map[string]interface{}{
			"name":       newName,
			"updated_at": time.Now(),
		}).Error
}

func (r *deviceRepository) Delete(ctx context.Context, deviceId string) error {
	return r.db.WithContext(ctx).
		Table("devices").
		Where("id = ?", deviceId).
		Delete(nil).Error
}

func (r *deviceRepository) ListByUser(ctx context.Context, userId string) ([]entities.Device, error) {
	var devices []entities.Device
	err := r.db.WithContext(ctx).
		Table("devices").
		Where("user_id = ?", userId).
		Find(&devices).Error
	return devices, err
}

func generateToken() (string, error) {
	b := make([]byte, 48)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}
