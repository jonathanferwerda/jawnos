# tests-for: engine/crates/jawn-web/tests/a9_accessibility_exit.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-a11y/src/accessibility.rs scripts/jawn_web_harness.pl desktop/jawnos_desktop/engine.py desktop/jawnos_desktop/jawn_web_shell.py desktop/tests/test_jawn_web_runtime.py docs/compositor-backed-engine.md docs/engine-a-compatibility.md docs/webengine-interface.md
# covers:    the jawn-web re-baseline slices (jobs 00000326, 00000327, 00000329,
#            00000330, 00000333): the A9.3 accessibility exit tests and the
#            re-exports they need, the A10.1 harness rows with no UNKNOWN status
#            and the fixed listing, the A11.1 engine-seam capability/feature
#            report, the A10.3 per-row legacy fallback policy, and the A11.4
#            re-baselined A-slice estimate.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $a9_test = "$root/engine/crates/jawn-web/tests/a9_accessibility_exit.rs";
my $lib_rs = "$root/engine/crates/jawn-web-host/src/lib.rs";
my $harness = "$root/scripts/jawn_web_harness.pl";
my $engine_py = "$root/desktop/jawnos_desktop/engine.py";
my $shell_py = "$root/desktop/jawnos_desktop/jawn_web_shell.py";
my $py_test = "$root/desktop/tests/test_jawn_web_runtime.py";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

# --- A9.3 accessibility exit tests --------------------------------------
ok(-f $a9_test, 'the A9.3 accessibility exit test file exists');
my $a9 = read_file($a9_test);
for my $needle (
    'tree_and_atspi_snapshot_carry_roles_names_states_and_handles',
    'walker_resolves_handles_and_drives_the_live_dom',
    'android_snapshot_and_focus_navigation_follow_the_page',
    'module_helpers_focus_and_activate_a_parsed_tree',
    'page.accessibility_tree()',
    'atspi_snapshot_json',
    'atspi_walker',
    'android_snapshot_json',
    'focus_accessibility_node',
    'activate_accessibility_node',
) {
    like($a9, qr/\Q$needle\E/, "the A9 exit test covers $needle");
}
my $lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
like($lib,
    qr/pub use accessibility::\{\s*activate_accessibility_node, build_accessibility_tree, focus_accessibility_node,\s*AccessibilityNode, AtspiEntry, AtspiWalker, Role,\s*\};/s,
    'lib.rs re-exports the accessibility walker and focus helpers');

# --- A10.1 harness rows: no UNKNOWN, fixed listing ----------------------
ok(-f $harness, 'the compatibility harness exists');
my $hs = read_file($harness);
my $unknown_rows = () = $hs =~ /jawnjs => 'UNKNOWN'/g;
is($unknown_rows, 0, 'no harness row defaults to UNKNOWN on jawnjs');
like($hs, qr/error_containment', area => '[^']+',\s*\n\s*verify => '[^']+',\s*\n\s*status => \{ jawnjs => 'PASS', none => 'SHIM-NEEDED' \}/,
    'error_containment records PASS on jawnjs');
like($hs, qr/jawnjs_runtime', area => '[^']+',\s*\n\s*verify => '[^']+',\s*\n\s*status => \{ jawnjs => 'PASS', none => 'SHIM-NEEDED' \}/,
    'jawnjs_runtime records PASS on jawnjs');
like($hs, qr/real_manager_js', area => '[^']+',\s*\n\s*verify => '[^']+',\s*\n\s*status => \{ jawnjs => 'PASS', none => 'SHIM-NEEDED' \}/,
    'real_manager_js records PASS on jawnjs');
like($hs, qr/a7_get_user_media', area => '[^']+',\s*\n\s*verify => '[^']+',\s*\n\s*status => \{ jawnjs => 'PASS', none => 'SHIM-NEEDED' \}/,
    'a7_get_user_media records PASS on jawnjs through the host permission grant');

my $list = `$^X "$harness" --list --machine dev 2>&1`;
is($? >> 8, 0, 'harness --list exits 0');
unlike($list, qr/Missing argument in printf/,
    'harness --list prints no printf argument warnings');
my $unknown_in_list = () = $list =~ /UNKNOWN/g;
is($unknown_in_list, 0, 'no row prints UNKNOWN in the listing');
like($list, qr/^ROW\s+jawnjs\s+none\s+AREA$/m, 'the listing has the row/backend/area header');
like($list, qr/^error_containment\s+PASS\s+SHIM-NEEDED\s+/m,
    'error_containment lists PASS on jawnjs and SHIM-NEEDED on none');
my $json = `$^X "$harness" --json --machine dev 2>&1`;
is($? >> 8, 0, 'harness --json exits 0');
unlike($json, qr/"status":"UNKNOWN"/, 'the JSON form has no UNKNOWN status');

# --- A11.1 engine seam capability and feature report --------------------
my $py = read_file($engine_py);
like($py, qr/def jawn_web_feature_report\(/, 'engine.py reports per-feature availability');
like($py, qr/def declared_capabilities\(name, host_record=None\)/,
    'declared_capabilities takes the parsed host record');
like($py, qr/if host_record:/, 'the jawn-web floor raises from the host record');
like($py, qr/"reason": "%s backend is not compiled/, 'the degradation carries a named reason');
like($py, qr/record\["features"\] = jawn_web_feature_report\(record\)/,
    'probe_jawn_web attaches the feature report');
my $shell = read_file($shell_py);
like($shell, qr/"features": record\.get\("features"\)/,
    'probe_facts reports the host feature rows');
like($shell, qr/engine\.declared_capabilities\("jawn-web", record\)/,
    'probe_facts raises the capability floor from the host record');

my $pyt = read_file($py_test);
like($pyt, qr/test_feature_report_reads_the_hosts_own_record/,
    'the python tests cover the feature report');
like($pyt, qr/test_declared_capabilities_raise_from_the_host_record_only/,
    'the python tests cover the raised floor');
my $py_run = `cd "$root" && python3 -m unittest discover -s desktop/tests -p 'test_jawn_web_runtime.py' 2>&1`;
is($? >> 8, 0, 'the jawn-web runtime seam python tests pass') or diag($py_run);
like($py_run, qr/OK/, 'the runtime seam unittest ran');

# --- A10.3 fallback policy and A11.4 re-baseline in the docs -------------
my $design = read_file($engine_doc);
utf8::decode($design);
like($design, qr/Legacy fallback selection policy per matrix row and machine \(2026-12-26, A10\.3\)/,
    'the design doc records the A10.3 fallback policy');
like($design, qr/\| Desktop shell \/ Manager pages \| Qt WebEngine/, 'the policy names the desktop fallback');
like($design, qr/\| Phone \/ Android \| Android WebView/, 'the policy names the phone fallback');
like($design, qr/\| Media \(RTC, capture, MSE, WebAudio, media elements\) \| `jawn-video` \/ `jawn-audio`/,
    'the policy names the media seam');
like($design, qr/\| Office vendor code \| legacy content view/, 'the policy names the Office legacy view');
like($design, qr/\| Accessibility \(live AT-SPI \/ Android bridge\) \|/, 'the policy names the accessibility fallback');

like($design, qr/Re-baselined 2026-12-26 \(A11\.4, job 00000333\)/,
    'the design doc records the A11.4 re-baseline');
like($design, qr/55\.5 h/, 'the re-baseline states the measured window');
like($design, qr/239 commits touched `engine\/crates`/, 'and the measured commit burn');
like($design, qr/remaining ~35\D45 agent-weeks/, 'and the remaining agent-week range');
like($design, qr/Superseded 2026-12-26 by the re-baseline/, 'the old total is marked superseded');
like($design, qr/3\D6 calendar weeks|3\D6 week/, 'and the re-baselined completion range is stated');

my $compat = read_file($compat_doc);
utf8::decode($compat);
like($compat, qr/A9\/A10\/A11 exit and seam slices landed 2026-12-26/,
    'the compatibility doc records the re-baseline slices');
like($compat, qr/A9\.3 accessibility exit checks landed \(job 00000326\)/,
    'and the A9.3 exit');
like($compat, qr/A10\.1 harness rows closed \(job 00000327\)/, 'and the A10.1 harness rows');
like($compat, qr/A10\.3 legacy fallback policy \(job 00000329\)/, 'and the A10.3 fallback policy');
like($compat, qr/A11\.1 engine seam capability report \(job 00000330\)/, 'and the A11.1 seam report');
like($compat, qr/A11\.4 re-baseline \(job 00000333\)/, 'and the A11.4 re-baseline');

done_testing();
