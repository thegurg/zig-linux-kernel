//! Shared ring-3 ABI definitions.
//!
//! This file intentionally has no kernel imports so the same constants and
//! structures can be used by userland programs built for the freestanding
//! target. The kernel's syscall dispatcher and `src/user/*.zig` both import it.

pub const sys_write: u64 = 1;
pub const sys_exit: u64 = 2;
pub const sys_yield: u64 = 3;
pub const sys_sleep_ms: u64 = 4;
pub const sys_getpid: u64 = 5;
pub const sys_open: u64 = 6;
pub const sys_read: u64 = 7;
pub const sys_close: u64 = 8;
pub const sys_fstat: u64 = 9;
pub const sys_lseek: u64 = 10;
pub const sys_brk: u64 = 11;
pub const sys_mmap: u64 = 12;
pub const sys_stat: u64 = 13;
pub const sys_getdents: u64 = 14;
pub const sys_mkdir: u64 = 15;
pub const sys_unlink: u64 = 16;
pub const sys_spawn: u64 = 17;
pub const sys_wait: u64 = 18;
pub const sys_pipe: u64 = 19;
pub const sys_dup: u64 = 20;
pub const sys_dup2: u64 = 21;

/// `spawn` takes a descriptor-inheritance mask as its fourth argument. Zero
/// keeps the historical behavior: the child starts with fresh console stdio.
pub const spawn_default_fds: u64 = 0;

pub const error_badsys: i64 = -1;
pub const error_noent: i64 = -2;
pub const error_io: i64 = -5;
pub const error_2big: i64 = -7;
pub const error_noexec: i64 = -8;
pub const error_badf: i64 = -9;
pub const error_child: i64 = -10;
pub const error_again: i64 = -11;
pub const error_nomem: i64 = -12;
pub const error_acces: i64 = -13;
pub const error_fault: i64 = -14;
pub const error_exist: i64 = -17;
pub const error_notdir: i64 = -20;
pub const error_isdir: i64 = -21;
pub const error_inval: i64 = -22;
pub const error_mfile: i64 = -24;
pub const error_spipe: i64 = -29;
pub const error_rofs: i64 = -30;
pub const error_pipe: i64 = -32;
pub const error_nametoolong: i64 = -36;
pub const error_nosys: i64 = -38;
pub const error_notempty: i64 = -39;

pub const open_read_only: u32 = 0;
pub const open_write_only: u32 = 1;
pub const open_read_write: u32 = 2;
pub const open_create: u32 = 0x40;
pub const open_truncate: u32 = 0x200;
pub const open_append: u32 = 0x400;

pub const seek_set: u32 = 0;
pub const seek_cur: u32 = 1;
pub const seek_end: u32 = 2;

pub const prot_read: u32 = 1;
pub const prot_write: u32 = 2;
pub const prot_exec: u32 = 4;

pub const map_private: u32 = 0x02;
pub const map_fixed: u32 = 0x10;
pub const map_anonymous: u32 = 0x20;

pub const stdin: u32 = 0;
pub const stdout: u32 = 1;
pub const stderr: u32 = 2;

pub const stat_kind_file: u32 = 1;
pub const stat_kind_console: u32 = 2;
pub const stat_kind_directory: u32 = 3;
pub const stat_kind_pipe: u32 = 4;

/// File metadata returned by `fstat` and `stat`. Kept to 16 bytes so the
/// userland layout is stable and easy to check.
pub const Stat = extern struct {
    size: u64,
    kind: u32,
    pad: u32,
};

/// Header written by `getdents` before each variable-length name. The name
/// follows immediately and the whole record is padded to an 8-byte boundary.
pub const Dirent = extern struct {
    ino: u64,
    kind: u32,
    name_len: u32,

    pub fn size(self: Dirent) usize {
        return (16 + self.name_len + 7) & ~@as(usize, 7);
    }
};

pub const max_path = 128;
pub const max_fds = 16;
pub const max_args = 8;
pub const max_arg_len = 64;
pub const max_spawn_image = 64 * 1024;

/// Per-process user virtual ranges. The ELF loader keeps code and data low;
/// the heap and anonymous-mapping windows live between the image and the
/// process stack near 2 GiB.
pub const heap_base: u64 = 0x0000_0000_1000_0000;
pub const heap_size: u64 = 0x0000_0000_0400_0000; // 64 MiB
pub const mmap_base: u64 = 0x0000_0000_4000_0000;
pub const mmap_size: u64 = 0x0000_0000_2000_0000; // 512 MiB
