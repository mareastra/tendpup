// SPDX-License-Identifier: MPL-2.0
package reconcile

import "testing"

func TestContainerDenylist(t *testing.T) {
	dangerous := [][2]string{
		{"privileged", "[Container]\nPrivileged=true\n"},
		{"privileged quotes", "[Container]\nPrivileged = \"yes\"\n"},
		{"privileged split quote", "[Container]\nPrivileged=tru\"e\"\n"},
		{"privileged number", "[Container]\nPrivileged=1\n"},
		{"podman privileged", "[Container]\nPodmanArgs=--privileged\n"},
		{"podman privileged =", "[Container]\nPodmanArgs = \"--privileged\"\n"},
		{"podman privileged true", "[Container]\nPodmanArgs=--privileged=true\n"},
		{"podman privileged continuation", "[Container]\nPodmanArgs=--env FOO=bar \\\n --privileged\n"},
		{"network host", "[Container]\nNetwork=host\n"},
		{"network host quoted", "[Container]\nNetwork = \"host\"\n"},
		{"network host options", "[Container]\nNetwork=host:ip=10.0.0.2\n"},
		{"network ns", "[Container]\nNetwork=ns:/proc/1/ns/net\n"},
		{"userns host", "[Container]\nUserNS=host\n"},
		{"userns ns", "[Container]\nUserNS=\"ns:/proc/1/ns/user\"\n"},
		{"pid host", "[Container]\nPid=host\n"},
		{"ipc host", "[Container]\nIPC=host\n"},
		{"uts host", "[Container]\nUTS=host\n"},
		{"cgroupns host", "[Container]\nCgroupNS=host\n"},
		{"podman network host", "[Container]\nPodmanArgs=--network host\n"},
		{"podman net host", "[Container]\nPodmanArgs=--net=host\n"},
		{"podman pid host", "[Container]\nPodmanArgs=--pid=host\n"},
		{"podman ipc host", "[Container]\nPodmanArgs=--ipc host\n"},
		{"podman uts host", "[Container]\nPodmanArgs=--uts=host\n"},
		{"podman userns host", "[Container]\nPodmanArgs=--userns=host\n"},
		{"podman userns ns", "[Container]\nPodmanArgs=--userns=ns:/proc/1/ns/user\n"},
		{"capability", "[Container]\nAddCapability=SYS_ADMIN\n"},
		{"capability all", "[Container]\nAddCapability=ALL\n"},
		{"capability prefix", "[Container]\nAddCapability=CAP_NET_ADMIN\n"},
		{"capability quoted", "[Container]\nAddCapability=\"CAP_SYS_ADMIN\"\n"},
		{"podman cap-add", "[Container]\nPodmanArgs=--cap-add=SYS_ADMIN\n"},
		{"podman cap-add value", "[Container]\nPodmanArgs=--cap-add SYS_ADMIN\n"},
		{"podman cap-add quoted", "[Container]\nPodmanArgs=\"--cap-add SYS_ADMIN\"\n"},
		{"device kmsg", "[Container]\nAddDevice=/dev/kmsg\n"},
		{"device disk", "[Container]\nAddDevice=/dev/sda\n"},
		{"device dev", "[Container]\nAddDevice=/dev\n"},
		{"device traversal", "[Container]\nAddDevice=/dev/../dev/sda\n"},
		{"podman device", "[Container]\nPodmanArgs=--device=/dev/mem\n"},
		{"podman device value", "[Container]\nPodmanArgs=--device /dev/kmsg\n"},
		{"security opt", "[Container]\nPodmanArgs=--security-opt seccomp=unconfined\n"},
		{"security opt equals", "[Container]\nPodmanArgs=--security-opt=label=disable\n"},
		{"security opt quoted", "[Container]\nPodmanArgs=\"--security-opt label=disable\"\n"},
		{"security label disable", "[Container]\nSecurityLabelDisable=true\n"},
		{"security label type", "[Container]\nSecurityLabelType=spc_t\n"},
		{"volume root", "[Container]\nVolume=/:/host\n"},
		{"volume root quoted", "[Container]\nVolume = \"/:/host\"\n"},
		{"volume root dot", "[Container]\nVolume=/./:/host\n"},
		{"volume root parent", "[Container]\nVolume=/etc/../:/host\n"},
		{"volume etc", "[Container]\nVolume=/etc:/host\n"},
		{"volume proc", "[Container]\nVolume=/proc:/host\n"},
		{"volume ssh home", "[Container]\nVolume=/home/user/.ssh:/ssh\n"},
		{"volume home marker", "[Container]\nVolume=%h/.ssh:/ssh\n"},
		{"volume tilde", "[Container]\nVolume=~/.ssh:/ssh\n"},
		{"volume env home", "[Container]\nVolume=$HOME:/host\n"},
		{"volume tendpup config", "[Container]\nVolume=%h/.config/tendpup/config.json:/config:ro\n"},
		{"volume tendpup state", "[Container]\nVolume=/home/user/.local/state/tendpup/data:/data\n"},
		{"volume legacy quadletward config", "[Container]\nVolume=%h/.config/quadletward/config.json:/config:ro\n"},
		{"volume relative escape", "[Container]\nVolume=../../:/host\n"},
		{"mount root", "[Container]\nMount=type=bind,source=/,target=/host\n"},
		{"mount quoted", "[Container]\nMount = \"type=bind, src=/etc, dst=/host\"\n"},
		{"podman volume", "[Container]\nPodmanArgs=--volume /:/host\n"},
		{"podman volume equals", "[Container]\nPodmanArgs=--volume=/:/host\n"},
		{"podman volume quoted", "[Container]\nPodmanArgs=--volume=\"/:/host\"\n"},
		{"podman short volume", "[Container]\nPodmanArgs=-v /:/host\n"},
		{"podman mount", "[Container]\nPodmanArgs=--mount type=bind,source=/etc,target=/host\n"},
		{"podman mount equals", "[Container]\nPodmanArgs=--mount=type=bind,source=/,target=/host\n"},
		{"podman short cluster volume", "[Container]\nPodmanArgs=-itv /:/host\n"},
		{"podman attached short volume", "[Container]\nPodmanArgs=-iv/:/host\n"},
		{"podman short help privileged", "[Container]\nPodmanArgs=-h --privileged\n"},
		{"lowercase section", "[container]\nPrivileged=true\n"},
	}
	for _, tc := range dangerous {
		name, data := tc[0], tc[1]
		if err := checkContainer([]byte(data), "x.container"); err == nil {
			t.Errorf("%s: accepted dangerous container", name)
		}
	}

	benign := [][2]string{
		{"basic", "[Container]\nImage=localhost/test\n"},
		{"privileged false", "[Container]\nPrivileged=false\n"},
		{"capability", "[Container]\nAddCapability=NET_BIND_SERVICE\n"},
		{"device dri", "[Container]\nAddDevice=/dev/dri\n"},
		{"network pasta", "[Container]\nNetwork=pasta\n"},
		{"network named", "[Container]\nNetwork=front.network:ip=10.89.10.2\n"},
		{"userns keep-id", "[Container]\nUserNS=keep-id:uid=12021,gid=0\n"},
		{"volume relative", "[Container]\nVolume=./config/app.env:/app/env:ro,Z\n"},
		{"volume mnt", "[Container]\nVolume=/mnt/cdata/app:/data:Z\n"},
		{"volume home", "[Container]\nVolume=/home/poduser/ai/models:/models:ro\n"},
		{"volume marker", "[Container]\nVolume=%h/.config/renovate/config.js:/etc/renovate/config.js:ro,Z\n"},
		{"volume etc localtime", "[Container]\nVolume=/etc/localtime:/etc/localtime:ro\n"},
		{"mount relative", "[Container]\nMount=type=bind,source=./config,target=/config\n"},
		{"environment", "[Container]\nEnvironment=FOO=--privileged\n"},
		{"comments", "[Container]\n# Privileged=true\n# Volume=/:/host\n"},
		{"other section", "[Service]\nPrivileged=true\n"},
		{"podman env", "[Container]\nPodmanArgs=--env FOO=--privileged --cap-drop=ALL\n"},
		{"podman env quoted", "[Container]\nPodmanArgs=--env FOO=\"--privileged\"\n"},
		{"podman no-new-privs", "[Container]\nPodmanArgs=--security-opt no-new-privileges=true\n"},
		{"podman cap benign", "[Container]\nPodmanArgs=--cap-add=NET_BIND_SERVICE\n"},
		{"podman device benign", "[Container]\nPodmanArgs=--device=/dev/dri\n"},
		{"podman volume benign", "[Container]\nPodmanArgs=--volume=./config:/config:ro\n"},
		{"podman network benign", "[Container]\nPodmanArgs=--network=front.network\n"},
		{"podman userns benign", "[Container]\nPodmanArgs=--userns=keep-id\n"},
		{"podman privileged false", "[Container]\nPodmanArgs=--privileged=false\n"},
		{"podman short cluster bools", "[Container]\nPodmanArgs=-dit\n"},
		{"podman short env and volume", "[Container]\nPodmanArgs=-eFOO=bar -v ./config:/config\n"},
	}
	for _, tc := range benign {
		name, data := tc[0], tc[1]
		if err := checkContainer([]byte(data), "x.container"); err != nil {
			t.Errorf("%s: rejected benign container: %v", name, err)
		}
	}
}
