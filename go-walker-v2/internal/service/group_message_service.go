package service

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"github.com/tomohavvk/go-walker-v2/internal/protocol/views"
	ws "github.com/tomohavvk/go-walker-v2/internal/protocol/ws"
	"github.com/tomohavvk/go-walker-v2/internal/repository"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
)

var ErrMessageEmpty = errors.New("message must not be empty")
var ErrMessageTooLong = errors.New("message must be at most 512 characters")

type GroupMessagesService interface {
	Create(ctx context.Context, userId string, in ws.CreateGroupMessageIn) (*ws.CreateGroupMessageOut, error)
	GetAllByGroupId(ctx context.Context, in ws.GetGroupMessagesIn) (*ws.GetGroupMessagesOut, error)
}

type groupMessagesService struct {
	logger   *slog.Logger
	repo     repository.GroupMessagesRepository
	userRepo repository.UserRepository
}

func NewGroupMessagesService(logger *slog.Logger, repo repository.GroupMessagesRepository, userRepo repository.UserRepository) GroupMessagesService {
	return &groupMessagesService{logger: logger, repo: repo, userRepo: userRepo}
}

func (s *groupMessagesService) Create(ctx context.Context, userId string, in ws.CreateGroupMessageIn) (*ws.CreateGroupMessageOut, error) {
	if len(in.Message) == 0 {
		return nil, ErrMessageEmpty
	}
	if len(in.Message) > 512 {
		return nil, ErrMessageTooLong
	}

	now := time.Now()
	msg := entities.GroupMessage{
		GroupId:      in.GroupId,
		AuthorUserId: userId,
		Message:      in.Message,
		CreatedAt:    now,
	}

	if err := s.repo.Insert(ctx, msg); err != nil {
		return nil, fmt.Errorf("create message: %w", err)
	}

	authorName := userId
	if user, err := s.userRepo.FindById(ctx, userId); err == nil && user != nil && user.Name != "" {
		authorName = user.Name
	}

	return &ws.CreateGroupMessageOut{
		GroupId:      in.GroupId,
		AuthorUserId: userId,
		AuthorName:   authorName,
		Message:      in.Message,
		CreatedAt:    now,
	}, nil
}

func (s *groupMessagesService) GetAllByGroupId(ctx context.Context, in ws.GetGroupMessagesIn) (*ws.GetGroupMessagesOut, error) {
	limit := clampLimit(in.Limit)

	messages, err := s.repo.FindAllByGroupId(ctx, in.GroupId, limit, in.Offset, in.Before)
	if err != nil {
		return nil, fmt.Errorf("get messages: %w", err)
	}

	msgViews := make([]views.GroupMessageView, 0, len(messages))
	for _, m := range messages {
		authorName := m.AuthorName
		if authorName == "" {
			authorName = m.AuthorUserId
		}
		msgViews = append(msgViews, views.GroupMessageView{
			GroupId:      m.GroupId,
			AuthorUserId: m.AuthorUserId,
			AuthorName:   authorName,
			Message:      m.Message,
			CreatedAt:    m.CreatedAt,
		})
	}

	return &ws.GetGroupMessagesOut{Messages: msgViews}, nil
}
