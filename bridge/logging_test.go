package main

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"strings"
	"testing"
)

func TestParseLogLevel(t *testing.T) {
	cases := map[string]slog.Level{
		"debug": slog.LevelDebug, "DEBUG": slog.LevelDebug,
		"info": slog.LevelInfo, "": slog.LevelInfo,
		"warn": slog.LevelWarn, "warning": slog.LevelWarn,
		"error": slog.LevelError,
	}
	for in, want := range cases {
		got, err := parseLogLevel(in)
		if err != nil || got != want {
			t.Errorf("parseLogLevel(%q) = %v, %v; want %v, nil", in, got, err, want)
		}
	}
	if _, err := parseLogLevel("nope"); err == nil {
		t.Error("parseLogLevel(nope) should error")
	}
}

func TestParseLogFormat(t *testing.T) {
	for _, in := range []string{"text", "TEXT", "", "json"} {
		if _, err := parseLogFormat(in); err != nil {
			t.Errorf("parseLogFormat(%q) unexpected error: %v", in, err)
		}
	}
	if _, err := parseLogFormat("xml"); err == nil {
		t.Error("parseLogFormat(xml) should error")
	}
}

func TestNewLoggerJSON(t *testing.T) {
	var buf bytes.Buffer
	l, err := newLogger("info", "json", &buf)
	if err != nil {
		t.Fatal(err)
	}
	l.Debug("hidden")
	l.Info("bridge listening", "component", "main", "port", 7473)
	lines := strings.Split(strings.TrimSpace(buf.String()), "\n")
	if len(lines) != 1 {
		t.Fatalf("got %d lines, want 1 (debug filtered): %q", len(lines), buf.String())
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(lines[0]), &m); err != nil {
		t.Fatalf("output not JSON: %v (%q)", err, lines[0])
	}
	if m["msg"] != "bridge listening" || m["component"] != "main" || m["level"] != "INFO" || m["port"] != float64(7473) {
		t.Errorf("unexpected fields: %v", m)
	}
}

func TestNewLoggerText(t *testing.T) {
	var buf bytes.Buffer
	l, err := newLogger("warn", "text", &buf)
	if err != nil {
		t.Fatal(err)
	}
	l.Info("filtered out")
	l.Warn("slow connection", "component", "conn", "type", "prompt")
	out := buf.String()
	if strings.Contains(out, "filtered out") {
		t.Errorf("info message should be filtered at warn level: %q", out)
	}
	if !strings.Contains(out, "level=WARN") || !strings.Contains(out, "msg=\"slow connection\"") || !strings.Contains(out, "type=prompt") {
		t.Errorf("unexpected text output: %q", out)
	}
}

func TestNewLoggerRejectsInvalid(t *testing.T) {
	var buf bytes.Buffer
	if _, err := newLogger("bogus", "text", &buf); err == nil {
		t.Error("expected error for invalid level")
	}
	if _, err := newLogger("info", "bogus", &buf); err == nil {
		t.Error("expected error for invalid format")
	}
}
