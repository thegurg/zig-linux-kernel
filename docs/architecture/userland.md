# Userland and syscalls

**Purpose:** describe the ring-3 syscall ABI, the per-task file-descriptor
layer, pipes and descriptor inheritance, directory streams, process creation and
waiting, user heap and anonymous mappings, and the freestanding multicall Zig
userland introduced in M22 and extended in M23.

**Implementation status:** M21, M22, and M23 are **IMPLEMENTED** and exercised by
the QEMU smoke test and an interactive serial shell. `fork`/`exec`, signals,
`munmap`, file-backed `mmap`, and a general userland runtime remain **PLANNED**.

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
| 14 | `getdents` | `fd, buf, count` | Bytes written |
| 15 | `mkdir` | `path` | 0 |
| 16 | `unlink` | `path` | 0 |
| 17 | `spawn` | `path, argv, argc, inherit_mask` | Encoded process handle |
| 18 | `wait` | `handle, timeout_ms` | Exit status, or `EAGAIN` on timeout |
| 19 | `pipe` | `fds_out` | 0; writes `[read_fd, write_fd]` |
| 20 | `dup` | `fd` | Lowest free descriptor |
| 21 | `dup2` | `old_fd, new_fd` | `new_fd` |

The fourth `spawn` argument lives in `r10`. A zero mask preserves the pre-M23
behaviour and gives the child fresh console stdio; otherwise each set bit selects
a parent descriptor to clone into the same number in the child.

Errors are small negative values: `EBADSYS` (-1), `ENOENT` (-2), `EIO` (-5),
`E2BIG` (-7), `ENOEXEC` (-8), `EBADF` (-9), `ECHILD` (-10), `EAGAIN` (-11),
`ENOMEM` (-12), `EACCES` (-13), `EFAULT` (-14), `EEXIST` (-17), `ENOTDIR` (-20),
`EISDIR` (-21), `EINVAL` (-22), `EMFILE` (-24), `ESPIPE` (-29), `EROFS` (-30),
`EPIPE` (-32), `ENAMETOOLONG` (-36), `ENOSYS` (-38), and `ENOTEMPTY` (-39).

`read` and `write` copy through a 256-byte kernel buffer, so a large request is
split into several backend calls and a partial transfer is reported as the
number of bytes already moved. Pipes are the exception on the write side: a
blocking write retries until the whole request is accepted or the pipe fails.

## File descriptors

[`src/fd.zig`](../../src/fd.zig) stores a fixed 16-entry table directly inside
`sched.Task`. Opening a file never allocates; closing the last descriptor is a
slot reset. User tasks start with:

| Descriptor | Kind |
| --- | --- |
| 0 | Console input (blocking) |
| 1 | Console output |
| 2 | Console output |

`open` installs a `vfs.File` in the lowest free slot at or above 3. Each open
descriptor owns its own read/write offset, because `vfs.File` carries the
offset by value. `dup` copies that value, so the duplicate gets an independent
offset rather than POSIX's shared file description; the divergence is recorded
in [technical debt](../development/technical-debt.md). `dup2` closes the target
first, is a no-op when `old_fd == new_fd`, and can redirect 0/1/2 for shell
save/restore sequences. `close` resets the slot. The table is reset when the
task finishes, so an exiting process cannot leak descriptors.

`fd.Table.read` rejects descriptors opened write-only with `EBADF` and rejects
directory descriptors with `EISDIR`. Console input is non-blocking at this
layer: it drains the UART RX buffer and returns zero when no byte is available.
`handleRead` turns that into blocking behaviour for fd 0 by sleeping 10 ms and
polling again; regular files keep the usual short-read/EOF semantics.

Writes are checked symmetrically: a read-only descriptor returns `EBADF`, a
backend without `write_fn` returns `EROFS`, and a directory returns `EISDIR`.
Open flags select the access mode, `O_CREAT`, `O_TRUNC`, and `O_APPEND`; create
and truncate are refused with `EROFS` on read-only mounts.

### Pipes

[`src/pipe.zig`](../../src/pipe.zig) owns a fixed pool of 16 pipes, each with a
4 KiB ring buffer from [`src/pipe_ring.zig`](../../src/pipe_ring.zig). A pipe
carries independent reader and writer reference counts. Descriptors hold those
references: `dup`, `dup2`, and `spawn` inheritance retain an end, while `close`
and process teardown release it. The pipe returns to the pool when both counts
reach zero, so a blocked reader always keeps its object alive.

`pipe` installs a read end and a write end in the lowest free slots, so a
typical first pipe uses fds 3 and 4. Reads return zero at EOF once the last
writer is closed. Writes return `EPIPE` once the last reader is closed; there is
no `SIGPIPE`. Both calls are non-blocking inside the pipe layer: they return
`EAGAIN` when the caller should retry, and the syscall layer sleeps 10 ms before
retrying. This matters because syscalls run with interrupts disabled on the
calling CPU; a busy loop would starve the timer that wakes the peer.

`fstat` reports `stat_kind_file`, `stat_kind_console`, `stat_kind_directory`, or
`stat_kind_pipe`; `stat` resolves a path through the VFS. The 16-byte `abi.Stat`
layout is:

```text
u64 size
u32 kind
u32 pad
```

`lseek` supports `SEEK_SET`, `SEEK_CUR`, and `SEEK_END` on regular files,
returns `ESPIPE` for pipes, and rejects console descriptors with `EINVAL`.
`getdents` accepts only file-table directory descriptors and returns `ENOTDIR`
for pipes and the console.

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

## Directories and the VFS contract

[`src/fs/vfs.zig`](../../src/fs/vfs.zig) carries an explicit entry kind
(`.file` or `.directory`) and optional backend hooks:

```zig
write_fn, create_fn, unlink_fn, truncate_fn, readdir_fn
```

`vfs.File.write/truncate/readdir`, `vfs.create`, `vfs.mkdir`, and `vfs.unlink`
route to those hooks. A backend that leaves a hook null is read-only for that
operation; the syscall layer checks `vfs.writable`, `vfs.creatable`, and
`vfs.removable` first so the caller receives `EROFS` instead of a silent
failure.

[`src/fs/ramfs.zig`](../../src/fs/ramfs.zig) implements all five hooks for the
writable root. FAT and tar leave them null and remain read-only volumes.
`getdents` consumes the descriptor offset as a directory index and writes
`abi.Dirent` headers followed by names padded to eight bytes:

```text
u64 ino
u32 kind
u32 name_len
u8  name[name_len]
u8  pad[...]
```

`mkdir` creates an explicit directory node, `unlink` removes a file or an empty
directory, and `stat`/`fstat` report the directory kind. Reads and writes on a
directory descriptor return `EISDIR`.

## Process control

`spawn` reads an ELF image from the VFS (at most 64 KiB), copies up to eight
NUL-terminated argument strings of at most 64 bytes each from user memory, and
starts a joinable scheduler task through [`src/process.zig`](../../src/process.zig).
The return value encodes a 32-bit pid and a 32-bit generation; `wait` validates
both parts and returns `ECHILD` for a stale or unknown handle.

The `r10` inherit mask selects parent descriptors to clone. A zero mask gives
the child fresh console stdio, preserving the pre-M23 behavior; any other mask
must stay below 16 bits and may only select open descriptors, otherwise `spawn`
fails with `EBADF`. `process.spawn` builds the child table before the task is
created and releases every retained pipe end if image loading or task creation
fails. This explicit selection is what lets a pipeline stage inherit only the
pipe ends it needs, which is required for EOF propagation.

`wait` polls the scheduler task state. A finite timeout is capped at 60 seconds;
a zero timeout waits indefinitely. The wait loop sleeps for one tick between
checks. Sleeping is important rather than cosmetic: the caller is inside a
syscall with interrupts disabled, so a busy `yield` loop would keep the CPU
from reaching its idle task and could starve the timer that must wake a blocked
child. On success `wait` reaps the process and returns its exit status. Because
the return value is a plain `i64`, a negative child status is not
distinguishable from a syscall error.

## Zig userland

[`src/user/m22.zig`](../../src/user/m22.zig) is a freestanding multicall Zig
program linked at `0x400000`. It is not a libc: it declares the `syscall` shim,
uses the shared ABI constants, and provides its own
`memcpy`/`memset`/`memmove`/`memcmp` because Zig may lower slice operations to
those symbols. It selects an applet from `argv[0]`:

| Applet | Behavior |
| --- | --- |
| `init` | Spawns `/bin/sh`, waits, reports the exit status, and restarts the shell. |
| `sh` | Line-oriented shell with `help`, `echo`, `exit`, `ls`, and `cat`; supports pipelines, redirection, and `sh -c <command>`. |
| `ls` | Lists a directory through `getdents`, marking directories with `/`. |
| `cat` | Copies each path to fd 1; with no path it copies standard input. |
| `echo` | Writes its arguments to fd 1, so it can run inside a pipeline. |
| `m22test` | Exercises the RAM root, directory stream, spawn/wait, and read-only mount checks. |
| `m23test` | Exercises pipes, `dup`/`dup2`, blocking transfer, and shell pipelines/redirection. |

All applets are links to the same `m22.elf` image; the image and file names are
kept from M22 even though the multicall program now covers both milestones.

The shell tokenizer understands spaces, tabs, `|`, `<`, `>`, and `>>`. It
supports at most four pipeline stages and eight arguments per stage. Each stage
resolves through `/bin/`; the builtins `help`, `exit`, and `echo` can be used
alone or with redirection, and `echo` also exists as an applet so it can appear
in a pipeline. Other builtins in a pipeline are rejected. The shell spawns each
stage with an explicit `0b111` mask, closes its own pipe ends immediately after
the spawn, and restores the saved descriptors, so the last writer's exit
produces EOF for the next stage. Input redirection is limited to the first
stage and output redirection to the last stage. Metacharacters delimit words, so
`echo hi\|cat>/tmp/x` parses the same as the spaced form. There is no quoting,
variable expansion, `&&`/`||`, or background `&`.

[`src/user/m22_start.S`](../../src/user/m22_start.S) provides `_start` and the
C-ABI-to-`int 0x80` shim. `_start` aligns the stack, calls `main`, and exits
through syscall 2. The shim moves `rdi/rsi/rdx/rcx/r8/r9` into
`rax/rdi/rsi/rdx/r10/r8` and reads the sixth argument from the stack, matching
the kernel convention.

[`src/user/m22.ld`](../../src/user/m22.ld) places `.text`, `.rodata`, and
`.data`/`.bss` in separate page-aligned `PT_LOAD` segments so the loader can
apply RX, RO+NX, and RW+NX. The resulting `m22.elf` is checked in and embedded
with `@embedFile`, like the older assembly fixture. Regenerate all fixtures
with:

```bash
export PATH=~/.local/opt/toolchain/zig-x86_64-linux-0.17.0:$PATH
bash tools/build-user.sh
```

The script compiles each Zig program with
`zig build-obj -target x86_64-freestanding` and links it with the host
`as`/`ld`. `user_abi.zig` is passed as a Zig module (`-Mabi=...`) because
`@import` cannot escape the root module's directory.

On normal boot the kernel loads `/bin/init` from the RAM root. `init` spawns
`/bin/sh`, so the serial console becomes an interactive userland shell; if the
image cannot be loaded or spawned, the kernel falls back to its in-kernel
shell.

## Test coverage

`selftestM21` in [`src/main.zig`](../../src/main.zig) spawns `m21.elf` through
the M17 process model, waits up to two seconds, requires exit status 0, reaps
the process, and checks that the process table is empty again. The user program
itself performs the detailed checks:

- `open("/fat/HELLO.TXT")`, `fstat` size 15, read and compare the contents,
  seek to 0, re-read, close, and verify the closed descriptor returns `EBADF`;
- a missing path returns `ENOENT`;
- `stat("/fat/SUB/NESTED.TXT")` reports size 20;
- `brk` grows by two pages, both pages read as zero, and a written pattern reads
  back;
- anonymous `mmap` returns a page-aligned address above the mapping base, the
  pages are zero-filled, and writes survive a read-back;
- a write-mode `open` returns `EROFS` for the read-only FAT volume.

`selftestM22` spawns `m22.elf` as `m22test` and checks the writable root and
userland paths. The program creates, writes, reads, stats, appends to, truncates,
lists, and unlinks `/tmp/...`, verifies that `/fat` still rejects writes, and
spawns `/bin/cat` and `/bin/ls` through `spawn`/`wait`.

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
selftest: checking M22 writable root and user shell
m22: user start
m22: fs create ok
m22: fs write ok
m22: fs read ok
m22: fs stat ok
m22: fs append ok
m22: fs truncate ok
m22: fs readdir ok
m22: fs unlink ok
m22: fs rofs ok
m22: spawn cat ok
m22: spawn ls ok
m22: spawn ok
m22: checks passed
m22: root mounts=3 applet_bytes=... status=0 reap=reaped pid=...
selftest: M22 checks passed
```

`selftestM23` spawns `/bin/m23test` and checks pipes and descriptor
inheritance end to end. The program performs a same-process pipe round trip,
verifies EOF after the last writer closes and `EPIPE` after the last reader
closes, redirects stdout with `dup2` and restores it, pushes 8 KiB through a
pipe into a spawned `sh -c "cat > ..."` (forcing blocking writes), and runs
pipeline and redirection commands through the shell. The smoke test also checks
that no pipes remain allocated afterward:

```text
selftest: checking M23 pipes and descriptor inheritance
m23: user start
m23: pipe roundtrip ok
m23: pipe eof ok
m23: pipe epipe ok
m23: dup2 redirect ok
m23: pipe blocking ok
m23: shell pipeline ok
m23: shell redirection ok
m23: checks passed
m23: applet_bytes=... status=0 reap=reaped pid=... pipes=0
selftest: M23 checks passed
```

The host tests also cover the pipe ring directly: empty/full transitions, byte
order across wrap, and zero-length operations.

## Limitations and planned work

- The writable root is an in-memory filesystem, so all writes are lost on
  reboot. FAT writes, persistence, rename, and link counts are **PLANNED**.
- The RAM filesystem is flat and bounded: 64 nodes, 128-byte paths, 63-byte
  names, and 64 KiB per file. There are no permissions or `chdir`, and paths are
  absolute.
- There is no `fork`/`exec`; processes are created only by loading an ELF image
  with `spawn`. There is no signal or job-control model, so pipes have no
  `SIGPIPE` delivery and the shell has no background `&`.
- The pipe pool is fixed at 16 pipes of 4 KiB each. A process waiting on a full
  or empty pipe polls in 10 ms sleeps instead of using per-pipe wait queues.
- `dup` copies a file's offset instead of sharing the file description, which
  diverges from POSIX for regular files; pipe ends still share the pipe object.
- `brk` does not shrink mappings and `mmap` has no `munmap` or `mprotect`.
- `mmap` is anonymous-only; file-backed mappings and shared mappings are
  **PLANNED**.
- Console input blocks by polling the UART in 10 ms sleeps rather than by an
  interrupt-driven TTY or line discipline. `cat` with no path therefore exits
  at the first empty console read instead of reading interactively.
- The userland is a small multicall image, not a reusable runtime or libc. The
  shell has no quoting or variable expansion.

## Related documentation

- [Architecture overview](overview.md)
- [Scheduling and process lifecycle](scheduling.md)
- [Memory management](memory.md)
- [Storage and filesystems](storage.md)
- [Technical debt](../development/technical-debt.md)
- [Roadmap](../development/roadmap.md)
