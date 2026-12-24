// mcp-serve: run the wp-ops MCP server as a Streamable HTTP service with
// bearer-token auth, and — when a tunnel tool is installed — print the exact
// URL + Authorization header block to paste into a web chat UI's custom
// connector dialog.
//
// Web chat surfaces (claude.ai, Le Chat, the ChatGPT web app) can only
// connect to remote MCP over a URL; they cannot spawn a local stdio process
// the way Claude Code / Vibe CLI / Codex CLI / the ChatGPT desktop app do.
// Those local clients should use `wp-ops mcp-register` instead — stdio needs
// no token, no port, no tunnel. mcp-serve exists for the URL-only clients:
// it generates a fresh token when none is configured, starts mcp-server/serve.sh
// (the HTTP sibling of run.sh, same rebuild-if-stale discipline), waits for
// the listener, optionally brings up a cloudflared/ngrok quick tunnel, prints
// the paste-ready block, and blocks until Ctrl+C, then tears both processes
// down.
package cmd

import (
	"bufio"
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	osexec "os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/spf13/cobra"
)

var (
	mcpServePort   int
	mcpServeHost   string
	mcpServeToken  string
	mcpServeTunnel string
)

var mcpServeCmd = &cobra.Command{
	Use:   "mcp-serve",
	Short: "Serve the wp-ops MCP server over HTTP with a bearer token, optionally via a public tunnel URL",
	Long: `mcp-serve runs the wp-ops MCP server in Streamable HTTP mode for clients
that connect by URL instead of spawning a local process — the claude.ai,
Le Chat, and ChatGPT web UIs (Settings/Connectors > add custom connector).
Local clients (Claude Code, Vibe CLI, Codex CLI, ChatGPT desktop) should use
"wp-ops mcp-register" and stdio instead; this command is for the web ones.

It generates a fresh bearer token when none is set (WP_OPS_MCP_TOKEN or
--token), starts the server on 127.0.0.1 (MCP_HTTP_PORT, default 3000), and
when cloudflared or ngrok is installed brings up a quick tunnel and prints
the exact URL + "Authorization: Bearer ..." block to paste into the
connector dialog. The tunnel dies with this process — for a stable URL, run
the server behind a TLS reverse proxy and skip the tunnel (--tunnel none).

Press Ctrl+C to stop.`,
	RunE: func(cc *cobra.Command, args []string) error {
		os.Exit(runMCPServe())
		return nil
	},
}

func init() {
	mcpServeCmd.Flags().IntVar(&mcpServePort, "port", 0, "port to listen on (default: $MCP_HTTP_PORT or 3000)")
	mcpServeCmd.Flags().StringVar(&mcpServeHost, "host", "", "interface to bind (default: $MCP_HTTP_HOST or 127.0.0.1)")
	mcpServeCmd.Flags().StringVar(&mcpServeToken, "token", "", "bearer token (default: $WP_OPS_MCP_TOKEN, else a fresh random one for this run)")
	mcpServeCmd.Flags().StringVar(&mcpServeTunnel, "tunnel", "auto", "public-URL tunnel: auto, cloudflared, ngrok, or none")
	rootCmd.AddCommand(mcpServeCmd)
}

func runMCPServe() int {
	root, err := repoRoot()
	if err != nil {
		fmt.Fprintf(os.Stderr, "mcp-serve: %v\n", err)
		return 1
	}
	serveSh := filepath.Join(root, "mcp-server", "serve.sh")
	if info, statErr := os.Stat(serveSh); statErr != nil || info.IsDir() {
		fmt.Fprintf(os.Stderr, "mcp-serve: expected %s to exist — is your wp-ops checkout/extraction intact?\n", serveSh)
		return 1
	}

	token := mcpServeToken
	if token == "" {
		token = os.Getenv("WP_OPS_MCP_TOKEN")
	}
	generated := false
	if token == "" {
		t, err := randomToken()
		if err != nil {
			fmt.Fprintf(os.Stderr, "mcp-serve: could not generate a token: %v\n", err)
			return 1
		}
		token = t
		generated = true
	}

	host := mcpServeHost
	if host == "" {
		host = os.Getenv("MCP_HTTP_HOST")
	}
	if host == "" {
		host = "127.0.0.1"
	}
	port := mcpServePort
	if port == 0 {
		if p := os.Getenv("MCP_HTTP_PORT"); p != "" {
			if n, err := strconv.Atoi(p); err == nil {
				port = n
			}
		}
	}
	if port == 0 {
		port = 3000
	}
	if host != "127.0.0.1" && host != "localhost" && host != "::1" {
		fmt.Fprintf(os.Stderr, "mcp-serve: warning — binding %s exposes the server beyond loopback; without TLS in front, the bearer token travels in cleartext.\n", host)
	}

	server := osexec.Command(serveSh)
	server.Env = append(os.Environ(),
		"MCP_TRANSPORT=http",
		"WP_OPS_MCP_TOKEN="+token,
		"MCP_HTTP_PORT="+strconv.Itoa(port),
		"MCP_HTTP_HOST="+host,
	)
	server.Stdout = os.Stdout
	server.Stderr = os.Stderr
	if err := server.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "mcp-serve: could not start %s: %v\n", serveSh, err)
		return 1
	}
	serverExited := make(chan error, 1)
	go func() { serverExited <- server.Wait() }()

	localBase := fmt.Sprintf("http://%s:%d", host, port)
	if err := waitReady(localBase+"/mcp", serverExited, 30*time.Second); err != nil {
		server.Process.Kill()
		<-serverExited
		fmt.Fprintf(os.Stderr, "mcp-serve: server did not become ready: %v\n", err)
		return 1
	}

	publicURL := ""
	tunnelName := ""
	if mcpServeTunnel != "none" {
		name, tool, pickErr := pickTunnel(mcpServeTunnel)
		if pickErr != nil {
			fmt.Fprintf(os.Stderr, "mcp-serve: no tunnel for a public URL (%v) — local URL only; --tunnel none silences this.\n", pickErr)
		} else {
			tunnelName = name
			fmt.Fprintf(os.Stderr, "mcp-serve: starting %s quick tunnel...\n", name)
			tun := osexec.Command(tool.bin, tool.args(localBase)...)
			tun.Stdin = nil
			stdout, err := tun.StdoutPipe()
			if err != nil {
				fmt.Fprintf(os.Stderr, "mcp-serve: tunnel stdout pipe: %v\n", err)
			} else {
				tun.Stderr = os.Stderr
				if err := tun.Start(); err != nil {
					fmt.Fprintf(os.Stderr, "mcp-serve: could not start %s: %v\n", tool.bin, err)
				} else {
					found := make(chan string, 1)
					go scanForURL(stdout, tool.re, found)
					if u, ok := waitTunnelURL(found, 30*time.Second); ok {
						publicURL = u
					} else {
						fmt.Fprintf(os.Stderr, "mcp-serve: timed out waiting for the %s URL — local URL only.\n", name)
					}
					defer func() {
						tun.Process.Kill()
						tun.Wait()
					}()
				}
			}
		}
	}

	fmt.Print(serveBanner(localBase+"/mcp", publicURL, token, tunnelName, generated))

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	select {
	case <-ctx.Done():
		fmt.Fprintln(os.Stderr, "\nmcp-serve: shutting down")
	case err := <-serverExited:
		fmt.Fprintf(os.Stderr, "\nmcp-serve: server exited on its own: %v\n", err)
	}
	server.Process.Kill()
	<-serverExited
	return 0
}

// randomToken returns a 64-char hex bearer token.
func randomToken() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// waitReady polls the MCP endpoint until it answers HTTP at all (any status —
// without the token the server answers 401, which still proves it is up) or
// the server process exits, whichever comes first.
func waitReady(url string, serverExited <-chan error, timeout time.Duration) error {
	client := &http.Client{Timeout: 2 * time.Second}
	deadline := time.Now().Add(timeout)
	for {
		select {
		case err := <-serverExited:
			return fmt.Errorf("server process exited before becoming ready: %w", err)
		default:
		}
		resp, err := client.Get(url)
		if err == nil {
			io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("no HTTP response from %s within %s (last error: %v)", url, timeout, err)
		}
		time.Sleep(200 * time.Millisecond)
	}
}

var (
	trycloudflareRe = regexp.MustCompile(`https://[a-zA-Z0-9-]+\.trycloudflare\.com`)
	ngrokRe         = regexp.MustCompile(`https://[a-zA-Z0-9.-]*ngrok[a-zA-Z0-9.-]*`)
)

// tunnelTool describes one quick-tunnel binary: how to launch it against a
// local base URL and which regex extracts the public URL from its output.
type tunnelTool struct {
	bin  string
	args func(localBase string) []string
	re   *regexp.Regexp
}

var tunnelTools = map[string]tunnelTool{
	"cloudflared": {
		bin:  "cloudflared",
		args: func(localBase string) []string { return []string{"tunnel", "--url", localBase} },
		re:   trycloudflareRe,
	},
	"ngrok": {
		bin:  "ngrok",
		args: func(localBase string) []string { return []string{"http", localBase, "--log=stdout"} },
		re:   ngrokRe,
	},
}

// pickTunnel resolves the --tunnel flag to a concrete tool. "auto" prefers
// cloudflared (no account needed for a quick tunnel) over ngrok.
func pickTunnel(choice string) (string, tunnelTool, error) {
	switch choice {
	case "auto":
		for _, name := range []string{"cloudflared", "ngrok"} {
			tool := tunnelTools[name]
			if _, err := mcpLookPath(tool.bin); err == nil {
				return name, tool, nil
			}
		}
		return "", tunnelTool{}, fmt.Errorf("neither cloudflared nor ngrok is on PATH (brew install cloudflared, or ngrok)")
	case "cloudflared", "ngrok":
		tool := tunnelTools[choice]
		if _, err := mcpLookPath(tool.bin); err != nil {
			return "", tunnelTool{}, fmt.Errorf("%s is not on PATH", choice)
		}
		return choice, tool, nil
	default:
		return "", tunnelTool{}, fmt.Errorf("unknown --tunnel value %q (want auto, cloudflared, ngrok, or none)", choice)
	}
}

// scanForURL forwards tunnel output to stderr and reports the first line
// matching re on found.
func scanForURL(r io.Reader, re *regexp.Regexp, found chan<- string) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Text()
		fmt.Fprintln(os.Stderr, "  "+line)
		if m := re.FindString(line); m != "" {
			select {
			case found <- m:
			default:
			}
		}
	}
}

func waitTunnelURL(found <-chan string, timeout time.Duration) (string, bool) {
	select {
	case u := <-found:
		return u, true
	case <-time.After(timeout):
		return "", false
	}
}

// serveBanner renders the paste-ready connection block for a web chat UI's
// custom-connector dialog.
func serveBanner(localURL, publicURL, token, tunnelName string, generated bool) string {
	var b strings.Builder
	b.WriteString("\nwp-ops MCP server is up (Streamable HTTP, bearer-token auth).\n\n")
	fmt.Fprintf(&b, "  Local URL:  %s\n", localURL)
	if publicURL != "" {
		fmt.Fprintf(&b, "  Public URL: %s/mcp   (via %s quick tunnel — dies with this process)\n", publicURL, tunnelName)
	}
	fmt.Fprintf(&b, "  Token:      %s", token)
	if generated {
		b.WriteString("   (generated for this run)")
	}
	b.WriteString("\n\n")
	b.WriteString("Paste into your chat client's \"add custom connector / MCP server\" dialog\n")
	b.WriteString("(claude.ai and Le Chat: Settings/Connectors; ChatGPT web needs a secure tunnel):\n\n")
	if publicURL != "" {
		fmt.Fprintf(&b, "  URL:     %s/mcp\n  Header:  Authorization: Bearer %s\n\n", publicURL, token)
	} else {
		b.WriteString("  No tunnel tool was available, and web clients cannot reach a loopback\n")
		b.WriteString("  address — install cloudflared or ngrok, or put a TLS reverse proxy in\n")
		b.WriteString("  front of the local URL. Local CLI/desktop clients don't need any of this:\n")
		b.WriteString("  register stdio instead with `wp-ops mcp-register --apply`.\n\n")
		fmt.Fprintf(&b, "  Local:   %s\n  Header:  Authorization: Bearer %s\n\n", localURL, token)
	}
	b.WriteString("Press Ctrl+C to stop.\n")
	return b.String()
}
