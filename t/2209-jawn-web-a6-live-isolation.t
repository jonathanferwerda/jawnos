# tests-for: engine/crates/jawn-web-host/src/process.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A6 live isolation slice: guest-side Linux namespace isolation in
#            enforce_sandbox_in_process (unshare of user/pid/mount/net, uid/gid
#            maps, private mount root), fail-closed off Linux, and the forked
#            child verification test. Crate tests (run by t/2105) cover
#            behavior; this pins the source and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $process = read_file("$host/src/process.rs");
my $content_process = read_file("$host/src/content_process.rs");
my $ipc = read_file("$host/src/ipc.rs");
my $host_bin = read_file("$crate/src/bin/jawn_web.rs");

like($process, qr/fn apply_namespace_isolation\b/, 'guest namespace isolation helper is present');
like($process, qr/libc::unshare\(flags\)/, 'the helper unshares the requested namespaces');
like($process, qr/libc::CLONE_NEWUSER/, 'with a user namespace');
like($process, qr/libc::CLONE_NEWPID/, 'a pid namespace');
like($process, qr/libc::CLONE_NEWNS/, 'a mount namespace');
like($process, qr/libc::CLONE_NEWNET/, 'and a network namespace when network is false');
like($process, qr/fn write_id_map\b/, 'uid/gid maps are written from stack buffers');
like($process, qr/libc::MS_REC \| libc::MS_PRIVATE/, 'the mount namespace is made private');
like($process, qr/namespace isolation is only enforced on Linux/, 'non-Linux runs fail closed');
like($process, qr/fn isolation_unshare_flags\b/, 'the unshare flags follow the profile');
like($process, qr/fn user_namespace_isolation_is_enforced_in_a_forked_child\b/, 'a forked child verifies real user-namespace isolation');
like($design, qr/guest Linux namespace isolation landed 2026-12-26/, 'the design note records guest namespace isolation');
like($acceptance, qr/guest Linux namespace isolation landed 2026-12-26/, 'and the acceptance plan records it');

like($process, qr/fn confine_root_filesystem\b/, 'mount isolation pivots to a minimal root');
like($process, qr/SYS_pivot_root/, 'using pivot_root');
like($process, qr/fn apply_seccomp_filter\b/, 'a seccomp-bpf filter is installed');
like($process, qr/SECCOMP_RET_ERRNO/, 'with an errno default for unlisted syscalls');
like($process, qr/SECCOMP_RET_ALLOW/, 'and an allowlist');
like($process, qr/fn seccomp_allowed_syscalls\b/, 'conditional on the network policy');
like($design, qr/seccomp and pivot_root confinement landed 2026-12-26/, 'the design note records seccomp and pivot_root confinement');
like($acceptance, qr/seccomp and pivot_root confinement landed 2026-12-26/, 'and the acceptance plan records it');

like($ipc, qr/IpcMessage::Capture\b/, 'the Capture IPC message asks for pixels');
like($ipc, qr/IpcMessage::Pixels\b/, 'and Pixels returns the frame data');
like($content_process, qr/pub struct WindowContentHost\b/, 'the host-side window driver is present');
like($content_process, qr/pub enum ContentHostStep\b/, 'with a crash/restart step result');
like($content_process, qr/pub fn capture\b/, 'it captures rendered frames');
like($content_process, qr/pub fn resize\b/, 'and reconfigures the surface on resize');
like($host_bin, qr/fn run_isolated_host\b/, 'the host binary routes untrusted pages to the content process');
like($design, qr/live host content-process wiring landed 2026-12-26/, 'the design note records live-host wiring');
like($acceptance, qr/live host content-process wiring landed 2026-12-26/, 'and the acceptance plan records it');

like($content_process, qr/"--runtime"/, 'the content process accepts a runtime flag');
like($content_process, qr/pub fn with_runtime\b/, 'the session takes a JS runtime and policy');
like($content_process, qr/page\.run_page\(url, &mut \*\*runtime, &self\.policy/, 'the content process runs page scripts under its policy');
like($content_process, qr/pub fn scripts_executed\b/, 'and exposes script execution counters');
like($host_bin, qr/runtime_name\.as_deref\(\)/, 'the host forwards its runtime name to the guest');
like($design, qr/content-process script execution landed 2026-12-26/, 'the design note records script execution in the content process');
like($acceptance, qr/content-process script execution landed 2026-12-26/, 'and the acceptance plan records it');

like($ipc, qr/IpcMessage::Pump\b/, 'the Pump IPC message drives due async work');
like($ipc, qr/IpcMessage::Pumped\b/, 'and Pumped reports change and next wakeup');
like($content_process, qr/fn pump_document\b/, 'the session pumps timers and async jobs');
like($content_process, qr/pub fn encode_input_event\b/, 'input events encode for the guest');
like($content_process, qr/pub fn decode_input_event\b/, 'and decode back to input events');
like($content_process, qr/pub fn send_input_event\b/, 'the host forwards typed input events');
like($content_process, qr/pub fn pump\b/, 'and pumps the guest');
like($content_process, qr/async_pumps/, 'the session counts async pumps');
like($design, qr/content-process timers and input landed 2026-12-26/, 'the design note records timers and input in the guest');
like($acceptance, qr/content-process timers and input landed 2026-12-26/, 'and the acceptance plan records it');

like($content_process, qr/pub struct WindowNavigation\b/, 'a window navigation answer names the routing');
like($content_process, qr/pub fn navigate\b/, 'the window host switches content process on a cross-site navigation');
like($content_process, qr/site_switches/, 'and counts the process switches');
like($content_process, qr/fn window_content_host_switches_process_on_cross_site_navigation\b/,
	'pinned by the cross-site crate test');
like($design, qr/site-isolation process switch landed 2026-12-27/, 'the design note records the cross-site switch');
like($acceptance, qr/site-isolation process switch landed 2026-12-27/, 'and the acceptance plan records it');

like($host_bin, qr/fn isolated_host_row_bound\b/, 'the isolated host checks its compositor row binding');
like($host_bin, qr/open_with_app_id\(title, content_app_id/, 'and opens a bound row for a content view');
like($host_bin, qr/let pump_js = content_view_js_pump_allowed\(row_bound, visible\)/,
	'freezing the guest pump while the row is hidden');
like($host_bin, qr/fn isolated_host_binds_to_a_row_only_with_a_page_id\b/,
	'pinned by the row-binding unit test');
like($design, qr/isolated host row binding landed 2026-12-27/, 'the design note records the isolated row binding');
like($acceptance, qr/isolated host row binding landed 2026-12-27/, 'and the acceptance plan records it');

done_testing();
