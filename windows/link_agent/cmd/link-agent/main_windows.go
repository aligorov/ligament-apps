//go:build windows

package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	linkagent "ligament-apps/windows/link_agent"
)

const (
	serviceName       = "LigamentLinkAgent"
	serviceRegistry   = `SOFTWARE\Ligament\2FA`
	policiesRegistry  = `SOFTWARE\Policies\Ligament\2FA`
	windowsVersionKey = `SOFTWARE\Microsoft\Windows NT\CurrentVersion`
	stopWaitLimit     = 15 * time.Second
)

var agentVersion = "1.1.182"

func main() {
	if len(os.Args) > 1 {
		switch {
		case os.Args[1] == "--capture-worker":
			runCaptureWorkerCLI()
			return
		case os.Args[1] == "--enroll" || strings.HasPrefix(os.Args[1], "--enroll="):
			runEnrollCLI()
			return
		case os.Args[1] == "--help" || os.Args[1] == "-h":
			printCLIUsage()
			return
		}
	}
	isService, err := svc.IsWindowsService()
	if err != nil {
		log.Fatalf("link agent: detect service context: %v", err)
	}
	if !isService {
		fmt.Fprintf(os.Stderr, "%s: Windows service binary\n\n", serviceName)
		fmt.Fprintf(os.Stderr, "Usage:\n")
		fmt.Fprintf(os.Stderr, "  %s --enroll=<token> [--server=https://...]\n", os.Args[0])
		fmt.Fprintf(os.Stderr, "  (as a Windows service: sc.exe start %s)\n", serviceName)
		os.Exit(1)
	}
	if err := svc.Run(serviceName, &agentService{}); err != nil {
		log.Fatalf("link agent: service dispatcher failed: %v", err)
	}
}

func printCLIUsage() {
	fmt.Printf("Ligament Link Agent v%s\n\n", agentVersion)
	fmt.Println("Usage:")
	fmt.Println("  ligament_link_agent.exe --enroll=<token> [--server=https://...]   Enroll host with server")
	fmt.Println("  ligament_link_agent.exe --capture-worker --pipe=...               Internal capture worker")
	fmt.Println("  sc.exe start LigamentLinkAgent                                    Run as Windows Service")
}

func runEnrollCLI() {
	var token string
	var serverURL string
	for _, arg := range os.Args[1:] {
		if strings.HasPrefix(arg, "--enroll=") {
			token = strings.TrimPrefix(arg, "--enroll=")
		} else if strings.HasPrefix(arg, "--server=") {
			serverURL = strings.TrimPrefix(arg, "--server=")
		} else if arg != "--enroll" && token == "" && !strings.HasPrefix(arg, "--") {
			token = arg
		}
	}
	if token == "" {
		fmt.Fprintln(os.Stderr, "Error: missing enrollment token")
		fmt.Fprintln(os.Stderr, "Usage: ligament_link_agent.exe --enroll=<token> [--server=https://...]")
		os.Exit(1)
	}
	config, err := readServiceConfig()
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error reading service config: %v\n", err)
		os.Exit(1)
	}
	if serverURL != "" {
		config.ServerURL = serverURL
		_, _ = configureBindingServerURL("", serverURL)
	}
	if config.ServerURL == "" {
		fmt.Fprintln(os.Stderr, "Error: ServerURL is not configured. Provide --server=https://... or set HKLM\\SOFTWARE\\Ligament\\2FA\\ServerURL")
		os.Exit(1)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	fingerprint, err := linkagent.EnrollAndStoreIdentity(ctx, config, token)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Enrollment failed: %v\n", err)
		os.Exit(1)
	}
	deleteRegistryEnrollToken()
	fmt.Printf("Host enrolled successfully! Fingerprint: %s\n", fingerprint)
	fmt.Println("The host is now registered. Start the service: sc.exe start LigamentLinkAgent")
}

func runCaptureWorkerCLI() {
	var pipePath string
	var sessionID uint32
	var targetFPS float64 = 1.0
	var quality int = 65
	var recordingOptions linkagent.CaptureWorkerOptions

	for _, arg := range os.Args[2:] {
		if arg == "--recording-indicator" {
			recordingOptions.ShowIndicator = true
		} else if arg == "--rdp-recording" {
			recordingOptions.RDP = true
		} else if strings.HasPrefix(arg, "--expires-at=") {
			recordingOptions.ExpiresAt, _ = time.Parse(time.RFC3339, strings.TrimPrefix(arg, "--expires-at="))
		} else if strings.HasPrefix(arg, "--requester-base64=") {
			name, _ := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(arg, "--requester-base64="))
			recordingOptions.RequesterName = string(name)
		} else if strings.HasPrefix(arg, "--username-base64=") {
			name, _ := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(arg, "--username-base64="))
			recordingOptions.Username = string(name)
		} else if strings.HasPrefix(arg, "--domain-base64=") {
			name, _ := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(arg, "--domain-base64="))
			recordingOptions.Domain = string(name)
		} else if strings.HasPrefix(arg, "--logon-time=") {
			recordingOptions.LogonTime, _ = time.Parse(time.RFC3339Nano, strings.TrimPrefix(arg, "--logon-time="))
		} else if strings.HasPrefix(arg, "--pipe=") {
			pipePath = strings.TrimPrefix(arg, "--pipe=")
		} else if strings.HasPrefix(arg, "--session-id=") {
			_, _ = fmt.Sscanf(strings.TrimPrefix(arg, "--session-id="), "%d", &sessionID)
		} else if strings.HasPrefix(arg, "--fps=") {
			_, _ = fmt.Sscanf(strings.TrimPrefix(arg, "--fps="), "%f", &targetFPS)
		} else if strings.HasPrefix(arg, "--quality=") {
			_, _ = fmt.Sscanf(strings.TrimPrefix(arg, "--quality="), "%d", &quality)
		}
	}

	if pipePath == "" {
		log.Fatal("capture worker: missing --pipe argument")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	if err := linkagent.RunCaptureWorker(ctx, pipePath, sessionID, targetFPS, quality, recordingOptions); err != nil {
		log.Fatalf("capture worker failed: %v", err)
	}
}

type agentService struct{}

type serviceWorkerResult struct {
	kind string
	err  error
}

func (*agentService) Execute(_ []string, requests <-chan svc.ChangeRequest, statuses chan<- svc.Status) (bool, uint32) {
	statuses <- svc.Status{State: svc.StartPending, WaitHint: uint32(15 * time.Second / time.Millisecond)}

	config, err := readServiceConfig()
	if err != nil {
		log.Printf("link agent: read service configuration: %v", err)
		return false, 1
	}
	_, identityErr := linkagent.LoadIdentity()
	if identityErr != nil && !errors.Is(identityErr, os.ErrNotExist) {
		log.Printf("link agent: load protected identity: %v", identityErr)
		return false, 1
	}
	if identityErr == nil {
		if err := linkagent.ValidateAgentWSMetadata(config); err != nil {
			log.Printf("link agent: invalid service configuration: %v", err)
			return false, 1
		}
	} else if err := linkagent.ValidateAgentHostMetadata(config); err != nil {
		log.Printf("link agent: invalid host metadata: %v", err)
		return false, 1
	}
	logger, closeLog, logErr := openServiceLog()
	if logErr == nil {
		defer closeLog()
	}

	ctx, cancel := context.WithCancel(context.Background())
	config.DeleteIdentity = linkagent.DeleteAgentIdentity
	defer cancel()
	workerBroker := linkagent.NewSessionWorkerBroker(linkagent.NewNativeSessionWorkerLauncher())
	workerBroker.SetServerURL(config.ServerURL)
	linkagent.SetWorkerLogger(func(format string, args ...any) {
		serviceLog(logger, logErr, "[WORKER] "+format, args...)
	})
	rdsSupervisor, rdsErr := linkagent.NewRDSSupervisor("", workerBroker.SendFrame, logger)
	if rdsErr != nil {
		serviceLog(logger, logErr, "RDS supervisor initialization failed: %v", rdsErr)
	} else {
		workerBroker.SetRDSSupervisor(rdsSupervisor)
		config.Capabilities["console_recording_v1"] = true
		defer rdsSupervisor.StopAll("service_shutdown")
		go func() {
			ticker := time.NewTicker(5 * time.Second)
			defer ticker.Stop()
			for {
				select {
				case <-ctx.Done():
					return
				case <-ticker.C:
					sessions, err := linkagent.EnumerateAllWTSSessions()
					if err == nil {
						rdsSupervisor.SyncActiveSessions(sessions)
					}
				}
			}
		}()
	}
	config.OnConnected = func(send func(any) error) {
		workerBroker.RebindSender(send)
		if rdsSupervisor != nil {
			go func() {
				sessions, err := linkagent.EnumerateAllWTSSessions()
				if err == nil {
					rdsSupervisor.SyncActiveSessions(sessions)
				}
			}()
		}
	}
	workerResults := make(chan serviceWorkerResult, 2)
	activeWorkers := 0
	startRuntime := func() {
		activeWorkers++
		go func() {
			err := linkagent.RunStoredAgent(ctx, config, linkagent.LoadIdentity, nil, workerBroker.Handler, func(err error) {
				serviceLog(logger, logErr, "WSS connection: %v", err)
			})
			workerResults <- serviceWorkerResult{kind: "runtime", err: err}
		}()
	}
	startBinding := func() {
		activeWorkers++
		go func() {
			err := linkagent.ServeOneBindingPipe(ctx, func(bindCtx context.Context, request linkagent.BindingRequest) (string, error) {
				serverURL, err := configureBindingServerURL(config.ServerURL, request.ServerURL)
				if err != nil {
					if errors.Is(err, linkagent.ErrBindingServerMismatch) {
						return "", &linkagent.BindingPublicError{Code: "server_mismatch", Err: err}
					}
					return "", &linkagent.BindingPublicError{Code: "identity_store_failed", Err: err}
				}
				config.ServerURL = serverURL
				fingerprint, err := linkagent.EnrollAndStoreIdentity(bindCtx, config, request.EnrollmentToken)
				if err != nil {
					serviceLog(logger, logErr, "L1 binding attempt rejected: %v", err)
					code := "enrollment_rejected"
					if errors.Is(err, linkagent.ErrHostAlreadyEnrolled) {
						code = "host_already_enrolled"
					} else if strings.Contains(err.Error(), "persist enrolled identity") {
						code = "identity_store_failed"
					}
					return "", &linkagent.BindingPublicError{Code: code, Err: err}
				}
				serviceLog(logger, logErr, "L1 binding completed: fingerprint=%s", fingerprint)
				return fingerprint, nil
			}, func(err error) {
				serviceLog(logger, logErr, "L1 binding pipe: %v", err)
			})
			workerResults <- serviceWorkerResult{kind: "binding", err: err}
		}()
	}
	if identityErr == nil {
		startRuntime()
	} else if enrollToken := readRegistryEnrollToken(); enrollToken != "" {
		serviceLog(logger, logErr, "found EnrollToken in registry, attempting automatic headless enrollment")
		fingerprint, err := linkagent.EnrollAndStoreIdentity(ctx, config, enrollToken)
		if err != nil {
			serviceLog(logger, logErr, "automatic headless enrollment failed: %v, falling back to local pipe", err)
			startBinding()
		} else {
			serviceLog(logger, logErr, "automatic headless enrollment succeeded: fingerprint=%s", fingerprint)
			deleteRegistryEnrollToken()
			startRuntime()
		}
	} else {
		startBinding()
	}
	statuses <- svc.Status{
		State:   svc.Running,
		Accepts: svc.AcceptStop | svc.AcceptShutdown | svc.AcceptSessionChange,
	}

	for {
		select {
		case result := <-workerResults:
			activeWorkers--
			if result.kind == "runtime" {
				if errors.Is(result.err, linkagent.ErrAgentUnbound) {
					serviceLog(logger, logErr, "archived identity removed; waiting for local enrollment")
					startBinding()
					continue
				}
				cancel()
				if errors.Is(result.err, context.Canceled) {
					return false, 0
				}
				serviceLog(logger, logErr, "agent runtime stopped: %v", result.err)
				return false, 1
			}
			if result.err != nil {
				cancel()
				if errors.Is(result.err, context.Canceled) {
					return false, 0
				}
				serviceLog(logger, logErr, "L1 binding pipe stopped: %v", result.err)
				return false, 1
			}
			startRuntime()
		case request, ok := <-requests:
			if !ok {
				cancel()
				return false, waitForWorkers(workerResults, activeWorkers, stopWaitLimit, logger, logErr)
			}
			switch request.Cmd {
			case svc.Interrogate:
				statuses <- request.CurrentStatus
			case svc.SessionChange:
				changeName := linkagent.SessionChangeName(request.EventType)
				if request.EventData == 0 {
					serviceLog(logger, logErr, "WTS event=%s session_id=unavailable (missing event data)", changeName)
					continue
				}
				notification := (*windows.WTSSESSION_NOTIFICATION)(uintptrToPointer(request.EventData))
				if notification.Size < uint32(unsafe.Sizeof(windows.WTSSESSION_NOTIFICATION{})) {
					serviceLog(logger, logErr, "WTS event=%s session_id=unavailable (invalid event data size)", changeName)
					continue
				}
				activeConsole := linkagent.GetActiveConsoleSessionID()
				serviceLog(logger, logErr, "WTS event=%s notification_session_id=%d active_console_session_id=%d",
					changeName, notification.SessionID, activeConsole)

				// Немедленная отправка обновления сессий на сервер при смене статуса (Logon, Lock, Unlock, Logoff)
				go func(evtName string) {
					time.Sleep(300 * time.Millisecond) // короткая пауза для стабилизации десктопа WTS
					t := linkagent.CollectHostTelemetry()
					_ = workerBroker.SendFrame(map[string]any{
						"type":              "session_change",
						"event":             evtName,
						"uptime_seconds":    t.UptimeSeconds,
						"cpu_usage_percent": t.CPUUsagePercent,
						"ram_used_mb":       t.RAMUsedMB,
						"ram_total_mb":      t.RAMTotalMB,
						"disk_total_gb":     t.DiskTotalGB,
						"disk_free_gb":      t.DiskFreeGB,
						"is_domain_joined":  t.IsDomainJoined,
						"sessions":          t.Sessions,
						"local_ips":         linkagent.CurrentLocalIPs(),
					})
				}(changeName)

				if rdsSupervisor != nil {
					switch request.EventType {
					case linkagent.WTSSessionLogon, linkagent.WTSRemoteConnect, linkagent.WTSSessionUnlock:
						go func(targetID uint32) {
							for attempt := 0; attempt < 3; attempt++ {
								if attempt > 0 {
									time.Sleep(1 * time.Second)
								} else {
									time.Sleep(500 * time.Millisecond)
								}
								sessions, _ := linkagent.EnumerateAllWTSSessions()
								for _, s := range sessions {
									if s.SessionID == targetID && s.Username != "" {
										rdsSupervisor.HandleSessionLogon(s)
										return
									}
								}
							}
						}(notification.SessionID)
					case linkagent.WTSSessionLock:
						rdsSupervisor.HandleSessionLock(notification.SessionID)
					case linkagent.WTSSessionLogoff, linkagent.WTSRemoteDisconnect:
						rdsSupervisor.HandleSessionLogoff(notification.SessionID, changeName)
					}
				}
			case svc.Stop, svc.Shutdown:
				statuses <- svc.Status{State: svc.StopPending, WaitHint: uint32(stopWaitLimit / time.Millisecond)}
				cancel()
				return false, waitForWorkers(workerResults, activeWorkers, stopWaitLimit, logger, logErr)
			}
		}
	}
}

func waitForWorkers(results <-chan serviceWorkerResult, active int, timeout time.Duration, logger *log.Logger, logErr error) uint32 {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for active > 0 {
		select {
		case result := <-results:
			active--
			if result.err != nil && !errors.Is(result.err, context.Canceled) {
				serviceLog(logger, logErr, "%s shutdown: %v", result.kind, result.err)
			}
		case <-timer.C:
			serviceLog(logger, logErr, "service shutdown exceeded %s", timeout)
			return 1
		}
	}
	return 0
}

func readServiceConfig() (linkagent.AgentWSConfig, error) {
	var serverURL string
	// 1. Check GPO Policies first (authoritative domain setting)
	if key, err := registry.OpenKey(registry.LOCAL_MACHINE, policiesRegistry, registry.QUERY_VALUE|registry.WOW64_64KEY); err == nil {
		serverURL, _, _ = key.GetStringValue("ServerURL")
		_ = key.Close()
	}
	// 2. Check local service registry
	if strings.TrimSpace(serverURL) == "" {
		key, err := registry.OpenKey(registry.LOCAL_MACHINE, serviceRegistry, registry.QUERY_VALUE|registry.WOW64_64KEY)
		if err == nil {
			serverURL, _, err = key.GetStringValue("ServerURL")
			_ = key.Close()
			if err != nil && !errors.Is(err, registry.ErrNotExist) {
				return linkagent.AgentWSConfig{}, fmt.Errorf("read ServerURL from HKLM\\%s: %w", serviceRegistry, err)
			}
		} else if !errors.Is(err, registry.ErrNotExist) {
			return linkagent.AgentWSConfig{}, fmt.Errorf("open HKLM\\%s: %w", serviceRegistry, err)
		}
	}

	hostname, err := os.Hostname()
	if err != nil || strings.TrimSpace(hostname) == "" {
		return linkagent.AgentWSConfig{}, errors.New("resolve host name")
	}
	osVersion := readWindowsVersion()
	config := linkagent.StoredAgentConfig(serverURL, hostname, osVersion, agentVersion, map[string]any{
		"windows_service": true,
		"session0":        true,
	})
	linkagent.ReportDisplayCapabilities(config.Capabilities)
	config.InteractiveUser = linkagent.CurrentInteractiveUser
	config.LocalIPs = linkagent.CurrentLocalIPs
	config.Telemetry = linkagent.CollectHostTelemetry
	config.PolicyStatus = linkagent.ReadHostPolicyStatus
	return config, nil
}

func configureBindingServerURL(configuredURL, requestedURL string) (string, error) {
	serverURL, persist, err := linkagent.ResolveBindingServerURL(configuredURL, requestedURL)
	if err != nil {
		return "", err
	}
	if !persist {
		return serverURL, nil
	}

	key, _, err := registry.CreateKey(registry.LOCAL_MACHINE, serviceRegistry,
		registry.SET_VALUE|registry.WOW64_64KEY)
	if err != nil {
		return "", fmt.Errorf("open HKLM\\%s for ServerURL: %w", serviceRegistry, err)
	}
	defer key.Close()
	if err := key.SetStringValue("ServerURL", serverURL); err != nil {
		return "", fmt.Errorf("save ServerURL to HKLM\\%s: %w", serviceRegistry, err)
	}
	return serverURL, nil
}

func readRegistryEnrollToken() string {
	// 1. Check GPO policy first
	if key, err := registry.OpenKey(registry.LOCAL_MACHINE, policiesRegistry, registry.QUERY_VALUE|registry.WOW64_64KEY); err == nil {
		val, _, err := key.GetStringValue("EnrollToken")
		_ = key.Close()
		if err == nil && strings.TrimSpace(val) != "" {
			return strings.TrimSpace(val)
		}
	}
	// 2. Check local service registry
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, serviceRegistry, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if err != nil {
		return ""
	}
	defer key.Close()
	val, _, err := key.GetStringValue("EnrollToken")
	if err != nil {
		return ""
	}
	return strings.TrimSpace(val)
}

func deleteRegistryEnrollToken() {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, serviceRegistry, registry.SET_VALUE|registry.WOW64_64KEY)
	if err != nil {
		return
	}
	defer key.Close()
	_ = key.DeleteValue("EnrollToken")
}

func readWindowsVersion() string {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, windowsVersionKey, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if err != nil {
		return ""
	}
	defer key.Close()
	product, _, _ := key.GetStringValue("ProductName")
	build, _, _ := key.GetStringValue("CurrentBuildNumber")
	var buildNum int
	if build != "" {
		_, _ = fmt.Sscanf(build, "%d", &buildNum)
	}
	if buildNum >= 22000 && strings.Contains(product, "Windows 10") {
		product = strings.Replace(product, "Windows 10", "Windows 11", 1)
	}
	if product == "" {
		return build
	}
	if build == "" {
		return product
	}
	return product + " (build " + build + ")"
}

type rotatingLogWriter struct {
	mu      sync.Mutex
	path    string
	maxSize int64
	size    int64
	file    *os.File
}

func (w *rotatingLogWriter) Write(p []byte) (n int, err error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.file == nil {
		return 0, os.ErrInvalid
	}
	if w.size+int64(len(p)) > w.maxSize {
		_ = w.file.Close()
		_ = os.Rename(w.path, w.path+".1")
		f, err := os.OpenFile(w.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
		if err != nil {
			return 0, err
		}
		w.file = f
		w.size = 0
	}
	n, err = w.file.Write(p)
	w.size += int64(n)
	return n, err
}

func (w *rotatingLogWriter) Close() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.file != nil {
		err := w.file.Close()
		w.file = nil
		return err
	}
	return nil
}

func openServiceLog() (*log.Logger, func(), error) {
	identityPath, err := linkagent.DefaultIdentityStorePath()
	if err != nil {
		return nil, func() {}, err
	}
	logPath := filepath.Join(filepath.Dir(identityPath), "agent.log")
	var initialSize int64
	if fi, err := os.Stat(logPath); err == nil {
		if fi.Size() > 5*1024*1024 {
			_ = os.Rename(logPath, logPath+".1")
		} else {
			initialSize = fi.Size()
		}
	}
	file, err := os.OpenFile(logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
	if err != nil {
		return nil, func() {}, err
	}
	writer := &rotatingLogWriter{
		path:    logPath,
		maxSize: 5 * 1024 * 1024,
		size:    initialSize,
		file:    file,
	}
	return log.New(writer, "", 0), func() { _ = writer.Close() }, nil
}

func inferAgentLogLevel(msg string) string {
	lower := strings.ToLower(msg)
	if strings.Contains(lower, "failed") || strings.Contains(lower, "error") ||
		strings.Contains(lower, "rejected") || strings.Contains(lower, "stopped") ||
		strings.Contains(lower, "exceeded") || strings.Contains(lower, "critical") {
		return "ERROR"
	}
	if strings.Contains(lower, "warn") || strings.Contains(lower, "mismatch") ||
		strings.Contains(lower, "restarting") || strings.Contains(lower, "timeout") {
		return "WARN"
	}
	return "INFO"
}

func serviceLog(logger *log.Logger, logErr error, format string, args ...any) {
	raw := fmt.Sprintf(format, args...)
	comp := "agent"
	msg := raw
	if strings.HasPrefix(msg, "[WORKER] ") {
		comp = "worker"
		msg = strings.TrimPrefix(msg, "[WORKER] ")
	}
	level := inferAgentLogLevel(msg)
	now := time.Now().UTC().Format("2006-01-02T15:04:05.000Z")
	line := fmt.Sprintf("%s level=%s comp=%s %s\r\n", now, level, comp, msg)
	if logger != nil {
		logger.Print(line)
		return
	}
	log.Printf("link agent (file log unavailable: %v): %s", logErr, strings.TrimRight(line, "\r\n"))
}

//go:nosplit
func uintptrToPointer(p uintptr) unsafe.Pointer {
	return *(*unsafe.Pointer)(unsafe.Pointer(&p))
}
