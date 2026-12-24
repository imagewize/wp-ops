package cmd

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const runShPath = "/fake/wp-ops/mcp-server/run.sh"

func TestCheckClaudeConfig(t *testing.T) {
	tmp := t.TempDir()

	t.Run("file missing", func(t *testing.T) {
		r := checkClaudeConfig(filepath.Join(tmp, "does-not-exist.json"), runShPath)
		if r.status != regNotFound {
			t.Fatalf("status = %v, want regNotFound", r.status)
		}
		if !strings.Contains(r.snippet, runShPath) {
			t.Errorf("snippet %q missing run.sh path", r.snippet)
		}
	})

	t.Run("already registered", func(t *testing.T) {
		path := filepath.Join(tmp, "registered.json")
		content := `{"mcpServers":{"wp-ops":{"command":"node","args":["x"]}},"projects":{}}`
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkClaudeConfig(path, runShPath)
		if r.status != regAlreadyRegistered {
			t.Fatalf("status = %v, want regAlreadyRegistered", r.status)
		}
	})

	t.Run("needs registration, other servers present", func(t *testing.T) {
		path := filepath.Join(tmp, "other.json")
		content := `{"mcpServers":{"some-other-tool":{"command":"x"}}}`
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkClaudeConfig(path, runShPath)
		if r.status != regNeedsRegistration {
			t.Fatalf("status = %v, want regNeedsRegistration", r.status)
		}
		if !strings.Contains(r.snippet, `"wp-ops"`) || !strings.Contains(r.snippet, runShPath) {
			t.Errorf("snippet missing expected content: %q", r.snippet)
		}
	})

	t.Run("malformed json", func(t *testing.T) {
		path := filepath.Join(tmp, "broken.json")
		if err := os.WriteFile(path, []byte("{not json"), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkClaudeConfig(path, runShPath)
		if r.status != regParseError {
			t.Fatalf("status = %v, want regParseError", r.status)
		}
		if r.parseErr == nil {
			t.Error("parseErr = nil, want non-nil")
		}
	})
}

func TestCheckVibeConfig(t *testing.T) {
	tmp := t.TempDir()

	t.Run("file missing", func(t *testing.T) {
		r := checkVibeConfig(filepath.Join(tmp, "does-not-exist.toml"), runShPath)
		if r.status != regNotFound {
			t.Fatalf("status = %v, want regNotFound", r.status)
		}
	})

	t.Run("already registered among other servers", func(t *testing.T) {
		path := filepath.Join(tmp, "registered.toml")
		content := `
[[mcp_servers]]
name = "fetch_server"
transport = "stdio"
command = "uvx"
args = ["mcp-server-fetch"]

[[mcp_servers]]
name = "wp_ops"
transport = "stdio"
command = "/some/path/run.sh"
args = []
`
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkVibeConfig(path, runShPath)
		if r.status != regAlreadyRegistered {
			t.Fatalf("status = %v, want regAlreadyRegistered", r.status)
		}
	})

	t.Run("needs registration", func(t *testing.T) {
		path := filepath.Join(tmp, "other.toml")
		content := `
[[mcp_servers]]
name = "fetch_server"
transport = "stdio"
command = "uvx"
args = ["mcp-server-fetch"]
`
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkVibeConfig(path, runShPath)
		if r.status != regNeedsRegistration {
			t.Fatalf("status = %v, want regNeedsRegistration", r.status)
		}
		if !strings.Contains(r.snippet, `name = "wp_ops"`) || !strings.Contains(r.snippet, runShPath) {
			t.Errorf("snippet missing expected content: %q", r.snippet)
		}
	})

	t.Run("malformed toml", func(t *testing.T) {
		path := filepath.Join(tmp, "broken.toml")
		if err := os.WriteFile(path, []byte("[[mcp_servers]\nname = "), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkVibeConfig(path, runShPath)
		if r.status != regParseError {
			t.Fatalf("status = %v, want regParseError", r.status)
		}
	})
}

func TestCheckCodexConfig(t *testing.T) {
	tmp := t.TempDir()

	t.Run("file missing", func(t *testing.T) {
		r := checkCodexConfig(filepath.Join(tmp, "does-not-exist.toml"), runShPath)
		if r.status != regNotFound {
			t.Fatalf("status = %v, want regNotFound", r.status)
		}
	})

	t.Run("already registered among other servers", func(t *testing.T) {
		path := filepath.Join(tmp, "registered.toml")
		content := `
[mcp_servers.context7]
command = "npx"
args = ["-y", "@upstash/context7-mcp"]

[mcp_servers.wp_ops]
command = "/some/path/run.sh"
args = []
`
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkCodexConfig(path, runShPath)
		if r.status != regAlreadyRegistered {
			t.Fatalf("status = %v, want regAlreadyRegistered", r.status)
		}
	})

	t.Run("needs registration", func(t *testing.T) {
		path := filepath.Join(tmp, "other.toml")
		content := `
[mcp_servers.context7]
command = "npx"
args = ["-y", "@upstash/context7-mcp"]
`
		if err := os.WriteFile(path, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		r := checkCodexConfig(path, runShPath)
		if r.status != regNeedsRegistration {
			t.Fatalf("status = %v, want regNeedsRegistration", r.status)
		}
		if !strings.Contains(r.snippet, `[mcp_servers.wp_ops]`) || !strings.Contains(r.snippet, runShPath) {
			t.Errorf("snippet missing expected content: %q", r.snippet)
		}
	})
}

func TestVendorAddArgs(t *testing.T) {
	cases := map[string]struct {
		bin      string
		contains []string
	}{
		"claude": {bin: "claude", contains: []string{"mcp", "add", "--transport", "stdio", "--scope", "user", "wp-ops", "--", runShPath}},
		"vibe":   {bin: "vibe", contains: []string{"mcp", "add", "wp_ops", "--transport", "stdio", "--command", runShPath}},
		"codex":  {bin: "codex", contains: []string{"mcp", "add", "wp_ops", "--", runShPath}},
	}
	for key, want := range cases {
		v, ok := vendorAdds[key]
		if !ok {
			t.Fatalf("vendorAdds missing key %q", key)
		}
		if v.bin != want.bin {
			t.Errorf("%s: bin = %q, want %q", key, v.bin, want.bin)
		}
		args := v.args(runShPath)
		if len(args) != len(want.contains) {
			t.Errorf("%s: args = %v", key, args)
			continue
		}
		for i, c := range want.contains {
			if args[i] != c {
				t.Errorf("%s: args[%d] = %q, want %q (full: %v)", key, i, args[i], c, args)
			}
		}
	}
}

// stubVendor replaces mcpLookPath and runVendorCmd for the duration of a test.
func stubVendor(t *testing.T, cliPresent bool, runErr error) *[]string {
	t.Helper()
	origLook, origRun := mcpLookPath, runVendorCmd
	var calls []string
	mcpLookPath = func(bin string) (string, error) {
		if cliPresent {
			return "/fake/" + bin, nil
		}
		return "", errors.New("not found")
	}
	runVendorCmd = func(dir, bin string, args []string) (string, error) {
		calls = append(calls, dir+"|"+bin+"|"+strings.Join(args, " "))
		if runErr != nil {
			return "boom", runErr
		}
		return "ok", nil
	}
	t.Cleanup(func() { mcpLookPath, runVendorCmd = origLook, origRun })
	return &calls
}

func TestApplyOne(t *testing.T) {
	needs := regReport{client: "Claude Code", key: "claude", path: "/x", status: regNeedsRegistration, snippet: "s"}

	t.Run("already registered is not attempted", func(t *testing.T) {
		calls := stubVendor(t, true, nil)
		_, attempted, err := applyOne(regReport{key: "claude", status: regAlreadyRegistered}, runShPath, "/home")
		if err != nil || attempted {
			t.Errorf("attempted=%v err=%v, want false/nil", attempted, err)
		}
		if len(*calls) != 0 {
			t.Errorf("vendor CLI ran despite already-registered: %v", *calls)
		}
	})

	t.Run("parse error is not attempted", func(t *testing.T) {
		calls := stubVendor(t, true, nil)
		_, attempted, err := applyOne(regReport{key: "claude", status: regParseError, parseErr: errors.New("bad")}, runShPath, "/home")
		if err != nil || attempted {
			t.Errorf("attempted=%v err=%v, want false/nil", attempted, err)
		}
		if len(*calls) != 0 {
			t.Errorf("vendor CLI ran despite parse error: %v", *calls)
		}
	})

	t.Run("needs registration, CLI present, success", func(t *testing.T) {
		calls := stubVendor(t, true, nil)
		msg, attempted, err := applyOne(needs, runShPath, "/home")
		if err != nil || !attempted {
			t.Fatalf("attempted=%v err=%v, want true/nil", attempted, err)
		}
		if !strings.Contains(msg, "registered via `claude") {
			t.Errorf("msg = %q", msg)
		}
		if len(*calls) != 1 || !strings.Contains((*calls)[0], runShPath) {
			t.Errorf("calls = %v", *calls)
		}
	})

	t.Run("needs registration, CLI missing, falls back", func(t *testing.T) {
		calls := stubVendor(t, false, nil)
		_, attempted, err := applyOne(needs, runShPath, "/home")
		if err != nil || attempted {
			t.Errorf("attempted=%v err=%v, want false/nil", attempted, err)
		}
		if len(*calls) != 0 {
			t.Errorf("vendor CLI ran without being on PATH: %v", *calls)
		}
	})

	t.Run("vendor CLI failure surfaces the error", func(t *testing.T) {
		stubVendor(t, true, errors.New("exit status 1"))
		_, attempted, err := applyOne(needs, runShPath, "/home")
		if err == nil || !attempted {
			t.Fatalf("attempted=%v err=%v, want true/non-nil", attempted, err)
		}
		if !strings.Contains(err.Error(), "boom") {
			t.Errorf("err should include vendor output, got %q", err.Error())
		}
	})
}

// TestPrintReportDoesNotPanic is a light smoke test over the four status
// branches — printReport's formatting isn't asserted character-for-character
// elsewhere, so this just guards against a panic (e.g. a nil parseErr
// dereference) regressing silently.
func TestPrintReportDoesNotPanic(t *testing.T) {
	reports := []regReport{
		{client: "X", path: "/x", status: regNotFound, snippet: "snippet"},
		{client: "X", path: "/x", status: regAlreadyRegistered},
		{client: "X", path: "/x", status: regNeedsRegistration, snippet: "snippet"},
		{client: "X", path: "/x", status: regParseError, parseErr: errors.New("boom")},
	}
	for _, r := range reports {
		captureStdout(t, func() { printReport(r) })
	}
}
