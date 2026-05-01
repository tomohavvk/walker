package service

import (
	"context"
	"fmt"
	"log/slog"
	"sort"
	"time"

	"github.com/tomohavvk/go-walker-v2/internal/protocol/views"
	"github.com/tomohavvk/go-walker-v2/internal/protocol/ws"
	"github.com/tomohavvk/go-walker-v2/internal/repository"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
)

type DeviceLocationService interface {
	PersistLocations(ctx context.Context, deviceId string, in ws.LocationPersistIn) (ws.PersistLocationOut, error)
	GetLatestByGroupId(ctx context.Context, userId string, in ws.GroupDevicesLocationsIn) (*ws.GroupDevicesLocationsOut, error)
	GetHistoryByDeviceId(ctx context.Context, in ws.GetDeviceLocationHistoryIn) (*ws.GetDeviceLocationHistoryOut, error)
	// GetLatestByDeviceId returns the freshest enriched location for one
	// device or nil if the device has no points yet. Used by the
	// subscribe_device_location snapshot + the persist_location fan-out
	// to live subscribers.
	GetLatestByDeviceId(ctx context.Context, deviceId string) (*views.DeviceLocationView, error)
}

type deviceLocationService struct {
	logger *slog.Logger
	repo   repository.DeviceLocationRepository
}

func NewDeviceLocationService(logger *slog.Logger, repo repository.DeviceLocationRepository) DeviceLocationService {
	return &deviceLocationService{logger: logger, repo: repo}
}

func (s *deviceLocationService) PersistLocations(ctx context.Context, deviceId string, in ws.LocationPersistIn) (ws.PersistLocationOut, error) {
	if len(in.Locations) == 0 {
		return ws.PersistLocationOut{}, nil
	}

	locs := make([]entities.DeviceLocation, 0, len(in.Locations))
	for _, l := range in.Locations {
		if l.Latitude < -90 || l.Latitude > 90 || l.Longitude < -180 || l.Longitude > 180 {
			continue
		}
		locs = append(locs, entities.DeviceLocation{
			DeviceId:         deviceId,
			Latitude:         l.Latitude,
			Longitude:        l.Longitude,
			Accuracy:         l.Accuracy,
			Altitude:         l.Altitude,
			Speed:            l.Speed,
			Bearing:          l.Bearing,
			AltitudeAccuracy: l.AltitudeAccuracy,
			Time:             time.Unix(l.Time/1000, (l.Time%1000)*int64(time.Millisecond)),
		})
	}

	if len(locs) == 0 {
		return ws.PersistLocationOut{}, nil
	}

	sort.Slice(locs, func(i, j int) bool {
		return locs[i].Time.Before(locs[j].Time)
	})

	if err := s.repo.UpsertBatch(ctx, locs); err != nil {
		return ws.PersistLocationOut{}, fmt.Errorf("persist locations: %w", err)
	}

	return ws.PersistLocationOut{}, nil
}

func (s *deviceLocationService) GetLatestByGroupId(ctx context.Context, userId string, in ws.GroupDevicesLocationsIn) (*ws.GroupDevicesLocationsOut, error) {
	locs, err := s.repo.GetLatestByGroupId(ctx, userId, in.GroupId)
	if err != nil {
		return nil, fmt.Errorf("get latest locations: %w", err)
	}

	locViews := make([]views.DeviceLocationView, 0, len(locs))
	for _, l := range locs {
		deviceName := l.DeviceName
		if deviceName == "" {
			deviceName = l.DeviceId
		}
		locViews = append(locViews, views.DeviceLocationView{
			DeviceId:         l.DeviceId,
			UserId:           l.UserId,
			DeviceName:       deviceName,
			DeviceColor:      l.DeviceColor,
			Latitude:         l.Latitude,
			Longitude:        l.Longitude,
			Accuracy:         l.Accuracy,
			Altitude:         l.Altitude,
			Speed:            l.Speed,
			Bearing:          l.Bearing,
			AltitudeAccuracy: l.AltitudeAccuracy,
			Time:             l.Time,
			IsOnline:         l.IsOnline,
		})
	}

	return &ws.GroupDevicesLocationsOut{Locations: locViews}, nil
}

func (s *deviceLocationService) GetLatestByDeviceId(ctx context.Context, deviceId string) (*views.DeviceLocationView, error) {
	l, err := s.repo.GetLatestByDeviceId(ctx, deviceId)
	if err != nil {
		return nil, fmt.Errorf("get latest by device id: %w", err)
	}
	if l == nil {
		return nil, nil
	}
	name := l.DeviceName
	if name == "" {
		name = l.DeviceId
	}
	v := views.DeviceLocationView{
		DeviceId:         l.DeviceId,
		UserId:           l.UserId,
		DeviceName:       name,
		DeviceColor:      l.DeviceColor,
		Latitude:         l.Latitude,
		Longitude:        l.Longitude,
		Accuracy:         l.Accuracy,
		Altitude:         l.Altitude,
		Speed:            l.Speed,
		Bearing:          l.Bearing,
		AltitudeAccuracy: l.AltitudeAccuracy,
		Time:             l.Time,
		IsOnline:         l.IsOnline,
	}
	return &v, nil
}

func (s *deviceLocationService) GetHistoryByDeviceId(ctx context.Context, in ws.GetDeviceLocationHistoryIn) (*ws.GetDeviceLocationHistoryOut, error) {
	limit := in.Limit
	if limit <= 0 || limit > 500 {
		limit = 200
	}

	locs, err := s.repo.GetHistoryByDeviceId(ctx, in.DeviceId, limit)
	if err != nil {
		return nil, fmt.Errorf("get device location history: %w", err)
	}

	locViews := make([]views.DeviceLocationView, 0, len(locs))
	for _, l := range locs {
		locViews = append(locViews, views.DeviceLocationView{
			DeviceId:         l.DeviceId,
			Latitude:         l.Latitude,
			Longitude:        l.Longitude,
			Accuracy:         l.Accuracy,
			Altitude:         l.Altitude,
			Speed:            l.Speed,
			Bearing:          l.Bearing,
			AltitudeAccuracy: l.AltitudeAccuracy,
			Time:             l.Time,
		})
	}

	return &ws.GetDeviceLocationHistoryOut{DeviceId: in.DeviceId, Locations: locViews}, nil
}
