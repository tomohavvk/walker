package ws

import protocol "github.com/tomohavvk/go-walker-v2/internal/protocol/ws"

// Bus decouples the producer of a broadcast (the request handler) from
// the goroutines that actually push bytes to a websocket connection.
// On a single-instance deploy this is just a loopback — the bus invokes
// the local Deliverer synchronously. In a multi-instance deploy a
// network bus (Redis Pub/Sub, NATS, ...) publishes the payload so every
// instance's subscriber loop can call DeliverGroupLocal / DeliverUsersLocal
// on its own set of connected clients.
type Bus interface {
	PublishGroup(groupId string, out protocol.MessageOut)
	PublishUsers(userIds []string, out protocol.MessageOut)
	Start(deliverer Deliverer) error
	Stop() error
}

// Deliverer is the hub-side interface the Bus calls back into to hand
// off a message for local delivery. The hub implements this.
type Deliverer interface {
	DeliverGroupLocal(groupId string, out protocol.MessageOut)
	DeliverUsersLocal(userIds []string, out protocol.MessageOut)
}

// LocalBus is the zero-coordination implementation used when the
// service runs as a single instance. Publish* calls the local
// Deliverer directly — no serialization, no network hop.
type LocalBus struct {
	deliverer Deliverer
}

func NewLocalBus() *LocalBus { return &LocalBus{} }

func (b *LocalBus) Start(d Deliverer) error {
	b.deliverer = d
	return nil
}

func (b *LocalBus) Stop() error { return nil }

func (b *LocalBus) PublishGroup(groupId string, out protocol.MessageOut) {
	if b.deliverer == nil {
		return
	}
	b.deliverer.DeliverGroupLocal(groupId, out)
}

func (b *LocalBus) PublishUsers(userIds []string, out protocol.MessageOut) {
	if b.deliverer == nil {
		return
	}
	b.deliverer.DeliverUsersLocal(userIds, out)
}
