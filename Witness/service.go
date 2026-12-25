package main

import (
	"encoding/xml"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

// Starting with the device, by what each system has for it. The unit names the program and its folder, nothing else.

const label = "com.cantrip.witness"

func systemdUnit(program, dir string) string {
	return `[Unit]
Description=Cantrip witness (votes in a Cantrip cluster)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart="` + program + `" run
Environment="CANTRIP_WITNESS_DIR=` + dir + `"
EnvironmentFile=-/etc/default/cantrip-witness
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
`
}

func launchdPlist(program, dir string) string {
	text := func(s string) string {
		var b strings.Builder
		_ = xml.EscapeText(&b, []byte(s))
		return b.String()
	}
	return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>` + label + `</string>
<key>ProgramArguments</key><array><string>` + text(program) + `</string><string>run</string></array>
<key>EnvironmentVariables</key><dict><key>CANTRIP_WITNESS_DIR</key><string>` + text(dir) + `</string></dict>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>StandardOutPath</key><string>` + text(filepath.Join(dir, "witness.log")) + `</string>
</dict></plist>
`
}

func command(name string, args ...string) error {
	out, err := exec.Command(name, args...).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s: %v: %s", name, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func service(install bool, dir string) error {
	program, err := os.Executable()
	if err != nil {
		return err
	}
	if dir, err = filepath.Abs(dir); err != nil {
		return err
	}
	if strings.ContainsAny(program+dir, "\"\n\r%") {
		return errors.New("the program's folder or CANTRIP_WITNESS_DIR has a character a service can't use")
	}
	if install {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return err
		}
	}
	switch runtime.GOOS {
	case "linux":
		unit := "/etc/systemd/system/cantrip-witness.service"
		if os.Geteuid() != 0 {
			return errors.New("run this as root: it adds a system service")
		}
		if !install {
			_ = command("systemctl", "disable", "--now", "cantrip-witness")
			return os.Remove(unit)
		}
		if err := os.WriteFile(unit, []byte(systemdUnit(program, dir)), 0o644); err != nil {
			return err
		}
		if err := command("systemctl", "daemon-reload"); err != nil {
			return err
		}
		return command("systemctl", "enable", "--now", "cantrip-witness")
	case "darwin":
		home, err := os.UserHomeDir()
		if err != nil {
			return err
		}
		plist, domain := filepath.Join(home, "Library/LaunchAgents", label+".plist"), fmt.Sprintf("gui/%d", os.Getuid())
		_ = command("launchctl", "bootout", domain+"/"+label)
		if !install {
			return os.Remove(plist)
		}
		if err := os.MkdirAll(filepath.Dir(plist), 0o755); err != nil {
			return err
		}
		if err := os.WriteFile(plist, []byte(launchdPlist(program, dir)), 0o644); err != nil {
			return err
		}
		return command("launchctl", "bootstrap", domain, plist)
	case "windows":
		if !install {
			_ = command("schtasks", "/End", "/TN", "Cantrip Witness")
			return command("schtasks", "/Delete", "/F", "/TN", "Cantrip Witness")
		}
		// It runs as the system, whose own folder is not this person's.
		if err := command("setx", "/M", "CANTRIP_WITNESS_DIR", dir); err != nil {
			return err
		}
		if err := command("schtasks", "/Create", "/F", "/TN", "Cantrip Witness", "/SC", "ONSTART", "/RU", "SYSTEM", "/TR", `"`+program+`" run`); err != nil {
			return err
		}
		return command("schtasks", "/Run", "/TN", "Cantrip Witness")
	}
	return fmt.Errorf("no service here for %s", runtime.GOOS)
}
