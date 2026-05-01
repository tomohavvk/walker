package ws

import (
	"log/slog"
	"net/http"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/gorilla/websocket"
	"github.com/tomohavvk/go-walker-v2/internal/middleware"
	protocol "github.com/tomohavvk/go-walker-v2/internal/protocol/ws"
	"github.com/tomohavvk/go-walker-v2/internal/service"
)

var upgrader = websocket.Upgrader{
	ReadBufferSize:  1024,
	WriteBufferSize: 1024,
	CheckOrigin:     func(r *http.Request) bool { return true },
}

func RegisterRoutes(
	engine *gin.Engine,
	logger *slog.Logger,
	handler *Handler,
	hub *Hub,
	deviceService service.DeviceService,
) {
	rateLimiter := middleware.NewRateLimiter(100, time.Minute)

	api := engine.Group("/api/v1")
	api.Use(middleware.AuthMiddleware(deviceService))

	api.GET("/ws", func(c *gin.Context) {
		deviceId, _ := c.Get(middleware.DeviceIDKey)
		userId, _ := c.Get(middleware.UserIDKey)
		handleWS(c.Writer, c.Request, logger, handler, hub, rateLimiter, userId.(string), deviceId.(string))
	})
}

func handleWS(
	w http.ResponseWriter,
	r *http.Request,
	logger *slog.Logger,
	handler *Handler,
	hub *Hub,
	rateLimiter *middleware.RateLimiter,
	userId string,
	deviceId string,
) {
	conn, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		logger.Error("websocket upgrade failed", slog.Any("error", err))
		return
	}

	client := &Client{
		DeviceId:    deviceId,
		UserId:      userId,
		Conn:        conn,
		ConnectedAt: time.Now(),
		send:        make(chan []byte, clientSendBuffer),
	}

	_ = conn.SetReadDeadline(time.Now().Add(pongWait))
	conn.SetPongHandler(func(string) error {
		return conn.SetReadDeadline(time.Now().Add(pongWait))
	})

	hub.register <- client

	defer func() {
		hub.unregister <- client
	}()

	ctx := r.Context()

	for {
		var msg protocol.MessageIn
		if err := conn.ReadJSON(&msg); err != nil {
			if websocket.IsCloseError(err, websocket.CloseAbnormalClosure, websocket.CloseGoingAway, websocket.CloseNormalClosure) {
				logger.Debug("websocket closed", slog.String("device_id", deviceId), slog.Any("error", err))
			} else if websocket.IsUnexpectedCloseError(err) {
				logger.Warn("websocket read error", slog.String("device_id", deviceId), slog.Any("error", err))
			} else {
				logger.Debug("websocket read ended", slog.String("device_id", deviceId), slog.Any("error", err))
			}
			return
		}

		_ = conn.SetReadDeadline(time.Now().Add(pongWait))

		if !rateLimiter.Allow(deviceId) {
			if !client.Enqueue(*asError("rate limit exceeded")) {
				return
			}
			continue
		}

		result := handler.HandleMessage(ctx, userId, deviceId, msg, hub)
		if result != nil {
			if !client.Enqueue(*result) {
				return
			}
		}
	}
}
