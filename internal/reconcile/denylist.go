// SPDX-License-Identifier: MPL-2.0
package reconcile

import (
	"fmt"
	"path"
	"strings"
	"unicode"
)

// checkContainer rejects a small fixed set of Quadlet options that would let a
// workload escape the workload user's rootless Podman boundary. The workload
// repository is still trusted as that user; this is not a general sandbox.
func checkContainer(data []byte, file string) error {
	section := ""
	for _, line := range logicalLines(data) {
		line = strings.TrimSpace(line)
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = strings.ToLower(strings.TrimSpace(line[1 : len(line)-1]))
			continue
		}
		if section != "container" {
			continue
		}
		key, raw, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		key = strings.ToLower(scalar(key))
		val := scalar(raw)
		switch key {
		case "privileged":
			if isTrue(val) {
				return deny(file, key, val)
			}
		case "network":
			if hostNamespace(val) {
				return deny(file, key, val)
			}
		case "userns":
			if hostNamespace(val) {
				return deny(file, key, val)
			}
		case "pid", "ipc", "uts", "cgroupns", "cgroup-ns":
			if hostNamespace(val) {
				return deny(file, key, val)
			}
		case "addcapability", "capadd", "cap-add":
			if dangerousCaps(val) {
				return deny(file, key, val)
			}
		case "adddevice", "device":
			if dangerousDevice(val) {
				return deny(file, key, val)
			}
		case "securitylabeldisable":
			if isTrue(val) {
				return deny(file, key, val)
			}
		case "securitylabeltype", "securitylabellevel", "securitylabelfiletype", "securitylabeluser", "securitylabelrole":
			if val != "" {
				return deny(file, key, val)
			}
		case "seccomp", "seccompprofile":
			if val != "" {
				return deny(file, key, val)
			}
		case "nonewprivileges":
			if isFalse(val) {
				return deny(file, key, val)
			}
		case "volume":
			if err := checkVolume(val, file); err != nil {
				return err
			}
		case "mount":
			if err := checkMount(val, file); err != nil {
				return err
			}
		case "podmanargs":
			if err := checkPodmanArgs(splitWords(raw), file); err != nil {
				return err
			}
		}
	}
	return nil
}

func deny(file, option, value string) error {
	return fmt.Errorf("%s: unsupported container option %s=%q", file, option, value)
}

func logicalLines(data []byte) []string {
	raw := strings.Split(strings.ReplaceAll(string(data), "\r\n", "\n"), "\n")
	var out []string
	var buf strings.Builder
	for _, line := range raw {
		line = strings.TrimSuffix(line, "\r")
		if buf.Len() == 0 {
			trimmed := strings.TrimSpace(line)
			if strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, ";") {
				continue
			}
		}
		if strings.HasSuffix(line, "\\") {
			buf.WriteString(strings.TrimSuffix(line, "\\"))
			continue
		}
		buf.WriteString(line)
		out = append(out, buf.String())
		buf.Reset()
	}
	if buf.Len() > 0 {
		out = append(out, buf.String())
	}
	return out
}

// splitWords implements enough of systemd's quoting and backslash escaping to
// avoid quote-based bypasses while keeping quoted values intact.
func splitWords(s string) []string {
	var words []string
	var b strings.Builder
	inSingle, inDouble, escaped, have := false, false, false, false
	flush := func() {
		if have {
			words = append(words, b.String())
			b.Reset()
			have = false
		}
	}
	for _, r := range s {
		if escaped {
			b.WriteRune(r)
			have = true
			escaped = false
			continue
		}
		if inSingle {
			if r == '\'' {
				inSingle = false
			} else {
				b.WriteRune(r)
				have = true
			}
			continue
		}
		if inDouble {
			switch r {
			case '\\':
				escaped = true
				have = true
			case '"':
				inDouble = false
			default:
				b.WriteRune(r)
				have = true
			}
			continue
		}
		switch {
		case r == '\\':
			escaped = true
			have = true
		case r == '\'':
			inSingle = true
			have = true
		case r == '"':
			inDouble = true
			have = true
		case unicode.IsSpace(r):
			flush()
		default:
			b.WriteRune(r)
			have = true
		}
	}
	if escaped {
		b.WriteRune('\\')
	}
	flush()
	return words
}

func scalar(raw string) string {
	return strings.TrimSpace(strings.Join(splitWords(raw), " "))
}

func parseBool(v string, vals ...string) bool {
	norm := strings.ToLower(strings.TrimSpace(v))
	for _, val := range vals {
		if norm == val {
			return true
		}
	}
	return false
}

func isTrue(v string) bool {
	return parseBool(v, "1", "true", "yes", "on", "y", "t")
}

func isFalse(v string) bool {
	return parseBool(v, "0", "false", "no", "off", "n", "f")
}

func hostNamespace(v string) bool {
	l := strings.ToLower(strings.TrimSpace(v))
	if l == "" {
		return false
	}
	if l == "host" || strings.HasPrefix(l, "host:") || strings.HasPrefix(l, "host,") {
		return true
	}
	return strings.HasPrefix(l, "ns:")
}

var dangerousCapabilities = map[string]bool{
	"all":                true,
	"sys_admin":          true,
	"sys_ptrace":         true,
	"sys_module":         true,
	"sys_rawio":          true,
	"sys_boot":           true,
	"sys_time":           true,
	"sys_resource":       true,
	"sys_nice":           true,
	"syslog":             true,
	"dac_read_search":    true,
	"dac_override":       true,
	"mknod":              true,
	"net_admin":          true,
	"net_raw":            true,
	"setuid":             true,
	"setgid":             true,
	"setfcap":            true,
	"setpcap":            true,
	"linux_immutable":    true,
	"mac_admin":          true,
	"mac_override":       true,
	"sys_chroot":         true,
	"audit_write":        true,
	"audit_control":      true,
	"wake_alarm":         true,
	"block_suspend":      true,
	"bpf":                true,
	"perfmon":            true,
	"checkpoint_restore": true,
	"sys_pacct":          true,
	"lease":              true,
	"ipc_lock":           true,
	"ipc_owner":          true,
}

func dangerousCaps(v string) bool {
	for _, field := range strings.FieldsFunc(v, func(r rune) bool { return r == ',' || unicode.IsSpace(r) }) {
		c := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(field)), "cap_")
		if dangerousCapabilities[c] {
			return true
		}
	}
	return false
}

func dangerousDevice(v string) bool {
	src := strings.TrimSpace(v)
	if i := strings.Index(src, ":"); i >= 0 {
		src = src[:i]
	}
	if src == "" {
		return false
	}
	p := src
	if strings.HasPrefix(p, "/") {
		p = path.Clean(p)
	}
	if p == "/dev" {
		return true
	}
	if !strings.HasPrefix(p, "/dev/") {
		return sensitivePath(src)
	}
	rest := strings.TrimPrefix(p, "/dev/")
	if rest == "dri" || strings.HasPrefix(rest, "dri/") {
		return false
	}
	for _, prefix := range []string{
		"mem", "kmem", "kmsg", "port", "console", "tty", "sd", "hd", "vd",
		"xvd", "nvme", "mmcblk", "disk/", "block/", "mapper/", "dm-", "loop",
		"ram", "raw/", "cpu/", "msr", "vhost", "net/tun", "watchdog", "rtc",
		"input/", "fb", "kvm",
	} {
		if rest == prefix || strings.HasPrefix(rest, prefix) {
			return true
		}
	}
	return false
}

func sensitiveMountErr(file, src string) error {
	return fmt.Errorf("%s: sensitive host mount source %q is not allowed", file, src)
}

func checkVolume(v, file string) error {
	parts := strings.SplitN(v, ":", 3)
	if len(parts) < 2 {
		return nil
	}
	src := strings.TrimSpace(parts[0])
	if src == "" {
		return nil
	}
	if sensitivePath(src) {
		return sensitiveMountErr(file, src)
	}
	return nil
}

func checkMount(v, file string) error {
	for _, field := range strings.Split(v, ",") {
		key, val, ok := strings.Cut(field, "=")
		if !ok {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(key)) {
		case "source", "src":
			src := strings.TrimSpace(val)
			if src != "" && sensitivePath(src) {
				return sensitiveMountErr(file, src)
			}
		}
	}
	return nil
}

// valueFlags are Podman short flags that consume the rest of the flag cluster
// (or the next argument) as their value. Other short flags are boolean and
// skipped when scanning a cluster.
var valueFlags = map[byte]bool{
	'a': true, 'c': true, 'e': true, 'm': true, 'p': true,
	'l': true, 'u': true, 'v': true, 'w': true,
}

func checkPodmanArgs(args []string, file string) error {
	take := func(i int, val string, has bool) (string, int, bool) {
		if has {
			return val, i, true
		}
		if i+1 < len(args) {
			return args[i+1], i + 1, true
		}
		return "", i, false
	}
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			break
		}
		if strings.HasPrefix(arg, "-") && strings.IndexFunc(arg, unicode.IsSpace) >= 0 {
			if fields := strings.Fields(arg); len(fields) > 1 {
				if err := checkPodmanArgs(fields, file); err != nil {
					return err
				}
				continue
			}
		}
		if strings.HasPrefix(arg, "--") {
			name, val, has := strings.Cut(arg, "=")
			name = strings.ToLower(name)
			switch name {
			case "--privileged":
				if !has || !isFalse(scalar(val)) {
					return deny(file, "--privileged", arg)
				}
			case "--cap-add":
				if v, ni, ok := take(i, val, has); ok {
					i = ni
					if dangerousCaps(scalar(v)) {
						return deny(file, name, v)
					}
				}
			case "--device":
				if v, ni, ok := take(i, val, has); ok {
					i = ni
					if dangerousDevice(scalar(v)) {
						return deny(file, name, v)
					}
				}
			case "--security-opt":
				if v, ni, ok := take(i, val, has); ok {
					i = ni
					if dangerousSecurityOpt(scalar(v)) {
						return deny(file, name, v)
					}
				}
			case "--userns", "--network", "--net", "--pid", "--ipc", "--uts", "--cgroupns":
				if v, ni, ok := take(i, val, has); ok {
					i = ni
					if hostNamespace(scalar(v)) {
						return deny(file, name, v)
					}
				}
			case "--volume":
				if v, ni, ok := take(i, val, has); ok {
					i = ni
					if err := checkVolume(scalar(v), file); err != nil {
						return err
					}
				}
			case "--mount":
				if v, ni, ok := take(i, val, has); ok {
					i = ni
					if err := checkMount(scalar(v), file); err != nil {
						return err
					}
				}
			default:
				if !has && takesValue(name) && i+1 < len(args) {
					i++
				}
			}
			continue
		}
		if strings.HasPrefix(arg, "-") && arg != "-" {
			for j := 1; j < len(arg); j++ {
				c := arg[j]
				if !valueFlags[c] {
					continue
				}
				val := arg[j+1:]
				if val == "" {
					if i+1 >= len(args) {
						break
					}
					i++
					val = args[i]
				} else {
					val = strings.TrimPrefix(val, "=")
				}
				if c == 'v' {
					if err := checkVolume(scalar(val), file); err != nil {
						return err
					}
				}
				break
			}
		}
	}
	return nil
}

func takesValue(flag string) bool {
	switch flag {
	case "--env", "--env-file", "--label", "--annotation", "--name", "--hostname",
		"--user", "--workdir", "--entrypoint", "--publish", "--expose", "--add-host",
		"--dns", "--dns-search", "--dns-option", "--ip", "--ip6", "--mac-address",
		"--network-alias", "--secret", "--log-driver", "--log-opt", "--restart",
		"--stop-signal", "--stop-timeout", "--health-cmd", "--health-interval",
		"--health-retries", "--health-start-period", "--health-timeout", "--pull",
		"--timeout", "--uidmap", "--gidmap", "--subuidname", "--subgidname",
		"--shm-size", "--ulimit", "--tmpfs", "--sysctl", "--group-add", "--cap-drop",
		"--root", "--runtime", "--conmon", "--cgroup-parent", "--cgroups", "--hooks-dir",
		"--image-volume", "--ipc", "--pid", "--uts", "--userns":
		return true
	}
	return false
}

func dangerousSecurityOpt(v string) bool {
	l := strings.ToLower(strings.TrimSpace(v))
	if l == "" {
		return false
	}
	for _, prefix := range []string{
		"seccomp=", "seccomp:", "apparmor=", "apparmor:", "label=", "label:",
		"systempaths=", "systempaths:", "unmask=", "unmask:", "proc-opts=",
		"proc-opts:", "mask=", "mask:", "privileged",
	} {
		if strings.HasPrefix(l, prefix) {
			return true
		}
	}
	if strings.HasPrefix(l, "no-new-privileges") {
		_, val, has := strings.Cut(l, "=")
		if has {
			return !isTrue(val)
		}
		return false
	}
	return false
}

func expandHome(s string) (string, bool) {
	for _, prefix := range []string{"$HOME", "${HOME}", "%h", "~"} {
		if s == prefix {
			return "~", true
		}
		if strings.HasPrefix(s, prefix+"/") {
			return "~/" + strings.TrimPrefix(s, prefix+"/"), true
		}
	}
	if strings.HasPrefix(s, "~") {
		return s, true
	}
	return s, false
}

func sensitiveHome(rest string) bool {
	if rest == "" || rest == "." {
		return true
	}
	for _, exact := range []string{
		".ssh", ".gnupg", ".docker", ".config", ".local", ".local/state",
		".local/share", ".kube", ".aws", ".azure", ".bashrc", ".bash_profile",
		".bash_login", ".profile", ".zshrc",
	} {
		if rest == exact {
			return true
		}
	}
	for _, prefix := range []string{
		".ssh/", ".gnupg/", ".docker/", ".config/containers", ".config/systemd",
		".config/tendpup", ".local/state/tendpup", ".local/share/containers",
		".kube/", ".aws/", ".azure/",
	} {
		if strings.HasPrefix(rest, prefix) {
			return true
		}
	}
	return false
}

func sensitivePath(src string) bool {
	s := strings.TrimSpace(src)
	if s == "" {
		return false
	}
	if h, ok := expandHome(s); ok {
		if h == "~" {
			return true
		}
		if !strings.HasPrefix(h, "~/") {
			return true // ~user
		}
		rest := path.Clean(strings.TrimPrefix(h, "~/"))
		if rest == ".." || strings.HasPrefix(rest, "../") {
			return true
		}
		return sensitiveHome(rest)
	}
	if strings.HasPrefix(s, "/") {
		p := path.Clean(s)
		if sensitiveAbs(p) {
			return true
		}
		if strings.HasPrefix(p, "/home/") {
			parts := strings.Split(strings.TrimPrefix(p, "/home/"), "/")
			if len(parts) == 1 {
				return true
			}
			return sensitiveHome(strings.Join(parts[1:], "/"))
		}
		return false
	}
	p := path.Clean(s)
	return p == ".." || strings.HasPrefix(p, "../")
}

func sensitiveAbs(p string) bool {
	for _, exact := range []string{
		"/", "/bin", "/boot", "/dev", "/etc", "/home", "/lib", "/lib32",
		"/lib64", "/libx32", "/media", "/mnt", "/opt", "/proc", "/root",
		"/run", "/sbin", "/srv", "/sys", "/tmp", "/usr", "/var", "/var/lib",
		"/var/run",
	} {
		if p == exact {
			return true
		}
	}
	for _, prefix := range []string{
		"/proc/", "/sys/", "/root/", "/boot/", "/dev/", "/run/systemd/",
		"/run/dbus/", "/run/docker", "/run/podman", "/run/containers",
		"/run/credentials", "/run/user/", "/var/run/", "/var/lib/docker",
		"/var/lib/containers", "/var/lib/systemd", "/etc/ssh", "/etc/shadow",
		"/etc/gshadow", "/etc/passwd", "/etc/group", "/etc/subuid", "/etc/subgid",
		"/etc/sudoers", "/etc/containers", "/etc/docker", "/etc/systemd",
		"/etc/cron", "/etc/pam.d", "/etc/security", "/etc/ld.so", "/etc/kubernetes",
		"/etc/profile", "/etc/bash", "/etc/environment",
	} {
		if strings.HasPrefix(p, prefix) {
			return true
		}
	}
	return false
}
