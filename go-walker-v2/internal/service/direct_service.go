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
	"github.com/tomohavvk/go-walker-v2/internal/util"
)

var (
	ErrCannotMessageSelf    = errors.New("cannot open a direct conversation with yourself")
	ErrRecipientNotFound    = errors.New("recipient user not found")
	ErrConversationNotFound = errors.New("conversation not found")
)

// SendResult carries enough data for the hub to fan a sent message out
// to both participants and to update read ticks for the recipient if
// they are already viewing the conversation.
type SendResult struct {
	Message         views.DirectMessageView
	AuthorUserId    string
	RecipientUserId string
}

// MarkReadResult is returned to the hub so it can notify the author of
// the messages that their copies are now marked read on the recipient.
type MarkReadResult struct {
	ConversationId string
	ReaderUserId   string
	AuthorUserId   string // the other participant — needs the broadcast
	ReadAt         time.Time
	MarkedCount    int64
}

type DirectService interface {
	OpenConversation(ctx context.Context, userId string, in ws.OpenDirectConversationIn) (*ws.OpenDirectConversationOut, error)
	ListConversations(ctx context.Context, userId string, in ws.GetDirectConversationsIn) (*ws.GetDirectConversationsOut, error)
	GetMessages(ctx context.Context, userId string, in ws.GetDirectMessagesIn) (*ws.GetDirectMessagesOut, error)
	SendMessage(ctx context.Context, userId string, in ws.SendDirectMessageIn) (*SendResult, error)
	MarkRead(ctx context.Context, userId string, in ws.MarkDirectReadIn) (*MarkReadResult, error)
}

// ContactAcceptanceChecker is the minimal slice of ContactService the
// direct service needs to gate sends/opens on mutual acceptance. A
// local interface keeps the import direction tidy and lets tests pass
// a stub.
type ContactAcceptanceChecker interface {
	AreAccepted(ctx context.Context, userA, userB string) (bool, error)
}

type directService struct {
	logger   *slog.Logger
	repo     repository.DirectRepository
	userRepo repository.UserRepository
	contacts ContactAcceptanceChecker
}

func NewDirectService(logger *slog.Logger, repo repository.DirectRepository, userRepo repository.UserRepository, contacts ContactAcceptanceChecker) DirectService {
	return &directService{logger: logger, repo: repo, userRepo: userRepo, contacts: contacts}
}

func (s *directService) OpenConversation(ctx context.Context, userId string, in ws.OpenDirectConversationIn) (*ws.OpenDirectConversationOut, error) {
	if in.OtherUserId == "" || in.OtherUserId == userId {
		return nil, ErrCannotMessageSelf
	}

	other, err := s.userRepo.FindById(ctx, in.OtherUserId)
	if err != nil || other == nil {
		return nil, ErrRecipientNotFound
	}

	// Contact-gate policy for OPEN:
	// If a conversation already exists we let the client open it so
	// prior DM history stays accessible even after the contacts pair
	// is revoked (or if the user was added to a group and got the DM
	// deep-link before accepting). Creating a brand-new conversation
	// with someone you aren't mutually accepted with is blocked —
	// that's the initiation path SendMessage is about to take.
	if s.contacts != nil {
		accepted, err := s.contacts.AreAccepted(ctx, userId, in.OtherUserId)
		if err != nil {
			return nil, fmt.Errorf("contact gate: %w", err)
		}
		if !accepted {
			// Peek for an existing conversation BEFORE calling
			// FindOrCreateConversation (which would create one).
			a, b := repository.OrderPair(userId, in.OtherUserId)
			existing, ferr := s.repo.FindConversationByPair(ctx, a, b)
			if ferr != nil {
				return nil, fmt.Errorf("find conversation by pair: %w", ferr)
			}
			if existing == nil {
				return nil, ErrContactsNotAccepted
			}
			view := s.conversationToView(*existing, userId, other)
			return &ws.OpenDirectConversationOut{Conversation: view}, nil
		}
	}

	newId := util.NewID()
	conv, _, err := s.repo.FindOrCreateConversation(ctx, newId, userId, in.OtherUserId)
	if err != nil {
		return nil, fmt.Errorf("find or create conversation: %w", err)
	}

	view := s.conversationToView(conv, userId, other)
	return &ws.OpenDirectConversationOut{Conversation: view}, nil
}

func (s *directService) ListConversations(ctx context.Context, userId string, in ws.GetDirectConversationsIn) (*ws.GetDirectConversationsOut, error) {
	limit := clampLimit(in.Limit)
	rows, err := s.repo.ListConversations(ctx, userId, limit, in.Offset, in.Since)
	if err != nil {
		return nil, fmt.Errorf("list conversations: %w", err)
	}

	out := make([]views.DirectConversationView, 0, len(rows))
	for _, c := range rows {
		out = append(out, views.DirectConversationView{
			Id:                      c.Id,
			OtherUserId:             c.OtherUserId,
			OtherUserName:           fallback(c.OtherUserName, c.OtherUserId),
			OtherUserColor:          c.OtherUserColor,
			CreatedAt:               c.CreatedAt,
			UpdatedAt:               c.UpdatedAt,
			LastMessageAt:           c.LastMessageAt,
			LastMessagePreview:      c.LastMessagePreview,
			LastMessageAuthorUserId: c.LastMessageAuthorUserId,
			UnreadCount:             c.UnreadCount,
		})
	}
	return &ws.GetDirectConversationsOut{Conversations: out, IsDelta: in.Since != nil}, nil
}

func (s *directService) GetMessages(ctx context.Context, userId string, in ws.GetDirectMessagesIn) (*ws.GetDirectMessagesOut, error) {
	conv, err := s.repo.FindConversationById(ctx, userId, in.ConversationId)
	if err != nil {
		return nil, fmt.Errorf("find conversation: %w", err)
	}
	if conv == nil {
		return nil, ErrConversationNotFound
	}

	limit := clampLimit(in.Limit)
	msgs, err := s.repo.FindMessages(ctx, in.ConversationId, limit, in.Offset, in.Before)
	if err != nil {
		return nil, fmt.Errorf("find messages: %w", err)
	}

	out := make([]views.DirectMessageView, 0, len(msgs))
	for _, m := range msgs {
		out = append(out, messageToView(m))
	}
	return &ws.GetDirectMessagesOut{ConversationId: in.ConversationId, Messages: out}, nil
}

func (s *directService) SendMessage(ctx context.Context, userId string, in ws.SendDirectMessageIn) (*SendResult, error) {
	if len(in.Message) == 0 {
		return nil, ErrMessageEmpty
	}
	if len(in.Message) > 512 {
		return nil, ErrMessageTooLong
	}

	conv, err := s.repo.FindConversationById(ctx, userId, in.ConversationId)
	if err != nil {
		return nil, fmt.Errorf("find conversation: %w", err)
	}
	if conv == nil {
		return nil, ErrConversationNotFound
	}

	recipient := conv.UserAId
	if recipient == userId {
		recipient = conv.UserBId
	}

	// Contact-gate policy for SEND:
	// Unlike OPEN (which permits read-only history access when a
	// conversation already exists), SEND always requires mutual
	// acceptance. This blocks new messages after a contact revoke and
	// after a pending-out flow that the other side hasn't accepted yet.
	if s.contacts != nil {
		accepted, gerr := s.contacts.AreAccepted(ctx, userId, recipient)
		if gerr != nil {
			return nil, fmt.Errorf("contact gate: %w", gerr)
		}
		if !accepted {
			return nil, ErrContactsNotAccepted
		}
	}

	now := time.Now()
	msg := entities.DirectMessage{
		Id:              util.NewID(),
		ConversationId:  conv.Id,
		AuthorUserId:    userId,
		RecipientUserId: recipient,
		Message:         in.Message,
		CreatedAt:       now,
	}
	if err := s.repo.InsertMessage(ctx, msg); err != nil {
		return nil, fmt.Errorf("insert message: %w", err)
	}

	return &SendResult{
		Message:         messageToView(msg),
		AuthorUserId:    userId,
		RecipientUserId: recipient,
	}, nil
}

func (s *directService) MarkRead(ctx context.Context, userId string, in ws.MarkDirectReadIn) (*MarkReadResult, error) {
	conv, err := s.repo.FindConversationById(ctx, userId, in.ConversationId)
	if err != nil {
		return nil, fmt.Errorf("find conversation: %w", err)
	}
	if conv == nil {
		return nil, ErrConversationNotFound
	}

	readAt, n, err := s.repo.MarkRead(ctx, in.ConversationId, userId)
	if err != nil {
		return nil, fmt.Errorf("mark read: %w", err)
	}

	author := conv.UserAId
	if author == userId {
		author = conv.UserBId
	}

	return &MarkReadResult{
		ConversationId: in.ConversationId,
		ReaderUserId:   userId,
		AuthorUserId:   author,
		ReadAt:         readAt,
		MarkedCount:    n,
	}, nil
}

func (s *directService) conversationToView(c entities.DirectConversation, viewerUserId string, other *entities.User) views.DirectConversationView {
	otherId := c.UserAId
	if otherId == viewerUserId {
		otherId = c.UserBId
	}
	name := otherId
	color := ""
	if other != nil {
		if other.Name != "" {
			name = other.Name
		}
		color = other.Color
	}
	return views.DirectConversationView{
		Id:                      c.Id,
		OtherUserId:             otherId,
		OtherUserName:           name,
		OtherUserColor:          color,
		CreatedAt:               c.CreatedAt,
		UpdatedAt:               c.UpdatedAt,
		LastMessageAt:           c.LastMessageAt,
		LastMessagePreview:      c.LastMessagePreview,
		LastMessageAuthorUserId: c.LastMessageAuthorUserId,
		UnreadCount:             0,
	}
}

func messageToView(m entities.DirectMessage) views.DirectMessageView {
	return views.DirectMessageView{
		Id:              m.Id,
		ConversationId:  m.ConversationId,
		AuthorUserId:    m.AuthorUserId,
		RecipientUserId: m.RecipientUserId,
		Message:         m.Message,
		CreatedAt:       m.CreatedAt,
		ReadAt:          m.ReadAt,
	}
}

func fallback(s, def string) string {
	if s == "" {
		return def
	}
	return s
}
