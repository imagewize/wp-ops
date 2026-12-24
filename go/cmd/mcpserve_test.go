package cmd

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestRandomToken(t *testing.T) {
	a, err := randomToken()
	if err != nil {
		t.Fatal(err)
	}
	if len(a) != 64 {
		t.Errorf("token length = %d, want 64 hex chars", len(a))
	}
	b, err := randomToken()
	if err != nil {
		t.Fatal(err)
	}
	if a == b {
		t.Error("two randomToken calls returned the same token")
	}
	for _, c := range a {
		if !strings.ContainsRune("0123456789abcdef", c) {
			t.Errorf("token contains non-hex char %q", c)
		}
	}
}

// stubLookPath replaces mcpLookPath for the duration of a test.
func stubLookPath(t *testing.T, present map[string]bool) {
	t.Helper()
	orig := mcpLookPath
	mcpLookPath = func(bin string) (string, error) {
		if present[bin] {
			return "/fake/" + bin, nil
		}
		return "", fmt.Errorf("not found: %s", bin)
	}
	t.Cleanup(func() { mcpLookPath = orig })
}

func TestPickTunnel(t *testing.T) {
	t.Run("auto prefers cloudflared", func(t *testing.T) {
		stubLookPath(t, map[string]bool{"cloudflared": true, "ngrok": true})
		name, tool, err := pickTunnel("auto")
		if err != nil || name != "cloudflared" || tool.bin != "cloudflared" {
			t.Fatalf("pickTunnel(auto) = %q, %v, %v", name, tool.bin, err)
		}
		args := tool.args("http://127.0.0.1:3000")
		if strings.Join(args, " ") != "tunnel --url http://127.0.0.1:3000" {
			t.Errorf("cloudflared args = %v", args)
		}
	})

	t.Run("auto falls back to ngrok", func(t *testing.T) {
		stubLookPath(t, map[string]bool{"ngrok": true})
		name, tool, err := pickTunnel("auto")
		if err != nil || name != "ngrok" || tool.bin != "ngrok" {
			t.Fatalf("pickTunnel(auto) = %q, %v, %v", name, tool.bin, err)
		}
		args := tool.args("http://127.0.0.1:3000")
		if args[0] != "http" || args[1] != "http://127.0.0.1:3000" {
			t.Errorf("ngrok args = %v", args)
		}
	})

	t.Run("auto with neither tool errors", func(t *testing.T) {
		stubLookPath(t, map[string]bool{})
		if _, _, err := pickTunnel("auto"); err == nil {
			t.Error("pickTunnel(auto) with no tools: err = nil, want non-nil")
		}
	})

	t.Run("explicit tool missing from PATH errors", func(t *testing.T) {
		stubLookPath(t, map[string]bool{"ngrok": true})
		if _, _, err := pickTunnel("cloudflared"); err == nil {
			t.Error("pickTunnel(cloudflared) without cloudflared: err = nil, want non-nil")
		}
	})

	t.Run("explicit tool present works", func(t *testing.T) {
		stubLookPath(t, map[string]bool{"ngrok": true})
		name, _, err := pickTunnel("ngrok")
		if err != nil || name != "ngrok" {
			t.Fatalf("pickTunnel(ngrok) = %q, %v", name, err)
		}
	})

	t.Run("bogus value errors", func(t *testing.T) {
		stubLookPath(t, map[string]bool{"cloudflared": true})
		if _, _, err := pickTunnel("tailscale"); err == nil {
			t.Error("pickTunnel(tailscale): err = nil, want non-nil")
		}
	})
}

func TestTunnelURLRegexes(t *testing.T) {
	cfLine := `2026-12-20T10:00:00Z INF |  Your quick Tunnel has been created! Visit it at: https://abc-def-ghi.trycloudflare.com  |`
	if m := trycloudflareRe.FindString(cfLine); m != "https://abc-def-ghi.trycloudflare.com" {
		t.Errorf("trycloudflareRe match = %q", m)
	}
	ngrokLine := `t=2026-12-20T10:00:00Z level=info msg="started tunnel" url=https://1a2b3c.ngrok-free.app obj=tunnels`
	if m := ngrokRe.FindString(ngrokLine); m != "https://1a2b3c.ngrok-free.app" {
		t.Errorf("ngrokRe match = %q", m)
	}
	if m := trycloudflareRe.FindString(ngrokLine); m != "" {
		t.Errorf("trycloudflareRe should not match an ngrok line, got %q", m)
	}
}

func TestScanForURLReportsFirstMatch(t *testing.T) {
	found := make(chan string, 1)
	input := "noise\nhttps://one.trycloudflare.com appears\nhttps://two.trycloudflare.com later\n"
	go scanForURL(strings.NewReader(input), trycloudflareRe, found)
	select {
	case u := <-found:
		if u != "https://one.trycloudflare.com" {
			t.Errorf("found = %q, want first match", u)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("scanForURL did not report a match")
	}
}

func TestWaitReady(t *testing.T) {
	t.Run("401 still means ready", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusUnauthorized)
		}))
		defer srv.Close()
		exited := make(chan error, 1)
		if err := waitReady(srv.URL+"/mcp", exited, 5*time.Second); err != nil {
			t.Fatalf("waitReady = %v, want nil", err)
		}
	})

	t.Run("dead port times out", func(t *testing.T) {
		exited := make(chan error, 1)
		start := time.Now()
		err := waitReady("http://127.0.0.1:1/mcp", exited, 500*time.Millisecond)
		if err == nil {
			t.Fatal("waitReady on a dead port: err = nil, want non-nil")
		}
		if time.Since(start) > 5*time.Second {
			t.Error("waitReady did not respect the timeout")
		}
	})

	t.Run("server exit is reported", func(t *testing.T) {
		exited := make(chan error, 1)
		exited <- fmt.Errorf("exit status 1")
		if err := waitReady("http://127.0.0.1:1/mcp", exited, 5*time.Second); err == nil {
			t.Fatal("waitReady with exited server: err = nil, want non-nil")
		}
	})
}

func TestServeBanner(t *testing.T) {
	t.Run("with public tunnel URL", func(t *testing.T) {
		b := serveBanner("http://127.0.0.1:3000/mcp", "https://abc.trycloudflare.com", "tok123", "cloudflared", true)
		for _, want := range []string{
			"http://127.0.0.1:3000/mcp",
			"https://abc.trycloudflare.com/mcp",
			"Authorization: Bearer tok123",
			"cloudflared",
			"generated for this run",
			"Ctrl+C",
		} {
			if !strings.Contains(b, want) {
				t.Errorf("banner missing %q:\n%s", want, b)
			}
		}
	})

	t.Run("without tunnel falls back to guidance", func(t *testing.T) {
		b := serveBanner("http://127.0.0.1:3000/mcp", "", "tok123", "", false)
		if !strings.Contains(b, "mcp-register --apply") {
			t.Errorf("no-tunnel banner should point at mcp-register --apply:\n%s", b)
		}
		if strings.Contains(b, "generated for this run") {
			t.Errorf("banner should not claim a generated token when generated=false:\n%s", b)
		}
	})
}
