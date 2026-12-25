package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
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
	argsFile := filepath.Join(dir, "args.txt")
	fakeTmux := filepath.Join(dir, "tmux")
	script := "#!/bin/sh\nif [ \"$1\" = has-session ]; then exit 1; fi\nprintf '%s\\n' \"$@\" > " + argsFile + "\nexit 0\n"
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
	if !strings.Contains(args[6], "--name 'my proj'") {
		t.Errorf("command arg %q should pass --name 'my proj'", args[6])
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

	// missing tmux falls back to spawning pi directly (tested separately below);
	// with no pi either it must fail.
	piBinOverride = filepath.Join(dir, "nope-pi")
	tmuxBinOverride = filepath.Join(dir, "nope")
	if _, err := createSession(work, ""); err == nil {
		t.Error("missing both tmux and pi should error")
	}
	piBinOverride = fakePi
	tmuxBinOverride = fakeTmux
	// empty name → pipe-<sequence>
	_ = os.Remove(argsFile)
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
	argsFile := filepath.Join(dir, "args.txt")
	// Fake tmux: "my-proj" already exists, so the new session must become "my-proj-2".
	script := "#!/bin/sh\n" +
		"if [ \"$1\" = has-session ]; then\n" +
		"  [ \"$3\" = \"=my-proj\" ] && exit 0\n" +
		"  exit 1\n" +
		"fi\n" +
		"printf '%s\\n' \"$@\" > " + argsFile + "\nexit 0\n"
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
	script := "#!/bin/sh\n" +
		"if [ \"$1\" = has-session ]; then\n" +
		"  case \"$3\" in =pipe-1|\"=pipe-2\") exit 0 ;; esac\n" +
		"  exit 1\n" +
		"fi\n" +
		"exit 0\n"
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
	fakeTmux := filepath.Join(dir, "tmux")
	// has-session fails → no existing tmux session with that name
	script := "#!/bin/sh\nif [ \"$1\" = has-session ]; then exit 1; fi\nexit 0\n"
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

func TestCreateSessionWithoutTmuxSpawnsPiDirectly(t *testing.T) {
	home := setupHome(t, "work")
	dir := t.TempDir()
	argsFile := filepath.Join(dir, "args.txt")
	cwdFile := filepath.Join(dir, "cwd.txt")
	fakePi := filepath.Join(dir, "pi")
	script := "#!/bin/sh\npwd > " + cwdFile + "\nprintf '%s\\n' \"$@\" > " + argsFile + "\nexit 0\n"
	if err := os.WriteFile(fakePi, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	piBinOverride = fakePi
	tmuxBinOverride = filepath.Join(dir, "no-tmux")
	t.Cleanup(func() { tmuxBinOverride = ""; piBinOverride = "" })

	work := filepath.Join(home, "work")
	name, err := createSession(work, "direct name")
	if err != nil {
		t.Fatalf("createSession without tmux: %v", err)
	}
	if name != "direct" {
		t.Errorf("name = %q, want \"direct\"", name)
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		if _, err := os.Stat(argsFile); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("fake pi was not started")
		}
		time.Sleep(10 * time.Millisecond)
	}
	raw, _ := os.ReadFile(argsFile)
	args := strings.TrimSpace(string(raw))
	if args != "--mode\nrpc\n--name\ndirect name" {
		t.Errorf("pi args = %q, want --mode rpc + --name + direct name", args)
	}
	cwd, _ := os.ReadFile(cwdFile)
	if strings.TrimSpace(string(cwd)) != work {
		t.Errorf("pi cwd = %q, want %q", strings.TrimSpace(string(cwd)), work)
	}
}
