package ws

import (
	"context"
	"log/slog"
	"net"
	"sync"
	"time"

	json "github.com/goccy/go-json"
	"github.com/gorilla/websocket"
	protocol "github.com/tomohavvk/go-walker-v2/internal/protocol/ws"
	"github.com/tomohavvk/go-walker-v2/internal/service"
)

const (
	// Per-client outbound buffer. Deep enough to absorb short bursts of
	// broadcasts without backpressure, small enough that a slow reader is
	// disconnected quickly rather than bloating memory.
	clientSendBuffer = 64
	// Write deadline — gorilla's WriteJSON doesn't honour ctx, so we set a
	// socket-level deadline per write.
	writeWait = 10 * time.Second
	// Ping interval — tuned so that a silent connection is proven dead within
	// ~1 minute without excessive traffic.
	pingInterval = 30 * time.Second
	pongWait     = 60 * time.Second
)

type Client struct {
	DeviceId    string
	UserId      string
	Conn        *websocket.Conn
	ConnectedAt time.Time

	// send is the client's outbound mailbox. All writes to the WS must go
	// through Enqueue / this channel — direct Conn.WriteJSON from another
	// goroutine races with the write pump and corrupts the stream.
	// We carry pre-marshaled frames (not MessageOut) so a broadcast only
	// pays the json.Marshal cost once regardless of recipient count.
	send chan []byte
	// closed via closeOnce when the client is torn down.
	closeOnce sync.Once
}

func (c *Client) EnqueueFrame(frame []byte) bool {
	defer func() {
		recover()
	}()
	select {
	case c.send <- frame:
		return true
	default:
		return false
	}
}

func (c *Client) Enqueue(out protocol.MessageOut) bool {
	frame, err := json.Marshal(out)
	if err != nil {
		return false
	}
	return c.EnqueueFrame(frame)
}

func (c *Client) closeSend() {
	c.closeOnce.Do(func() {
		close(c.send)
	})
}

// ContactWatchers is the minimal interface the hub needs to discover
// which users should be notified when a given user's presence flips.
// Declared locally to avoid importing the repository package.
type ContactWatchers interface {
	FindWatchers(ctx context.Context, targetUserId string) ([]string, error)
}

type Hub struct {
	logger        *slog.Logger
	clients       map[string]*Client         // keyed by deviceId
	userDevices   map[string]map[string]bool // userId -> set of connected deviceIds
	mu            sync.RWMutex
	register      chan *Client
	unregister    chan *Client
	bus           Bus
	groupService  service.GroupService
	deviceService service.DeviceService
	watchers      ContactWatchers
	// Cache of online user IDs per group. A user is tracked here as long
	// as at least one of their devices is connected.
	groupMembers map[string]map[string]bool
	gmMu         sync.RWMutex

	// Live device-location subscriptions. deviceSubscribers[deviceId]
	// is the set of userIds that want device_location_update pushes
	// for that device. userSubscriptions is the reverse index used to
	// drop every subscription held by a user when their last device
	// disconnects, without scanning every entry in deviceSubscribers.
	deviceSubscribers map[string]map[string]bool
	userSubscriptions map[string]map[string]bool
	dsMu              sync.RWMutex
}

func NewHub(logger *slog.Logger, bus Bus, groupService service.GroupService, deviceService service.DeviceService, watchers ContactWatchers) *Hub {
	h := &Hub{
		logger:            logger,
		clients:           make(map[string]*Client),
		userDevices:       make(map[string]map[string]bool),
		register:          make(chan *Client),
		unregister:        make(chan *Client),
		bus:               bus,
		groupService:      groupService,
		deviceService:     deviceService,
		watchers:          watchers,
		groupMembers:      make(map[string]map[string]bool),
		deviceSubscribers: make(map[string]map[string]bool),
		userSubscriptions: make(map[string]map[string]bool),
	}
	return h
}

// BroadcastGroup publishes a group-scoped message through the bus.
func (h *Hub) BroadcastGroup(msg *protocol.CreateGroupMessageOut) {
	data, err := json.Marshal(msg)
	if err != nil {
		h.logger.Error("failed to marshal broadcast message", slog.Any("error", err))
		return
	}
	h.bus.PublishGroup(msg.GroupId, protocol.MessageOut{
		Type: protocol.CreateGroupMessageOutType,
		Data: data,
	})
}

// IsUserOnline reports whether any device of userId is currently
// connected to this hub. O(1) map lookup — safe to call from request
// handlers.
func (h *Hub) IsUserOnline(userId string) bool {
	h.mu.RLock()
	defer h.mu.RUnlock()
	devs, ok := h.userDevices[userId]
	return ok && len(devs) > 0
}

// SendToUsers publishes a user-scoped message through the bus. The bus
// callback fans out to every locally-connected device of every listed
// user.
func (h *Hub) SendToUsers(userIds []string, out protocol.MessageOut) {
	h.bus.PublishUsers(userIds, out)
}

// DeliverGroupLocal is the Deliverer entry point the Bus calls back into.
// It fans the payload out to members of groupId — translated from user
// ids to all of each user's locally-connected devices.
func (h *Hub) DeliverGroupLocal(groupId string, out protocol.MessageOut) {
	h.gmMu.RLock()
	members := h.groupMembers[groupId]
	userIds := make([]string, 0, len(members))
	for id := range members {
		userIds = append(userIds, id)
	}
	h.gmMu.RUnlock()
	h.fanOutUsers(userIds, out)
}

// DeliverUsersLocal is the Deliverer entry point for 1:N delivery to a
// list of user ids — each resolved to all its connected devices.
func (h *Hub) DeliverUsersLocal(userIds []string, out protocol.MessageOut) {
	h.fanOutUsers(userIds, out)
}

func (h *Hub) Run() {
	for {
		select {
		case client := <-h.register:
			h.handleRegister(client)
		case client := <-h.unregister:
			h.handleUnregister(client)
		}
	}
}

func (h *Hub) handleRegister(client *Client) {
	h.mu.Lock()
	defer h.mu.Unlock()

	h.logger.Info("client registered",
		slog.String("device_id", client.DeviceId),
		slog.String("user_id", client.UserId),
	)

	addr := ""
	if client.Conn != nil {
		host, _, err := net.SplitHostPort(client.Conn.RemoteAddr().String())
		if err == nil {
			addr = host
		} else {
			addr = client.Conn.RemoteAddr().String()
		}
	}

	if err := h.deviceService.Register(context.Background(), client.DeviceId, addr); err != nil {
		h.logger.Error("failed to register device", slog.String("device_id", client.DeviceId), slog.Any("error", err))
		return
	}

	if prev, ok := h.clients[client.DeviceId]; ok {
		prev.closeSend()
	}
	h.clients[client.DeviceId] = client

	devs, ok := h.userDevices[client.UserId]
	firstConnect := false
	if !ok {
		devs = make(map[string]bool)
		h.userDevices[client.UserId] = devs
		firstConnect = true
	} else if len(devs) == 0 {
		// Defensive: empty map kept from a prior last-disconnect path
		// would still count as a first-connect edge.
		firstConnect = true
	}
	devs[client.DeviceId] = true

	// Populate the per-group online-members cache for this user so
	// handleBroadcast can fan out without hitting Postgres. Runs off the
	// hub goroutine to keep registration latency flat.
	go h.primeGroupMembers(client.UserId)

	// On the 0->1 device transition, push a presence=online delta to
	// every user who has this user in their contact list. Fire-and-forget
	// so the register path stays snappy.
	if firstConnect {
		go h.broadcastPresence(client.UserId, true)
	}

	go h.writePump(client)
}

// primeGroupMembers loads the user's group membership list and records
// it in groupMembers so that a subsequent broadcast for any of those
// groups finds this user without a DB lookup.
func (h *Hub) primeGroupMembers(userId string) {
	groupIds, err := h.groupService.FindGroupIdsByUserId(context.Background(), userId)
	if err != nil {
		h.logger.Error("prime group members failed",
			slog.String("user_id", userId), slog.Any("error", err))
		return
	}
	h.gmMu.Lock()
	defer h.gmMu.Unlock()
	for _, gid := range groupIds {
		members, ok := h.groupMembers[gid]
		if !ok {
			members = make(map[string]bool)
			h.groupMembers[gid] = members
		}
		members[userId] = true
	}
}

// TrackGroupMembership records a user as a member of a group in the
// online cache. Called when a user just joined a group so the first
// post-join broadcast includes them without a race against primer.
func (h *Hub) TrackGroupMembership(userId string, groupId string) {
	h.gmMu.Lock()
	defer h.gmMu.Unlock()
	members, ok := h.groupMembers[groupId]
	if !ok {
		members = make(map[string]bool)
		h.groupMembers[groupId] = members
	}
	members[userId] = true
}

// IsGroupMember answers from the in-memory online-members cache —
// O(1) map lookup, no DB roundtrip. Populated by primeGroupMembers on
// connect and kept current via Track/Untrack on join/leave, so for any
// user with an active WS connection on THIS instance the cache is
// authoritative: a `true` here means "is definitely a member". A
// `false` is NOT authoritative — it can mean (a) not a member,
// (b) primer goroutine hasn't finished yet (sub-100ms race on
// connect), (c) stale connection. Callers must fall back to the
// service-level DB check on false.
//
// In multi-instance deployments this stays correct because a user's
// WS connection lives on exactly one instance — requests from them
// only arrive on that instance, so the LOCAL cache is exactly what
// that instance needs. Cross-instance membership changes (admin kick
// etc.) would be propagated via Bus pub/sub when we ship the Redis
// swap.
func (h *Hub) IsGroupMember(userId string, groupId string) bool {
	h.gmMu.RLock()
	defer h.gmMu.RUnlock()
	members, ok := h.groupMembers[groupId]
	if !ok {
		return false
	}
	return members[userId]
}

// UntrackGroupMembership removes a user from the online cache for a
// group.
func (h *Hub) UntrackGroupMembership(userId string, groupId string) {
	h.gmMu.Lock()
	defer h.gmMu.Unlock()
	if members, ok := h.groupMembers[groupId]; ok {
		delete(members, userId)
		if len(members) == 0 {
			delete(h.groupMembers, groupId)
		}
	}
}

func (h *Hub) handleUnregister(client *Client) {
	h.mu.Lock()
	defer h.mu.Unlock()

	existing, ok := h.clients[client.DeviceId]
	if !ok {
		client.closeSend()
		return
	}

	// Don't unregister if a newer connection replaced this one
	if existing.ConnectedAt.After(client.ConnectedAt) {
		client.closeSend()
		return
	}

	h.logger.Info("client unregistered",
		slog.String("device_id", client.DeviceId),
		slog.String("user_id", client.UserId),
	)

	if err := h.deviceService.Unregister(context.Background(), client.DeviceId); err != nil {
		h.logger.Error("failed to unregister device", slog.String("device_id", client.DeviceId), slog.Any("error", err))
	}

	delete(h.clients, client.DeviceId)
	client.closeSend()

	// Drop this device from userDevices; if the user has no more
	// connected devices, also evict them from groupMembers caches.
	userId := client.UserId
	var userWentOffline bool
	if devs, ok := h.userDevices[userId]; ok {
		delete(devs, client.DeviceId)
		if len(devs) == 0 {
			delete(h.userDevices, userId)
			userWentOffline = true
		}
	}

	if userWentOffline {
		go h.broadcastPresence(userId, false)
		h.gmMu.Lock()
		for gid, members := range h.groupMembers {
			delete(members, userId)
			if len(members) == 0 {
				delete(h.groupMembers, gid)
			}
		}
		h.gmMu.Unlock()
		h.dropAllSubscriptionsOf(userId)
	}
}

// fanOutUsers marshals `out` once and fans it out to every connected
// device of every user in userIds.
func (h *Hub) fanOutUsers(userIds []string, out protocol.MessageOut) {
	frame, err := json.Marshal(out)
	if err != nil {
		h.logger.Error("fanOut marshal failed", slog.Any("error", err))
		return
	}

	h.mu.RLock()
	// Collect target deviceIds upfront so we don't hold the RLock while
	// enqueuing to potentially-slow clients' channels below the bound.
	targets := make([]*Client, 0)
	for _, uid := range userIds {
		devs, ok := h.userDevices[uid]
		if !ok {
			continue
		}
		for deviceId := range devs {
			if c, ok := h.clients[deviceId]; ok {
				targets = append(targets, c)
			}
		}
	}
	h.mu.RUnlock()

	for _, client := range targets {
		if !client.EnqueueFrame(frame) {
			h.logger.Warn("slow client — dropping",
				slog.String("device_id", client.DeviceId))
			go func(c *Client) {
				h.unregister <- c
			}(client)
		}
	}
}

// SubscribeDeviceLocation registers userId as a live listener for
// deviceId's location updates. Subsequent persist_location on that
// device fans a device_location_update frame to every user in the
// subscribers set (subject to location-hidden filtering at dispatch).
func (h *Hub) SubscribeDeviceLocation(userId, deviceId string) {
	h.dsMu.Lock()
	defer h.dsMu.Unlock()
	subs, ok := h.deviceSubscribers[deviceId]
	if !ok {
		subs = make(map[string]bool)
		h.deviceSubscribers[deviceId] = subs
	}
	subs[userId] = true
	rev, ok := h.userSubscriptions[userId]
	if !ok {
		rev = make(map[string]bool)
		h.userSubscriptions[userId] = rev
	}
	rev[deviceId] = true
}

// UnsubscribeDeviceLocation removes one (userId, deviceId) pair from
// the live-subscriptions map. Safe to call for pairs that were never
// registered.
func (h *Hub) UnsubscribeDeviceLocation(userId, deviceId string) {
	h.dsMu.Lock()
	defer h.dsMu.Unlock()
	if subs, ok := h.deviceSubscribers[deviceId]; ok {
		delete(subs, userId)
		if len(subs) == 0 {
			delete(h.deviceSubscribers, deviceId)
		}
	}
	if rev, ok := h.userSubscriptions[userId]; ok {
		delete(rev, deviceId)
		if len(rev) == 0 {
			delete(h.userSubscriptions, userId)
		}
	}
}

// GetDeviceSubscribers returns a snapshot of userIds subscribed to
// live updates for deviceId. Returns nil if nobody is listening.
func (h *Hub) GetDeviceSubscribers(deviceId string) []string {
	h.dsMu.RLock()
	defer h.dsMu.RUnlock()
	subs, ok := h.deviceSubscribers[deviceId]
	if !ok || len(subs) == 0 {
		return nil
	}
	out := make([]string, 0, len(subs))
	for uid := range subs {
		out = append(out, uid)
	}
	return out
}

// dropAllSubscriptionsOf is called when a user's last device
// disconnects. Iterates the reverse index so we touch only the
// deviceIds this user had subscribed to instead of scanning the whole
// deviceSubscribers map.
func (h *Hub) dropAllSubscriptionsOf(userId string) {
	h.dsMu.Lock()
	defer h.dsMu.Unlock()
	rev, ok := h.userSubscriptions[userId]
	if !ok {
		return
	}
	for deviceId := range rev {
		if subs, ok := h.deviceSubscribers[deviceId]; ok {
			delete(subs, userId)
			if len(subs) == 0 {
				delete(h.deviceSubscribers, deviceId)
			}
		}
	}
	delete(h.userSubscriptions, userId)
}

// broadcastPresence queries who lists userId as a contact, then pushes
// a presence delta to every such watcher who currently has at least one
// device online on this hub. Offline watchers are skipped — no queue.
// Runs in its own goroutine; panic-safe so a DB blip or marshal error
// never takes the hub down.
func (h *Hub) broadcastPresence(userId string, online bool) {
	defer func() {
		if r := recover(); r != nil {
			h.logger.Error("broadcastPresence panic",
				slog.String("user_id", userId), slog.Any("recover", r))
		}
	}()
	if h.watchers == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	watcherIds, err := h.watchers.FindWatchers(ctx, userId)
	if err != nil {
		h.logger.Error("find watchers failed",
			slog.String("user_id", userId), slog.Any("error", err))
		return
	}
	if len(watcherIds) == 0 {
		return
	}
	data, err := json.Marshal(protocol.PresenceOut{UserId: userId, Online: online})
	if err != nil {
		h.logger.Error("presence marshal failed", slog.Any("error", err))
		return
	}
	h.fanOutUsers(watcherIds, protocol.MessageOut{
		Type: protocol.PresenceOutType,
		Data: data,
	})
}

func (h *Hub) writePump(client *Client) {
	ticker := time.NewTicker(pingInterval)
	defer func() {
		ticker.Stop()
		_ = client.Conn.Close()
	}()

	for {
		select {
		case frame, ok := <-client.send:
			if !ok {
				_ = client.Conn.SetWriteDeadline(time.Now().Add(writeWait))
				_ = client.Conn.WriteMessage(websocket.CloseMessage, []byte{})
				return
			}
			_ = client.Conn.SetWriteDeadline(time.Now().Add(writeWait))
			if err := client.Conn.WriteMessage(websocket.TextMessage, frame); err != nil {
				h.logger.Warn("ws write error",
					slog.String("device_id", client.DeviceId),
					slog.Any("error", err))
				return
			}
		case <-ticker.C:
			_ = client.Conn.SetWriteDeadline(time.Now().Add(writeWait))
			if err := client.Conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				h.logger.Warn("ws ping error",
					slog.String("device_id", client.DeviceId),
					slog.Any("error", err))
				return
			}
		}
	}
}
