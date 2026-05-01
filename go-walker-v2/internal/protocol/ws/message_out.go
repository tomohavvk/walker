package ws

import (
	"encoding/json"
	"time"

	"github.com/tomohavvk/go-walker-v2/internal/protocol/views"
)

type MessageOutType string

const (
	ErrorOutType                    MessageOutType = "error"
	PersistLocationOutType          MessageOutType = "persist_location"
	GroupDevicesLocationsOutType    MessageOutType = "group_devices_locations"
	CreateGroupOutType              MessageOutType = "create_group"
	JoinGroupOutType                MessageOutType = "join_group"
	CreateGroupMessageOutType       MessageOutType = "create_group_message"
	GetGroupMessagesOutType         MessageOutType = "get_group_messages"
	GetGroupsOutType                MessageOutType = "get_groups"
	SearchGroupsOutType             MessageOutType = "search_groups"
	IsPublicIdAvailableOutType      MessageOutType = "is_public_id_available"
	UpdateDeviceNameOutType         MessageOutType = "update_device_name"
	UpdateUserNameOutType           MessageOutType = "update_user_name"
	UpdateUserColorOutType          MessageOutType = "update_user_color"
	GetDeviceLocationHistoryOutType MessageOutType = "get_device_location_history"
	OpenDirectConversationOutType   MessageOutType = "open_direct_conversation"
	GetDirectConversationsOutType   MessageOutType = "get_direct_conversations"
	GetDirectMessagesOutType        MessageOutType = "get_direct_messages"
	SendDirectMessageOutType        MessageOutType = "send_direct_message"
	MarkDirectReadOutType           MessageOutType = "mark_direct_read"
	DirectReadOutType               MessageOutType = "direct_read"
	MarkGroupReadOutType            MessageOutType = "mark_group_read"
	LeaveGroupOutType               MessageOutType = "leave_group"
	AddContactOutType               MessageOutType = "add_contact"
	RemoveContactOutType            MessageOutType = "remove_contact"
	AcceptContactRequestOutType     MessageOutType = "accept_contact_request"
	DeclineContactRequestOutType    MessageOutType = "decline_contact_request"
	// ContactRequestReceivedOutType is a server-push (no matching IN
	// type) sent to B when A sends a contact request.
	ContactRequestReceivedOutType MessageOutType = "contact_request_received"
	// ContactRequestAcceptedOutType is a server-push (no matching IN
	// type) sent to A when B accepts A's pending request.
	ContactRequestAcceptedOutType MessageOutType = "contact_request_accepted"
	// ContactLocationHiddenChangedOutType is a server-push (no matching
	// IN type) sent to B when A toggles `location_hidden` on A's side
	// of the (A,B) contacts pair. Carries B's perspective of the pair
	// so B's cached ContactView refreshes — in particular, the
	// SQL-masked `latest_device_id`/`latest_lat`/`latest_lng`/
	// `latest_time` flip to null the moment A hides from B, which
	// causes the "View on Map" affordance to disappear without
	// requiring a client restart + fresh get_contacts. Flipping from
	// hidden back to visible re-populates the latest-location fields
	// on the next push.
	ContactLocationHiddenChangedOutType MessageOutType = "contact_location_hidden_changed"
	GetContactsOutType                  MessageOutType = "get_contacts"
	SetContactLocationHiddenOutType     MessageOutType = "set_contact_location_hidden"
	SearchUsersOutType                  MessageOutType = "search_users"
	PresenceOutType                     MessageOutType = "presence"
	SubscribeDeviceLocationOutType      MessageOutType = "subscribe_device_location"
	// DeviceLocationUpdateOutType is a server-push (no IN counterpart)
	// delivered to subscribers of a device whenever that device persists
	// a new location. Payload mirrors a single DeviceLocationView.
	DeviceLocationUpdateOutType MessageOutType = "device_location_update"
)

type MessageOut struct {
	Type MessageOutType  `json:"type"`
	Data json.RawMessage `json:"data"`
}

type PersistLocationOut struct{}

type CreateGroupOut struct {
	Group views.GroupView `json:"group"`
}

type JoinGroupOut struct {
	UserGroup views.UserGroupView `json:"user_group"`
}

type GetGroupsOut struct {
	Groups  []views.GroupView `json:"groups"`
	IsDelta bool              `json:"is_delta"`
}

type GroupDevicesLocationsOut struct {
	Locations []views.DeviceLocationView `json:"locations"`
}

type SearchGroupsOut struct {
	Groups []views.GroupView `json:"groups"`
}

type CreateGroupMessageOut struct {
	GroupId      string    `json:"group_id"`
	AuthorUserId string    `json:"author_user_id"`
	AuthorName   string    `json:"author_name"`
	Message      string    `json:"message"`
	CreatedAt    time.Time `json:"created_at"`
}

type LeaveGroupOut struct {
	GroupId string `json:"group_id"`
}

type MarkGroupReadOut struct {
	GroupId string    `json:"group_id"`
	ReadAt  time.Time `json:"read_at"`
}

type GetGroupMessagesOut struct {
	Messages []views.GroupMessageView `json:"messages"`
}

type IsPublicIdAvailableOut struct {
	Available bool `json:"available"`
}

type UpdateDeviceNameOut struct {
	Name string `json:"name"`
}

type UpdateUserNameOut struct {
	Name string `json:"name"`
}

type UpdateUserColorOut struct {
	Color string `json:"color"`
}

type GetDeviceLocationHistoryOut struct {
	DeviceId  string                     `json:"device_id"`
	Locations []views.DeviceLocationView `json:"locations"`
}

type ErrorOut struct {
	Error string `json:"error"`
}

type OpenDirectConversationOut struct {
	Conversation views.DirectConversationView `json:"conversation"`
}

type GetDirectConversationsOut struct {
	Conversations []views.DirectConversationView `json:"conversations"`
	IsDelta       bool                           `json:"is_delta"`
}

type GetDirectMessagesOut struct {
	ConversationId string                    `json:"conversation_id"`
	Messages       []views.DirectMessageView `json:"messages"`
}

type SendDirectMessageOut struct {
	Message views.DirectMessageView `json:"message"`
}

type MarkDirectReadOut struct {
	ConversationId string    `json:"conversation_id"`
	ReadAt         time.Time `json:"read_at"`
}

type AddContactOut struct {
	Contact views.ContactView `json:"contact"`
}

type RemoveContactOut struct {
	ContactUserId string `json:"contact_user_id"`
}

type AcceptContactRequestOut struct {
	Contact views.ContactView `json:"contact"`
}

type DeclineContactRequestOut struct {
	ContactUserId string `json:"contact_user_id"`
}

// ContactRequestReceivedOut is pushed to B (the target of a new
// contact request from A). B sees this only if online; offline B
// discovers the pending-in row on the next get_contacts.
type ContactRequestReceivedOut struct {
	Contact views.ContactView `json:"contact"`
}

// ContactRequestAcceptedOut is pushed to A (the original requester)
// when B accepts the pending request. Only delivered if A is online;
// offline A sees the flipped status on next get_contacts.
type ContactRequestAcceptedOut struct {
	Contact views.ContactView `json:"contact"`
}

type GetContactsOut struct {
	Contacts []views.ContactView `json:"contacts"`
	IsDelta  bool                `json:"is_delta"`
}

type SetContactLocationHiddenOut struct {
	Contact views.ContactView `json:"contact"`
}

type SearchUsersOut struct {
	Users []views.UserLiteView `json:"users"`
}

// PresenceOut is server-pushed to every user who has UserId in their
// contact list whenever UserId's first device connects (online=true)
// or last device disconnects (online=false).
type PresenceOut struct {
	UserId string `json:"user_id"`
	Online bool   `json:"online"`
}

// DirectReadOut is broadcast to the author of the messages that were
// just marked read, so they can flip their delivery ticks.
type DirectReadOut struct {
	ConversationId string    `json:"conversation_id"`
	ReaderUserId   string    `json:"reader_user_id"`
	ReadAt         time.Time `json:"read_at"`
}

// SubscribeDeviceLocationOut is the ack for a subscribe request. The
// server echoes the current latest point (if any) so the client can
// snap its pin to the freshest state before any updates arrive.
type SubscribeDeviceLocationOut struct {
	DeviceId string                    `json:"device_id"`
	Location *views.DeviceLocationView `json:"location,omitempty"`
}

// DeviceLocationUpdateOut is the push delivered to every subscriber of
// a device on each persist_location. Carries the single new point.
type DeviceLocationUpdateOut struct {
	Location views.DeviceLocationView `json:"location"`
}
