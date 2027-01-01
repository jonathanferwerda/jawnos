# tests-for: kernel/Cargo.lock kernel/crates/j-media/Cargo.toml kernel/crates/j-media/src/lib.rs kernel/crates/j-media-router/Cargo.toml kernel/crates/j-media-router/src/lib.rs docs/j-kernel.md
# covers:    J slice 6 (host half): the user-space media router crate
#            (capability-gated endpoints, format-matched edges, zero-copy
#            buffer routing over the j-media table, capture device grants
#            behind the privacy filter's ConsentGate, service restart
#            revocation) and the j-media device power state / media clock
#            helpers, plus the slice 6 roadmap status.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
like(read_file($manifest), qr/"crates\/(?:j-media-router|\*)"/, 'j-media-router is covered by the kernel workspace members');
my $router_manifest = read_file("$root/kernel/crates/j-media-router/Cargo.toml");
like($router_manifest, qr/^name = "j-media-router"$/m, 'j-media-router manifest names j-media-router');
like($router_manifest, qr/^j-media = \{ path = "\.\.\/j-media" \}$/m, 'j-media-router depends only on j-media');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-media-router"\nversion = "0\.1\.0"/, 'the kernel lock records j-media-router');

my $media = read_file("$root/kernel/crates/j-media/src/lib.rs");
like($media, qr/pub enum PowerState \{/, 'j-media has device power states');
like($media, qr/pub struct DevicePower \{/, 'the device power policy exists');
like($media, qr/pub fn tick\(&mut self\) -> PowerState/, 'idle ticks move the device state');
like($media, qr/pub fn suspend\(&mut self\) -> PowerState/, 'explicit suspend exists');
like($media, qr/pub fn resume\(&mut self\) -> PowerState/, 'explicit resume exists');
like($media, qr/pub struct MediaClock \{/, 'the media clock exists');
like($media, qr/pub fn advance\(&mut self, frames: u32\) -> u64/, 'the clock advances frames');
like($media, qr/pub fn duration_ns\(&self, frames: u32\) -> u64/, 'frames convert to nanoseconds');
like($media, qr/pub fn frames_for_ns\(&self, nanoseconds: u64\) -> u64/, 'nanoseconds convert to frames');
like($media, qr/fn power_state_idles_then_suspends_and_resumes/, 'the power policy test is present');
like($media, qr/fn media_clock_advances_and_converts_frames_and_nanoseconds/, 'the media clock test is present');
unlike($media, qr/\b(?:Vec|Box|String|alloc::)/, 'j-media never allocates');

my $router = read_file("$root/kernel/crates/j-media-router/src/lib.rs");
like($router, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-media-router is no_std outside tests');
like($router, qr/pub const MAX_ENDPOINTS: usize = 16;/, 'the endpoint table is bounded');
like($router, qr/pub const MAX_EDGES: usize = 32;/, 'the edge table is bounded');
like($router, qr/pub const MAX_DEVICE_GRANTS: usize = 8;/, 'the capture grant table is bounded');
like($router, qr/pub enum EndpointKind \{/, 'endpoint kinds exist');
for my $kind (qw(AppStream AudioOut AudioIn VideoOut VideoIn Camera Screen Microphone)) {
	like($router, qr/^\t${kind},$/m, "EndpointKind has $kind");
}
like($router, qr/pub enum CaptureDevice \{/, 'capture devices exist');
like($router, qr/pub enum RouterError \{/, 'the router error is bounded');
like($router, qr/pub trait CaptureGate \{/, 'the privacy filter consent seam exists');
like($router, qr/impl CaptureGate for DenyAll/, 'the default gate denies all capture');
like($router, qr/pub struct PermissionGate \{/, 'the per-service permission gate exists');
like($router, qr/pub fn grant_device\(/, 'capture grants go through the gate');
like($router, qr/pub fn register\(&mut self, kind: EndpointKind, format: u32, service: u16\)/, 'endpoint registration is exported');
like($router, qr/pub fn connect\(&mut self, from: u16, to: u16, from_token: u64, to_token: u64\)/, 'connecting needs both endpoint tokens');
like($router, qr/pub fn route\(/, 'buffer routing is exported');
like($router, qr/pub fn revoke_service\(&mut self, service: u16\) -> usize/, 'a restarted service loses its routes and grants');
like($router, qr/pub struct RouteDelivery \{/, 'routing returns the consumer grant and geometry');
like($router, qr/fn endpoints_validate_kind_and_format/, 'the endpoint validation test is present');
like($router, qr/fn connect_requires_endpoint_tokens_and_matching_format/, 'the connect authority/format test is present');
like($router, qr/fn buffer_route_grants_read_only_and_refuses_format_or_authority/, 'the buffer route test is present');
like($router, qr/fn capture_devices_need_privacy_consent/, 'the capture consent test is present');
like($router, qr/fn service_restart_drops_endpoints_edges_and_capture/, 'the service restart test is present');
like($router, qr/fn audio_and_video_services_exchange_zero_copy_buffers/, 'the audio/video zero-copy exchange test is present');
unlike($router, qr/\b(?:Vec|Box|String|alloc::)/, 'j-media-router never allocates');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 6 — Audio\/video mechanisms and the media router.*\*\*Status:\*\* in progress.*kernel\/crates\/j-media-router/s, 'the roadmap records the slice 6 host half built');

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
my $cargo = $ENV{'CARGO'} || find_tool('cargo', "$ENV{'HOME'}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 12 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-media-router 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-media-router passes') or diag($out);
	like($out, qr/test result: ok\. 6 passed; 0 failed/, 'the j-media-router tests ran');
	like($out, qr/endpoints_validate_kind_and_format/, 'endpoints validate kind and format');
	like($out, qr/connect_requires_endpoint_tokens_and_matching_format/, 'connections require both tokens and a matching format');
	like($out, qr/buffer_route_grants_read_only_and_refuses_format_or_authority/, 'buffer routing delegates read-only and refuses authority/format');
	like($out, qr/capture_devices_need_privacy_consent/, 'capture devices need privacy consent');
	like($out, qr/service_restart_drops_endpoints_edges_and_capture/, 'a restarted service drops its endpoints, edges and capture');
	like($out, qr/audio_and_video_services_exchange_zero_copy_buffers/, 'audio and video services exchange zero-copy buffers');
	my $media_out = `'$cargo' test --offline --manifest-path '$manifest' -p j-media 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-media passes') or diag($media_out);
	like($media_out, qr/test result: ok\. 12 passed; 0 failed/, 'the j-media tests ran');
	like($media_out, qr/power_state_idles_then_suspends_and_resumes/, 'device power states idle, suspend and resume');
	like($media_out, qr/media_clock_advances_and_converts_frames_and_nanoseconds/, 'the media clock converts frames and nanoseconds');
}

done_testing();
