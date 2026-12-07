# Userland and syscalls

**Purpose:** describe the ring-3 syscall ABI, the per-task file-descriptor
layer, user heap and anonymous mappings, and the freestanding Zig userland
program introduced in M21.

**Implementation status:** M21 is **IMPLEMENTED** and exercised by the QEMU
smoke test. File writes, directory streams, `fork`/`exec`, `munmap`, file-backed
`mmap`, and a general userland runtime are **PLANNED**.

## Entry and register convention

User code enters the kernel through the DPL3 gate for `int 0x80`
([`src/syscall.zig`](../../src/syscall.zig), vector 128). The interrupt stub has
already saved all general-purpose registers, so the dispatcher reads and writes
the saved frame directly. The convention matches Linux x86_64:

| Register | Meaning |
| --- | --- |
| `rax` | Syscall number on entry, result on return |
| `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9` | Arguments 1-6 |
| `rcx`, `r11` | Clobbered by the `int` instruction, not part of the ABI |
| `rax` | Negative error value on failure |

The shared constants live in
[`src/user_abi.zig`](../../src/user_abi.zig), which has no kernel imports and is
compiled both into the kernel and into the Zig userland program. That keeps the
syscall numbers, flags, error values, and `Stat` layout in one place.

Only user tasks may call the ABI: the dispatcher checks `task.is_user` and
rejects kernel tasks with `EINVAL`. Every pointer is copied through
`vmm.copyFromUser` / `vmm.copyToUser`, so a bad or non-canonical address returns
`EFAULT` instead of faulting the kernel.

## Syscall table

| Number | Name | Arguments | Result |
| --- | --- | --- | --- |
| 1 | `write` | `fd, buf, count` | Bytes written |
| 2 | `exit` | `status` | Does not return |
| 3 | `yield` | - | 0 |
| 4 | `sleep_ms` | `milliseconds` | 0 |
| 5 | `getpid` | - | Task ID |
| 6 | `open` | `path, flags` | File descriptor |
| 7 | `read` | `fd, buf, count` | Bytes read, 0 at EOF |
| 8 | `close` | `fd` | 0 |
| 9 | `fstat` | `fd, stat_out` | 0 |
| 10 | `lseek` | `fd, offset, whence` | New offset |
| 11 | `brk` | `address` | Current break |
| 12 | `mmap` | `addr, length, prot, flags, fd, offset` | Base address |
| 13 | `stat` | `path, stat_out` | 0 |

Errors are small negative values: `EBADSYS` (-1), `ENOENT` (-2), `EIO` (-5),
`EBADF` (-9), `ENOMEM` (-12), `EACCES` (-13), `EFAULT` (-14), `EINVAL` (-22),
`EMFILE` (-24), `EROFS` (-30), `ENAMETOOLONG` (-36), and `ENOSYS` (-38).

`read` and `write` copy through a 256-byte kernel buffer, so a large request is
split into several backend calls and a partial transfer is reported as the
number of bytes already moved.

## File descriptors

[`src/fd.zig`](../../src/fd.zig) stores a fixed 16-entry table directly inside
`sched.Task`. Opening a file never allocates; closing the last descriptor is a
slot reset. User tasks start with:

| Descriptor | Kind |
| --- | --- |
| 0 | Console input (currently EOF) |
| 1 | Console output |
| 2 | Console output |

`open` installs a `vfs.File` in the lowest free slot at or above 3. Each open
descriptor owns its own read/write offset, because `vfs.File` carries the
offset by value. `close` resets the slot. The table is reset when the task
finishes, so an exiting process cannot leak descriptors.

The console is writable and the VFS is not: a write to a regular file returns
`EROFS` unless the backend supplies a write function. `fd.Table.write` checks
`vfs.File.writable()` before calling the backend, so a read-only mount fails
loudly instead of silently discarding data.

`fstat` reports `stat_kind_file` or `stat_kind_console`; `stat` resolves a path
through the VFS. The 16-byte `abi.Stat` layout is:

```text
u64 size
u32 kind
u32 pad
```

`lseek` supports `SEEK_SET`, `SEEK_CUR`, and `SEEK_END` on regular files and
rejects console descriptors with `EINVAL`.

## User memory: `brk` and `mmap`

The loader keeps code and data below 16 MiB and the stack near 7 MiB. M21 adds
two higher user windows, defined in `user_abi.zig`:

| Window | Base | Size | Purpose |
| --- | --- | --- | --- |
| Heap | `0x0000_0000_1000_0000` (256 MiB) | 64 MiB | `brk` |
| Anonymous mappings | `0x0000_0000_4000_0000` (1 GiB) | 512 MiB | `mmap` |

Both windows stay below `vmm.user_max_address` (128 TiB) and above the loaded
image and stack.

`brk(0)` returns the current break. A non-zero request must stay inside the
heap window and may only grow the break; the pages between the old and new
page-aligned ends are allocated from the PMM, zero-filled, and mapped `RW+NX`
with the user bit. A request that cannot be satisfied returns `ENOMEM`, and the
break is left unchanged. Shrinking is accepted by lowering `brk_current` but
does not unmap pages.

`mmap` currently supports only anonymous private mappings
(`MAP_ANONYMOUS | MAP_PRIVATE`). With `addr == 0` it allocates the next range at
the anonymous base; with `MAP_FIXED` it requires a page-aligned address inside
the window and fails if any page is already mapped. Every page is fresh,
zero-filled, and `RW+NX`. The `prot` argument is accepted but ignored, and
file-backed mappings, `munmap`, and `mprotect` are not implemented; a
non-anonymous mapping returns `ENOSYS`.

## VFS write contract

[`src/fs/vfs.zig`](../../src/fs/vfs.zig) gained an optional backend
`write_fn`:

```zig
write_fn: ?*const fn (context, entry, offset, buffer) usize = null,
```

FAT and tar leave it null because both are read-only. `vfs.File.write` updates
the offset and grows `entry.size` when a backend writes past the old end, so a
future RAM filesystem can plug in without changing the descriptor layer. The
kernel does not yet have a writable root, which is why `open` with any write
flag returns `EROFS`.

## Zig userland fixture

[`src/user/m21.zig`](../../src/user/m21.zig) is a freestanding Zig program
linked at `0x400000`. It is not a libc: it declares the `syscall` shim, uses the
shared ABI constants, and provides its own `memcpy`/`memset`/`memmove`/`memcmp`
because Zig may lower slice operations to those symbols.

[`src/user/m21_start.S`](../../src/user/m21_start.S) provides `_start` and the
C-ABI-to-`int 0x80` shim. `_start` aligns the stack, calls `main`, and exits
through syscall 2. The shim moves `rdi/rsi/rdx/rcx/r8/r9` into
`rax/rdi/rsi/rdx/r10/r8` and reads the sixth argument from the stack, matching
the kernel convention.

[`src/user/m21.ld`](../../src/user/m21.ld) places `.text`, `.rodata`, and
`.data`/`.bss` in separate page-aligned `PT_LOAD` segments so the loader can
apply RX, RO+NX, and RW+NX. The resulting `m21.elf` is checked in and embedded
with `@embedFile`, like the older assembly fixtures. Regenerate all three
fixtures with:

```bash
export PATH=~/.local/opt/toolchain/zig-x86_64-linux-0.17.0:$PATH
bash tools/build-user.sh
```

The script compiles `m21.zig` with `zig build-obj -target x86_64-freestanding`
and links it with the host `as`/`ld`. `user_abi.zig` is passed as a Zig module
(`-Mabi=...`) because `@import` cannot escape the root module's directory.

## Test coverage

`selftestM21` in [`src/main.zig`](../../src/main.zig) spawns `m21.elf` through
the M17 process model, waits up to two seconds, requires exit status 0, reaps
the process, and checks that the process table is empty again. The user program
itself performs the detailed checks:

- `open("/HELLO.TXT")`, `fstat` size 15, read and compare the contents, seek to
  0, re-read, close, and verify the closed descriptor returns `EBADF`;
- a missing path returns `ENOENT`;
- `stat("/SUB/NESTED.TXT")` reports size 20;
- `brk` grows by two pages, both pages read as zero, and a written pattern reads
  back;
- anonymous `mmap` returns a page-aligned address above the mapping base, the
  pages are zero-filled, and writes survive a read-back;
- a write-mode `open` returns `EROFS`.

The smoke test asserts the serial markers:

```text
m21: user start
m21: user fd ok
m21: user stat ok
m21: user brk ok
m21: user mmap ok
m21: user checks passed
m21: user status=0 reap=reaped pid=...
selftest: M21 checks passed
```

## Limitations and planned work

- The VFS is read-only. A writable RAM filesystem and on-disk FAT writes are
  **PLANNED** for M22.
- There are no directory streams (`getdents`), permissions, or `chdir`; paths
  are absolute.
- Descriptors are not inherited because there is no `fork`/`exec`.
- `brk` does not shrink mappings and `mmap` has no `munmap` or `mprotect`.
- `mmap` is anonymous-only; file-backed mappings and shared mappings are
  **PLANNED**.
- Console input returns EOF; a line-oriented shell over the serial port is
  **PLANNED**.
- There is no signal, job-control, or thread model.
- The userland program is a single test image, not a reusable runtime or libc.

## Related documentation

- [Architecture overview](overview.md)
- [Scheduling and process lifecycle](scheduling.md)
- [Memory management](memory.md)
- [Storage and filesystems](storage.md)
- [Technical debt](../development/technical-debt.md)
- [Roadmap](../development/roadmap.md)
