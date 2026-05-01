package ws

import (
	"encoding/json"
	"time"
)

type MessageInType string

const (
	PersistLocationInType          MessageInType = "persist_location"
	GroupDevicesLocationsInType    MessageInType = "group_devices_locations"
	CreateGroupInType              MessageInType = "create_group"
	JoinGroupInType                MessageInType = "join_group"
	GetGroupsInType                MessageInType = "get_groups"
	CreateGroupMessageInType       MessageInType = "create_group_message"
	GetGroupMessagesInType         MessageInType = "get_group_messages"
	SearchGroupsInType             MessageInType = "search_groups"
	IsPublicIdAvailableInType      MessageInType = "is_public_id_available"
	UpdateDeviceNameInType         MessageInType = "update_device_name"
	UpdateUserNameInType           MessageInType = "update_user_name"
	UpdateUserColorInType          MessageInType = "update_user_color"
	GetDeviceLocationHistoryInType MessageInType = "get_device_location_history"
	OpenDirectConversationInType   MessageInType = "open_direct_conversation"
	GetDirectConversationsInType   MessageInType = "get_direct_conversations"
	GetDirectMessagesInType        MessageInType = "get_direct_messages"
	SendDirectMessageInType        MessageInType = "send_direct_message"
	MarkDirectReadInType           MessageInType = "mark_direct_read"
	MarkGroupReadInType            MessageInType = "mark_group_read"
	LeaveGroupInType               MessageInType = "leave_group"
	AddContactInType               MessageInType = "add_contact"
	AddContactByUserIdInType       MessageInType = "add_contact_by_user_id"
	RemoveContactInType            MessageInType = "remove_contact"
	AcceptContactRequestInType     MessageInType = "accept_contact_request"
	DeclineContactRequestInType    MessageInType = "decline_contact_request"
	GetContactsInType              MessageInType = "get_contacts"
	SetContactLocationHiddenInType MessageInType = "set_contact_location_hidden"
	SearchUsersInType              MessageInType = "search_users"
	// SubscribeDeviceLocationInType opens a live push stream for one
	// device: the server will deliver a device_location_update frame
	// whenever that device persists a new point. Auth gate: owner of
	// the device, or a contact with status='accepted' and not hidden.
	SubscribeDeviceLocationInType   MessageInType = "subscribe_device_location"
	UnsubscribeDeviceLocationInType MessageInType = "unsubscribe_device_location"
)

type MessageIn struct {
	Type MessageInType   `json:"type"`
	Data json.RawMessage `json:"data"`
}

type DeviceLocation struct {
	Latitude         float64 `json:"latitude"`
	Longitude        float64 `json:"longitude"`
	Accuracy         float64 `json:"accuracy"`
	Altitude         float64 `json:"altitude"`
	Speed            float64 `json:"speed"`
	Time             int64   `json:"time"`
	Bearing          float64 `json:"bearing"`
	AltitudeAccuracy float64 `json:"altitude_accuracy"`
}

type LocationPersistIn struct {
	Locations []DeviceLocation `json:"locations"`
}

type GroupDevicesLocationsIn struct {
	GroupId string `json:"group_id"`
}

type CreateGroupIn struct {
	Id          string  `json:"id"`
	Name        string  `json:"name"`
	IsPublic    bool    `json:"is_public"`
	PublicId    *string `json:"public_id,omitempty"`
	Description *string `json:"description,omitempty"`
}

type JoinGroupIn struct {
	GroupId string `json:"group_id"`
}

type CreateGroupMessageIn struct {
	GroupId string `json:"group_id"`
	Message string `json:"message"`
}

type GetGroupMessagesIn struct {
	GroupId string     `json:"group_id"`
	Limit   int        `json:"limit"`
	Offset  int        `json:"offset"`
	Before  *time.Time `json:"before,omitempty"`
}

type GetGroupsIn struct {
	Limit  int        `json:"limit"`
	Offset int        `json:"offset"`
	Since  *time.Time `json:"since,omitempty"`
}

type SearchGroupsIn struct {
	Filter string `json:"filter"`
	Limit  int    `json:"limit"`
	Offset int    `json:"offset"`
}

type IsPublicIdAvailableIn struct {
	PublicId string `json:"public_id"`
}

type UpdateDeviceNameIn struct {
	Name string `json:"name"`
}

type UpdateUserNameIn struct {
	Name string `json:"name"`
}

type UpdateUserColorIn struct {
	Color string `json:"color"`
}

type GetDeviceLocationHistoryIn struct {
	DeviceId string `json:"device_id"`
	Limit    int    `json:"limit"`
}

type OpenDirectConversationIn struct {
	OtherUserId string `json:"other_user_id"`
}

type GetDirectConversationsIn struct {
	Limit  int        `json:"limit"`
	Offset int        `json:"offset"`
	Since  *time.Time `json:"since,omitempty"`
}

type GetDirectMessagesIn struct {
	ConversationId string     `json:"conversation_id"`
	Limit          int        `json:"limit"`
	Offset         int        `json:"offset"`
	Before         *time.Time `json:"before,omitempty"`
}

type SendDirectMessageIn struct {
	ConversationId string `json:"conversation_id"`
	Message        string `json:"message"`
}

type MarkDirectReadIn struct {
	ConversationId string `json:"conversation_id"`
}

type MarkGroupReadIn struct {
	GroupId string `json:"group_id"`
}

type LeaveGroupIn struct {
	GroupId string `json:"group_id"`
}

type AddContactIn struct {
	Username string `json:"username"`
}

type AddContactByUserIdIn struct {
	UserId string `json:"user_id"`
}

type RemoveContactIn struct {
	ContactUserId string `json:"contact_user_id"`
}

type AcceptContactRequestIn struct {
	ContactUserId string `json:"contact_user_id"`
}

type DeclineContactRequestIn struct {
	ContactUserId string `json:"contact_user_id"`
}

type GetContactsIn struct {
	Limit  int        `json:"limit"`
	Offset int        `json:"offset"`
	Since  *time.Time `json:"since,omitempty"`
}

type SetContactLocationHiddenIn struct {
	ContactUserId string `json:"contact_user_id"`
	Hidden        bool   `json:"hidden"`
}

type SearchUsersIn struct {
	Query  string `json:"query"`
	Limit  int    `json:"limit"`
	Offset int    `json:"offset"`
}

type SubscribeDeviceLocationIn struct {
	DeviceId string `json:"device_id"`
}

type UnsubscribeDeviceLocationIn struct {
	DeviceId string `json:"device_id"`
}
