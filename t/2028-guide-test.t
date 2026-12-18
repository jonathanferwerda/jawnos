# tests-for: scripts/guide_test.pl
# covers:    Guide write verification coverage report: loads the app-action
#            registry standalone, separates reads from writes, counts writes
#            with a non-empty verify spec (plain or variant selector) as
#            covered, validates the accepted allowlist (every entry needs a
#            reason), narrows by app, prints JSON, and --strict fails on a new
#            uncovered write. The test runs the CLI only and never opens a
#            database.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin;
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/guide_test.pl";
my $allow_file = "$root/scripts/guide_test_accepted.json";

sub run_cli {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out>;
	my $stderr = <$err>;
	$stdout = '' unless defined $stdout;
	$stderr = '' unless defined $stderr;
	close $out;
	close $err;
	waitpid($pid, 0);
	my $code = $? >> 8;
	return ($code, $stdout, $stderr, $stdout . $stderr);
}

sub decode_json_or_die {
	my ($text, $what) = @_;
	my $data = eval { JSON::PP::decode_json($text) };
	ok(!$@ && ref $data eq 'HASH', "$what is one JSON object")
		or diag("JSON error: $@");
	return $data || {};
}

sub action_names {
	my ($list) = @_;
	return map { ref $_ eq 'HASH' ? ($_->{'action'} // '') : "$_" } @{$list || []};
}

# --help is safe and does not need the registry.
{
	my ($code, $stdout, $stderr, $all) = run_cli('--help');
	is($code, 0, '--help exits 0');
	like($stdout, qr/Guide write-verification coverage report/, '--help prints usage');
	like($stdout, qr/--strict/, '--help documents --strict');
	like($stdout, qr/guide_test_accepted\.json/, '--help names the allowlist');
}

# The default report is human readable and exits cleanly with the shipped list.
{
	my ($code, $stdout, $stderr, $all) = run_cli();
	is($code, 0, 'default report exits 0');
	like($stdout, qr/actions: \d+\s+reads: \d+\s+writes: \d+/, 'the summary counts actions, reads and writes');
	like($stdout, qr/covered: \d+\s+accepted: \d+\s+uncovered: \d+/, 'the summary counts coverage');
	like($stdout, qr/\[covered\]\s+music\/transport/, 'the report marks music/transport covered');
	like($stdout, qr/\[covered\]\s+sound\/set_volume/, 'the report marks sound/set_volume covered');
}

# The JSON report has the same data and the counts add up.
my $report;
{
	my ($code, $stdout, $stderr, $all) = run_cli('--json');
	is($code, 0, '--json exits 0');
	$report = decode_json_or_die($stdout, 'the JSON report');
	my $t = $report->{'totals'} || {};
	is($t->{'actions'}, ($t->{'reads'} // -1) + ($t->{'writes'} // -1),
		'actions = reads + writes');
	is($t->{'writes'}, ($t->{'covered'} // -1) + ($t->{'accepted'} // -1) + ($t->{'uncovered'} // -1),
		'writes = covered + accepted + uncovered');
	is(scalar(@{ $report->{'covered'} || [] }), $t->{'covered'}, 'covered list matches the count');
	is(scalar(@{ $report->{'accepted'} || [] }), $t->{'accepted'}, 'accepted list matches the count');
	is(scalar(@{ $report->{'uncovered'} || [] }), $t->{'uncovered'}, 'uncovered list matches the count');
	cmp_ok($t->{'writes'}, '>=', $t->{'covered'}, 'write count is at least the covered count');
	my @covered = action_names($report->{'covered'});
	ok((grep { $_ eq 'music/transport' } @covered), 'music/transport is covered');
	ok((grep { $_ eq 'sound/set_volume' } @covered), 'sound/set_volume is covered');
	ok($t->{'actions'} > 0 && $t->{'writes'} > 0 && $t->{'reads'} > 0, 'the registry was populated');
	is(ref $report->{'apps'}, 'HASH', 'the report has a per-app summary');
	my $apps_writes = 0;
	$apps_writes += ($_->{'writes'} // 0) for values %{ $report->{'apps'} };
	is($apps_writes, $t->{'writes'}, 'the per-app write counts add up');
	is($report->{'app'} // '', '', 'no app filter is set by default');
}

# --app narrows to one app.
{
	my ($code, $stdout, $stderr, $all) = run_cli('--app', 'music', '--json');
	is($code, 0, '--app music --json exits 0');
	my $r = decode_json_or_die($stdout, 'the narrowed JSON report');
	is($r->{'app'}, 'music', 'the report records the app filter');
	is_deeply([ sort keys %{ $r->{'apps'} || {} } ], ['music'],
		'the per-app summary holds only music');
	my @covered = action_names($r->{'covered'});
	ok((grep { $_ eq 'music/transport' } @covered), 'music/transport is covered in the music slice');
	ok(!(grep { $_ eq 'sound/set_volume' } @covered), 'sound/set_volume is outside the music slice');
	my $writes = 0;
	$writes += ($_->{'writes'} // 0) for values %{ $r->{'apps'} };
	is($r->{'totals'}{'writes'}, $writes, 'the narrowed write count matches its app row');
	cmp_ok($r->{'totals'}{'writes'}, '>', 0, 'the music slice has writes');
	cmp_ok($r->{'totals'}{'actions'}, '<', $report->{'totals'}{'actions'},
		'--app narrows the action count');
}

# --app also narrows the human report.
{
	my ($code, $stdout, $stderr, $all) = run_cli('--app', 'music');
	is($code, 0, '--app music exits 0');
	like($stdout, qr/^app: music$/m, 'the human report names the app filter');
	unlike($stdout, qr/^\s+\[(?:covered|accepted|uncovered)\]\s+sound\//m,
		'the human report leaves other apps out');
}

# Strict passes with the shipped allowlist.
{
	my ($code, $stdout, $stderr, $all) = run_cli('--strict');
	is($code, 0, '--strict passes with the shipped allowlist');
}

# A custom allowlist missing one currently-uncovered write names it and trips
# strict.
my $tmp = tempdir(CLEANUP => 1);
my $accepted = JSON::PP::decode_json(do {
	open my $fh, '<', $allow_file or die "cannot read $allow_file: $!";
	local $/;
	my $raw = <$fh>;
	close $fh;
	$raw;
});
my $missing = 'camera/photo';
ok(exists $accepted->{$missing}, 'the shipped allowlist seeds the known uncovered write');
my %shrunk = %{$accepted};
delete $shrunk{$missing};
my $shrunk_file = "$tmp/accepted-missing-camera-photo.json";
{
	open my $fh, '>', $shrunk_file or die "cannot write $shrunk_file: $!";
	print $fh JSON::PP->new->canonical->pretty->encode(\%shrunk);
	close $fh;
}
{
	my ($code, $stdout, $stderr, $all) = run_cli('--json', '--allow', $shrunk_file);
	is($code, 0, 'a custom allowlist still reports cleanly without --strict');
	my $r = decode_json_or_die($stdout, 'the custom-allowlist report');
	my @uncovered = action_names($r->{'uncovered'});
	is_deeply(\@uncovered, [$missing], 'the known uncovered write appears as uncovered');
	is($r->{'totals'}{'uncovered'}, 1, 'the uncovered count is one');
	my @acc = action_names($r->{'accepted'});
	ok(!(grep { $_ eq $missing } @acc), 'the missing action is not in the accepted list');
}
{
	my ($code, $stdout, $stderr, $all) = run_cli('--strict', '--allow', $shrunk_file);
	is($code, 1, '--strict exits 1 when a write is neither covered nor accepted');
	like($all, qr/\Q$missing\E/, 'the failing output names the uncovered write');
	like($all, qr/[Uu]ncovered/, 'the failing output labels the uncovered section');
}
{
	my ($code, $stdout, $stderr, $all) = run_cli('--strict', '--app', 'music');
	is($code, 0, '--strict --app music passes with the shipped allowlist');
}

# An accepted entry without a reason is a report error.
my $reasonless_file = "$tmp/accepted-reasonless.json";
{
	open my $fh, '>', $reasonless_file or die "cannot write $reasonless_file: $!";
	print $fh JSON::PP->new->canonical->encode({ $missing => '' });
	close $fh;
}
{
	my ($code, $stdout, $stderr, $all) = run_cli('--allow', $reasonless_file);
	isnt($code, 0, 'an accepted entry without a reason fails the report');
	like($all, qr/error/i, 'the output calls it an error');
	like($all, qr/\Q$missing\E/, 'the error names the accepted entry');
	like($all, qr/reason/i, 'the error says the reason is missing');
}
{
	my ($code, $stdout, $stderr, $all) = run_cli('--json', '--allow', $reasonless_file);
	isnt($code, 0, 'the JSON report also fails on a reasonless accepted entry');
	my $r = decode_json_or_die($stdout, 'the reasonless-allowlist JSON report');
	ok((grep { /$missing/ && /reason/i } @{ $r->{'errors'} || [] }),
		'the JSON errors name the entry and the missing reason');
	my @uncovered = action_names($r->{'uncovered'});
	ok((grep { $_ eq $missing } @uncovered),
		'a reasonless accepted entry does not count as accepted');
}

# The script is a read-only report: it names no database handle.
{
	open my $fh, '<', $script or die "cannot read $script: $!";
	local $/;
	my $src = <$fh>;
	close $fh;
	unlike($src, qr/\bDBI\b|jawnos\.db/, 'guide_test.pl opens no database');
}

done_testing();
