package service

import (
	"context"
	"log/slog"
	"time"

	"github.com/tomohavvk/go-walker-v2/internal/repository"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
)

type DeviceService interface {
	Register(ctx context.Context, deviceId string, remoteAddr string) error
	Unregister(ctx context.Context, deviceId string) error
	FindById(ctx context.Context, deviceId string) (*entities.Device, error)
	FindByToken(ctx context.Context, token string) (*entities.Device, error)
	UpdateName(ctx context.Context, deviceId string, name string) error
	ListByUser(ctx context.Context, userId string) ([]entities.Device, error)
}

type deviceService struct {
	logger *slog.Logger
	repo   repository.DeviceRepository
}

func NewDeviceService(logger *slog.Logger, repo repository.DeviceRepository) DeviceService {
	return &deviceService{logger: logger, repo: repo}
}

func (s *deviceService) Register(ctx context.Context, deviceId string, remoteAddr string) error {
	now := time.Now()
	device := entities.Device{
		Id:         deviceId,
		Status:     "online",
		RemoteAddr: remoteAddr,
		UpdatedAt:  now,
	}
	return s.repo.Register(ctx, device)
}

func (s *deviceService) Unregister(ctx context.Context, deviceId string) error {
	return s.repo.Unregister(ctx, deviceId)
}

func (s *deviceService) FindById(ctx context.Context, deviceId string) (*entities.Device, error) {
	return s.repo.FindById(ctx, deviceId)
}

func (s *deviceService) FindByToken(ctx context.Context, token string) (*entities.Device, error) {
	return s.repo.FindByToken(ctx, token)
}

func (s *deviceService) UpdateName(ctx context.Context, deviceId string, name string) error {
	return s.repo.UpdateName(ctx, deviceId, name)
}

func (s *deviceService) ListByUser(ctx context.Context, userId string) ([]entities.Device, error) {
	return s.repo.ListByUser(ctx, userId)
}
