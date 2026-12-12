//! Storage bring-up shared by normal boot and the M18 selftest.
//!
//! The sequence is intentionally non-fatal: a machine without a legacy
//! virtio-blk device still boots, and the caller can inspect which layers came
//! up. The VFS is reset and mounted only once per call; a second call rebuilds
//! the same mounts from the current device state.

const pci = @import("drivers/pci.zig");
const virtio_blk = @import("drivers/virtio_blk.zig");
const fat = @import("fs/fat.zig");
const ramfs = @import("fs/ramfs.zig");
const tar = @import("fs/tar.zig");
const vfs = @import("fs/vfs.zig");
const initramfs = @import("initramfs.zig");
const user = @import("user.zig");

pub const Status = struct {
    pci_devices: usize = 0,
    ramfs: bool = false,
    virtio: bool = false,
    fat: bool = false,
    initramfs: bool = false,
    blk: ?virtio_blk.Info = null,
    virtio_error: ?anyerror = null,
    fat_error: ?anyerror = null,
    initramfs_bytes: usize = 0,
};

const motd = "welcome to zig-kernel\n";
const readme = "zig-kernel writable RAM root: /bin /etc /tmp /fat /initramfs\n";

var volume: fat.Volume = undefined;
var archive_data: []const u8 = &.{};

/// Install the embedded userland into the writable root. The same multicall
/// image is stored under each applet name; `argv[0]` selects the behaviour.
fn installUserland() void {
    _ = vfs.mkdir("/bin");
    _ = vfs.mkdir("/etc");
    _ = vfs.mkdir("/tmp");

    _ = ramfs.install("/bin/init", user.m22_elf);
    _ = ramfs.install("/bin/sh", user.m22_elf);
    _ = ramfs.install("/bin/ls", user.m22_elf);
    _ = ramfs.install("/bin/cat", user.m22_elf);
    _ = ramfs.install("/bin/echo", user.m22_elf);
    _ = ramfs.install("/bin/m22test", user.m22_elf);
    _ = ramfs.install("/bin/m23test", user.m22_elf);
    _ = ramfs.install("/etc/motd", motd);
    _ = ramfs.install("/README", readme);
}

pub fn init() Status {
    var status = Status{};
    status.pci_devices = pci.init();

    // The writable in-memory filesystem is always the root. Device-backed and
    // archive filesystems are mounted below it as read-only volumes.
    vfs.reset();
    ramfs.reset();
    status.ramfs = vfs.mount("/", ramfs.backend());
    // Mount-point directories are real nodes in the root so directory listings
    // show the mounted volumes even though `open` resolves through the mount.
    _ = vfs.mkdir("/fat");
    _ = vfs.mkdir("/initramfs");
    installUserland();

    if (initramfs.find()) |found| {
        archive_data = found.data;
        status.initramfs = vfs.mount("/initramfs", tar.vfsBackend(&archive_data));
        status.initramfs_bytes = found.data.len;
    }

    if (pci.find(pci.virtio_vendor_id, pci.virtio_legacy_blk_device_id) == null) {
        return status;
    }

    const info = virtio_blk.init() catch |err| {
        status.virtio_error = err;
        return status;
    };
    status.virtio = true;
    status.blk = info;

    fat.mount(&volume, virtio_blk.blockDevice()) catch |err| {
        status.fat_error = err;
        return status;
    };
    status.fat = true;
    _ = vfs.mount("/fat", fat.vfsBackend(&volume));

    return status;
}

pub fn fatVolume() ?*fat.Volume {
    return &volume;
}

pub fn archive() ?[]const u8 {
    if (archive_data.len == 0) return null;
    return archive_data;
}
