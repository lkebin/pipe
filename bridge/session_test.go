package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func jsonMarshal(v any) ([]byte, error) { return json.Marshal(v) }

// setupHome points HOME at a fresh temp dir and creates the given subdirs.
func setupHome(t *testing.T, dirs ...string) string {
	t.Helper()
	home := t.TempDir()
	// Resolve symlinks (macOS /var -> /private/var) so assertions match EvalSymlinks output.
	home, err := filepath.EvalSymlinks(home)
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)
	for _, d := range dirs {
		if err := os.MkdirAll(filepath.Join(home, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return home
}

// newFakeTmux writes a stateful fake tmux: has-session succeeds for sessions
// recorded in its sessions file, new-session appends the requested name.
func newFakeTmux(t *testing.T, dir string, initial ...string) (tmuxPath, sessionsFile, argsFile string) {
	t.Helper()
	sessionsFile = filepath.Join(dir, "sessions.txt")
	argsFile = filepath.Join(dir, "args.txt")
	var b strings.Builder
	for _, s := range initial {
		b.WriteString(s + "\n")
	}
	if err := os.WriteFile(sessionsFile, []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	script := "#!/bin/sh\n" +
		"case \"$1\" in\n" +
		"  has-session)\n" +
		"    name=$(printf '%s' \"$3\" | sed 's/^=//')\n" +
		"    grep -qxF \"$name\" " + sessionsFile + " 2>/dev/null && exit 0\n" +
		"    exit 1 ;;\n" +
		"  new-session)\n" +
		"    echo \"$4\" >> " + sessionsFile + "\n" +
		"    printf '%s\\n' \"$@\" > " + argsFile + "\n" +
		"    exit 0 ;;\n" +
		"esac\n" +
		"exit 0\n"
	tmuxPath = filepath.Join(dir, "tmux")
	if err := os.WriteFile(tmuxPath, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return tmuxPath, sessionsFile, argsFile
}

func dirNames(dirs []DirEntry) []string {
	out := make([]string, len(dirs))
	for i, d := range dirs {
		out[i] = d.Name
	}
	return out
}

func TestListDirsRootAndSubdir(t *testing.T) {
	home := setupHome(t, "alpha", "beta", "alpha/nested", ".hidden")
	if err := os.WriteFile(filepath.Join(home, "file.txt"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	outside := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(home, "escape")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(home, "alpha"), filepath.Join(home, "link-in")); err != nil {
		t.Fatal(err)
	}

	path, parent, dirs, err := listDirs("")
	if err != nil {
		t.Fatalf("listDirs root: %v", err)
	}
	if path != home || parent != "" {
		t.Errorf("path=%q parent=%q, want %q and \"\"", path, parent, home)
	}
	got := strings.Join(dirNames(dirs), ",")
	// hidden file/dir, file.txt, and the escaping symlink are excluded; in-home link listed.
	if got != "alpha,beta,link-in" {
		t.Errorf("root dirs = %q, want alpha,beta,link-in", got)
	}

	path, parent, dirs, err = listDirs(filepath.Join(home, "alpha"))
	if err != nil {
		t.Fatalf("listDirs alpha: %v", err)
	}
	if path != filepath.Join(home, "alpha") || parent != home {
		t.Errorf("path=%q parent=%q", path, parent)
	}
	if got := strings.Join(dirNames(dirs), ","); got != "nested" {
		t.Errorf("alpha dirs = %q, want nested", got)
	}
}

func TestListDirsRejectsOutsideAndMissing(t *testing.T) {
	home := setupHome(t, "alpha")
	if _, _, _, err := listDirs(".."); err == nil {
		t.Error("listDirs(..) should be rejected")
	}
	if _, _, _, err := listDirs("/etc"); err == nil {
		t.Error("listDirs(/etc) should be rejected")
	}
	if _, _, _, err := listDirs(filepath.Join(home, "missing")); err == nil {
		t.Error("listDirs(missing) should error")
	}
	// symlink pointing outside home must be rejected too
	outside := t.TempDir()
	if err := os.Symlink(outside, filepath.Join(home, "escape")); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := listDirs(filepath.Join(home, "escape")); err == nil {
		t.Error("listDirs(symlink outside home) should be rejected")
	}
	// a file is not a directory
	if err := os.WriteFile(filepath.Join(home, "f"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := listDirs(filepath.Join(home, "f")); err == nil {
		t.Error("listDirs(file) should error")
	}
}

func TestMakeSessionDir(t *testing.T) {
	home := setupHome(t, "project")
	path, err := makeSessionDir(home, "newdir")
	if err != nil {
		t.Fatalf("makeSessionDir: %v", err)
	}
	if path != filepath.Join(home, "newdir") {
		t.Errorf("path = %q", path)
	}
	if fi, err := os.Stat(path); err != nil || !fi.IsDir() {
		t.Errorf("created dir missing: %v", err)
	}
	// already exists
	if _, err := makeSessionDir(home, "newdir"); err == nil {
		t.Error("existing dir should error")
	}
	// invalid names
	for _, name := range []string{"", ".", "..", ".hidden", "a/b", `a\b`} {
		if _, err := makeSessionDir(home, name); err == nil {
			t.Errorf("name %q should be rejected", name)
		}
	}
	// bad parents
	if _, err := makeSessionDir(filepath.Join(home, "missing"), "x"); err == nil {
		t.Error("missing parent should error")
	}
	if _, err := makeSessionDir("/etc", "x"); err == nil {
		t.Error("parent outside home should error")
	}
	if _, err := makeSessionDir("..", "x"); err == nil {
		t.Error("relative escaping parent should error")
	}
}

func TestCreateSessionValidationAndSpawn(t *testing.T) {
	home := setupHome(t, "work")
	// fake tmux recording its argv to a file
	dir := t.TempDir()
	fakeTmux, _, argsFile := newFakeTmux(t, dir)
	fakePi := filepath.Join(dir, "pi")
	if err := os.WriteFile(fakePi, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	tmuxBinOverride = fakeTmux
	piBinOverride = fakePi
	t.Cleanup(func() { tmuxBinOverride = ""; piBinOverride = "" })

	work := filepath.Join(home, "work")
	name, err := createSession(work, "my proj")
	if err != nil {
		t.Fatalf("createSession: %v", err)
	}
	if name != "my proj" {
		t.Errorf("tmux session name = %q, want custom name \"my proj\"", name)
	}
	raw, err := os.ReadFile(argsFile)
	if err != nil {
		t.Fatal(err)
	}
	args := strings.Split(strings.TrimSpace(string(raw)), "\n")
	joined := strings.Join(args, " ")
	if args[0] != "new-session" || args[1] != "-d" || args[2] != "-s" || args[3] != name {
		t.Errorf("unexpected tmux args: %v", args)
	}
	if args[4] != "-c" || args[5] != work {
		t.Errorf("cwd args: %v", args)
	}
	if !strings.Contains(args[6], fakePi) {
		t.Errorf("command arg %q should point at pi binary %q", args[6], fakePi)
	}
	if !strings.Contains(args[6], "--name") || !strings.Contains(args[6], "my proj") {
		t.Errorf("command arg %q should pass --name with my proj", args[6])
	}
	if !strings.Contains(args[6], "-lc") {
		t.Errorf("command arg %q should run through a non-interactive login shell", args[6])
	}
	_ = joined

	// validation errors
	if _, err := createSession(filepath.Join(home, "missing"), ""); err == nil {
		t.Error("missing cwd should error")
	}
	if _, err := createSession("/etc", ""); err == nil {
		t.Error("cwd outside home should error")
	}
	if _, err := createSession("..", ""); err == nil {
		t.Error("escaping cwd should error")
	}
	file := filepath.Join(home, "afile")
	if err := os.WriteFile(file, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := createSession(file, ""); err == nil {
		t.Error("file cwd should error")
	}

	// missing tmux binary
	tmuxBinOverride = filepath.Join(dir, "nope")
	if _, err := createSession(work, ""); err == nil {
		t.Error("missing tmux should error")
	}
	tmuxBinOverride = fakeTmux
	// empty name → pipe-<sequence>
	name2, err := createSession(work, "")
	if err != nil {
		t.Fatalf("createSession(empty name): %v", err)
	}
	if name2 != "pipe-1" {
		t.Errorf("tmux session name = %q, want pipe-1", name2)
	}
	if _, err := createSession(work, "bad\nname"); err == nil {
		t.Error("newline in session name should error")
	}
	if _, err := createSession(work, strings.Repeat("x", 101)); err == nil {
		t.Error("overlong session name should error")
	}
}

func TestCreateSessionSanitizesAndDedupesTmuxName(t *testing.T) {
	home := setupHome(t, "work")
	dir := t.TempDir()
	// Fake tmux: "my-proj" already exists, so the new session must become "my-proj-2".
	fakeTmux, _, _ := newFakeTmux(t, dir, "my-proj")
	fakePi := filepath.Join(dir, "pi")
	if err := os.WriteFile(fakePi, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	tmuxBinOverride = fakeTmux
	piBinOverride = fakePi
	t.Cleanup(func() { tmuxBinOverride = ""; piBinOverride = "" })

	name, err := createSession(filepath.Join(home, "work"), "my:proj.v1")
	if err != nil {
		t.Fatalf("createSession: %v", err)
	}
	if name != "my-proj-v1" {
		t.Errorf("tmux name = %q, want my-proj-v1 (':' and '.' sanitized)", name)
	}
	// Conflict with an existing tmux session name gets a -2 suffix.
	name, err = createSession(filepath.Join(home, "work"), "my-proj")
	if err != nil {
		t.Fatalf("createSession (conflict): %v", err)
	}
	if name != "my-proj-2" {
		t.Errorf("tmux name = %q, want my-proj-2", name)
	}
}

func TestCreateSessionEmptyNameUsesSequence(t *testing.T) {
	home := setupHome(t, "work")
	dir := t.TempDir()
	// Fake tmux: pipe-1 and pipe-2 already exist.
	fakeTmux, _, _ := newFakeTmux(t, dir, "pipe-1", "pipe-2")
	fakePi := filepath.Join(dir, "pi")
	if err := os.WriteFile(fakePi, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	tmuxBinOverride = fakeTmux
	piBinOverride = fakePi
	t.Cleanup(func() { tmuxBinOverride = ""; piBinOverride = "" })

	name, err := createSession(filepath.Join(home, "work"), "")
	if err != nil {
		t.Fatalf("createSession: %v", err)
	}
	if name != "pipe-3" {
		t.Errorf("tmux name = %q, want pipe-3 (next unused sequence)", name)
	}
}

func TestSessionCommandsOverWS(t *testing.T) {
	home := setupHome(t, "proj1")
	dir := t.TempDir()
	fakeTmux, _, _ := newFakeTmux(t, dir)
	fakePi := filepath.Join(dir, "pi")
	if err := os.WriteFile(fakePi, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	tmuxBinOverride = fakeTmux
	piBinOverride = fakePi
	t.Cleanup(func() { tmuxBinOverride = ""; piBinOverride = "" })

	env := newTestEnv(t)
	cl := env.dialClient(t)

	cl.send(map[string]any{"type": "list_dirs", "reqId": "r1"})
	m := cl.expect("dirs")
	if m["reqId"] != "r1" || m["path"] != home {
		t.Errorf("dirs response: %v", m)
	}
	raw, _ := jsonMarshal(m["dirs"])
	if !strings.Contains(string(raw), "proj1") {
		t.Errorf("dirs = %s, want proj1", raw)
	}

	cl.send(map[string]any{"type": "mkdir", "reqId": "r2", "parent": home, "name": "fresh"})
	m = cl.expect("mkdir_ok")
	if m["reqId"] != "r2" || m["path"] != filepath.Join(home, "fresh") {
		t.Errorf("mkdir_ok = %v", m)
	}

	cl.send(map[string]any{"type": "mkdir", "reqId": "r3", "parent": home, "name": "../x"})
	m = cl.expect("error")
	if m["reqId"] != "r3" || m["error"] == "" {
		t.Errorf("error = %v", m)
	}

	cl.send(map[string]any{"type": "create_session", "reqId": "r4", "path": filepath.Join(home, "proj1"), "name": "proj1"})
	m = cl.expect("session_created")
	if m["reqId"] != "r4" || m["tmux"] != "proj1" {
		t.Errorf("session_created = %v, want tmux=proj1", m)
	}

	cl.send(map[string]any{"type": "create_session", "reqId": "r5", "path": "/etc", "name": "x"})
	m = cl.expect("error")
	if m["reqId"] != "r5" || m["error"] == "" {
		t.Errorf("error = %v", m)
	}
}

func TestTmuxEnvStripsSessionVars(t *testing.T) {
	t.Setenv("TMUX", "/tmp/stale-socket,1,0")
	t.Setenv("TMUX_PANE", "%3")
	t.Setenv("KEEP_ME", "1")
	env := tmuxEnv()
	for _, kv := range env {
		if strings.HasPrefix(kv, "TMUX=") || strings.HasPrefix(kv, "TMUX_PANE=") {
			t.Errorf("tmuxEnv leaked %q", kv)
		}
	}
	found := false
	for _, kv := range env {
		if kv == "KEEP_ME=1" {
			found = true
		}
	}
	if !found {
		t.Error("tmuxEnv dropped unrelated variables")
	}
}

func TestCreateSessionReportsImmediateExit(t *testing.T) {
	home := setupHome(t, "work")
	dir := t.TempDir()
	// Fake tmux: new-session succeeds but the session immediately disappears.
	script := "#!/bin/sh\nif [ \"$1\" = has-session ]; then exit 1; fi\nexit 0\n"
	fakeTmux := filepath.Join(dir, "tmux")
	if err := os.WriteFile(fakeTmux, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	fakePi := filepath.Join(dir, "pi")
	if err := os.WriteFile(fakePi, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	tmuxBinOverride = fakeTmux
	piBinOverride = fakePi
	t.Cleanup(func() { tmuxBinOverride = ""; piBinOverride = "" })

	if _, err := createSession(filepath.Join(home, "work"), "dies"); err == nil {
		t.Error("createSession should error when the tmux session exits immediately")
	}
}

func TestPiCommandLineUsesLoginShell(t *testing.T) {
	t.Setenv("SHELL", "/bin/zsh")
	cmd := piCommandLine("/opt/pi", "my session")
	if !strings.Contains(cmd, "-lc") || strings.Contains(cmd, "-ilc") {
		t.Errorf("should use non-interactive login shell -lc: %s", cmd)
	}
	if !strings.Contains(cmd, "/opt/pi") || !strings.Contains(cmd, "my session") {
		t.Errorf("command should contain pi path and session name: %s", cmd)
	}
	if !strings.Contains(cmd, "exec ") {
		t.Errorf("command should exec pi: %s", cmd)
	}
}
