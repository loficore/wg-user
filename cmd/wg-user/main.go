// Command wg-user runs the userspace WireGuard tunnel, either over the
// kernel's UDP sockets ([Transport] Mode = off) or through a wstunnel
// WebSocket (Mode = wstunnel), and keeps the run/state file the shell CLI and
// WebUI read.
//
// Subcommands:
//
//	wg-user [run] [-c FILE] [-v]
//	wg-user configtest [-c FILE]
//	wg-user version
package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/loficore/wg-user/internal/config"
	"github.com/loficore/wg-user/internal/device"
	"github.com/loficore/wg-user/internal/state"
	"github.com/loficore/wg-user/internal/wgbind"
	"github.com/loficore/wg-user/internal/wstunnel"
	"golang.zx2c4.com/wireguard/conn"
	wgdevice "golang.zx2c4.com/wireguard/device"
)

// version is the build version, overridden at link time with
// -ldflags "-X main.version=$(VERSION)".
var version = "dev"

// heartbeatEvery is how often the daemon rewrites run/state when nothing
// changed. The rewrite exists only to advance the heartbeat, which is how shell
// and WebUI readers tell a quiet daemon from a frozen one. It is a var, not a
// const, so tests can shorten it.
var heartbeatEvery = 10 * time.Second

// transportClosed is the wstunnel client's terminal state, after Close. It is a
// literal like "off": cmd does not import the client's private state names.
const transportClosed = "closed"

// Exit codes. A config or usage problem is distinct from a runtime failure so
// the shell CLI can tell "your file is wrong" from "the tunnel died".
const (
	exitOK    = 0
	exitError = 1
	exitUsage = 2
)

const usage = `usage:
  wg-user [run] [-c FILE] [-v]
  wg-user configtest [-c FILE]
  wg-user version
`

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	code := realMain(ctx, os.Args[1:], os.Stdout, os.Stderr)
	stop()
	os.Exit(code)
}

// realMain dispatches one wg-user invocation and returns its exit code. All
// human output goes to stdout or stderr so tests can capture it.
func realMain(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	// No argument, or a leading flag, means the default subcommand: run.
	subcommand := "run"
	rest := args
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		subcommand = args[0]
		rest = args[1:]
	}

	switch subcommand {
	case "run":
		return run(ctx, rest, stderr)
	case "configtest":
		return configtest(rest, stdout, stderr)
	case "version":
		fmt.Fprintf(stdout, "wg-user %s\n", version)
		return exitOK
	default:
		fmt.Fprintf(stderr, "wg-user: unknown subcommand %q\n%s", subcommand, usage)
		return exitUsage
	}
}

// options are the flags the subcommands accept. run adds -v.
type options struct {
	configPath string
	verbose    bool
}

// parseOptions parses the flags of subcommand name. verbose is accepted only
// when withVerbose is true. A parse failure or a stray positional argument is
// a usage error; the caller returns exitUsage.
func parseOptions(name string, args []string, withVerbose bool, stderr io.Writer) (options, bool) {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	// The flag package's own messages lack the wg-user prefix, so they are
	// suppressed and re-printed below in the same shape as every other error.
	fs.SetOutput(io.Discard)

	opts := options{configPath: defaultConfigPath()}
	fs.StringVar(&opts.configPath, "c", opts.configPath, "path to the configuration file")
	if withVerbose {
		fs.BoolVar(&opts.verbose, "v", false, "enable verbose wireguard-go logging")
	}

	if err := fs.Parse(args); err != nil {
		fmt.Fprintf(stderr, "wg-user: %v\n%s", err, usage)
		return options{}, false
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(stderr, "wg-user: unexpected argument %q\n%s", fs.Arg(0), usage)
		return options{}, false
	}
	return opts, true
}

// defaultConfigPath is <exe>/../etc/wireproxy.conf, relative to the installed
// binary.
func defaultConfigPath() string {
	exe, err := os.Executable()
	if err != nil {
		return filepath.Join("etc", "wireproxy.conf")
	}
	return filepath.Join(filepath.Dir(exe), "..", "etc", "wireproxy.conf")
}

// configtest loads the configuration and reports whether it is valid without
// touching the network or the state file.
func configtest(args []string, stdout, stderr io.Writer) int {
	opts, ok := parseOptions("configtest", args, false, stderr)
	if !ok {
		return exitUsage
	}

	if _, err := config.Load(opts.configPath); err != nil {
		// config.Load prefixes its errors with "config <path>:".
		fmt.Fprintf(stderr, "wg-user: %v\n", err)
		return exitUsage
	}

	fmt.Fprintln(stdout, "Config OK")
	return exitOK
}

// run brings the device up, serves cfg.WireProxy.Routines and blocks until ctx
// is cancelled or the transport fails permanently.
func run(ctx context.Context, args []string, stderr io.Writer) int {
	opts, ok := parseOptions("run", args, true, stderr)
	if !ok {
		return exitUsage
	}

	// wireproxy logs every DNS lookup on the standard logger; see
	// chatterFilter. Install the filter before a routine can resolve anything.
	log.SetOutput(&chatterFilter{w: stderr, verbose: opts.verbose})

	// Android freezes a per-app cgroup (/uid_<uid>/pid_<pid>) when the app is
	// backgrounded, and every process started from that app inherits it — the
	// WebUI runs inside the KernelSU app, so "restart" from there used to hand
	// the daemon a cgroup the framework could freeze. It then stayed alive,
	// kept its pid file and its last state, and did nothing: the transport
	// looked stuck in "connecting" and no restart helped. Leave the cgroup
	// before anything else, because a frozen process cannot run this code
	// later.
	if esc, err := device.EscapeAppCgroup(); err != nil {
		fmt.Fprintf(stderr, "wg-user: warning: %v; the daemon may be frozen while the app that started it is backgrounded\n", err)
	} else if esc.Moved {
		fmt.Fprintf(stderr, "wg-user: left Android app cgroup %s so the framework cannot freeze the daemon\n", esc.From)
	}

	cfg, err := config.Load(opts.configPath)
	if err != nil {
		fmt.Fprintf(stderr, "wg-user: %v\n", err)
		return exitUsage
	}

	// wireguard-go picks its level by which callbacks exist, so newLogger wires
	// both and gates verbose output inside Verbosef. Both write to the stderr
	// this process was given: wireguard-go's own NewLogger writes to the
	// process's real stdout and decorates lines with ERROR/DEBUG and a
	// timestamp, which would bypass the wg-user: prefix rule.
	logger := newLogger(stderr, opts.verbose)

	// Pick the transport before the device comes up: wireguard-go takes the
	// conn.Bind at construction time. off mode is the kernel's UDP bind and
	// never changes; wstunnel mode is one Client whose State drives the state
	// file.
	transport := cfg.Transport.Mode
	detail := "udp"
	// off mode has no transport to connect: its state is "off", not one of the
	// wstunnel client states, so status never claims a disabled transport is up.
	transportState := "off"
	var client *wstunnel.Client
	var bind conn.Bind

	if transport == config.ModeWstunnel {
		// config.Load guarantees exactly one [Peer] with a non-nil Endpoint.
		client = wstunnel.New(wstunnel.Config{
			URL:       cfg.Transport.URL,
			Path:      cfg.Transport.Path,
			Target:    *cfg.WireProxy.Device.Peers[0].Endpoint,
			Username:  cfg.Transport.Username,
			Password:  cfg.Transport.Password,
			Insecure:  cfg.Transport.Insecure,
			Keepalive: cfg.Transport.Keepalive,
		})
		bind = wgbind.New(client)
		detail = cfg.Transport.URL
		transportState = client.State()
	} else {
		bind = conn.NewDefaultBind()
	}

	vt, err := device.Create(cfg.WireProxy, bind, logger)
	if err != nil {
		if client != nil {
			client.Close()
		}
		fmt.Fprintf(stderr, "wg-user: %v\n", err)
		return exitError
	}

	for _, routine := range cfg.WireProxy.Routines {
		go routine.SpawnRoutine(vt)
	}

	// The supervisor's context is detached from ctx. Run's watchdog closes the
	// client the moment its context ends, so inheriting the signal's
	// cancellation would close the transport concurrently with — not after —
	// vt.Dev.Close(). Only stopClient, called once the device is down, may end
	// Run.
	clientCtx, stopClient := context.WithCancel(context.WithoutCancel(ctx))
	defer stopClient()

	var (
		runErrCh    chan error
		runReturned bool
	)
	if client != nil {
		runErrCh = make(chan error, 1)
		go func() { runErrCh <- client.Run(clientCtx) }()
		// Run may already have published a connection; report that instead of
		// the state the Client was constructed with.
		transportState = client.State()
	}

	// snapshot reads the transport's current state and last error. In off mode
	// there is no transport to ask, so both keep their startup values.
	snapshot := func() state.State {
		s := state.State{
			Transport:       transport,
			TransportState:  transportState,
			TransportDetail: detail,
		}
		if client != nil {
			s.TransportState = client.State()
			s.TransportError = client.LastError()
			// Close does not clear LastError, so a deliberate shutdown would
			// otherwise publish the error that preceded it as a live failure.
			if s.TransportState == transportClosed {
				s.TransportError = ""
			}
		}
		return s
	}

	// The daemon can be started before the shell has created run/.
	statePath := statePathFor(cfg.Path)
	initial := snapshot()
	initial.Updated = time.Now()
	initial.Heartbeat = initial.Updated
	if err := os.MkdirAll(filepath.Dir(statePath), 0o755); err != nil {
		fmt.Fprintf(stderr, "wg-user: state: %v\n", err)
	} else if err := writeState(statePath, initial); err != nil {
		fmt.Fprintf(stderr, "wg-user: %v\n", err)
	}

	// The state file carries the transport state, the transport's last error
	// and a heartbeat. due decides every rewrite: a real change is written on
	// the next tick, and an unchanged snapshot is rewritten only once per
	// heartbeatEvery, so the daemon does not busy-write but a frozen one still
	// goes stale. The poller runs in both transport modes: off mode has no
	// transport, but its heartbeat still has to show the daemon is alive.
	stopPoll := make(chan struct{})
	pollDone := make(chan struct{})
	go func() {
		defer close(pollDone)

		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()

		prev := initial
		lastWrite := initial.Heartbeat
		for {
			select {
			case <-ctx.Done():
				return
			case <-stopPoll:
				return
			case now := <-ticker.C:
				cur := snapshot()
				if !due(prev, cur, lastWrite, now) {
					continue
				}
				cur.Heartbeat = now
				if sameContent(prev, cur) {
					// A heartbeat-only rewrite keeps updated at the last
					// content change, which is what its readers mean by it.
					cur.Updated = prev.Updated
				} else {
					cur.Updated = now
				}
				if err := writeState(statePath, cur); err != nil {
					fmt.Fprintf(stderr, "wg-user: %v\n", err)
					continue
				}
				prev = cur
				lastWrite = now
			}
		}
	}()

	var runErr error
	if client != nil {
		select {
		case <-ctx.Done():
		case runErr = <-runErrCh:
			runReturned = true
			// A permanent failure (for example a TLS certificate error) must
			// not look like a clean signal exit.
			if runErr != nil {
				fmt.Fprintf(stderr, "wg-user: %v\n", runErr)
			}
		}
	} else {
		<-ctx.Done()
	}

	// Shutdown order is load-bearing: Dev.Close ends wireguard-go's receive
	// routines and the bind's generation before the transport they read from
	// goes away. Only after Dev.Close returns does stopClient end Run, whose
	// watchdog closes the client.
	//
	// TODO: a permanent dial error (for example failed TLS certificate
	// verification) is the one path cmd cannot order this way: Run closes the
	// client itself before returning the error, so the transport goes first.
	// That is acceptable because the process is already exiting — the receive
	// routine merely stops early and nothing consumes it afterwards.
	vt.Dev.Close()

	if client != nil {
		stopClient()
		client.Close()
		if !runReturned {
			// Both cancellation and Close end Run; wait for it so the state
			// poller and the file removal below cannot race it.
			if err := <-runErrCh; err != nil && runErr == nil {
				fmt.Fprintf(stderr, "wg-user: %v\n", err)
				runErr = err
			}
		}
	}

	close(stopPoll)
	<-pollDone

	if err := os.Remove(statePath); err != nil && !errors.Is(err, fs.ErrNotExist) {
		fmt.Fprintf(stderr, "wg-user: %v\n", err)
	}

	if runErr != nil {
		return exitError
	}
	return exitOK
}

// statePathFor returns <config dir>/../run/state, the file the shell CLI and
// WebUI read. The path is cleaned so the parent hop does not leak into it.
func statePathFor(configPath string) string {
	return filepath.Clean(filepath.Join(filepath.Dir(configPath), "..", "run", "state"))
}

// writeState replaces the state file with one snapshot of the daemon, filling
// in the pid this process runs under. Every write — startup and heartbeat —
// goes through here.
func writeState(path string, s state.State) error {
	s.PID = os.Getpid()
	return state.Write(path, s)
}

// sameContent reports whether two snapshots have the same content: the fields
// whose change counts as a real state change, as opposed to a heartbeat-only
// rewrite.
func sameContent(a, b state.State) bool {
	return a.Transport == b.Transport &&
		a.TransportState == b.TransportState &&
		a.TransportDetail == b.TransportDetail &&
		a.TransportError == b.TransportError
}

// due is the single decision point for rewriting the state file: a content
// change is written at once, and an unchanged snapshot only once per
// heartbeatEvery so the heartbeat keeps advancing.
func due(prev, cur state.State, lastWrite, now time.Time) bool {
	return !sameContent(prev, cur) || now.Sub(lastWrite) >= heartbeatEvery
}

// chatterFilter wraps the standard logger's output. The only standard-library
// logger user in the daemon is wireproxy: every DNS lookup goes through
// VirtualTun.Resolve, which logs "Resolving address for %s" on the standard
// logger (wireproxy@v1.1.3/routine.go:124), burying real errors under one line
// per lookup. Non-verbose mode drops exactly those lines; everything else — a
// failed dial, a fatal error — still reaches the writer.
//
// It is installed with log.SetOutput, which is safe: wireproxy never calls
// log.Set*, so nothing overwrites it, and the daemon's own wg-user: lines use
// wgdevice.Logger straight to stderr, so they never pass through this filter.
type chatterFilter struct {
	w       io.Writer
	verbose bool
}

// Write drops wireproxy's DNS chatter unless verbose. It reports the full
// length even when it discards p: the standard logger treats any short write as
// an error and prints that error for every dropped line.
func (f *chatterFilter) Write(p []byte) (int, error) {
	if !f.verbose && bytes.Contains(p, []byte("Resolving address for ")) {
		return len(p), nil
	}
	return f.w.Write(p)
}

// newLogger builds wireguard-go's logger on w, which must be safe for
// concurrent use because the device logs from several goroutines.
//
// Both callbacks are always non-nil: wireguard-go selects its log level by
// which callbacks exist, so a nil Verbosef would be the only way to disable
// verbose lines and would also make -v impossible to honour dynamically. The
// level gate therefore lives inside Verbosef.
func newLogger(w io.Writer, verbose bool) *wgdevice.Logger {
	return &wgdevice.Logger{
		Verbosef: func(format string, args ...any) {
			if !verbose {
				return
			}
			fmt.Fprintf(w, "wg-user: "+format+"\n", args...)
		},
		Errorf: func(format string, args ...any) {
			fmt.Fprintf(w, "wg-user: "+format+"\n", args...)
		},
	}
}
