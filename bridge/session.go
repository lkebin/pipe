package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
)

// Binary overrides set from the -pi / -tmux flags in main.
var (
	piBinOverride   string
	tmuxBinOverride string
)

func homeRoot() (string, error) {
	home, err := os.UserHomeDir()
	if err != nil || home == "" || !filepath.IsAbs(home) {
		return "", errors.New("home directory is not set (HOME)")
	}
	return home, nil
}

func insideHome(real, homeReal string) bool {
	return real == homeReal || strings.HasPrefix(real, homeReal+string(filepath.Separator))
}

// resolveInsideHome resolves p ("" = $HOME) to a real absolute path and ensures
// it stays within $HOME after symlink resolution.
func resolveInsideHome(p string) (string, error) {
	home, err := homeRoot()
	if err != nil {
		return "", err
	}
	homeReal, err := filepath.EvalSymlinks(home)
	if err != nil {
		return "", fmt.Errorf("resolve home: %w", err)
	}
	if p == "" {
		return homeReal, nil
	}
	if !filepath.IsAbs(p) {
		p = filepath.Join(homeReal, p)
	}
	real, err := filepath.EvalSymlinks(filepath.Clean(p))
	if err != nil {
		return "", errors.New("no such directory")
	}
	if !insideHome(real, homeReal) {
		return "", errors.New("path is outside home directory")
	}
	return real, nil
}

// listDirs lists the subdirectories of p ("" = $HOME), hiding dotfiles and
// symlinks that resolve outside $HOME.
func listDirs(p string) (path, parent string, dirs []DirEntry, err error) {
	homeReal, err := resolveInsideHome("")
	if err != nil {
		return "", "", nil, err
	}
	real, err := resolveInsideHome(p)
	if err != nil {
		return "", "", nil, err
	}
	fi, err := os.Stat(real)
	if err != nil || !fi.IsDir() {
		return "", "", nil, errors.New("not a directory")
	}
	items, err := os.ReadDir(real)
	if err != nil {
		return "", "", nil, err
	}
	for _, it := range items {
		name := it.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		full := filepath.Join(real, name)
		// Stat follows symlinks: only real directories are listed.
		dfi, err := os.Stat(full)
		if err != nil || !dfi.IsDir() {
			continue
		}
		r, err := filepath.EvalSymlinks(full)
		if err != nil || !insideHome(r, homeReal) {
			continue
		}
		dirs = append(dirs, DirEntry{Name: name})
	}
	sort.Slice(dirs, func(i, j int) bool { return dirs[i].Name < dirs[j].Name })
	if real != homeReal {
		parent = filepath.Dir(real)
	}
	return real, parent, dirs, nil
}

// makeSessionDir creates a single new directory "name" under parent (inside $HOME).
func makeSessionDir(parent, name string) (string, error) {
	if name == "" || name == "." || name == ".." || strings.HasPrefix(name, ".") ||
		strings.ContainsAny(name, `/\`) || strings.ContainsRune(name, 0) {
		return "", errors.New("invalid directory name")
	}
	realParent, err := resolveInsideHome(parent)
	if err != nil {
		return "", err
	}
	fi, err := os.Stat(realParent)
	if err != nil || !fi.IsDir() {
		return "", errors.New("parent is not a directory")
	}
	target := filepath.Join(realParent, name)
	if _, err := os.Lstat(target); err == nil {
		return "", errors.New("already exists")
	}
	if err := os.Mkdir(target, 0o755); err != nil {
		return "", err
	}
	return target, nil
}

// findBinary resolves override (if set) or looks for name in PATH and common
// per-user / Homebrew locations (launchd's PATH is minimal).
func findBinary(override, name string) (string, error) {
	if override != "" {
		abs, err := filepath.Abs(override)
		if err == nil {
			if fi, err := os.Stat(abs); err == nil && !fi.IsDir() && fi.Mode()&0o111 != 0 {
				return abs, nil
			}
		}
		return "", fmt.Errorf("%s not found at %s", name, override)
	}
	if p, err := exec.LookPath(name); err == nil {
		return p, nil
	}
	home, _ := homeRoot()
	for _, d := range []string{
		filepath.Join(home, ".local/bin"),
		filepath.Join(home, ".pi/agent/bin"),
		"/opt/homebrew/bin",
		"/usr/local/bin",
		"/usr/bin",
	} {
		p := filepath.Join(d, name)
		if fi, err := os.Stat(p); err == nil && !fi.IsDir() && fi.Mode()&0o111 != 0 {
			return p, nil
		}
	}
	return "", fmt.Errorf("%s not found in PATH or common locations", name)
}

func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// sanitizeTmuxName turns a user session name into a valid tmux session name
// (tmux forbids '.' and ':').
func sanitizeTmuxName(name string) string {
	name = strings.TrimSpace(name)
	r := strings.NewReplacer(":", "-", ".", "-", "\n", "", "\r", "", "\x00", "")
	name = strings.TrimSpace(r.Replace(name))
	if runes := []rune(name); len(runes) > 64 {
		name = strings.TrimSpace(string(runes[:64]))
	}
	return name
}

func tmuxSessionExists(tmux, name string) bool {
	return exec.Command(tmux, "has-session", "-t", "="+name).Run() == nil
}

func validateSessionName(name string) error {
	if len(name) > 100 {
		return errors.New("session name too long")
	}
	if strings.ContainsAny(name, "\n\r\x00") {
		return errors.New("invalid session name")
	}
	return nil
}

// createSession starts a pi session in cwd. When tmux is available it runs pi
// inside a detached tmux session; otherwise (e.g. headless servers without
// tmux) it spawns pi directly, detached from the bridge process.
// sessionName is passed to pi via --name when non-empty.
// It returns the tmux session name, or "direct" for the direct launcher.
func createSession(cwd, sessionName string) (string, error) {
	if err := validateSessionName(sessionName); err != nil {
		return "", err
	}
	real, err := resolveInsideHome(cwd)
	if err != nil {
		return "", err
	}
	fi, err := os.Stat(real)
	if err != nil || !fi.IsDir() {
		return "", errors.New("not a directory")
	}
	pi, err := findBinary(piBinOverride, "pi")
	if err != nil {
		return "", err
	}
	tmux, tmuxErr := findBinary(tmuxBinOverride, "tmux")
	if tmuxErr != nil {
		// No tmux: launch pi in RPC mode, detached from the bridge process.
		// RPC mode keeps pi alive without a TTY as long as stdin stays open and
		// stdout is drained; the pi-pipe extension still connects to the bridge.
		args := []string{"--mode", "rpc"}
		if sessionName != "" {
			args = append(args, "--name", sessionName)
		}
		cmd := exec.Command(pi, args...)
		cmd.Dir = real
		detachProcess(cmd)
		stdin, err := cmd.StdinPipe()
		if err != nil {
			return "", fmt.Errorf("pi stdin pipe: %w", err)
		}
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			return "", fmt.Errorf("pi stdout pipe: %w", err)
		}
		if err := cmd.Start(); err != nil {
			return "", fmt.Errorf("start pi: %w", err)
		}
		go func() {
			// Keep stdin open (so pi doesn't see EOF and shut down) while
			// draining stdout so pi never blocks on a full pipe.
			_, _ = io.Copy(io.Discard, stdout)
			_ = stdin.Close()
		}()
		// Reap the child while the bridge is alive; the detached process keeps
		// running after the bridge exits.
		go func() { _ = cmd.Wait() }()
		logger.Info("session started directly (tmux not found)", "component", "session",
			"cwd", real, "name", sessionName)
		return "direct", nil
	}
	cmdline := shellQuote(pi)
	if sessionName != "" {
		cmdline += " --name " + shellQuote(sessionName)
	}
	// tmux session name: the custom name (sanitized, made unique), or pipe-<N>
	// with the smallest unused sequence number when the name is empty.
	name := ""
	if base := sanitizeTmuxName(sessionName); base != "" {
		name = base
		if tmuxSessionExists(tmux, name) {
			for i := 2; ; i++ {
				if cand := fmt.Sprintf("%s-%d", base, i); !tmuxSessionExists(tmux, cand) {
					name = cand
					break
				}
			}
		}
	} else {
		for i := 1; ; i++ {
			if cand := fmt.Sprintf("pipe-%d", i); !tmuxSessionExists(tmux, cand) {
				name = cand
				break
			}
		}
	}
	cmd := exec.Command(tmux, "new-session", "-d", "-s", name, "-c", real, cmdline)
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("tmux new-session: %v: %s", err, strings.TrimSpace(string(out)))
	}
	return name, nil
}
