package main

import (
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
)

// logger is the package-wide structured logger. main() replaces it with one
// configured from -log-level / -log-format; tests and library-style callers
// keep this default.
var logger = slog.New(slog.NewTextHandler(os.Stderr, nil))

// fatal logs an error and exits non-zero (slog has no Fatal level).
func fatal(msg string, args ...any) {
	logger.Error(msg, args...)
	os.Exit(1)
}

func parseLogLevel(s string) (slog.Level, error) {
	switch strings.ToLower(s) {
	case "debug":
		return slog.LevelDebug, nil
	case "info", "":
		return slog.LevelInfo, nil
	case "warn", "warning":
		return slog.LevelWarn, nil
	case "error":
		return slog.LevelError, nil
	}
	return slog.LevelInfo, fmt.Errorf("invalid log level %q (want debug|info|warn|error)", s)
}

func parseLogFormat(s string) (string, error) {
	switch strings.ToLower(s) {
	case "text", "":
		return "text", nil
	case "json":
		return "json", nil
	}
	return "text", fmt.Errorf("invalid log format %q (want text|json)", s)
}

// newLogger builds a structured logger writing to w.
func newLogger(level, format string, w io.Writer) (*slog.Logger, error) {
	lv, err := parseLogLevel(level)
	if err != nil {
		return nil, err
	}
	f, err := parseLogFormat(format)
	if err != nil {
		return nil, err
	}
	opts := &slog.HandlerOptions{Level: lv}
	if f == "json" {
		return slog.New(slog.NewJSONHandler(w, opts)), nil
	}
	return slog.New(slog.NewTextHandler(w, opts)), nil
}
