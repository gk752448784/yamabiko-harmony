// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

//go:build linux

package tun

import (
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

// FromFD wraps an externally created TUN file descriptor (e.g. from HarmonyOS
// VpnExtensionAbility's vpnConnection.create(config)) into a *Device.
// It duplicates fd so Device.Close() does not race with the platform VPN manager.
func FromFD(fd int, name string) (*Device, error) {
	if fd < 0 {
		return nil, fmt.Errorf("tun: invalid fd %d", fd)
	}
	dupFd, err := unix.Dup(fd)
	if err != nil {
		return nil, fmt.Errorf("tun: dup fd %d: %w", fd, err)
	}
	unix.CloseOnExec(dupFd)
	if err := unix.SetNonblock(dupFd, true); err != nil {
		_ = unix.Close(dupFd)
		return nil, fmt.Errorf("tun: set nonblock: %w", err)
	}
	if name == "" {
		name = "vpn-tun"
	}
	f := os.NewFile(uintptr(dupFd), name)
	raw, err := f.SyscallConn()
	if err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("tun: syscall conn: %w", err)
	}
	return device(f, raw, name), nil
}
