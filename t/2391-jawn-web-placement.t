# tests-for: scripts/jawn_web_placement.pl qa/ui/webkit_probe.py engine/crates/jawn-web/examples/oracle_probe.rs
# covers:    S1 jawn-web placement harness — the diff script, the Qt probe geometry
#            option and the jawn-web oracle_probe geometry option (job 00001420)

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin ();
use JSON::PP;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/jawn_web_placement.pl";
my $qt = "$root/qa/ui/webkit_probe.py";
my $probe = "$root/engine/crates/jawn-web/examples/oracle_probe.rs";

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "$path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

ok(-f $script, 'scripts/jawn_web_placement.pl exists');
ok(-f $qt, 'qa/ui/webkit_probe.py exists');
ok(-f $probe, 'oracle_probe.rs exists');

# --- the Qt probe gains a geometry option -----------------------------------
my $qt_text = slurp($qt);
like($qt_text, qr/GEOMETRY_JS\s*=/, 'the Qt probe has a geometry query script');
like($qt_text, qr/--geometry/, 'the Qt probe documents --geometry');
like($qt_text, qr/def parse_cli\(/, 'the Qt probe parses --width/--height/--geometry');
like($qt_text, qr/getBoundingClientRect\(\)/, 'the Qt geometry rows come from getBoundingClientRect');

# --- the jawn-web probe gains the same geometry option ----------------------
my $probe_text = slurp($probe);
like($probe_text, qr/"--geometry"/, 'oracle_probe accepts --geometry FILE');
like($probe_text, qr/"--runtime"/, 'oracle_probe accepts --runtime NAME');
like($probe_text, qr/jawn_web::select_runtime\(/, 'oracle_probe runs the page scripts with the jawnjs runtime');
like($probe_text, qr/fn geometry_json\(/, 'oracle_probe builds the geometry JSON');
like($probe_text, qr/\\"geometry\\":\[/, 'the geometry document carries a geometry array');

# --- the diff script: functions and exit codes ------------------------------
require $script;

my $row = sub {
	my (%a) = @_;
	return { i => 0, selector => 'div#a', tag => 'div', id => 'a', cls => '', x => 10, y => 20, w => 30, h => 40, %a };
};
my $same = diff_sets([$row->()], [$row->()], top => 20, tolerance => 2);
is($same->{'compared'}, 1, 'a matching row is compared');
is($same->{'over_tolerance'}, 0, 'an identical row is within tolerance');
is($same->{'max_drift_px'}, 0, 'an identical row has zero drift');

my $within = diff_sets([$row->()], [$row->(x => 11)], top => 20, tolerance => 2);
is($within->{'over_tolerance'}, 0, 'a 1 px drift is within the 2 px tolerance');
is($within->{'max_drift_px'}, 1, 'the 1 px drift is measured');

my $over = diff_sets([$row->()], [$row->(x => 40)], top => 20, tolerance => 2);
is($over->{'over_tolerance'}, 1, 'a 30 px drift is over tolerance');
is($over->{'top_misplaced'}[0]{'dx'}, 30, 'the misplaced row carries its dx');
is($over->{'top_misplaced'}[0]{'reference'}{'x'}, 40, 'the misplaced row carries the reference rect');

my $only = diff_sets([$row->(), $row->(i => 1, selector => 'div#b', id => 'b')], [$row->()], top => 20, tolerance => 2);
is($only->{'only_in_jawnweb'}, 1, 'a row only in jawn-web is counted');
is($only->{'only_in_reference'}, 0, 'no reference-only rows when the reference matches');
is($only->{'compared'}, 1, 'only the shared row is compared');

# --- the CLI: --diff exit 0 (clean) / 1 (drift) and --json shape ------------
my $dir = tempdir('placement-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);
sub write_geo {
	my ($name, @rows) = @_;
	my $path = "$dir/$name";
	open(my $fh, '>', $path) or die "$path: $!\n";
	print {$fh} JSON::PP->new->canonical->encode({
		engine => 'jawnweb', width => 1366, height => 738, geometry => [@rows],
	});
	close $fh;
	return $path;
}
my $mine = write_geo('mine.json', $row->());
my $ref_ok = write_geo('ref-ok.json', $row->());
my $ref_bad = write_geo('ref-bad.json', $row->(y => 120));
my $ref_short = write_geo('ref-short.json');

my $clean_out = `$^X $script --diff $mine $ref_ok --json`;
my $clean_exit = $? >> 8;
is($clean_exit, 0, '--diff exits 0 when the rows line up');
my $clean_json = eval { JSON::PP->new->decode($clean_out) };
is(ref $clean_json, 'HASH', '--json prints one JSON object');
ok($clean_json->{'ok'}, 'the JSON says ok for a clean diff');

my $drift_out = `$^X $script --diff $mine $ref_bad --json --tolerance 2`;
my $drift_exit = $? >> 8;
is($drift_exit, 1, '--diff exits 1 when a row drifts over tolerance');
my $drift_json = eval { JSON::PP->new->decode($drift_out) };
is($drift_json->{'over_tolerance'}, 1, 'the JSON counts the over-tolerance row');
is($drift_json->{'top_misplaced'}[0]{'dy'}, 100, 'the top misplaced row carries the y delta');

my $mismatch_out = `$^X $script --diff $mine $ref_short --json`;
my $mismatch_exit = $? >> 8;
is($mismatch_exit, 1, '--diff exits 1 when the row sets do not line up');

my @bad = `$^X $script --diff $mine /nonexistent.json 2>&1`;
my $bad_exit = $? >> 8;
is($bad_exit, 2, '--diff exits 2 on a missing or unreadable file');

like($clean_out, qr/"compared":1/, 'the JSON reports the compared count');

# --- the script's text mentions both engines and the probe commands ---------
my $script_text = slurp($script);
like($script_text, qr/oracle_probe/, 'the run mode uses the jawn-web oracle_probe example');
like($script_text, qr/webkit_probe\.py/, 'the run mode uses the Qt webkit_probe');
like($script_text, qr/--geometry/, 'the run mode passes --geometry to both probes');
like($script_text, qr/'--runtime', 'jawnjs'/, 'the run mode runs the page scripts with jawnjs for the jawn-web probe');
like($script_text, qr/--html FILE/, 'the usage names --html FILE');
like($script_text, qr/--url URL/, 'the usage names --url URL');

done_testing();
