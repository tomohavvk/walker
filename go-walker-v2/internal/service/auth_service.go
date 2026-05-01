package service

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"fmt"
	"log/slog"
	"regexp"
	"strings"

	"golang.org/x/crypto/argon2"

	"github.com/tomohavvk/go-walker-v2/internal/repository"
	"github.com/tomohavvk/go-walker-v2/internal/repository/entities"
	"github.com/tomohavvk/go-walker-v2/internal/util"
)

var (
	ErrInvalidUsername    = errors.New("username must be 3-20 chars, [a-z0-9_]")
	ErrInvalidPassword    = errors.New("password must be at least 8 characters")
	ErrUsernameTaken      = errors.New("username already taken")
	ErrInvalidCredentials = errors.New("invalid credentials")
	ErrDeviceOwnedByOther = errors.New("device already bound to a different user")
	ErrDeviceNameTaken    = errors.New("device name already used on this account")
	ErrDeviceIdRequired   = errors.New("device_id is required")
)

var usernameRe = regexp.MustCompile(`^[a-z0-9_]{3,20}$`)

// Argon2id params — tuned for a reasonable signup/login cost on
// commodity hardware.
const (
	argonTime    = 1
	argonMemory  = 64 * 1024
	argonThreads = 4
	argonSaltLen = 16
	argonKeyLen  = 32
)

type AuthService interface {
	Signup(ctx context.Context, username, password, deviceId, deviceName, remoteAddr string) (*entities.User, *entities.Device, error)
	Login(ctx context.Context, username, password, deviceId, deviceName, remoteAddr string) (*entities.User, *entities.Device, error)
	CheckUsername(ctx context.Context, username string) (bool, error)
	Logout(ctx context.Context, deviceId string) error
}

type authService struct {
	logger     *slog.Logger
	userRepo   repository.UserRepository
	deviceRepo repository.DeviceRepository
}

func NewAuthService(logger *slog.Logger, userRepo repository.UserRepository, deviceRepo repository.DeviceRepository) AuthService {
	return &authService{logger: logger, userRepo: userRepo, deviceRepo: deviceRepo}
}

func normalizeUsername(u string) string { return strings.ToLower(strings.TrimSpace(u)) }

func validateUsername(u string) error {
	if !usernameRe.MatchString(u) {
		return ErrInvalidUsername
	}
	return nil
}

func validatePassword(p string) error {
	if len(p) < 8 {
		return ErrInvalidPassword
	}
	return nil
}

func hashPassword(password string) (string, error) {
	salt := make([]byte, argonSaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	key := argon2.IDKey([]byte(password), salt, argonTime, argonMemory, argonThreads, argonKeyLen)
	encoded := fmt.Sprintf("$argon2id$v=%d$m=%d,t=%d,p=%d$%s$%s",
		argon2.Version, argonMemory, argonTime, argonThreads,
		base64.RawStdEncoding.EncodeToString(salt),
		base64.RawStdEncoding.EncodeToString(key),
	)
	return encoded, nil
}

// verifyPassword parses an argon2id hash of the form produced by
// hashPassword and constant-time compares against the candidate password.
func verifyPassword(encoded, password string) bool {
	parts := strings.Split(encoded, "$")
	// ["", "argon2id", "v=19", "m=...,t=...,p=...", "salt", "hash"]
	if len(parts) != 6 || parts[1] != "argon2id" {
		return false
	}
	var version int
	if _, err := fmt.Sscanf(parts[2], "v=%d", &version); err != nil {
		return false
	}
	var memory uint32
	var time uint32
	var threads uint8
	if _, err := fmt.Sscanf(parts[3], "m=%d,t=%d,p=%d", &memory, &time, &threads); err != nil {
		return false
	}
	salt, err := base64.RawStdEncoding.DecodeString(parts[4])
	if err != nil {
		return false
	}
	wantKey, err := base64.RawStdEncoding.DecodeString(parts[5])
	if err != nil {
		return false
	}
	gotKey := argon2.IDKey([]byte(password), salt, time, memory, threads, uint32(len(wantKey)))
	return subtle.ConstantTimeCompare(gotKey, wantKey) == 1
}

func (s *authService) CheckUsername(ctx context.Context, username string) (bool, error) {
	u := normalizeUsername(username)
	if err := validateUsername(u); err != nil {
		return false, err
	}
	exists, err := s.userRepo.UsernameExists(ctx, u)
	if err != nil {
		return false, err
	}
	return !exists, nil
}

func (s *authService) Signup(ctx context.Context, username, password, deviceId, deviceName, remoteAddr string) (*entities.User, *entities.Device, error) {
	u := normalizeUsername(username)
	if err := validateUsername(u); err != nil {
		return nil, nil, err
	}
	if err := validatePassword(password); err != nil {
		return nil, nil, err
	}
	if deviceId == "" {
		return nil, nil, ErrDeviceIdRequired
	}

	exists, err := s.userRepo.UsernameExists(ctx, u)
	if err != nil {
		return nil, nil, fmt.Errorf("check username: %w", err)
	}
	if exists {
		return nil, nil, ErrUsernameTaken
	}

	hash, err := hashPassword(password)
	if err != nil {
		return nil, nil, fmt.Errorf("hash password: %w", err)
	}

	user := entities.User{
		Id:           util.NewID(),
		Username:     u,
		PasswordHash: hash,
		Name:         u,
		Color:        randomUserColor(),
	}
	if err := s.userRepo.Create(ctx, user); err != nil {
		return nil, nil, fmt.Errorf("create user: %w", err)
	}

	if deviceName == "" {
		deviceName = deviceId
	}
	device, err := s.deviceRepo.CreateForUser(ctx, user.Id, deviceId, deviceName, remoteAddr)
	if err != nil {
		if isUniqueViolation(err) {
			return nil, nil, ErrDeviceNameTaken
		}
		return nil, nil, fmt.Errorf("create device: %w", err)
	}
	return &user, &device, nil
}

func (s *authService) Login(ctx context.Context, username, password, deviceId, deviceName, remoteAddr string) (*entities.User, *entities.Device, error) {
	u := normalizeUsername(username)
	if err := validateUsername(u); err != nil {
		return nil, nil, ErrInvalidCredentials
	}
	if deviceId == "" {
		return nil, nil, ErrDeviceIdRequired
	}

	user, err := s.userRepo.FindByUsername(ctx, u)
	if err != nil {
		return nil, nil, fmt.Errorf("lookup user: %w", err)
	}
	if user == nil {
		return nil, nil, ErrInvalidCredentials
	}
	if !verifyPassword(user.PasswordHash, password) {
		return nil, nil, ErrInvalidCredentials
	}

	if deviceName == "" {
		deviceName = deviceId
	}

	existing, err := s.deviceRepo.FindById(ctx, deviceId)
	if err != nil {
		return nil, nil, fmt.Errorf("lookup device: %w", err)
	}

	if existing != nil {
		if existing.UserId != user.Id {
			return nil, nil, ErrDeviceOwnedByOther
		}
		// Same user re-logging in on a known device: rotate token + refresh name.
		newToken, err := s.deviceRepo.RotateToken(ctx, deviceId)
		if err != nil {
			return nil, nil, fmt.Errorf("rotate token: %w", err)
		}
		if err := s.deviceRepo.UpdateNameForUser(ctx, user.Id, deviceId, deviceName); err != nil {
			if !isUniqueViolation(err) {
				return nil, nil, fmt.Errorf("update device name: %w", err)
			}
			// Name collision: keep the old one; caller still gets a valid token.
		}
		existing.Token = newToken
		existing.Name = deviceName
		existing.UserId = user.Id
		return user, existing, nil
	}

	device, err := s.deviceRepo.CreateForUser(ctx, user.Id, deviceId, deviceName, remoteAddr)
	if err != nil {
		if isUniqueViolation(err) {
			return nil, nil, ErrDeviceNameTaken
		}
		return nil, nil, fmt.Errorf("create device: %w", err)
	}
	return user, &device, nil
}

func (s *authService) Logout(ctx context.Context, deviceId string) error {
	return s.deviceRepo.Delete(ctx, deviceId)
}

// isUniqueViolation detects Postgres SQLSTATE 23505 surfaced by pgx/gorm
// without pulling in the pgx error package at this layer.
func isUniqueViolation(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "SQLSTATE 23505") || strings.Contains(msg, "duplicate key") || strings.Contains(msg, "unique constraint")
}

var userColors = []string{
	"#FF6B6B", "#4ECDC4", "#45B7D1", "#96CEB4", "#FFEAA7",
	"#DDA0DD", "#98D8C8", "#F7DC6F", "#BB8FCE", "#85C1E9",
	"#F0B27A", "#76D7C4", "#F1948A", "#82E0AA", "#D7BDE2",
}

func randomUserColor() string {
	b := make([]byte, 1)
	if _, err := rand.Read(b); err != nil {
		return userColors[0]
	}
	return userColors[int(b[0])%len(userColors)]
}
