#!/usr/bin/perl
# tests-for: scripts/utf8_output_audit.pl scripts/utf8_output_audit_allowlist.txt scripts/agent_jobs.pl scripts/agent_claim.pl scripts/agent_teams.pl scripts/project_harness.pl scripts/accessibility_linux.pl scripts/desktop_x11.pl scripts/sensors_linux.pl scripts/charm_gate.pl scripts/voice_charm_eval.pl scripts/roadmap_slices.pl
# covers:    the UTF-8 output convention audit: scripts/*.pl stays clean,
#            the audit catches a wide-literal print and a double-encoded
#            JSON print, and the board scripts print wide text without
#            "Wide character in print"

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Encode qw(decode encode);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

my $root  = abs_path("$FindBin::Bin/..");
my $audit = "$root/scripts/utf8_output_audit.pl";

sub run_cmd {
	my ($cwd, @cmd) = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o, $e);
}

my ($code, $out, $err) = run_cmd($root, $^X, $audit);
is($code, 0, 'the UTF-8 output audit is clean on scripts/*.pl') or diag($out . $err);
like($out, qr/clean/, 'the audit reports clean');
unlike($err, qr/Wide character/, 'the audit itself prints no wide-character warning');

# --- the audit detects both defect shapes -----------------------------------
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/scripts");
open my $wf, '>:encoding(UTF-8)', "$dir/scripts/wide_literal.pl" or die "$!";
print $wf "use utf8;\nprint \"width \x{2014} dash\\n\";\n";
close $wf;
open my $df, '>:encoding(UTF-8)', "$dir/scripts/double_encode.pl" or die "$!";
print $df "use JSON::PP ();\nbinmode(STDOUT, ':encoding(UTF-8)');\nprint JSON::PP->new->utf8->canonical->encode({ t => 'x' }), \"\\n\";\n";
close $df;
open my $dcf, '>:encoding(UTF-8)', "$dir/scripts/decoded_text.pl" or die "$!";
print $dcf "use JSON::PP ();\nmy \$d = JSON::PP->new->utf8->decode('{}');\nprint \"decoded\\n\";\n";
close $dcf;
($code, $out, $err) = run_cmd($root, $^X, $audit, "--root=$dir", '--json');
is($code, 1, 'the audit exits 1 on findings');
my $report = eval { JSON::PP->new->utf8->decode($out) };
is(ref $report, 'HASH', 'the audit --json answer parses');
my %kinds = map { $_->{'kind'} => 1 } @{ $report->{'findings'} || [] };
ok($kinds{'wide-literal'}, 'the audit flags a wide literal printed without a layer');
ok($kinds{'double-encode'}, 'the audit flags UTF-8 JSON bytes printed through a UTF-8 layer');
ok($kinds{'decoded-text'}, 'the audit flags decoded text printed without a layer');

# --- the allowlist suppresses only the decoded-text debt ---------------------
open my $af, '>', "$dir/scripts/utf8_output_audit_allowlist.txt" or die "$!";
print $af "# fixture allowlist\nscripts/decoded_text.pl\n";
close $af;
($code, $out, $err) = run_cmd($root, $^X, $audit, "--root=$dir", '--json');
is($code, 1, 'the audit still exits 1 for wide-literal and double-encode');
$report = eval { JSON::PP->new->utf8->decode($out) };
%kinds = map { $_->{'kind'} => 1 } @{ $report->{'findings'} || [] };
ok(!$kinds{'decoded-text'}, 'the allowlist hides an allowlisted decoded-text script');
ok($kinds{'wide-literal'} && $kinds{'double-encode'},
	'the allowlist leaves wide-literal and double-encode findings gated');

# --- the board scripts print wide text without warning ----------------------
my $board = tempdir(CLEANUP => 1);
make_path("$board/agent-claims/jobs");
my $job = JSON::PP->new->utf8->encode({
	id => '00000001', status => 'open', title => "jawnql \x{2014} sealed \x{26A1}",
	body => "body \x{2014} \x{1F600}", labels => ['bug'], paths => ["a \x{2014} b"],
});
open my $jf, '>', "$board/agent-claims/jobs/00000001.json" or die "$!";
print $jf $job;
close $jf;

my $cwd = getcwd();
chdir $root or die "chdir $root: $!";
{
	local $ENV{'AGENT_JOBS_COMMON'} = $board;
	($code, $out, $err) = run_cmd($root, $^X, "$root/scripts/agent_jobs.pl", 'list');
	is($code, 0, 'agent_jobs.pl list works on a wide job') or diag($out . $err);
	unlike($out . $err, qr/Wide character in (?:print|printf)/,
		'agent_jobs.pl list prints a wide title and body without warning');
	like(decode('UTF-8', $out), qr/jawnql \x{2014} sealed/, 'the wide title reaches human output');
	($code, $out, $err) = run_cmd($root, $^X, "$root/scripts/agent_jobs.pl", 'list', '--json');
	is($code, 0, 'agent_jobs.pl list --json works on a wide job') or diag($out . $err);
	unlike($out . $err, qr/Wide character/, 'agent_jobs.pl list --json prints without warning');
	my $doc = eval { JSON::PP->new->utf8->decode($out) };
	is(ref $doc, 'HASH', 'the wide job JSON parses as characters');
	is($doc->{'jobs'}[0]{'title'}, "jawnql \x{2014} sealed \x{26A1}",
		'wide title survives JSON output without double encoding');
}
chdir $cwd or die "chdir back: $!";

done_testing();
