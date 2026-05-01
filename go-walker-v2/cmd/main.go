package main

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/tracelog"
	"github.com/tomohavvk/go-walker-v2/config"
	"github.com/tomohavvk/go-walker-v2/db"
	"github.com/tomohavvk/go-walker-v2/internal/api"
	wsapi "github.com/tomohavvk/go-walker-v2/internal/api/ws"
	"github.com/tomohavvk/go-walker-v2/internal/repository"
	"github.com/tomohavvk/go-walker-v2/internal/service"
	"github.com/tomohavvk/go-walker-v2/logging"
	"gorm.io/driver/postgres"
	"gorm.io/gorm"
	gormlogger "gorm.io/gorm/logger"
)

func main() {
	cfg, err := config.Load()
	if err != nil {
		slog.Error("failed to load config", slog.Any("error", err))
		os.Exit(1)
	}

	logger := logging.NewLogger(cfg.LogLevel)

	if err := db.RunMigrations(logger, cfg.DB); err != nil {
		logger.Error("failed to run migrations", slog.Any("error", err))
		os.Exit(1)
	}

	gormDB, err := initDB(cfg.DB)
	if err != nil {
		logger.Error("failed to connect to database", slog.Any("error", err))
		os.Exit(1)
	}

	pgxPool, err := initPgxPool(cfg.DB, logger)
	if err != nil {
		logger.Error("failed to init pgx pool", slog.Any("error", err))
		os.Exit(1)
	}
	defer pgxPool.Close()

	// Repositories
	userRepo := repository.NewUserRepository(gormDB, pgxPool)
	deviceRepo := repository.NewDeviceRepository(gormDB)
	groupRepo := repository.NewGroupRepository(gormDB)
	groupMsgRepo := repository.NewGroupMessagesRepository(gormDB, pgxPool)
	deviceLocRepo := repository.NewDeviceLocationRepository(gormDB, pgxPool)
	directRepo := repository.NewDirectRepository(gormDB, pgxPool)
	contactRepo := repository.NewContactRepository(gormDB, pgxPool)

	// Services
	userSvc := service.NewUserService(logger, userRepo)
	deviceSvc := service.NewDeviceService(logger, deviceRepo)
	authSvc := service.NewAuthService(logger, userRepo, deviceRepo)
	groupSvc := service.NewGroupService(logger, groupRepo)
	groupMsgSvc := service.NewGroupMessagesService(logger, groupMsgRepo, userRepo)
	deviceLocSvc := service.NewDeviceLocationService(logger, deviceLocRepo)

	// Hub is built up front so the ContactService can query live
	// presence (IsUserOnline) when enriching ContactView rows and so
	// it can emit contact request/accept server-pushes through hub
	// SendToUsers (via the ContactEventBus interface).
	bus := wsapi.NewLocalBus()
	hub := wsapi.NewHub(logger, bus, groupSvc, deviceSvc, contactRepo)
	if err := bus.Start(hub); err != nil {
		logger.Error("bus start failed", slog.Any("error", err))
	}
	go hub.Run()

	contactSvc := service.NewContactService(logger, contactRepo, userRepo, hub, hub)
	// DirectService depends on ContactService for the send/open contact
	// gate — contactSvc satisfies ContactAcceptanceChecker.
	directSvc := service.NewDirectService(logger, directRepo, userRepo, contactSvc)

	// WebSocket handler
	wsHandler := wsapi.NewHandler(logger, deviceLocSvc, deviceSvc, userSvc, groupSvc, groupMsgSvc, directSvc, contactSvc)

	// Gin engine
	engine := gin.Default()

	// HTTP routes (health checks)
	api.RegisterHTTPRoutes(engine)

	// Auth routes (no middleware)
	api.RegisterAuthRoutes(engine, authSvc, deviceSvc)

	// WebSocket routes (auth-protected)
	wsapi.RegisterRoutes(engine, logger, wsHandler, hub, deviceSvc)

	// HTTP server
	server := &http.Server{
		Addr:    cfg.Server.Addr(),
		Handler: engine,
	}

	// Graceful shutdown
	go func() {
		logger.Info("server starting", slog.String("addr", cfg.Server.Addr()))
		if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			logger.Error("server error", slog.Any("error", err))
			os.Exit(1)
		}
	}()

	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)
	<-quit

	logger.Info("shutting down server...")

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	if err := server.Shutdown(ctx); err != nil {
		logger.Error("server shutdown error", slog.Any("error", err))
	}

	sqlDB, _ := gormDB.DB()
	if sqlDB != nil {
		sqlDB.Close()
	}

	logger.Info("server stopped")
}

func initDB(cfg config.DBConfig) (*gorm.DB, error) {
	gormCfg := &gorm.Config{
		Logger: gormlogger.Default.LogMode(gormlogger.Info),
	}

	gormDB, err := gorm.Open(postgres.Open(cfg.DSN()), gormCfg)
	if err != nil {
		return nil, fmt.Errorf("open database: %w", err)
	}

	sqlDB, err := gormDB.DB()
	if err != nil {
		return nil, fmt.Errorf("get sql.DB: %w", err)
	}

	sqlDB.SetMaxOpenConns(cfg.MaxConnections)
	sqlDB.SetMaxIdleConns(cfg.MaxConnections / 2)
	sqlDB.SetConnMaxLifetime(time.Hour)

	return gormDB, nil
}

// initPgxPool builds a dedicated pgx connection pool used by hot read
// queries that bypass GORM (device location history / latest-by-group).
// We size it independently of the GORM pool so reflective reads and
// direct scans don't contend for the same connections.
func initPgxPool(cfg config.DBConfig, logger *slog.Logger) (*pgxpool.Pool, error) {
	poolCfg, err := pgxpool.ParseConfig(cfg.DSN())
	if err != nil {
		return nil, fmt.Errorf("parse pgx config: %w", err)
	}
	poolCfg.MaxConns = int32(cfg.MaxConnections)
	poolCfg.MaxConnLifetime = time.Hour

	// Opt-in pgx query tracing: `PGX_TRACE=1` logs every query/exec
	// with SQL + args + elapsed time at Debug. Off by default — in
	// prod this would flood logs and leak PII via args.
	if os.Getenv("PGX_TRACE") == "1" {
		poolCfg.ConnConfig.Tracer = &tracelog.TraceLog{
			Logger:   pgxSlogAdapter{logger: logger},
			LogLevel: tracelog.LogLevelDebug,
		}
		logger.Info("pgx query tracing enabled (PGX_TRACE=1)")
	}

	pool, err := pgxpool.NewWithConfig(context.Background(), poolCfg)
	if err != nil {
		return nil, fmt.Errorf("open pgx pool: %w", err)
	}
	return pool, nil
}

// pgxSlogAdapter bridges pgx tracelog → slog. pgx emits one entry
// per Query/Exec/BatchQuery with `sql`, `args`, `time`, `rowCount`
// in the data map; we forward them as structured attrs.
type pgxSlogAdapter struct {
	logger *slog.Logger
}

func (a pgxSlogAdapter) Log(ctx context.Context, level tracelog.LogLevel, msg string, data map[string]any) {
	attrs := make([]any, 0, len(data)*2)
	for k, v := range data {
		attrs = append(attrs, k, v)
	}
	switch level {
	case tracelog.LogLevelTrace, tracelog.LogLevelDebug:
		a.logger.Debug("pgx "+msg, attrs...)
	case tracelog.LogLevelInfo:
		a.logger.Info("pgx "+msg, attrs...)
	case tracelog.LogLevelWarn:
		a.logger.Warn("pgx "+msg, attrs...)
	case tracelog.LogLevelError:
		a.logger.Error("pgx "+msg, attrs...)
	default:
		a.logger.Info("pgx "+msg, attrs...)
	}
}
