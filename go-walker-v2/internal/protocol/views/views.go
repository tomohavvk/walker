package views

import "time"

type GroupView struct {
	Id                      string     `json:"id"`
	OwnerUserId             string     `json:"owner_user_id"`
	Name                    string     `json:"name"`
	IsJoined                bool       `json:"is_joined"`
	IsPublic                bool       `json:"is_public"`
	PublicId                *string    `json:"public_id,omitempty"`
	Description             *string    `json:"description,omitempty"`
	CreatedAt               time.Time  `json:"created_at"`
	UpdatedAt               time.Time  `json:"updated_at"`
	LastMessageAt           *time.Time `json:"last_message_at,omitempty"`
	LastMessagePreview      *string    `json:"last_message_preview,omitempty"`
	LastMessageAuthorUserId *string    `json:"last_message_author_user_id,omitempty"`
	LastMessageAuthorName   *string    `json:"last_message_author_name,omitempty"`
	UnreadCount             int        `json:"unread_count"`
}

type UserGroupView struct {
	GroupId   string    `json:"group_id"`
	UserId    string    `json:"user_id"`
	CreatedAt time.Time `json:"created_at"`
}

type GroupMessageView struct {
	GroupId      string    `json:"group_id"`
	AuthorUserId string    `json:"author_user_id"`
	AuthorName   string    `json:"author_name"`
	Message      string    `json:"message"`
	CreatedAt    time.Time `json:"created_at"`
}

type DeviceLocationView struct {
	DeviceId         string    `json:"device_id"`
	UserId           string    `json:"user_id,omitempty"`
	DeviceName       string    `json:"device_name"`
	DeviceColor      string    `json:"device_color"`
	Latitude         float64   `json:"latitude"`
	Longitude        float64   `json:"longitude"`
	Accuracy         float64   `json:"accuracy"`
	Altitude         float64   `json:"altitude"`
	Speed            float64   `json:"speed"`
	Bearing          float64   `json:"bearing"`
	AltitudeAccuracy float64   `json:"altitude_accuracy"`
	Time             time.Time `json:"time"`
	IsOnline         bool      `json:"is_online"`
}

type DirectConversationView struct {
	Id                      string     `json:"id"`
	OtherUserId             string     `json:"other_user_id"`
	OtherUserName           string     `json:"other_user_name"`
	OtherUserColor          string     `json:"other_user_color"`
	CreatedAt               time.Time  `json:"created_at"`
	UpdatedAt               time.Time  `json:"updated_at"`
	LastMessageAt           *time.Time `json:"last_message_at,omitempty"`
	LastMessagePreview      *string    `json:"last_message_preview,omitempty"`
	LastMessageAuthorUserId *string    `json:"last_message_author_user_id,omitempty"`
	UnreadCount             int        `json:"unread_count"`
}

type ContactView struct {
	UserId string `json:"user_id"`
	// Status is one of "pending_out" (we sent a request and are waiting
	// for the other side), "pending_in" (they sent a request we haven't
	// answered yet), or "accepted" (mutual). Clients should filter and
	// render accordingly.
	Status           string     `json:"status"`
	Username         string     `json:"username"`
	Name             string     `json:"name"`
	Color            string     `json:"color"`
	LocationHidden   bool       `json:"location_hidden"`
	Online           bool       `json:"online"`
	UpdatedAt        time.Time  `json:"updated_at"`
	LatestDeviceId   *string    `json:"latest_device_id,omitempty"`
	LatestLat        *float64   `json:"latest_lat,omitempty"`
	LatestLng        *float64   `json:"latest_lng,omitempty"`
	LatestLocationAt *time.Time `json:"latest_location_at,omitempty"`
}

type UserLiteView struct {
	UserId   string `json:"user_id"`
	Username string `json:"username"`
	Name     string `json:"name"`
	Color    string `json:"color"`
}

type DirectMessageView struct {
	Id              string     `json:"id"`
	ConversationId  string     `json:"conversation_id"`
	AuthorUserId    string     `json:"author_user_id"`
	RecipientUserId string     `json:"recipient_user_id"`
	Message         string     `json:"message"`
	CreatedAt       time.Time  `json:"created_at"`
	ReadAt          *time.Time `json:"read_at,omitempty"`
}
