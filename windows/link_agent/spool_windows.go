//go:build windows

package linkagent

import (
	"os"
	"path/filepath"
)

func defaultSpoolDirectory() string {
	programData := os.Getenv("ProgramData")
	if programData == "" {
		programData = `C:\ProgramData`
	}
	return filepath.Join(programData, "Ligament", "Spool")
}

func ensureSecureDirectory(dir string) error {
	return ensureProtectedDirectory(dir)
}
