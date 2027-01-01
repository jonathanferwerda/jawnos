// Ring-3 JawnOS network service (`docs/j-kernel.md` Slice 4): a small native
// user-space process that binds the virtio-net driver service, opens a
// capability-gated UDP socket endpoint on the kernel-issued port, receives the
// request datagram the kernel delivers to that endpoint, answers it with the
// reply payload, and proves a send without the network capability is refused.
//
// The kernel embeds this source with `global_asm!(include_str!(..))` in
// `kernel/crates/j-core/src/net_service.rs`, copies the bytes into the user
// code page and starts it at CPL 3 with `rdi` = the data page VA.
//
// Data page layout (byte offsets; the kernel prefills the facts and reads the
// results from the same page):
//    0  u64  SYS_NET_BIND result          (0 = bound)
//    8  u64  SYS_NET_SOCKET result        (0 = listening)
//   16  u64  SYS_NET_RECV result          (request payload length)
//   32  u64  SYS_NET_SEND result          (reply frame length)
//   40  u64  SYS_NET_SEND without caps    (must be -11 = E_NO_CAPABILITY)
//   48  u64  stage (1 bound, 2 listening, 3 received, 4 replied, 5 done)
//   56  u64  spin counter
//   64  u64  fact: net device index
//   72  u64  fact: capability bits (CAP_NET_SERVICE)
//   80  u64  fact: socket port
//   88  u64  fact: reply payload length
//  128  bytes received request payload (written by SYS_NET_RECV)
//  256  bytes reply payload ("J-NET-ACK", prefilled by the kernel)
//
// Syscall ABI (vector 0x80; rax = number, rdi/rsi/rdx/r10 = arguments):
//   10 SYS_NET_BIND   rdi = device index, r10 = caps
//   11 SYS_NET_SOCKET rdi = port, rsi = protocol (0 = UDP), r10 = caps
//   12 SYS_NET_RECV   rdi = user out VA, r10 = caps
//   13 SYS_NET_SEND   rdi = user payload VA, rsi = length, r10 = caps
	.section .text

	.p2align 4
	.global j_net_service_program
	.global j_net_service_program_end
j_net_service_program:
	mov r12, rdi
	// Bind the virtio-net driver service (device index, capability bits).
	mov eax, 10
	mov rdi, [r12 + 64]
	mov r10, [r12 + 72]
	int 0x80
	mov [r12 + 0], rax
	mov qword ptr [r12 + 48], 1
	// Open the capability-gated UDP endpoint on the kernel-assigned port.
	mov eax, 11
	mov rdi, [r12 + 80]
	xor esi, esi
	mov r10, [r12 + 72]
	int 0x80
	mov [r12 + 8], rax
	mov qword ptr [r12 + 48], 2
.Lnet_recv:
	// Wait for the kernel to deliver the request datagram to the endpoint.
	mov eax, 12
	lea rdi, [r12 + 128]
	mov r10, [r12 + 72]
	int 0x80
	mov [r12 + 16], rax
	test rax, rax
	jns .Lnet_answered
	// Empty ring: yield and poll again.
	mov eax, 0
	int 0x80
	jmp .Lnet_recv
.Lnet_answered:
	mov qword ptr [r12 + 48], 3
	// Answer the request with the capability-gated reply.
	mov eax, 13
	lea rdi, [r12 + 256]
	mov rsi, [r12 + 88]
	mov r10, [r12 + 72]
	int 0x80
	mov [r12 + 32], rax
	mov qword ptr [r12 + 48], 4
	// The same send without the capability must be refused.
	mov eax, 13
	lea rdi, [r12 + 256]
	mov rsi, [r12 + 88]
	xor r10d, r10d
	int 0x80
	mov [r12 + 40], rax
	mov qword ptr [r12 + 48], 5
.Lnet_spin:
	inc qword ptr [r12 + 56]
	jmp .Lnet_spin
j_net_service_program_end:
