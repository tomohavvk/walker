package middleware

import (
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/tomohavvk/go-walker-v2/internal/service"
)

const (
	DeviceIDKey = "device_id"
	UserIDKey   = "user_id"
)

func AuthMiddleware(deviceService service.DeviceService) gin.HandlerFunc {
	return func(c *gin.Context) {
		authHeader := c.GetHeader("Authorization")
		if authHeader == "" {
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "missing authorization header"})
			return
		}

		token := strings.TrimPrefix(authHeader, "Bearer ")
		if token == authHeader {
			c.AbortWithStatusJSON(http.StatusUnauthorized, gin.H{"error": "invalid authorization format"})
			return
		}

		device, err := deviceService.FindByToken(c.Request.Context(), token)
		if err != nil {
			// 410 Gone is the signal to the iOS client that the token is
			// irrecoverably stale (e.g. after a server DB wipe) — the
			// client clears Keychain and re-authenticates instead of
			// spinning in a reconnect loop on 401.
			c.AbortWithStatusJSON(http.StatusGone, gin.H{"error": "unknown token"})
			return
		}

		c.Set(DeviceIDKey, device.Id)
		c.Set(UserIDKey, device.UserId)
		c.Next()
	}
}
