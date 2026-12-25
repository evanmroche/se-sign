// Command agent-sign is the Agent Sign relay daemon and its small CLI.
//
//	agent-sign serve [-config /etc/agent-sign/config.json] [-state /var/lib/agent-sign] [-run /run/agent-sign] [-agent-mode 0660]
//	agent-sign pair [-run /run/agent-sign]
//	agent-sign unpair [-run /run/agent-sign] [device]
//	agent-sign devices [-run /run/agent-sign]
//	agent-sign status [-run /run/agent-sign]
//	agent-sign health [-run /run/agent-sign]
//	agent-sign cert -key <name> -in <key.pub> -out <key-cert.pub> [-sock $SSH_AUTH_SOCK]
//	agent-sign version
//
// The defaults above are for Linux. On macOS they are ~/.config/agent-sign/config.json,
// ~/.local/state/agent-sign, ~/.local/state/agent-sign/run, and 0600 (defaults_darwin.go).
package main

import (
	"bufio"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"text/tabwriter"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/certcmd"
	"github.com/evanmroche/agent-sign/relay/internal/server"
)

// The release and the full commit, set at build time with
// -ldflags "-X main.version=<release> -X main.commit=<40 hex>".
var version, commit = "dev", "dev"

// fullVersion is the version as the devices write theirs.
func fullVersion() string { return version + "+" + commit }

func usage() {
	fmt.Fprintln(os.Stderr, "usage: agent-sign serve|pair|unpair|devices|status|health|cert|version [flags]")
	os.Exit(2)
}

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	cmd, args := os.Args[1], os.Args[2:]
	defCfg, defState, defRun := defaultPaths()
	switch cmd {
	case "serve":
		fl := flag.NewFlagSet("serve", flag.ExitOnError)
		cfg := fl.String("config", defCfg, "config file")
		state := fl.String("state", defState, "state directory")
		run := fl.String("run", defRun, "runtime directory for the sockets")
		mode := fl.String("agent-mode", fmt.Sprintf("%#o", defaultAgentMode), "mode of the agent socket (0600 or 0660)")
		update := fl.String("update-state", defaultUpdateState, "file with the state of the updater (empty: the desk installs this relay)")
		fl.Parse(args)
		agentMode, err := parseAgentMode(*mode)
		if err != nil {
			fmt.Fprintln(os.Stderr, "agent-sign:", err)
			os.Exit(2)
		}
		if err := serve(*cfg, *state, *run, *update, agentMode); err != nil {
			fmt.Fprintln(os.Stderr, "agent-sign:", err)
			os.Exit(1)
		}
	case "pair", "unpair", "devices", "status", "health":
		fl := flag.NewFlagSet(cmd, flag.ExitOnError)
		run := fl.String("run", defRun, "runtime directory for the sockets")
		fl.Parse(args)
		line, err := controlLine(cmd, fl.Args())
		if err != nil {
			fmt.Fprintln(os.Stderr, "agent-sign:", err)
			os.Exit(2)
		}
		if err := control(filepath.Join(*run, "control.sock"), line); err != nil {
			if errors.Is(err, errUnhealthy) {
				os.Exit(1) // the problems are printed
			}
			fmt.Fprintln(os.Stderr, "agent-sign:", err)
			os.Exit(1)
		}
	case "cert":
		os.Exit(certcmd.Run(args, os.Stderr))
	case "version":
		fmt.Println("agent-sign", fullVersion())
	default:
		usage()
	}
}

// parseAgentMode accepts only 0600 (owner only) and 0660 (owner and group).
// Any other mode would open the socket wider than the design allows.
func parseAgentMode(s string) (os.FileMode, error) {
	switch s {
	case "0600", "600":
		return 0o600, nil
	case "0660", "660":
		return 0o660, nil
	}
	return 0, fmt.Errorf("-agent-mode must be 0600 or 0660, not %q", s)
}

func serve(cfgPath, stateDir, runDir, updateState string, agentMode os.FileMode) error {
	logger := log.New(os.Stderr, "", 0)
	// Every file and socket the daemon makes starts private. The agent socket
	// is opened to its group below.
	syscall.Umask(0o077)
	// Before anything can fail: launchd starts a relay that fails again and again.
	if err := trimLog(defaultLog(), os.Stderr); err != nil {
		logger.Printf("cannot cut the log file: %v", err)
	}

	cfg, err := server.LoadConfig(cfgPath)
	if err != nil {
		return err
	}
	// systemd makes these on Linux. A LaunchAgent does not, so make them here.
	// MkdirAll leaves an existing directory and its mode as they are.
	for _, d := range []string{stateDir, runDir} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return err
		}
		if err := checkOwner(d, os.Geteuid()); err != nil {
			return err
		}
	}
	// Two daemons on one state would overwrite each other's devices. A second one on the
	// same runtime directory would take the sockets away. Two names, because -state and
	// -run can be one directory.
	for _, p := range []string{filepath.Join(stateDir, "state.lock"), filepath.Join(runDir, "run.lock")} {
		f, err := lockFile(p)
		if err != nil {
			return err
		}
		defer f.Close()
	}
	// control.sock has the longer name.
	if err := checkSockPath(filepath.Join(runDir, "control.sock")); err != nil {
		return err
	}
	// The port comes before the sockets: when it is taken, nothing has changed.
	httpL, err := net.Listen("tcp", cfg.Listen)
	if err != nil {
		return err
	}
	defer httpL.Close()
	s, err := server.New(cfg, stateDir, logger)
	if err != nil {
		return err
	}
	s.Version, s.Commit = version, commit
	s.UpdateState, s.UpdateRequest = updateState, filepath.Join(runDir, "update-request")
	if cfg.APNs != nil {
		s.Push, s.PushProblem = newPusher(*cfg.APNs, logger)
	} else {
		logger.Printf("apns: off, no apns block in the config")
	}

	agentL, err := listenUnix(filepath.Join(runDir, "agent.sock"), agentMode)
	if err != nil {
		return err
	}
	ctlL, err := listenUnix(filepath.Join(runDir, "control.sock"), 0o600)
	if err != nil {
		return err
	}
	hs := &http.Server{
		Handler:           s.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       120 * time.Second,
		MaxHeaderBytes:    16 << 10,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	go s.RunSweeper(ctx)
	errc := make(chan error, 3)
	go func() { errc <- s.ServeAgent(agentL) }()
	go func() { errc <- s.ServeControl(ctlL) }()
	go func() { errc <- hs.Serve(s.LimitListener(httpL)) }()
	logger.Printf("agent-sign %s: relay %s rk=%s, agent %s, http %s", fullVersion(), cfg.Name, s.RK(), agentL.Addr(), httpL.Addr())

	select {
	case <-ctx.Done():
		err = nil
	case err = <-errc:
	}
	// The whole stop stays under 5 seconds, because launchd then kills the process.
	agentL.Close()
	pctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	s.Shutdown(pctx)
	ctlL.Close()
	sctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	hs.Shutdown(sctx)
	return err
}

// newPusher loads the push keys. The main key serves both environments, unless there is a sandbox
// key for development. One bad key does not stop the push with the other. The text says what is
// wrong, for agent-sign health.
func newPusher(c server.APNsConfig, logger *log.Logger) (server.Pusher, string) {
	var problems []string
	load := func(file, id, what string) *apns.Client {
		key, err := apns.LoadKey(file)
		if err != nil {
			logger.Printf("apns: %s, cannot load key: %v", what, err)
			problems = append(problems, fmt.Sprintf("push is %s: cannot load the APNs key: %v", what, err))
			return nil
		}
		return apns.New(key, id, c.TeamID, c.Topic)
	}
	var p apns.ByEnv
	if c.Sandbox == nil {
		p.Production = load(c.KeyFile, c.KeyID, "off")
		p.Development = p.Production
	} else {
		p.Production = load(c.KeyFile, c.KeyID, "off for builds from TestFlight and the App Store")
		p.Development = load(c.Sandbox.KeyFile, c.Sandbox.KeyID, "off for builds from Xcode")
	}
	problem := strings.Join(problems, "; ")
	if p.Production == nil && p.Development == nil {
		return nil, problem
	}
	return p, problem
}

// maxSockPath is the longest path of a Unix socket: 103 bytes on macOS, 107 on Linux.
const maxSockPath = len(syscall.RawSockaddrUnix{}.Path) - 1

// checkSockPath names the cause, because the kernel says only "invalid argument".
func checkSockPath(path string) error {
	if len(path) > maxSockPath {
		return fmt.Errorf("the socket path %s is too long: %d bytes, and the limit is %d. Use a shorter -run", path, len(path), maxSockPath)
	}
	return nil
}

// listenUnix replaces any stale socket at path and sets its mode.
func listenUnix(path string, mode os.FileMode) (net.Listener, error) {
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	l, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, mode); err != nil {
		l.Close()
		return nil, err
	}
	return l, nil
}

// controlLine builds the control socket line. Only unpair takes an
// argument: the name of one device.
func controlLine(cmd string, args []string) (string, error) {
	switch {
	case len(args) == 0:
		return cmd, nil
	case cmd == "unpair" && len(args) == 1 && args[0] != "" && !strings.ContainsAny(args[0], "\r\n"):
		return cmd + " " + args[0], nil
	}
	return "", fmt.Errorf("usage: agent-sign %s%s", cmd, map[bool]string{true: " [device]"}[cmd == "unpair"])
}

// errUnhealthy means that agent-sign health printed at least one problem.
var errUnhealthy = errors.New("the relay has a problem")

// control sends one command line to the daemon and prints its answer.
func control(sock, line string) error {
	if err := checkSockPath(sock); err != nil {
		return err
	}
	c, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		return fmt.Errorf("cannot reach the daemon: %w", err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(15 * time.Second))
	if _, err := c.Write([]byte(line + "\n")); err != nil {
		return err
	}
	answer, err := bufio.NewReader(c).ReadBytes('\n')
	if err != nil {
		return err
	}
	var r server.ControlReply
	if err := json.Unmarshal(answer, &r); err != nil {
		return err
	}
	if !r.OK {
		return errors.New(r.Error)
	}
	switch {
	case line == "unpair":
		fmt.Println("Unpaired every device. The agent lists no keys now.")
		return nil
	case strings.HasPrefix(line, "unpair "):
		fmt.Printf("Unpaired %q. Its keys are no longer listed.\n", strings.TrimPrefix(line, "unpair "))
		return nil
	case line == "devices":
		if r.Devices == nil {
			return errors.New("the daemon sent no device list")
		}
		printDevices(os.Stdout, *r.Devices)
		return nil
	case line == "status":
		if r.Pending == nil {
			return errors.New("the daemon sent no status")
		}
		// agent-sign-update and install.sh read the first line. Do not change it.
		fmt.Printf("pending %d\nversion %s\n", *r.Pending, r.Version)
		if r.Update != nil {
			fmt.Println(updateLine(*r.Update))
		}
		return nil
	case line == "health":
		if r.Problems == nil {
			return errors.New("the daemon sent no health report")
		}
		for _, p := range *r.Problems {
			fmt.Println(p)
		}
		if len(*r.Problems) > 0 {
			return errUnhealthy
		}
		fmt.Println("ok")
		return nil
	}
	fmt.Println(r.Link)
	fmt.Println("The link works once, for 10 minutes.")
	// The link has the rk, so the device checks it by itself. It shows it later as "Relay ID".
	fmt.Printf("Relay ID (rk): %s\n", r.RK)
	if q, err := exec.LookPath("qrencode"); err == nil {
		qc := exec.Command(q, "-t", "ansiutf8", r.Link)
		qc.Stdout, qc.Stderr = os.Stdout, os.Stderr
		if err := qc.Run(); err != nil {
			fmt.Fprintln(os.Stderr, "qrencode:", err)
		}
	} else {
		fmt.Println("To show a code that the iPhone can scan, install the package qrencode. Then run this command again.")
	}
	return nil
}

// updateLine says what the updater does.
func updateLine(u server.UpdateInfo) string {
	line := "updates " + u.Mode
	if u.Mode == "on" {
		line += ", " + u.State
	}
	if u.Target != "" {
		line += " " + u.Target
	}
	if u.Error != "" {
		line += ": " + u.Error
	}
	return line
}

// printDevices writes the paired devices as a table.
func printDevices(w io.Writer, ds []server.DeviceInfo) {
	if len(ds) == 0 {
		fmt.Fprintln(w, "No devices are paired.")
		return
	}
	tw := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "DEVICE\tKEYS\tPUSH\tPAIRED\tVERSION\tLAST CALL\tTRANSPORT KEY")
	for _, d := range ds {
		push := "no"
		if d.Push {
			push = "yes"
		}
		seen := "-"
		if d.Seen != 0 {
			seen = minute(d.Seen)
			if d.SeenSaved {
				seen += " or later"
			}
		}
		fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", strconv.Quote(d.Device), strings.Join(d.Keys, ","), push, minute(d.Paired), cmp.Or(d.Version, "-"), seen, d.TransportFP)
	}
	tw.Flush()
	for _, d := range ds {
		if d.PushOK != nil && !*d.PushOK {
			fmt.Fprintf(w, "The last push to %s failed at %s: %s\n", strconv.Quote(d.Device), minute(d.PushAt), d.PushError)
		}
	}
}

// minute writes a Unix time, in UTC.
func minute(t int64) string { return time.Unix(t, 0).UTC().Format("2006-01-02 15:04Z") }
