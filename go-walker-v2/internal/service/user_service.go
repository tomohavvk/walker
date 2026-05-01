package service

import (
	"context"
	"log/slog"
	"strings"

	"github.com/tomohavvk/go-walker-v2/internal/protocol/views"
	ws "github.com/tomohavvk/go-walker-v2/internal/protocol/ws"
	"github.com/tomohavvk/go-walker-v2/internal/repository"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
)

type UserService interface {
	FindById(ctx context.Context, id string) (*entities.User, error)
	UpdateName(ctx context.Context, userId, name string) error
	UpdateColor(ctx context.Context, userId, color string) error
	SearchUsers(ctx context.Context, userId string, in ws.SearchUsersIn) (*ws.SearchUsersOut, error)
}

type userService struct {
	logger *slog.Logger
	repo   repository.UserRepository
}

func NewUserService(logger *slog.Logger, repo repository.UserRepository) UserService {
	return &userService{logger: logger, repo: repo}
}

func (s *userService) FindById(ctx context.Context, id string) (*entities.User, error) {
	return s.repo.FindById(ctx, id)
}

func (s *userService) UpdateName(ctx context.Context, userId, name string) error {
	return s.repo.UpdateName(ctx, userId, name)
}

func (s *userService) UpdateColor(ctx context.Context, userId, color string) error {
	return s.repo.UpdateColor(ctx, userId, color)
}

func (s *userService) SearchUsers(ctx context.Context, userId string, in ws.SearchUsersIn) (*ws.SearchUsersOut, error) {
	q := strings.TrimSpace(in.Query)
	if len(q) < 2 {
		return &ws.SearchUsersOut{Users: []views.UserLiteView{}}, nil
	}
	limit := in.Limit
	if limit <= 0 {
		limit = 20
	}
	if limit > 50 {
		limit = 50
	}
	offset := in.Offset
	if offset < 0 {
		offset = 0
	}
	rows, err := s.repo.Search(ctx, q, userId, limit, offset)
	if err != nil {
		return nil, err
	}
	out := make([]views.UserLiteView, 0, len(rows))
	for _, u := range rows {
		out = append(out, views.UserLiteView{
			UserId:   u.UserId,
			Username: u.Username,
			Name:     u.Name,
			Color:    u.Color,
		})
	}
	return &ws.SearchUsersOut{Users: out}, nil
}
