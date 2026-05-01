package config

import (
	"fmt"

	"github.com/caarlos0/env/v9"
)

type DBConfig struct {
	Host           string `env:"DB_HOST" envDefault:"localhost"`
	Port           int    `env:"DB_PORT" envDefault:"5432"`
	Name           string `env:"DB_NAME" envDefault:"walker_service"`
	User           string `env:"DB_USER" envDefault:"root"`
	Password       string `env:"DB_PASSWORD" envDefault:"password"`
	MaxConnections int    `env:"DB_MAX_CONNECTIONS" envDefault:"10"`
}

func (c DBConfig) DSN() string {
	return fmt.Sprintf("user=%s password=%s dbname=%s host=%s port=%d sslmode=disable",
		c.User, c.Password, c.Name, c.Host, c.Port)
}

type ServerConfig struct {
	Host string `env:"SERVER_HOST" envDefault:"0.0.0.0"`
	Port int    `env:"SERVER_PORT" envDefault:"8080"`
}

func (c ServerConfig) Addr() string {
	return fmt.Sprintf("%s:%d", c.Host, c.Port)
}

type AppConfig struct {
	DB       DBConfig
	Server   ServerConfig
	LogLevel int `env:"LOG_LEVEL" envDefault:"-4"`
}

func Load() (AppConfig, error) {
	cfg := AppConfig{}
	if err := env.Parse(&cfg); err != nil {
		return cfg, fmt.Errorf("parse config: %w", err)
	}
	if err := env.Parse(&cfg.DB); err != nil {
		return cfg, fmt.Errorf("parse db config: %w", err)
	}
	if err := env.Parse(&cfg.Server); err != nil {
		return cfg, fmt.Errorf("parse server config: %w", err)
	}
	return cfg, nil
}
