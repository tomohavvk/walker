package api

import (
	"net/http"

	"github.com/gin-gonic/gin"
)

func RegisterHTTPRoutes(engine *gin.Engine) {
	engine.GET("/probes/readiness", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"status": "ready"})
	})

	engine.GET("/probes/liveness", func(c *gin.Context) {
		c.JSON(http.StatusOK, gin.H{"status": "live"})
	})
}
