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

var (
	ErrGroupNameTooLong = errors.New("group name must be 1-128 characters")
	ErrDescTooLong      = errors.New("description must be at most 256 characters")
	ErrPublicIdInvalid  = errors.New("public_id must be 5-32 characters")
	ErrNotMember        = errors.New("not a member of this group")
	ErrPaginationLimit  = errors.New("limit must be 1-100")
)

type GroupService interface {
	Create(ctx context.Context, userId string, in ws.CreateGroupIn) (*ws.CreateGroupOut, error)
	SearchGroups(ctx context.Context, userId string, in ws.SearchGroupsIn) (*ws.SearchGroupsOut, error)
	GetAllByUserId(ctx context.Context, userId string, in ws.GetGroupsIn) (*ws.GetGroupsOut, error)
	Join(ctx context.Context, userId string, in ws.JoinGroupIn) (*ws.JoinGroupOut, error)
	IsPublicIdAvailable(ctx context.Context, publicId string) (*ws.IsPublicIdAvailableOut, error)
	FindOnlineUserIdsByGroupId(ctx context.Context, groupId string) ([]string, error)
	FindGroupIdsByUserId(ctx context.Context, userId string) ([]string, error)
	CheckMembership(ctx context.Context, userId string, groupId string) error
	SharesAnyGroup(ctx context.Context, userA string, userB string) (bool, error)
	MarkRead(ctx context.Context, userId string, groupId string) (time.Time, error)
	Leave(ctx context.Context, userId string, groupId string) error
}

type groupService struct {
	logger *slog.Logger
	repo   repository.GroupRepository
}

func NewGroupService(logger *slog.Logger, repo repository.GroupRepository) GroupService {
	return &groupService{logger: logger, repo: repo}
}

func clampLimit(limit int) int {
	if limit < 1 {
		return 20
	}
	if limit > 100 {
		return 100
	}
	return limit
}

func (s *groupService) Create(ctx context.Context, userId string, in ws.CreateGroupIn) (*ws.CreateGroupOut, error) {
	if len(in.Name) < 1 || len(in.Name) > 128 {
		return nil, ErrGroupNameTooLong
	}
	if in.Description != nil && len(*in.Description) > 256 {
		return nil, ErrDescTooLong
	}
	if in.IsPublic && in.PublicId != nil {
		pid := *in.PublicId
		if len(pid) < 5 || len(pid) > 32 {
			return nil, ErrPublicIdInvalid
		}
	}

	now := time.Now()
	isJoined := true
	group := entities.Group{
		Id:          in.Id,
		OwnerUserId: userId,
		Name:        in.Name,
		IsPublic:    in.IsPublic,
		PublicId:    in.PublicId,
		Description: in.Description,
		CreatedAt:   now,
		UpdatedAt:   now,
		IsJoined:    &isJoined,
	}

	userGroup := entities.UserGroup{
		UserId:    userId,
		GroupId:   in.Id,
		CreatedAt: now,
	}

	if err := s.repo.Insert(ctx, group, userGroup); err != nil {
		return nil, fmt.Errorf("create group: %w", err)
	}

	return &ws.CreateGroupOut{
		Group: groupToView(group),
	}, nil
}

func (s *groupService) SearchGroups(ctx context.Context, userId string, in ws.SearchGroupsIn) (*ws.SearchGroupsOut, error) {
	limit := clampLimit(in.Limit)
	groups, err := s.repo.SearchGroups(ctx, userId, in.Filter, limit, in.Offset)
	if err != nil {
		return nil, fmt.Errorf("search groups: %w", err)
	}

	groupViews := make([]views.GroupView, 0, len(groups))
	for _, g := range groups {
		groupViews = append(groupViews, groupToView(g))
	}

	return &ws.SearchGroupsOut{Groups: groupViews}, nil
}

func (s *groupService) GetAllByUserId(ctx context.Context, userId string, in ws.GetGroupsIn) (*ws.GetGroupsOut, error) {
	limit := clampLimit(in.Limit)
	groups, err := s.repo.FindAllByUserId(ctx, userId, limit, in.Offset, in.Since)
	if err != nil {
		return nil, fmt.Errorf("get groups: %w", err)
	}

	groupViews := make([]views.GroupView, 0, len(groups))
	for _, g := range groups {
		groupViews = append(groupViews, groupToView(g))
	}

	return &ws.GetGroupsOut{Groups: groupViews, IsDelta: in.Since != nil}, nil
}

func (s *groupService) Join(ctx context.Context, userId string, in ws.JoinGroupIn) (*ws.JoinGroupOut, error) {
	now := time.Now()
	ug := entities.UserGroup{
		UserId:    userId,
		GroupId:   in.GroupId,
		CreatedAt: now,
	}

	if err := s.repo.Join(ctx, ug); err != nil {
		return nil, fmt.Errorf("join group: %w", err)
	}

	return &ws.JoinGroupOut{
		UserGroup: views.UserGroupView{
			GroupId:   in.GroupId,
			UserId:    userId,
			CreatedAt: now,
		},
	}, nil
}

func (s *groupService) IsPublicIdAvailable(ctx context.Context, publicId string) (*ws.IsPublicIdAvailableOut, error) {
	group, err := s.repo.FindByPublicId(ctx, publicId)
	if err != nil {
		return &ws.IsPublicIdAvailableOut{Available: true}, nil
	}
	return &ws.IsPublicIdAvailableOut{Available: group == nil}, nil
}

func (s *groupService) FindOnlineUserIdsByGroupId(ctx context.Context, groupId string) ([]string, error) {
	return s.repo.FindOnlineUserIdsByGroupId(ctx, groupId)
}

func (s *groupService) FindGroupIdsByUserId(ctx context.Context, userId string) ([]string, error) {
	return s.repo.FindGroupIdsByUserId(ctx, userId)
}

func (s *groupService) CheckMembership(ctx context.Context, userId string, groupId string) error {
	isMember, err := s.repo.IsMember(ctx, userId, groupId)
	if err != nil {
		return fmt.Errorf("check membership: %w", err)
	}
	if !isMember {
		return ErrNotMember
	}
	return nil
}

// SharesAnyGroup — true iff both users share at least one group.
// Gates location/history access between group-mates who aren't mutual
// contacts: joining a group is explicit opt-in to share location with
// its members, so contact-level "hidden" toggles don't apply here.
func (s *groupService) SharesAnyGroup(ctx context.Context, userA string, userB string) (bool, error) {
	return s.repo.SharesAnyGroup(ctx, userA, userB)
}

func (s *groupService) MarkRead(ctx context.Context, userId string, groupId string) (time.Time, error) {
	if err := s.CheckMembership(ctx, userId, groupId); err != nil {
		return time.Time{}, err
	}
	now := time.Now()
	if err := s.repo.MarkRead(ctx, userId, groupId, now); err != nil {
		return time.Time{}, fmt.Errorf("mark group read: %w", err)
	}
	return now, nil
}

func (s *groupService) Leave(ctx context.Context, userId string, groupId string) error {
	if err := s.CheckMembership(ctx, userId, groupId); err != nil {
		return err
	}
	if err := s.repo.Leave(ctx, userId, groupId); err != nil {
		return fmt.Errorf("leave group: %w", err)
	}
	return nil
}

func groupToView(g entities.Group) views.GroupView {
	isJoined := false
	if g.IsJoined != nil {
		isJoined = *g.IsJoined
	}
	var authorName *string
	if g.LastMessageAuthorName != "" {
		n := g.LastMessageAuthorName
		authorName = &n
	}
	return views.GroupView{
		Id:                      g.Id,
		OwnerUserId:             g.OwnerUserId,
		Name:                    g.Name,
		IsJoined:                isJoined,
		IsPublic:                g.IsPublic,
		PublicId:                g.PublicId,
		Description:             g.Description,
		CreatedAt:               g.CreatedAt,
		UpdatedAt:               g.UpdatedAt,
		LastMessageAt:           g.LastMessageAt,
		LastMessagePreview:      g.LastMessagePreview,
		LastMessageAuthorUserId: g.LastMessageAuthorUserId,
		LastMessageAuthorName:   authorName,
		UnreadCount:             g.UnreadCount,
	}
}
