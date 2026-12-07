/* M21 userland entry point and syscall shim.
 *
 * `main` is the Zig entry exported by m21.zig. The kernel enters `_start`
 * with a SysV-style stack, but this program takes no arguments, so the shim
 * only aligns the stack before the call.
 *
 * syscall(n, a1, a2, a3, a4, a5, a6)
 *   C ABI:    n=rdi a1=rsi a2=rdx a3=rcx a4=r8  a5=r9  a6=stack
 *   kernel:   n=rax a1=rdi a2=rsi a3=rdx a4=r10 a5=r8  a6=r9
 */

.section .text
.global _start
.type _start, @function
_start:
    xor %rbp, %rbp
    and $-16, %rsp
    call main
    mov %eax, %edi
    mov $2, %eax                 /* SYS_EXIT */
    int $0x80
1:  jmp 1b
.size _start, .-_start

.global syscall
.type syscall, @function
syscall:
    mov %rdi, %rax
    mov %rsi, %rdi
    mov %rdx, %rsi
    mov %rcx, %rdx
    mov %r8, %r10
    mov %r9, %r8
    mov 8(%rsp), %r9
    int $0x80
    ret
.size syscall, .-syscall
