package logging

import (
	"log/slog"
	"os"
)

func NewLogger(level int) *slog.Logger {
	opts := &slog.HandlerOptions{
		Level:     slog.Level(level),
		AddSource: true,
	}
	handler := slog.NewJSONHandler(os.Stdout, opts)
	return slog.New(handler)
}
