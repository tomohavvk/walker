package entities

import "time"

type User struct {
	Id           string
	Username     string
	PasswordHash string
	Name         string
	Color        string
	CreatedAt    time.Time
	UpdatedAt    time.Time
}

type Device struct {
	Id         string
	UserId     string
	Token      string
	Name       string
	Status     string
	RemoteAddr string
	CreatedAt  time.Time
	UpdatedAt  time.Time
}

type DeviceLocation struct {
	DeviceId         string
	UserId           string `gorm:"<-:false"` // joined from devices.user_id
	Latitude         float64
	Longitude        float64
	Accuracy         float64
	Altitude         float64
	Speed            float64
	Bearing          float64
	AltitudeAccuracy float64
	Time             time.Time
	IsOnline         bool   `gorm:"<-:false"`
	DeviceName       string `gorm:"<-:false"` // sourced from owning user's name via JOIN
	DeviceColor      string `gorm:"<-:false"` // sourced from owning user's color via JOIN
}

type Group struct {
	Id                      string
	OwnerUserId             string
	Name                    string
	IsPublic                bool
	PublicId                *string
	Description             *string
	CreatedAt               time.Time
	UpdatedAt               time.Time
	LastMessageAt           *time.Time
	LastMessagePreview      *string
	LastMessageAuthorUserId *string

	// Joined, not persisted.
	IsJoined              *bool  `gorm:"<-:false"`
	LastMessageAuthorName string `gorm:"<-:false"`
	UnreadCount           int    `gorm:"<-:false"`
}

type GroupMessage struct {
	GroupId      string
	AuthorUserId string
	Message      string
	CreatedAt    time.Time
	AuthorName   string `gorm:"<-:false"`
}

type UserGroup struct {
	UserId     string
	GroupId    string
	CreatedAt  time.Time
	LastReadAt *time.Time
}

type DirectConversation struct {
	Id                      string
	UserAId                 string
	UserBId                 string
	CreatedAt               time.Time
	UpdatedAt               time.Time
	LastMessageAt           *time.Time
	LastMessagePreview      *string
	LastMessageAuthorUserId *string

	// Joined columns (not persisted).
	OtherUserId    string `gorm:"<-:false"`
	OtherUserName  string `gorm:"<-:false"`
	OtherUserColor string `gorm:"<-:false"`
	UnreadCount    int    `gorm:"<-:false"`
}

type Contact struct {
	OwnerUserId    string
	ContactUserId  string
	CreatedAt      time.Time
	UpdatedAt      time.Time
	LocationHidden bool
	// Status is one of "pending_out", "pending_in", "accepted".
	// See db/migration/002_contacts.up.sql for the request/accept model.
	Status string

	// Joined from the contact's user row.
	Username string `gorm:"<-:false"`
	Name     string `gorm:"<-:false"`
	Color    string `gorm:"<-:false"`

	// Joined latest location from the contact's most-recent device.
	IsOnline         bool       `gorm:"<-:false"`
	LatestDeviceId   *string    `gorm:"<-:false"`
	LatestLatitude   *float64   `gorm:"<-:false"`
	LatestLongitude  *float64   `gorm:"<-:false"`
	LatestLocationAt *time.Time `gorm:"<-:false"`
}

type DirectMessage struct {
	Id              string
	ConversationId  string
	AuthorUserId    string
	RecipientUserId string
	Message         string
	CreatedAt       time.Time
	ReadAt          *time.Time
}
