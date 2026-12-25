package main

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"time"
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

// tmuxEnv returns the current environment without TMUX/TMUX_PANE. A bridge
// started from inside an old tmux session (or via an SSH session that forwarded
// TMUX) would otherwise hand tmux a stale socket path, making new-session fail
// even though tmux could start its own server.
func tmuxEnv() []string {
	var env []string
	for _, kv := range os.Environ() {
		if strings.HasPrefix(kv, "TMUX=") || strings.HasPrefix(kv, "TMUX_PANE=") {
			continue
		}
		env = append(env, kv)
	}
	return env
}

func tmuxSessionExists(tmux, name string) bool {
	cmd := exec.Command(tmux, "has-session", "-t", "="+name)
	cmd.Env = tmuxEnv()
	return cmd.Run() == nil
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

// loginShell returns the user's login shell ($SHELL, /etc/passwd, /bin/sh).
func loginShell() string {
	if s := os.Getenv("SHELL"); s != "" {
		return s
	}
	if u, err := user.Current(); err == nil {
		if f, err := os.Open("/etc/passwd"); err == nil {
			defer f.Close()
			sc := bufio.NewScanner(f)
			for sc.Scan() {
				parts := strings.Split(sc.Text(), ":")
				if len(parts) >= 7 && parts[0] == u.Username && parts[6] != "" {
					return parts[6]
				}
			}
		}
		if runtime.GOOS == "darwin" {
			if out, err := exec.Command("dscl", ".", "-read", "/Users/"+u.Username, "UserShell").Output(); err == nil {
				if idx := strings.Index(string(out), "UserShell:"); idx >= 0 {
					if sh := strings.TrimSpace(string(out)[idx+len("UserShell:"):]); sh != "" {
						return sh
					}
				}
			}
		}
	}
	return "/bin/sh"
}

// piCommandLine builds the command tmux runs for a new session.
//
// tmux runs a plain `-c` non-interactive shell for a shell-command, which for
// zsh only reads ~/.zshenv (no ~/.zprofile, no ~/.zshrc). We use a
// non-interactive *login* shell (`-lc`) instead: it sources the environment
// files (~/.zshenv + ~/.zprofile for zsh, ~/.profile for sh/bash) so PATH,
// node, API keys and proxies are available, while skipping interactive-only
// ~/.zshrc (prompt, plugins, aliases) that would only slow down or add noise
// to background sessions.
func piCommandLine(pi, sessionName string) string {
	cmd := "exec " + shellQuote(pi)
	if sessionName != "" {
		cmd += " --name " + shellQuote(sessionName)
	}
	return shellQuote(loginShell()) + " -lc " + shellQuote(cmd)
}

// createSession starts a detached tmux session running pi in cwd.
// sessionName is passed to pi via --name when non-empty.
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
	tmux, err := findBinary(tmuxBinOverride, "tmux")
	if err != nil {
		return "", err
	}
	pi, err := findBinary(piBinOverride, "pi")
	if err != nil {
		return "", err
	}
	cmdline := piCommandLine(pi, sessionName)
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
	cmd.Env = tmuxEnv()
	out, err := cmd.CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("tmux new-session: %v: %s", err, strings.TrimSpace(string(out)))
	}
	// `tmux new-session -d` reports success even if the command inside exits
	// immediately (e.g. pi cannot find node in the bridge's PATH). Verify the
	// session survives briefly so the client gets a real error instead of a
	// phantom "created" session.
	for i := 0; i < 6; i++ {
		time.Sleep(100 * time.Millisecond)
		if tmuxSessionExists(tmux, name) {
			return name, nil
		}
	}
	return "", errors.New("tmux session exited immediately after start (check that pi can run in the bridge's environment, e.g. node in PATH)")
}
