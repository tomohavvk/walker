package api

import (
	"errors"
	"net/http"
	"strings"

	"github.com/gin-gonic/gin"
	"github.com/tomohavvk/go-walker-v2/internal/service"
)

func RegisterAuthRoutes(engine *gin.Engine, authSvc service.AuthService, deviceSvc service.DeviceService) {
	grp := engine.Group("/api/v1/auth")

	grp.POST("/check-username", func(c *gin.Context) {
		var req struct {
			Username string `json:"username" binding:"required"`
		}
		if err := c.ShouldBindJSON(&req); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": "username is required"})
			return
		}
		available, err := authSvc.CheckUsername(c.Request.Context(), req.Username)
		if err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": err.Error()})
			return
		}
		c.JSON(http.StatusOK, gin.H{"available": available})
	})

	grp.POST("/signup", func(c *gin.Context) {
		var req struct {
			Username   string `json:"username" binding:"required"`
			Password   string `json:"password" binding:"required"`
			DeviceId   string `json:"device_id" binding:"required"`
			DeviceName string `json:"device_name"`
		}
		if err := c.ShouldBindJSON(&req); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": "missing required fields"})
			return
		}
		user, device, err := authSvc.Signup(c.Request.Context(), req.Username, req.Password, req.DeviceId, req.DeviceName, c.ClientIP())
		if err != nil {
			c.JSON(authErrStatus(err), gin.H{"error": err.Error()})
			return
		}
		c.JSON(http.StatusCreated, gin.H{
			"user_id":   user.Id,
			"token":     device.Token,
			"device_id": device.Id,
			"color":     user.Color,
		})
	})

	grp.POST("/login", func(c *gin.Context) {
		var req struct {
			Username   string `json:"username" binding:"required"`
			Password   string `json:"password" binding:"required"`
			DeviceId   string `json:"device_id" binding:"required"`
			DeviceName string `json:"device_name"`
		}
		if err := c.ShouldBindJSON(&req); err != nil {
			c.JSON(http.StatusBadRequest, gin.H{"error": "missing required fields"})
			return
		}
		user, device, err := authSvc.Login(c.Request.Context(), req.Username, req.Password, req.DeviceId, req.DeviceName, c.ClientIP())
		if err != nil {
			c.JSON(authErrStatus(err), gin.H{"error": err.Error()})
			return
		}
		c.JSON(http.StatusOK, gin.H{
			"user_id":   user.Id,
			"token":     device.Token,
			"device_id": device.Id,
			"color":     user.Color,
		})
	})

	grp.POST("/logout", func(c *gin.Context) {
		authHeader := c.GetHeader("Authorization")
		token := strings.TrimPrefix(authHeader, "Bearer ")
		if token == "" || token == authHeader {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "missing or invalid authorization header"})
			return
		}
		device, err := deviceSvc.FindByToken(c.Request.Context(), token)
		if err != nil || device == nil {
			c.JSON(http.StatusUnauthorized, gin.H{"error": "unknown token"})
			return
		}
		if err := authSvc.Logout(c.Request.Context(), device.Id); err != nil {
			c.JSON(http.StatusInternalServerError, gin.H{"error": "logout failed"})
			return
		}
		c.Status(http.StatusNoContent)
	})
}

func authErrStatus(err error) int {
	switch {
	case errors.Is(err, service.ErrUsernameTaken), errors.Is(err, service.ErrDeviceOwnedByOther), errors.Is(err, service.ErrDeviceNameTaken):
		return http.StatusConflict
	case errors.Is(err, service.ErrInvalidCredentials):
		return http.StatusUnauthorized
	case errors.Is(err, service.ErrInvalidUsername), errors.Is(err, service.ErrInvalidPassword), errors.Is(err, service.ErrDeviceIdRequired):
		return http.StatusBadRequest
	default:
		return http.StatusInternalServerError
	}
}
