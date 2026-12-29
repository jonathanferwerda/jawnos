# tests-for: engine/crates/jawn-web-host/src/scripts.rs engine/crates/jawn-web-host/src/modules.rs engine/crates/jawn-web-dom/src/forms.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-net/src/csp.rs engine/crates/jawn-web-dom/src/layout_api.rs engine/crates/jawn-web/tests/a4_five_slices_next.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A4 slices: script failure line/column locations, multi-name
#            module exports, form validation/submission JS bindings, report-only
#            CSP violations and the document/window surface. The crate tests
#            cover behavior; this pins the modules, entry points, integration
#            tests and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $netdir = "$root/engine/crates/jawn-web-net";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a4_five_slices_next.rs");

# Slice 1: A4.1 script error locations.
my $scripts = read_file("$host/src/scripts.rs");
like($scripts, qr/pub line: Option<usize>/, 'ScriptFailure carries a line');
like($scripts, qr/pub column: Option<usize>/, 'and a column');
like($scripts, qr/pub fn parse_error_location\b/, 'a parser reads a backend error location');
like($scripts, qr/pub fn location\b/, 'and ScriptFailure formats source:line:column');
like($scripts, qr/fn fail_with_location\b/, 'eval and module failures record the location');
like($scripts, qr/error_locations_parse_from_backend_messages/, 'with a unit test');
like($integration, qr/fn script_error_location_parses_backend_messages/, 'and an integration test');
like($design, qr/A4\.1 script error locations landed 2026-12-24/,
	'the design note records script error locations');
like($acceptance, qr/A4\.1 script error locations landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.1 module multi-name exports.
my $modules = read_file("$host/src/modules.rs");
like($modules, qr/fn declared_names\b/, 'multi-name exports split declarators');
like($modules, qr/fn split_top_level_commas\b/, 'without splitting inside strings or parens');
like($modules, qr/multi_name_and_mixed_declarators_export_every_binding/, 'with a unit test');
like($integration, qr/fn multi_name_module_exports_bind_every_name/, 'and an integration test');
like($design, qr/A4\.1 module multi-name exports landed 2026-12-24/,
	'the design note records multi-name exports');
like($acceptance, qr/A4\.1 module multi-name exports landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A4.3 form validation and submission JS bindings.
my $forms = read_file("$domdir/src/forms.rs");
my $bindings = read_file("$host/src/dom_bindings.rs");
like($forms, qr/pub fn validation_message\b/, 'Dom exposes validationMessage');
like($forms, qr/pub fn script_submit_form\b/, 'and the script submit path');
like($bindings, qr/__jawn_dom_validity_json/, 'validity flags cross the bridge');
like($bindings, qr/__jawn_dom_report_validity/, 'reportValidity crosses the bridge');
like($bindings, qr/__jawn_dom_form_request_submit/, 'requestSubmit crosses the bridge');
like($bindings, qr/get validationMessage\(\)/, 'the shim exposes validationMessage');
like($bindings, qr/setCustomValidity: function/, 'and setCustomValidity');
like($forms, qr/validation_message_and_script_submit_follow_constraints/, 'with a unit test');
like($integration, qr/fn form_validation_and_submission_bindings_answer_scripts/,
	'and an integration test');
like($design, qr/A4\.3 form validation and submission JS bindings landed 2026-12-24/,
	'the design note records the form bindings');
like($acceptance, qr/A4\.3 form validation and submission JS bindings landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A4.4 report-only CSP violations.
my $csp = read_file("$netdir/src/csp.rs");
like($csp, qr/pub struct CspViolation\b/, 'a violation record exists');
like($csp, qr/pub struct CspReportLog\b/, 'and a bounded violation log');
like($csp, qr/pub fn parse_report_only\b/, 'report-only policies parse separately');
like($csp, qr/pub fn report_only_would_block\b/, 'and answer what they would refuse');
like($csp, qr/fn inline_sources_allow\b/, 'inline sources are checked once');
like(read_file("$root/engine/crates/jawn-web-host/src/page_wiring_tests.rs"), qr/page_report_only_meta_records_violations_without_blocking_scripts/,
	'with a unit test (Page-level, in jawn-web/src/page_wiring_tests.rs after the crate split)');
like($integration, qr/fn report_only_csp_never_blocks_and_records_violations/,
	'and an integration test');
like($design, qr/A4\.4 report-only CSP violations landed 2026-12-24/,
	'the design note records report-only CSP');
like($acceptance, qr/A4\.4 report-only CSP violations landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A4.3 document and window surface.
my $layout_api = read_file("$domdir/src/layout_api.rs");
like($bindings, qr/__jawn_dom_visible/, 'visibility reaches the shim');
like($bindings, qr/document, 'readyState'/, 'document.readyState is installed');
like($bindings, qr/document, 'visibilityState'/, 'and visibilityState');
like($bindings, qr/document, 'cookie'/, 'and document.cookie');
like($bindings, qr/globalThis\.addEventListener/, 'window listeners are installed');
like($bindings, qr/globalThis\.screen =/, 'and screen');
like($bindings, qr/globalThis\.scrollTo/, 'with window scrolling');
like($layout_api, qr/pub fn visible_json\b/, 'layout bindings carry visibility');
like($integration, qr/fn document_visibility_and_window_surface_reach_page_scripts/,
	'and an integration test');
like($design, qr/A4\.3 document and window surface landed 2026-12-24/,
	'the design note records the window surface');
like($acceptance, qr/A4\.3 document and window surface landed 2026-12-24/,
	'and the acceptance plan records it');

# Cargo: the integration test passes.
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a4_five_slices_next 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-web a4_five_slices_next passes') or diag($out);
	like($out, qr/document_visibility_and_window_surface_reach_page_scripts/,
		'the window surface integration test ran');
}

done_testing();
