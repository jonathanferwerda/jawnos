# tests-for: kernel/Cargo.lock kernel/crates/j-media/Cargo.toml kernel/crates/j-media/src/lib.rs kernel/crates/j-media/src/dac.rs kernel/crates/j-media-router/Cargo.toml kernel/crates/j-media-router/src/lib.rs kernel/crates/j-media-router/tests/pipelines.rs kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/media.rs kernel/crates/j-core/src/ring3.rs kernel/crates/j-core/src/lib.rs engine/crates/jawn-audio-core/src/media_service.rs engine/crates/jawn-video/src/media_service.rs engine/crates/jawn-audio-core/src/lib.rs engine/crates/jawn-video/src/lib.rs scripts/j_kernel.pl docs/j-kernel.md
# covers:    J slice 6 remainder (job 00001344): the kernel media mechanism
#            (j-core/src/media.rs, syscalls 17-24 with CAP_MEDIA, the router
#            and buffer table, audio DMA ring, media clock, device power) and
#            the ring-3 audio/video services proof over QEMU (--media mode:
#            endpoints, edges, zero-copy routing with read grants, capture
#            consent mic-only, RT audio service playing 64 frames of the DMA
#            ring, device power suspend/resume).

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $media = read_file("$root/kernel/crates/j-core/src/media.rs");
unlike($media, qr/```|<think|jawnos_write|Oops careful/, 'media.rs carries no stray prose or tool-call fragment');
like($media, qr/pub const CAP_MEDIA: u32 = 0x0010_0000;/, 'CAP_MEDIA gates the media syscalls');
for my $nr (17 .. 24) {
	like($media, qr/pub const SYS_[A-Z_]+: u64 = $nr;/, "media syscall $nr is pinned");
}
like($media, qr/pub fn sys_endpoint\(/, 'the endpoint register syscall exists');
like($media, qr/pub fn sys_connect\(/, 'the connect syscall exists');
like($media, qr/pub fn sys_buffer\(/, 'the buffer syscall exists');
like($media, qr/pub fn sys_route\(/, 'the route syscall exists');
like($media, qr/pub fn sys_check\(/, 'the consumer check syscall exists');
like($media, qr/pub fn sys_ring\(/, 'the DMA ring syscall exists');
like($media, qr/pub fn sys_ring_push\(/, 'the ring push syscall exists');
like($media, qr/pub fn sys_capture\(/, 'the capture grant syscall exists');
like($media, qr/fn endpoint_kind\(/, 'endpoint kinds are mapped');
like($media, qr/fn capture_device\(/, 'capture devices are mapped');
like($media, qr/j_media_audio_program:/, 'the ring-3 audio service is embedded');
like($media, qr/j_media_video_program:/, 'the ring-3 video service is embedded');
like($media, qr/\.allow_service\(MEDIA_SERVICE_AUDIO as u16, CaptureDevice::Microphone\)/, 'the privacy gate consents the microphone to the audio service only');
like($media, qr/base_priority != priority::PRIO_MEDIA_RT/, 'the audio service is real-time class');
like($media, qr/PRIO_KERNEL/, 'the proof thread runs in the mechanism band');
like($media, qr/J: media endpoints=/, 'the endpoints marker is printed');
like($media, qr/J: media done ok/, 'the done marker is printed');
like($media, qr/J: media FAIL/, 'and a bounded failure marker');
like($media, qr/J: media audio class=rt priority=/, 'the RT audio line is printed');
like($media, qr/J: media capture device=mic service=1 granted=1/, 'the authorised capture marker is printed');
my $ring3 = read_file("$root/kernel/crates/j-core/src/ring3.rs");
for my $name (qw(SYS_MEDIA_ENDPOINT SYS_MEDIA_CONNECT SYS_MEDIA_BUFFER SYS_MEDIA_ROUTE SYS_MEDIA_CHECK SYS_MEDIA_RING SYS_MEDIA_RING_PUSH SYS_MEDIA_CAPTURE)) {
	like($ring3, qr/pub const $name: u64 = \d+;/, "ring3 dispatches $name");
}
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod media;$/m, 'j-core exports the media module');
like($lib, qr/media::boot_if_present\(\);/, 'the boot path runs the media mechanism');
my $manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($manifest, qr/^j-media = \{ path = "\.\.\/j-media" \}$/m, 'j-core depends on j-media');
like($manifest, qr/^j-media-router = \{ path = "\.\.\/j-media-router" \}$/m, 'and j-media-router');
my $router = read_file("$root/kernel/crates/j-media-router/src/lib.rs");
like($router, qr/pub fn consumer_check\(/, 'the router answers a consumer read-grant check');
like($router, qr/#\[derive\(Clone, Copy\)\]\npub struct PermissionGate/, 'the permission gate is copyable for the kernel gate');
my $runner = read_file("$root/scripts/j_kernel.pl");
like($runner, qr/'--media'/, 'the runner has a --media mode');
like($runner, qr/name=opt\/j\/media,string=1/, 'passing fw_cfg opt/j/media');
like($runner, qr/J: media done ok/, 'and waiting for the media done line');
like($runner, qr/j_kernel: media services proof ok/, 'and reporting the proof');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 6 — Audio\/video mechanisms and the media router.*\*\*Status:\*\* built/s, 'the roadmap records slice 6 built');
like($doc, qr/j-core\/src\/media\.rs.*CAP_MEDIA/s, 'the roadmap describes the kernel media mechanism');
like($doc, qr/Known limitation.*CAP_MEDIA/s, 'and the caller-supplied capability limitation');
my $media_dac = read_file("$root/kernel/crates/j-media/src/dac.rs");
like($media_dac, qr/pub struct AudioDac/, 'the interrupt-driven DAC mechanism exists');
like($media_dac, qr/pub fn tick_irq\(/, 'with a period interrupt entry point');
like($media_dac, qr/pub struct AudioCapture/, 'the gated capture ring exists');
like($media_dac, qr/pub struct IommuMap/, 'the DMA-BUF IOMMU mapping table exists');
like($media_dac, qr/fn dac_plays_periods_and_counts_underruns/, 'a host test pins DAC periods and underruns');
like($media_dac, qr/fn iommu_maps_granted_buffers_and_revokes/, 'a host test pins IOMMU map/translate/revoke');
like($router, qr/pub fn register_pipeline\(/, 'the router registers engine pipelines');
like($router, qr/pub fn revoke_pipelines\(/, 'and revokes them per service');
my $pipe_test = read_file("$root/kernel/crates/j-media-router/tests/pipelines.rs");
like($pipe_test, qr/engine_pipelines_register_under_the_privacy_gate_and_revoke/, 'the pipeline privacy gate and revoke paths are tested');
my $audio_svc = read_file("$root/engine/crates/jawn-audio-core/src/media_service.rs");
like($audio_svc, qr/pub fn pipeline\(\)/, 'jawn-audio-core exposes its media router pipeline descriptor');
like($audio_svc, qr/fn audio_pipeline_stages_chain_formats_and_bounds/, 'with a host test of its stage chain');
my $video_svc = read_file("$root/engine/crates/jawn-video/src/media_service.rs");
like($video_svc, qr/pub fn pipeline\(\)/, 'jawn-video exposes its media router pipeline descriptor');
like($video_svc, qr/fn video_pipeline_stages_chain_formats_and_bounds/, 'with a host test of its stage chain');
like($media, qr/J: media dac rate=48000/, 'the interrupt-driven DAC marker is printed');
like($media, qr/J: media capture rate=48000/, 'the capture ring marker is printed');
like($media, qr/J: media iommu mapped=1 translate=ok/, 'the DMA-BUF IOMMU marker is printed');
like($media, qr/J: media engine pipelines=/, 'the engine pipeline marker is printed');
like($media, qr/Safety invariant for the `&'static mut Inner`/, 'the state() single-hart safety invariant is documented');
like($media, qr/descriptor tag in this metadata-only model/, 'the buffer base is documented as a descriptor tag, not a DMA address');

sub find_tool {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}
my $rustc = $ENV{'RUSTC'} || find_tool('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_tool('qemu-system-x86_64', '/usr/bin');
my $ovmf = $ENV{'OVMF'} || '';
if (!length $ovmf) {
	for my $path ('/usr/share/ovmf/OVMF.fd', '/usr/share/OVMF/OVMF.fd', '/usr/share/qemu/OVMF.fd') {
		if (-f $path) { $ovmf = $path; last; }
	}
}
my $have_target = 0;
if (length $rustc) {
	my $sysroot = `'$rustc' --print sysroot 2>/dev/null`;
	$sysroot =~ s/\s+\z//;
	$have_target = 1 if length $sysroot && -d "$sysroot/lib/rustlib/x86_64-unknown-uefi";
}
my $cargo = $ENV{'CARGO'} || find_tool('cargo', "$ENV{'HOME'}/.cargo/bin");
my $why = '';
$why ||= 'no cargo toolchain on this machine' unless length $cargo;
$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
$why ||= 'no OVMF firmware found' unless length $ovmf;

SKIP: {
	skip $why, 15 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = '';
	my $code = 1;
	for my $attempt (1, 2) {
		$out = `'$^X' '$root/scripts/j_kernel.pl' --media --timeout 120 2>&1`;
		$code = $? >> 8;
		last if $code == 0 && $out =~ /^J: media done ok$/m;
		diag("media QEMU attempt $attempt failed (exit $code)") if $attempt == 1;
	}
	is($code, 0, 'the media services QEMU proof passes') or diag($out);
	like($out, qr/^J: media endpoints=4 edges=2 routed=2$/m, 'both services registered endpoints, connected and routed their buffers');
	like($out, qr/^J: media audio buffer=\d+ route=0 check=0 bytes=48000$/m, 'the audio buffer routed with a consumer read grant');
	like($out, qr/^J: media video buffer=\d+ route=0 check=0 bytes=32768$/m, 'the video buffer routed with a consumer read grant');
	like($out, qr/^J: media capture device=mic service=1 granted=1$/m, 'the audio service was granted the microphone');
	like($out, qr/^J: media capture device=camera service=1 granted=0$/m, 'the audio service was refused the camera');
	like($out, qr/^J: media capture device=mic service=2 granted=0$/m, 'the video service was refused the microphone');
	like($out, qr/^J: media audio class=rt priority=5 ring_consumed=64 underruns=\d+ pushes=\d+ clock_frames=64$/m, 'the RT audio service played 64 frames of the DMA ring and advanced the media clock');
	like($out, qr/^J: media power idle=8 suspended=8 resumed=8$/m, 'the device power state suspended and resumed');
	like($out, qr/^J: media dac rate=48000 period=16 ring=64 played=40 silence=24 underruns=2 irqs=4$/m, 'the interrupt-driven DAC played two periods and padded two underruns with silence');
	like($out, qr/^J: media capture rate=48000 ring=32 frames=16 drained=16 granted=1$/m, 'the gated capture ring accepted and drained 16 frames');
	like($out, qr/^J: media iommu mapped=1 translate=ok bytes=4096 revoked=1$/m, 'the DMA-BUF IOMMU mapping translated and revoked');
	like($out, qr/^J: media engine pipelines=2 capture=allowed video_capture=denied revoked=2$/m, 'the engine pipelines registered under the capture gate and revoked');
	like($out, qr/^J: media done ok$/m, 'the media proof finished ok');
	unlike($out, qr/^J: media FAIL/m, 'no media proof step failed');
	like($out, qr/^j_kernel: media services proof ok$/m, 'the runner reports success');
}

done_testing();
