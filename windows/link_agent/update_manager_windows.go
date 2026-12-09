//go:build windows

package linkagent

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func defaultUpdateCacheDir() string {
	progData := os.Getenv("ProgramData")
	if progData == "" {
		progData = `C:\ProgramData`
	}
	return filepath.Join(progData, "Ligament", "cache")
}

func ensureSecureUpdateDir(dir string) error {
	return ensureProtectedDirectory(dir)
}

func executeInstallerDetached(msiPath string, waitSeconds int) error {
	cleanMSI := filepath.Clean(msiPath)
	if strings.ContainsAny(cleanMSI, `"&|<>^`+"\r\n") {
		return errors.New("unsafe installer path")
	}
	if err := rejectReparsePoint(cleanMSI); err != nil {
		return err
	}

	progData := os.Getenv("ProgramData")
	if progData == "" {
		progData = `C:\ProgramData`
	}
	cacheDir := filepath.Join(progData, "Ligament", "cache")
	if err := ensureProtectedDirectory(cacheDir); err != nil {
		return fmt.Errorf("secure update directory: %w", err)
	}
	ligamentDir := filepath.Dir(cacheDir)

	lockFile := filepath.Join(ligamentDir, "upgrading.lock")
	logFile := filepath.Join(ligamentDir, "update.log")

	if err := os.WriteFile(lockFile, []byte("upgrading"), 0o600); err != nil {
		return fmt.Errorf("write upgrade lock: %w", err)
	}

	if waitSeconds <= 0 {
		waitSeconds = 5
	}

	sysRoot := os.Getenv("SystemRoot")
	if sysRoot == "" {
		sysRoot = `C:\Windows`
	}
	sys32 := filepath.Join(sysRoot, "System32")
	taskkillExe := filepath.Join(sys32, "taskkill.exe")
	msiexecExe := filepath.Join(sys32, "msiexec.exe")

	// Запускаем установку из горутины без bat-скрипта и cmd.exe /c, исключая командные инъекции.
	go func() {
		time.Sleep(time.Duration(waitSeconds) * time.Second)
		killCmd := exec.Command(taskkillExe, "/f", "/im", "ligament_authenticator.exe")
		killCmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: 0x08000000}
		_ = killCmd.Run()

		cmd := exec.Command(
			msiexecExe,
			"/i", cleanMSI,
			"/qn",
			"/norestart",
			"MSIRESTARTMANAGERCONTROL=Disable",
			"/l*v", logFile,
		)
		cmd.SysProcAttr = &syscall.SysProcAttr{
			HideWindow:    true,
			CreationFlags: 0x08000000 | syscall.CREATE_NEW_PROCESS_GROUP,
		}
		if err := cmd.Start(); err != nil {
			_ = os.Remove(lockFile)
			return
		}
		if cmd.Process != nil {
			_ = cmd.Process.Release()
		}
	}()

	return nil
}
