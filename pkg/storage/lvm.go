// Copyright (C) 2023-2026  Red Hat, Inc.
//
// Example of direct LVM management without DBus
// This is a better approach for production CSI drivers

package storage

import (
	"fmt"
	"strings"

	"k8s.io/klog/v2"
)

// LVMManager handles LVM operations by executing commands on the host
type LVMManager struct {
	executor Executor
}

// NewLVMManager creates a new LVM manager
func NewLVMManager(executor Executor) *LVMManager {
	return &LVMManager{
		executor: executor,
	}
}

// execCommand runs a command via the manager's executor, which handles
// nsenter transparently when running in a container
func (m *LVMManager) execCommand(name string, args ...string) (string, error) {
	klog.V(4).Infof("Executing: %s %v", name, args)
	return m.executor.Run(name, args...)
}

// VolumeGroupExists reports whether a volume group exists on the host
func (m *LVMManager) VolumeGroupExists(vgName string) (bool, error) {
	output, err := m.execCommand("vgs",
		"--noheadings",
		"-o", "vg_name",
		vgName,
	)
	if err != nil {
		// lvm tools exit with status 5 when the requested object does not
		// exist; the wrapped error carries the exit status and stderr.
		// A missing lvm binary is a real error, not an absent VG.
		msg := err.Error()
		if strings.Contains(msg, "executable file not found") {
			return false, err
		}
		if strings.Contains(msg, "exit status 5") || strings.Contains(msg, "not found") {
			return false, nil
		}
		return false, fmt.Errorf("failed to check VG existence: %w", err)
	}

	return strings.Contains(output, vgName), nil
}

// CreateVolumeGroup creates an LVM volume group
func (m *LVMManager) CreateVolumeGroup(vgName string, devices []string) error {
	klog.Infof("Creating volume group %s on devices %v", vgName, devices)

	// Initialize physical volumes
	for _, dev := range devices {
		if _, err := m.execCommand("pvcreate", "-f", dev); err != nil {
			return fmt.Errorf("failed to create PV on %s: %w", dev, err)
		}
	}

	// Create volume group
	args := append([]string{vgName}, devices...)
	if _, err := m.execCommand("vgcreate", args...); err != nil {
		return fmt.Errorf("failed to create VG %s: %w", vgName, err)
	}

	return nil
}

// CreateLogicalVolume creates an LVM logical volume
func (m *LVMManager) CreateLogicalVolume(vgName, lvName, size string) (string, error) {
	klog.Infof("Creating LV %s/%s with size %s", vgName, lvName, size)

	// Create the LV
	_, err := m.execCommand("lvcreate",
		"-n", lvName,
		"-L", size,
		vgName,
	)
	if err != nil {
		return "", fmt.Errorf("failed to create LV: %w", err)
	}

	// Return device path
	devicePath := fmt.Sprintf("/dev/%s/%s", vgName, lvName)
	return devicePath, nil
}

// CreateFilesystem creates a filesystem on a device
func (m *LVMManager) CreateFilesystem(device, fsType string) error {
	klog.Infof("Creating %s filesystem on %s", fsType, device)

	var cmd string
	var args []string

	switch fsType {
	case "xfs":
		cmd = "mkfs.xfs"
		args = []string{"-f", device}
	case "ext4":
		cmd = "mkfs.ext4"
		args = []string{"-F", device}
	case "btrfs":
		cmd = "mkfs.btrfs"
		args = []string{"-f", device}
	default:
		return fmt.Errorf("unsupported filesystem type: %s", fsType)
	}

	if _, err := m.execCommand(cmd, args...); err != nil {
		return fmt.Errorf("failed to create %s filesystem: %w", fsType, err)
	}

	return nil
}

// DeleteLogicalVolume deletes an LVM logical volume
func (m *LVMManager) DeleteLogicalVolume(vgName, lvName string) error {
	klog.Infof("Deleting LV %s/%s", vgName, lvName)

	lvPath := fmt.Sprintf("%s/%s", vgName, lvName)
	_, err := m.execCommand("lvremove", "-f", lvPath)
	if err != nil {
		return fmt.Errorf("failed to delete LV: %w", err)
	}

	return nil
}

// GetVolumeGroupSize returns the size and free space of a VG
func (m *LVMManager) GetVolumeGroupSize(vgName string) (total, free int64, err error) {
	// Use vgs command with specific format
	output, err := m.execCommand("vgs",
		"--noheadings",
		"--units", "b",
		"--nosuffix",
		"-o", "vg_size,vg_free",
		vgName,
	)
	if err != nil {
		return 0, 0, fmt.Errorf("failed to get VG size: %w", err)
	}

	// Parse output: "  total_bytes  free_bytes"
	fields := strings.Fields(output)
	if len(fields) < 2 {
		return 0, 0, fmt.Errorf("unexpected vgs output: %s", output)
	}

	fmt.Sscanf(fields[0], "%d", &total)
	fmt.Sscanf(fields[1], "%d", &free)

	return total, free, nil
}

// GetLogicalVolumeSize returns the size of a logical volume in bytes
func (m *LVMManager) GetLogicalVolumeSize(vgName, lvName string) (int64, error) {
	output, err := m.execCommand("lvs",
		"--noheadings",
		"--units", "b",
		"--nosuffix",
		"-o", "lv_size",
		fmt.Sprintf("%s/%s", vgName, lvName),
	)
	if err != nil {
		return 0, fmt.Errorf("failed to get LV size: %w", err)
	}

	var size int64
	if _, err := fmt.Sscanf(strings.TrimSpace(output), "%d", &size); err != nil {
		return 0, fmt.Errorf("unexpected lvs output %q: %w", output, err)
	}
	return size, nil
}

// LVInfo describes a logical volume
type LVInfo struct {
	Name string
	Size int64
	// Pool is true for thin pools and other pool devices, which are
	// driver infrastructure rather than provisioned volumes
	Pool bool
}

// ListLogicalVolumes lists the logical volumes in a volume group, in
// report order. Pool devices are flagged so callers can skip them.
func (m *LVMManager) ListLogicalVolumes(vgName string) ([]LVInfo, error) {
	output, err := m.execCommand("lvs",
		"--noheadings",
		"--units", "b",
		"--nosuffix",
		"-o", "lv_name,lv_size,lv_attr",
		vgName,
	)
	if err != nil {
		return nil, fmt.Errorf("failed to list LVs: %w", err)
	}

	var vols []LVInfo
	for _, line := range strings.Split(strings.TrimSpace(output), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 3 {
			continue
		}
		var size int64
		fmt.Sscanf(fields[1], "%d", &size)
		attr := fields[2]
		vols = append(vols, LVInfo{
			Name: fields[0],
			Size: size,
			// lv_attr first byte 't' = thin pool (other pool types also
			// carry the 't' state in newer lvm; this is a prototype filter)
			Pool: strings.HasPrefix(attr, "t"),
		})
	}
	return vols, nil
}

// DeviceIsAvailable reports whether a device is safe to use as a physical
// volume: it must exist, and neither the device nor any partition of it may
// be mounted. This is the guard that stops a mistyped storage class
// parameter from destroying the root disk.
func (m *LVMManager) DeviceIsAvailable(device string) (bool, error) {
	// lsblk fails on nonexistent devices
	if _, err := m.execCommand("lsblk", "-n", "-o", "NAME", device); err != nil {
		return false, nil
	}
	// device must be a whole disk or loop device, not a partition of one
	output, err := m.execCommand("lsblk", "-nrp", "-o", "TYPE", device)
	if err != nil {
		return false, fmt.Errorf("failed to inspect device %s: %w", device, err)
	}
	deviceType := strings.TrimSpace(strings.Split(output, "\n")[0])
	if deviceType != "disk" && deviceType != "loop" {
		return false, nil
	}
	// no mountpoint on the device or any of its children (covers the root
	// disk, whose partitions are mounted)
	output, err = m.execCommand("lsblk", "-nrp", "-o", "MOUNTPOINT", device)
	if err != nil {
		return false, fmt.Errorf("failed to check mountpoints of %s: %w", device, err)
	}
	for _, line := range strings.Split(output, "\n") {
		if strings.TrimSpace(line) != "" {
			return false, nil
		}
	}
	return true, nil
}
func (m *LVMManager) VolumeExists(vgName, lvName string) (bool, error) {
	lvPath := fmt.Sprintf("%s/%s", vgName, lvName)
	_, err := m.execCommand("lvs", lvPath)
	if err != nil {
		// lvm tools exit with status 5 when the requested object does not
		// exist; the wrapped error carries the exit status and stderr.
		// A missing lvm binary is a real error, not an absent volume.
		msg := err.Error()
		if strings.Contains(msg, "executable file not found") {
			return false, err
		}
		if strings.Contains(msg, "exit status 5") || strings.Contains(msg, "not found") {
			return false, nil
		}
		return false, err
	}
	return true, nil
}

// ResizeVolume expands a logical volume and its filesystem
func (m *LVMManager) ResizeVolume(vgName, lvName, newSize string) error {
	klog.Infof("Resizing LV %s/%s to %s", vgName, lvName, newSize)

	lvPath := fmt.Sprintf("%s/%s", vgName, lvName)

	// Resize the LV
	_, err := m.execCommand("lvextend", "-L", newSize, lvPath)
	if err != nil {
		return fmt.Errorf("failed to resize LV: %w", err)
	}

	// Resize the filesystem (works for xfs and ext4)
	devicePath := fmt.Sprintf("/dev/%s", lvPath)
	if _, err := m.execCommand("resize2fs", devicePath); err != nil {
		// Try xfs_growfs if resize2fs failed (likely XFS)
		if _, err := m.execCommand("xfs_growfs", devicePath); err != nil {
			return fmt.Errorf("failed to resize filesystem: %w", err)
		}
	}

	return nil
}
