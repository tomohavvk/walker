package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"

	gojson "github.com/goccy/go-json"
	"github.com/tomohavvk/go-walker-v2/internal/protocol/views"
	ws "github.com/tomohavvk/go-walker-v2/internal/protocol/ws"
	"github.com/tomohavvk/go-walker-v2/internal/repository"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
)

var (
	ErrContactUserNotFound = errors.New("contact user not found")
	ErrCannotAddSelf       = errors.New("cannot add yourself as a contact")
	ErrContactNotFound     = errors.New("contact not found")
	// ErrNoPendingRequest is returned when accept/decline is called on
	// a pair that isn't in pending_in for the acceptor. The WS handler
	// surfaces this as the "contacts_no_pending_request" error code.
	ErrNoPendingRequest = errors.New("no pending contact request")
	// ErrContactsNotAccepted gates direct-message send: both sides must
	// have status='accepted' on the contacts pair. The WS handler
	// surfaces this as the "contacts_not_accepted" error code so the
	// client can show "You need to accept each other as contacts first."
	ErrContactsNotAccepted = errors.New("contacts_not_accepted")
)

// Error codes surfaced to the client via the standard `error` frame.
// Clients should branch on these strings; free-form messages are not
// stable.
const (
	ErrCodeContactsNotAccepted = "contacts_not_accepted"
	ErrCodeNoPendingRequest    = "contacts_no_pending_request"
)

type ContactService interface {
	AddByUsername(ctx context.Context, ownerUserId, username string) (*ws.AddContactOut, error)
	AddByUserId(ctx context.Context, ownerUserId, targetUserId string) (*ws.AddContactOut, error)
	AcceptRequest(ctx context.Context, ownerUserId, contactUserId string) (*ws.AcceptContactRequestOut, error)
	DeclineRequest(ctx context.Context, ownerUserId, contactUserId string) error
	Remove(ctx context.Context, ownerUserId, contactUserId string) error
	List(ctx context.Context, ownerUserId string, in ws.GetContactsIn) (*ws.GetContactsOut, error)
	SetLocationHidden(ctx context.Context, ownerUserId, contactUserId string, hidden bool) (*views.ContactView, error)
	// IsLocationHidden is used by location broadcast paths to check
	// whether the contact's owner has hidden their location from a given
	// viewer. "from" is the device/user whose location is being sent,
	// "to" is the recipient.
	IsLocationHidden(ctx context.Context, fromUserId, toUserId string) (bool, error)
	// AreAccepted returns true iff both-sided contact rows exist with
	// status='accepted' for the (userA,userB) pair. Used by the direct
	// message gate.
	AreAccepted(ctx context.Context, userA, userB string) (bool, error)
}

// OnlineChecker is satisfied by the Hub and gives the contact service a
// way to stamp the computed `online` field on each ContactView. A small
// interface keeps the service free of a direct hub import.
type OnlineChecker interface {
	IsUserOnline(userId string) bool
}

// ContactEventBus is the minimal interface the contact service needs to
// fan server-push frames out to online users. The hub implements it;
// declaring a small interface here keeps the service free of a hub
// import and mirrors the OnlineChecker pattern already in use.
type ContactEventBus interface {
	SendToUsers(userIds []string, out ws.MessageOut)
}

type contactService struct {
	logger   *slog.Logger
	repo     repository.ContactRepository
	userRepo repository.UserRepository
	online   OnlineChecker
	events   ContactEventBus
}

func NewContactService(
	logger *slog.Logger,
	repo repository.ContactRepository,
	userRepo repository.UserRepository,
	online OnlineChecker,
	events ContactEventBus,
) ContactService {
	return &contactService{
		logger:   logger,
		repo:     repo,
		userRepo: userRepo,
		online:   online,
		events:   events,
	}
}

// AddByUsername sends a contact request from ownerUserId to the user
// with the given username. The pair is always inserted atomically
// (pending_out for the requester, pending_in for the target). If a
// pair already exists in any status, AddPair is a no-op and we return
// the current view — the call is idempotent by design so spam-taps or
// offline-queued duplicate frames don't error out.
//
// On successful commit we fire `contact_request_received` to the
// target if they're online. Offline targets will see the pending_in
// row on their next get_contacts.
func (s *contactService) AddByUsername(ctx context.Context, ownerUserId, username string) (*ws.AddContactOut, error) {
	if username == "" {
		return nil, ErrContactUserNotFound
	}
	target, err := s.userRepo.FindByUsername(ctx, username)
	if err != nil {
		return nil, fmt.Errorf("find user by username: %w", err)
	}
	if target == nil {
		return nil, ErrContactUserNotFound
	}
	return s.addPairAndFanout(ctx, ownerUserId, target.Id)
}

// AddByUserId is the userId-addressed counterpart to AddByUsername —
// used by UI paths (group avatar tap, QR scan later) where the target's
// username isn't known or reliable, but the userId is. Same semantics
// and idempotency guarantees otherwise.
func (s *contactService) AddByUserId(ctx context.Context, ownerUserId, targetUserId string) (*ws.AddContactOut, error) {
	if targetUserId == "" {
		return nil, ErrContactUserNotFound
	}
	target, err := s.userRepo.FindById(ctx, targetUserId)
	if err != nil {
		return nil, fmt.Errorf("find user by id: %w", err)
	}
	if target == nil {
		return nil, ErrContactUserNotFound
	}
	return s.addPairAndFanout(ctx, ownerUserId, target.Id)
}

// Common tail of AddByUsername / AddByUserId: insert (idempotent) the
// pending pair, re-read the enriched owner-side view for the HTTP-style
// response, and fire the server-push to the target if they're online.
func (s *contactService) addPairAndFanout(ctx context.Context, ownerUserId, targetUserId string) (*ws.AddContactOut, error) {
	if targetUserId == ownerUserId {
		return nil, ErrCannotAddSelf
	}
	if err := s.repo.AddPair(ctx, ownerUserId, targetUserId); err != nil {
		return nil, fmt.Errorf("add contact pair: %w", err)
	}
	enriched, err := s.repo.FindEnrichedOne(ctx, ownerUserId, targetUserId)
	if err != nil {
		return nil, fmt.Errorf("find enriched: %w", err)
	}
	if enriched == nil {
		return nil, ErrContactNotFound
	}
	requesterView := s.toView(*enriched)

	// Fire server-push to the target (if online). Fetch the target's
	// perspective (owner=target) so it carries status='pending_in' and
	// username/color of the requester. Best-effort: a failure here
	// doesn't invalidate the completed insert.
	s.pushToTarget(ctx, targetUserId, ownerUserId, ws.ContactRequestReceivedOutType)

	return &ws.AddContactOut{Contact: requesterView}, nil
}

// AcceptRequest flips both rows of the pair to 'accepted'. The caller
// (ownerUserId) must hold the pending_in row; calling from the
// pending_out side or on a non-existent pair returns
// ErrNoPendingRequest.
//
// Fires `contact_request_accepted` to the original requester on
// success, so their UI can flip status without polling.
func (s *contactService) AcceptRequest(ctx context.Context, ownerUserId, contactUserId string) (*ws.AcceptContactRequestOut, error) {
	if contactUserId == "" || contactUserId == ownerUserId {
		return nil, ErrNoPendingRequest
	}
	n, err := s.repo.AcceptPair(ctx, ownerUserId, contactUserId)
	if err != nil {
		return nil, fmt.Errorf("accept pair: %w", err)
	}
	// Two rows should flip; zero means nothing was pending_in for this
	// owner. One is an invariant violation but we still surface it as
	// "no pending" so the client doesn't get stuck.
	if n == 0 {
		return nil, ErrNoPendingRequest
	}
	enriched, err := s.repo.FindEnrichedOne(ctx, ownerUserId, contactUserId)
	if err != nil {
		return nil, fmt.Errorf("find enriched: %w", err)
	}
	if enriched == nil {
		return nil, ErrContactNotFound
	}
	acceptorView := s.toView(*enriched)

	// Push to the requester with THEIR view of the pair (owner=requester
	// → status='accepted', other fields describe the acceptor).
	s.pushToTarget(ctx, contactUserId, ownerUserId, ws.ContactRequestAcceptedOutType)

	return &ws.AcceptContactRequestOut{Contact: acceptorView}, nil
}

// DeclineRequest deletes both rows of the pending pair. It's a no-op
// if the acceptor side isn't in pending_in (e.g. already accepted or
// already gone) — we return ErrNoPendingRequest so clients can refresh.
func (s *contactService) DeclineRequest(ctx context.Context, ownerUserId, contactUserId string) error {
	if contactUserId == "" || contactUserId == ownerUserId {
		return ErrNoPendingRequest
	}
	n, err := s.repo.DeclinePair(ctx, ownerUserId, contactUserId)
	if err != nil {
		return fmt.Errorf("decline pair: %w", err)
	}
	if n == 0 {
		return ErrNoPendingRequest
	}
	// No push to the requester on decline by design — server shouldn't
	// confirm "you were declined" for UX / social-friction reasons.
	// Offline behaviour: requester sees the row disappear on next
	// get_contacts.
	return nil
}

// Remove symmetrically deletes both rows. Works for cancel-pending-out
// (owner's row is pending_out), decline-equivalent, or remove-accepted.
func (s *contactService) Remove(ctx context.Context, ownerUserId, contactUserId string) error {
	if contactUserId == "" {
		return ErrContactNotFound
	}
	return s.repo.RemovePair(ctx, ownerUserId, contactUserId)
}

func (s *contactService) List(ctx context.Context, ownerUserId string, in ws.GetContactsIn) (*ws.GetContactsOut, error) {
	limit := clampLimit(in.Limit)
	rows, err := s.repo.ListEnriched(ctx, ownerUserId, in.Since, limit, in.Offset)
	if err != nil {
		return nil, fmt.Errorf("list contacts: %w", err)
	}
	// Return every status (accepted / pending_in / pending_out) — the
	// client filters into the appropriate tabs/sections.
	out := make([]views.ContactView, 0, len(rows))
	for _, c := range rows {
		out = append(out, s.toView(c))
	}
	return &ws.GetContactsOut{Contacts: out, IsDelta: in.Since != nil}, nil
}

func (s *contactService) SetLocationHidden(ctx context.Context, ownerUserId, contactUserId string, hidden bool) (*views.ContactView, error) {
	if err := s.repo.SetLocationHidden(ctx, ownerUserId, contactUserId, hidden); err != nil {
		return nil, fmt.Errorf("set location hidden: %w", err)
	}
	// Push the refreshed pair to the other side so their cached
	// ContactView updates immediately. The target's perspective is
	// what we want: when `owner=contactUserId, contact=ownerUserId`
	// is fetched, the SQL privacy masking sees `c_rev.location_hidden`
	// = the value we just wrote and nulls out latest_device_id /
	// latest_lat / latest_lng / latest_time accordingly. Without this
	// push, the other side keeps showing "View on Map" until their
	// next cold get_contacts.
	s.pushToTarget(ctx, contactUserId, ownerUserId, ws.ContactLocationHiddenChangedOutType)
	return s.refreshView(ctx, ownerUserId, contactUserId)
}

func (s *contactService) IsLocationHidden(ctx context.Context, fromUserId, toUserId string) (bool, error) {
	// location_hidden is set by the owner ON the contact, meaning
	// "hide my location from this contact". So when user `from` is
	// broadcasting to `to`, we look up from=owner, to=contact.
	return s.repo.IsLocationHidden(ctx, fromUserId, toUserId)
}

func (s *contactService) AreAccepted(ctx context.Context, userA, userB string) (bool, error) {
	if userA == "" || userB == "" || userA == userB {
		return false, nil
	}
	return s.repo.AreAccepted(ctx, userA, userB)
}

func (s *contactService) refreshView(ctx context.Context, ownerUserId, contactUserId string) (*views.ContactView, error) {
	enriched, err := s.repo.FindEnrichedOne(ctx, ownerUserId, contactUserId)
	if err != nil {
		return nil, fmt.Errorf("find enriched: %w", err)
	}
	if enriched == nil {
		return nil, ErrContactNotFound
	}
	v := s.toView(*enriched)
	return &v, nil
}

// pushToTarget builds the target's enriched view (owner=target) and
// emits a single server-push frame if the target is online. Best-effort
// — any error is logged and swallowed so a DB blip or marshal failure
// can never roll back the caller's completed mutation.
func (s *contactService) pushToTarget(ctx context.Context, targetUserId, otherUserId string, outType ws.MessageOutType) {
	if s.events == nil {
		return
	}
	if s.online != nil && !s.online.IsUserOnline(targetUserId) {
		return
	}
	enriched, err := s.repo.FindEnrichedOne(ctx, targetUserId, otherUserId)
	if err != nil || enriched == nil {
		if err != nil {
			s.logger.Warn("contact event fetch failed",
				slog.String("target", targetUserId), slog.Any("error", err))
		}
		return
	}
	v := s.toView(*enriched)
	// Shape is the same for both push types: { contact: ContactView }.
	data, err := marshalContactPayload(v)
	if err != nil {
		s.logger.Warn("contact event marshal failed", slog.Any("error", err))
		return
	}
	s.events.SendToUsers([]string{targetUserId}, ws.MessageOut{Type: outType, Data: data})
}

// marshalContactPayload serialises a {contact: ContactView} body to
// raw JSON using goccy/go-json, matching the rest of the outbound
// marshal path. The json.RawMessage return type is what ws.MessageOut
// expects as its Data field.
func marshalContactPayload(v views.ContactView) (json.RawMessage, error) {
	body := struct {
		Contact views.ContactView `json:"contact"`
	}{Contact: v}
	return gojson.Marshal(body)
}

func (s *contactService) toView(c entities.Contact) views.ContactView {
	online := false
	if s.online != nil {
		online = s.online.IsUserOnline(c.ContactUserId)
	}
	v := views.ContactView{
		UserId:           c.ContactUserId,
		Status:           c.Status,
		Username:         c.Username,
		Name:             c.Name,
		Color:            c.Color,
		LocationHidden:   c.LocationHidden,
		Online:           online || c.IsOnline,
		UpdatedAt:        c.UpdatedAt,
		LatestDeviceId:   c.LatestDeviceId,
		LatestLat:        c.LatestLatitude,
		LatestLng:        c.LatestLongitude,
		LatestLocationAt: c.LatestLocationAt,
	}
	return v
}
