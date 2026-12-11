package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

type options struct {
	binary           string
	config           string
	localConfig      string
	shell            string
	sudoCommand      string
	probes           []string
	interval         time.Duration
	timeout          time.Duration
	failureThreshold int
}

type connectivity struct {
	online      bool
	failures    int
	initialized bool
}

type managedProcess struct {
	command *exec.Cmd
	done    chan error
}

func main() {
	binary := flag.String("binary", "./orbitx", "path to the OrbitX executable")
	config := flag.String("config", "./orbitx.config.sh", "path to the OrbitX shell configuration")
	localConfig := flag.String("local-config", "./orbitx.local.config.sh", "optional local configuration path")
	shell := flag.String("shell", "sh", "shell used to source configuration")
	sudoCommand := flag.String("sudo-command", "sudo", "sudo executable; empty runs OrbitX directly")
	probes := flag.String("probes", "http://connectivitycheck.gstatic.com/generate_204,http://clients3.google.com/generate_204,http://cp.cloudflare.com/generate_204,google.com:443,cloudflare.com:443,1.1.1.1:80,8.8.8.8:53", "comma-separated HTTP URLs or TCP host:port internet probes")
	interval := flag.Duration("interval", 5*time.Second, "time between internet checks")
	timeout := flag.Duration("timeout", 2*time.Second, "timeout for each internet probe")
	failureThreshold := flag.Int("failure-threshold", 2, "consecutive failed checks before stopping OrbitX")
	flag.Parse()

	args := flag.Args()
	if len(args) == 0 {
		fatal(fmt.Errorf("provide OrbitX arguments after --, for example: -m server"))
	}

	settings := options{
		binary:           *binary,
		config:           *config,
		localConfig:      *localConfig,
		shell:            *shell,
		sudoCommand:      *sudoCommand,
		probes:           strings.Split(*probes, ","),
		interval:         *interval,
		timeout:          *timeout,
		failureThreshold: *failureThreshold,
	}
	if err := settings.validate(); err != nil {
		fatal(err)
	}

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if err := supervise(ctx, settings, args); err != nil {
		fatal(err)
	}
}

func (o options) validate() error {
	if strings.TrimSpace(o.binary) == "" {
		return fmt.Errorf("OrbitX executable path cannot be empty")
	}
	if strings.TrimSpace(o.config) == "" {
		return fmt.Errorf("OrbitX configuration path cannot be empty")
	}
	if strings.TrimSpace(o.shell) == "" {
		return fmt.Errorf("shell executable cannot be empty")
	}
	if o.interval <= 0 {
		return fmt.Errorf("check interval must be greater than zero")
	}
	if o.timeout <= 0 {
		return fmt.Errorf("probe timeout must be greater than zero")
	}
	if o.failureThreshold <= 0 {
		return fmt.Errorf("failure threshold must be greater than zero")
	}
	if len(o.probes) == 0 {
		return fmt.Errorf("at least one internet probe endpoint is required")
	}
	for _, probe := range o.probes {
		probe = strings.TrimSpace(probe)
		if strings.Contains(probe, "://") {
			parsed, err := url.ParseRequestURI(probe)
			if err != nil || parsed.Host == "" || (parsed.Scheme != "http" && parsed.Scheme != "https") {
				return fmt.Errorf("invalid internet probe URL %q; expected an http or https URL", probe)
			}
			continue
		}
		host, port, err := net.SplitHostPort(probe)
		if err != nil || host == "" || port == "" {
			return fmt.Errorf("invalid internet probe %q; expected an http(s) URL or host:port", probe)
		}
	}
	return nil
}

func supervise(ctx context.Context, settings options, args []string) error {
	ticker := time.NewTicker(settings.interval)
	defer ticker.Stop()

	var state connectivity
	var child *managedProcess

	for {
		if ctx.Err() != nil {
			return stopProcess(child)
		}

		available := internetAvailable(settings.probes, settings.timeout)
		if ctx.Err() != nil {
			return stopProcess(child)
		}
		online, changed := state.observe(available, settings.failureThreshold)
		if changed {
			if online {
				fmt.Println("orbitx-monitor: internet connected")
			} else {
				fmt.Println("orbitx-monitor: internet disconnected")
			}
		}

		if online {
			if child != nil {
				select {
				case err := <-child.done:
					reportExit(err)
					child = nil
				default:
				}
			}
			if child == nil {
				started, err := startProcess(applicationCommand(settings, args))
				if err != nil {
					return err
				}
				child = started
				fmt.Printf("orbitx-monitor: started OrbitX (PID %d)\n", child.command.Process.Pid)
			}
		} else if child != nil {
			fmt.Println("orbitx-monitor: stopping OrbitX while internet is disconnected")
			if err := stopProcess(child); err != nil {
				return err
			}
			child = nil
		}

		select {
		case <-ctx.Done():
			return stopProcess(child)
		case err := <-processDone(child):
			reportExit(err)
			child = nil
		case <-ticker.C:
		}
	}
}

func (state *connectivity) observe(available bool, failureThreshold int) (online, changed bool) {
	wasInitialized := state.initialized
	previous := state.online
	state.initialized = true
	if available {
		state.online = true
		state.failures = 0
	} else {
		state.failures++
		if state.failures >= failureThreshold {
			state.online = false
		}
	}
	return state.online, !wasInitialized || state.online != previous
}

func applicationCommand(settings options, args []string) *exec.Cmd {
	const sourceAndRun = `
config=$1
local_config=$2
sudo_command=$3
shift 3
. "$config" || exit 1
if [ -n "$local_config" ] && [ -f "$local_config" ]; then
    . "$local_config" || exit 1
fi
if [ -n "$sudo_command" ]; then
    exec "$sudo_command" -E "$@"
fi
exec "$@"
`
	commandArgs := []string{
		"-c",
		sourceAndRun,
		"orbitx-monitor",
		settings.config,
		settings.localConfig,
		settings.sudoCommand,
		settings.binary,
	}
	commandArgs = append(commandArgs, args...)
	return exec.Command(settings.shell, commandArgs...)
}

func internetAvailable(probes []string, timeout time.Duration) bool {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	results := make(chan bool, len(probes))
	for _, probe := range probes {
		go func(probe string) {
			results <- probeAvailable(ctx, strings.TrimSpace(probe))
		}(probe)
	}
	for range probes {
		select {
		case available := <-results:
			if available {
				return true
			}
		case <-ctx.Done():
			return false
		}
	}
	return false
}

func probeAvailable(ctx context.Context, probe string) bool {
	if strings.Contains(probe, "://") {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, probe, nil)
		if err == nil {
			client := http.Client{
				CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
					return http.ErrUseLastResponse
				},
			}
			response, err := client.Do(request)
			if err == nil {
				_ = response.Body.Close()
				return response.StatusCode == http.StatusNoContent
			}
		}
		return false
	}

	connection, err := (&net.Dialer{}).DialContext(ctx, "tcp", probe)
	if err != nil {
		return false
	}
	_ = connection.Close()
	return true
}

func startProcess(command *exec.Cmd) (*managedProcess, error) {
	command.Stdout = os.Stdout
	command.Stderr = os.Stderr
	if err := command.Start(); err != nil {
		return nil, fmt.Errorf("start OrbitX command: %w", err)
	}

	child := &managedProcess{command: command, done: make(chan error, 1)}
	go func() {
		child.done <- command.Wait()
	}()
	return child, nil
}

func stopProcess(child *managedProcess) error {
	if child == nil {
		return nil
	}
	if err := child.command.Process.Signal(syscall.SIGTERM); err != nil && !errors.Is(err, os.ErrProcessDone) {
		if killErr := child.command.Process.Kill(); killErr != nil && !errors.Is(killErr, os.ErrProcessDone) {
			return fmt.Errorf("send termination signal to OrbitX process %d: %v; force stop failed: %w", child.command.Process.Pid, err, killErr)
		}
		<-child.done
		return fmt.Errorf("send termination signal to OrbitX process %d; process was force-stopped: %w", child.command.Process.Pid, err)
	}

	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	select {
	case <-child.done:
		return nil
	case <-timer.C:
		fmt.Fprintf(os.Stderr, "orbitx-monitor: OrbitX process %d did not stop after SIGTERM; sending SIGKILL\n", child.command.Process.Pid)
		if err := child.command.Process.Kill(); err != nil && !errors.Is(err, os.ErrProcessDone) {
			return fmt.Errorf("force stop OrbitX process %d: %w", child.command.Process.Pid, err)
		}
		<-child.done
		return nil
	}
}

func processDone(child *managedProcess) <-chan error {
	if child == nil {
		return nil
	}
	return child.done
}

func reportExit(err error) {
	if err != nil {
		fmt.Printf("orbitx-monitor: OrbitX exited: %v\n", err)
	} else {
		fmt.Println("orbitx-monitor: OrbitX exited")
	}
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "orbitx-monitor:", err)
	os.Exit(1)
}
