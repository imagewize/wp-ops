// mcp-register: detect + print, or detect + apply. Checks whether the MCP
// client configs wp-ops knows how to register with (Claude Code, Mistral Vibe,
// OpenAI Codex CLI) already have a wp-ops stdio entry, and for each one that's
// missing it, prints the exact block to add — using the real, resolved path
// to mcp-server/run.sh (via repoRoot(), the same dev-checkout-or-extracted-
// assets resolution every other command already uses).
//
// Default is read-only: it never writes to a config file it doesn't own.
// Claude's ~/.claude.json in particular can carry a lot of unrelated state
// (per-project settings, etc.) that a naive rewrite could clobber; printing
// the snippet and letting the user paste it is the safe default. With
// --apply it instead delegates the write to each client's own CLI
// (`claude mcp add` / `vibe mcp add` / `codex mcp add`), which owns its config
// format and merge rules — wp-ops never parses-and-rewrites the file itself.
// Clients whose CLI is not on PATH still get the printed snippet.
package cmd

import (
	"encoding/json"
	"fmt"
	"os"
	osexec "os/exec"
	"path/filepath"
	"strings"

	"github.com/BurntSushi/toml"
	"github.com/spf13/cobra"
)

var mcpRegisterApply bool

var mcpRegisterCmd = &cobra.Command{
	Use:   "mcp-register",
	Short: "Show MCP registration snippets for Claude Code, Mistral Vibe, and Codex CLI",
	Long: `mcp-register checks whether ~/.claude.json, ~/.vibe/config.toml, and
~/.codex/config.toml already have a wp-ops MCP entry, and for each one
missing it, prints the exact stdio block to add — using the real, resolved
path to mcp-server/run.sh.

Read-only by default: never writes to a config file it doesn't own. With
--apply, registers through each client's own CLI (claude/vibe/codex
"mcp add") when that CLI is installed, and prints the snippet only as a
fallback for clients without one.`,
	RunE: func(cc *cobra.Command, args []string) error {
		os.Exit(runMCPRegister())
		return nil
	},
}

func init() {
	mcpRegisterCmd.Flags().BoolVar(&mcpRegisterApply, "apply", false,
		"register via each client's own CLI (claude/vibe/codex mcp add) instead of only printing snippets")
	rootCmd.AddCommand(mcpRegisterCmd)
}

// mcpLookPath and runVendorCmd are package vars so tests can stub them;
// mcpserve.go reuses mcpLookPath for tunnel-tool detection.
var mcpLookPath = osexec.LookPath

var runVendorCmd = func(dir, bin string, args []string) (string, error) {
	cmd := osexec.Command(bin, args...)
	// Run from the home directory so a client that defaults to project-scope
	// registration (vibe/codex read ./.codex|/.vibe config in the cwd) writes
	// its user-level file instead of committing a machine-local path into a
	// repo the cwd might be sitting in.
	cmd.Dir = dir
	out, err := cmd.CombinedOutput()
	return string(out), err
}

// vendorAdd describes how to register wp-ops with one MCP client through that
// client's own CLI. The server name matches what the check functions look
// for ("wp-ops" for Claude, "wp_ops" for Vibe/Codex), so a re-check after
// applying confirms the entry landed.
type vendorAdd struct {
	bin  string
	args func(runSh string) []string
}

var vendorAdds = map[string]vendorAdd{
	"claude": {
		bin: "claude",
		args: func(runSh string) []string {
			return []string{"mcp", "add", "--transport", "stdio", "--scope", "user", "wp-ops", "--", runSh}
		},
	},
	"vibe": {
		bin: "vibe",
		args: func(runSh string) []string {
			return []string{"mcp", "add", "wp_ops", "--transport", "stdio", "--command", runSh}
		},
	},
	"codex": {
		bin: "codex",
		args: func(runSh string) []string {
			return []string{"mcp", "add", "wp_ops", "--", runSh}
		},
	},
}

// configChecks re-reads a client config to verify an applied registration.
var configChecks = map[string]func(path, runSh string) regReport{
	"claude": checkClaudeConfig,
	"vibe":   checkVibeConfig,
	"codex":  checkCodexConfig,
}

type regStatus int

const (
	regNotFound regStatus = iota
	regAlreadyRegistered
	regNeedsRegistration
	regParseError
)

type regReport struct {
	client   string
	key      string // "claude" | "vibe" | "codex" — indexes vendorAdds/configChecks
	path     string
	status   regStatus
	snippet  string // set for regNeedsRegistration and regNotFound
	parseErr error  // set for regParseError
}

func runMCPRegister() int {
	root, err := repoRoot()
	if err != nil {
		fmt.Fprintf(os.Stderr, "mcp-register: %v\n", err)
		return 1
	}
	runSh := filepath.Join(root, "mcp-server", "run.sh")
	if info, statErr := os.Stat(runSh); statErr != nil || info.IsDir() {
		fmt.Fprintf(os.Stderr, "mcp-register: expected %s to exist — is your wp-ops checkout/extraction intact?\n", runSh)
		return 1
	}

	home, err := os.UserHomeDir()
	if err != nil {
		fmt.Fprintf(os.Stderr, "mcp-register: %v\n", err)
		return 1
	}

	reports := []regReport{
		checkClaudeConfig(filepath.Join(home, ".claude.json"), runSh),
		checkVibeConfig(filepath.Join(home, ".vibe", "config.toml"), runSh),
		checkCodexConfig(filepath.Join(home, ".codex", "config.toml"), runSh),
	}
	for i, r := range reports {
		if i > 0 {
			fmt.Println()
		}
		if mcpRegisterApply {
			printApplied(r, runSh, home)
		} else {
			printReport(r)
		}
	}
	return 0
}

// printApplied handles one client under --apply: register through the
// client's own CLI when installed, verify by re-reading the config, and fall
// back to the printed snippet whenever no safe automatic path exists.
func printApplied(r regReport, runSh, home string) {
	fmt.Printf("%s (%s):\n", r.client, r.path)
	msg, attempted, err := applyOne(r, runSh, home)
	if err != nil {
		fmt.Printf("  %v\n  Falling back to the manual snippet:\n\n%s\n", err, indent(r.snippet))
		return
	}
	if !attempted {
		printReportBody(r)
		return
	}
	fmt.Printf("  %s\n", msg)
	if check, ok := configChecks[r.key]; ok {
		if again := check(r.path, runSh); again.status == regAlreadyRegistered {
			fmt.Println("  Verified: the wp-ops entry is now present. Restart the client to load it.")
		} else {
			fmt.Printf("  Warning: re-check of %s did not find the entry — confirm by hand.\n", r.path)
		}
	}
}

// applyOne tries to register wp-ops with one client through that client's own
// CLI. attempted=false with err=nil means there is no automatic path (client
// CLI not installed, already registered, or an unparseable config) and the
// caller should print the snippet instead.
func applyOne(r regReport, runSh, home string) (msg string, attempted bool, err error) {
	switch r.status {
	case regAlreadyRegistered:
		return "already registered — nothing to do", false, nil
	case regParseError:
		return fmt.Sprintf("config exists but couldn't be parsed (%v) — leaving it untouched", r.parseErr), false, nil
	}
	v, ok := vendorAdds[r.key]
	if !ok {
		return "", false, nil
	}
	if _, lookErr := mcpLookPath(v.bin); lookErr != nil {
		return "", false, nil
	}
	args := v.args(runSh)
	out, runErr := runVendorCmd(home, v.bin, args)
	if runErr != nil {
		detail := strings.TrimSpace(out)
		if detail != "" {
			detail = "\n" + detail
		}
		return "", true, fmt.Errorf("`%s %s` failed: %w%s", v.bin, strings.Join(args, " "), runErr, detail)
	}
	return fmt.Sprintf("registered via `%s %s`", v.bin, strings.Join(args, " ")), true, nil
}

func printReport(r regReport) {
	fmt.Printf("%s (%s):\n", r.client, r.path)
	printReportBody(r)
}

func printReportBody(r regReport) {
	switch r.status {
	case regNotFound:
		fmt.Println("  not found — this client doesn't appear to be set up on this machine yet.")
		fmt.Println("  To register wp-ops once it is, create that file with:")
		fmt.Println()
		fmt.Println(indent(r.snippet))
	case regAlreadyRegistered:
		fmt.Println("  already registered.")
	case regNeedsRegistration:
		fmt.Println("  no wp-ops entry found. Add this block:")
		fmt.Println()
		fmt.Println(indent(r.snippet))
	case regParseError:
		fmt.Printf("  found but couldn't parse (%v) — check it by hand; see mcp-server/README.md for the manual snippet.\n", r.parseErr)
	}
}

func indent(s string) string {
	out := "  "
	for _, r := range s {
		out += string(r)
		if r == '\n' {
			out += "  "
		}
	}
	return out
}

// --- Claude Code (~/.claude.json, JSON) ---

type claudeConfig struct {
	McpServers map[string]any `json:"mcpServers"`
}

func checkClaudeConfig(path, runSh string) regReport {
	r := regReport{client: "Claude Code", key: "claude", path: path}

	snippet := fmt.Sprintf(`{
  "mcpServers": {
    "wp-ops": {
      "command": %q,
      "args": []
    }
  }
}`, runSh)

	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		r.status = regNotFound
		r.snippet = snippet
		return r
	}
	if err != nil {
		r.status = regParseError
		r.parseErr = err
		return r
	}

	var cfg claudeConfig
	if err := json.Unmarshal(data, &cfg); err != nil {
		r.status = regParseError
		r.parseErr = err
		return r
	}
	if _, ok := cfg.McpServers["wp-ops"]; ok {
		r.status = regAlreadyRegistered
		return r
	}
	r.status = regNeedsRegistration
	// Only the entry to merge in, not the whole file — ~/.claude.json
	// already exists and almost certainly has other settings alongside it.
	r.snippet = fmt.Sprintf(`"wp-ops": {
  "command": %q,
  "args": []
}`, runSh)
	return r
}

// --- Mistral Vibe (~/.vibe/config.toml, [[mcp_servers]] array of tables) ---

type vibeConfig struct {
	McpServers []struct {
		Name string `toml:"name"`
	} `toml:"mcp_servers"`
}

func checkVibeConfig(path, runSh string) regReport {
	r := regReport{client: "Mistral Vibe", key: "vibe", path: path}

	snippet := fmt.Sprintf(`[[mcp_servers]]
name = "wp_ops"
transport = "stdio"
command = %q
args = []`, runSh)

	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		r.status = regNotFound
		r.snippet = snippet
		return r
	}
	if err != nil {
		r.status = regParseError
		r.parseErr = err
		return r
	}

	var cfg vibeConfig
	if err := toml.Unmarshal(data, &cfg); err != nil {
		r.status = regParseError
		r.parseErr = err
		return r
	}
	for _, s := range cfg.McpServers {
		if s.Name == "wp_ops" {
			r.status = regAlreadyRegistered
			return r
		}
	}
	r.status = regNeedsRegistration
	r.snippet = snippet
	return r
}

// --- OpenAI Codex CLI (~/.codex/config.toml, [mcp_servers.<name>] keyed table) ---

type codexConfig struct {
	McpServers map[string]any `toml:"mcp_servers"`
}

func checkCodexConfig(path, runSh string) regReport {
	r := regReport{client: "OpenAI Codex CLI", key: "codex", path: path}

	snippet := fmt.Sprintf(`[mcp_servers.wp_ops]
command = %q
args = []`, runSh)

	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		r.status = regNotFound
		r.snippet = snippet
		return r
	}
	if err != nil {
		r.status = regParseError
		r.parseErr = err
		return r
	}

	var cfg codexConfig
	if err := toml.Unmarshal(data, &cfg); err != nil {
		r.status = regParseError
		r.parseErr = err
		return r
	}
	if _, ok := cfg.McpServers["wp_ops"]; ok {
		r.status = regAlreadyRegistered
		return r
	}
	r.status = regNeedsRegistration
	r.snippet = snippet
	return r
}
