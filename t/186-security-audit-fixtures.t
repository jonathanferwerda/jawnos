# tests-for: scripts/security_audit.pl qa/security/allowlist.json qa/systemd/jawnos-security-audit.service qa/systemd/jawnos-security-audit.timer
# covers:    Fixture roots prove the audit rules fire - shell, eval, the Mojo quote, the
#           peer pin, insecure TLS - and an evidence pin survives a reflow.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;

my $root = abs_path("$FindBin::Bin/..");

# A fixture repo proves the guards fire, so a rule that silently stops matching
# is caught. The audit greps git-tracked source, so the fixture is committed,
# not merely written.
my $fx = tempdir(CLEANUP => 1);
make_path("$fx/lib", "$fx/perl");
write_file("$fx/lib/Bad.pm", join "\n",
	'package Bad;',
	'my $x = $row->{\'secret\'};',
	'my $y = `echo "$x" | base64 --decode`;',
	'my $w = system("cd \"$repo\" && ls $x");',
	'my $z = subs::peer_verify($c, $rm);',
	'my $q = system("ls ".quote($x));',
	'1;',
	'');
write_file("$fx/perl/Keep.pl", "1;\n");
# One real call, four shapes of prose. Only the call is a finding, and the
# trailing comment proves a line is judged by how it starts.
write_file("$fx/perl/Tls.pl", join "\n",
	'package Tls;',
	'my $ua = Mojo::UserAgent->new;',
	'# $ua->insecure(1) is disabled in prose only',
	'// setInsecure() only clears optional CA pointers',
	'/* setInsecure() in a block comment */',
	' * setInsecure() in a continuation line',
	'$ua->insecure(1)->get($url); # a real call, trailing note or not',
	'1;',
	'');
system('git', '-C', $fx, 'init', '-q');
system('git', '-C', $fx, 'config', 'user.email', 'test@example.invalid');
system('git', '-C', $fx, 'config', 'user.name', 'JawnOS test');
system('git', '-C', $fx, 'add', '-A');
is(system('git', '-C', $fx, 'commit', '-q', '-m', 'fixture'), 0, 'the fixture repo commits');
my $fx_json = `perl "$root/scripts/security_audit.pl" --check --json --root "$fx" 2>&1`;
my $fx_report = eval { JSON::PP->new->decode($fx_json) } || {};
my %fx_ids = map { $_->{'id'} => 1 } @{ $fx_report->{'findings'} || [] };
ok($fx_ids{'perl.shell.base64'}, 'the shell-base64 rule fires on a fixture') or diag($fx_json);
ok($fx_ids{'perl.shell.double_quoted'}, 'the double-quoted-system rule fires on a fixture') or diag($fx_json);
ok($fx_ids{'perl.shell.mojo_quote'}, 'the Mojo quote rule fires on a fixture') or diag($fx_json);
ok($fx_ids{'peer.no_pin'}, 'the unpinned-peer rule fires on a fixture') or diag($fx_json);
my @fx_tls = grep { $_->{'id'} eq 'tls.insecure' } @{ $fx_report->{'findings'} || [] };
is(scalar @fx_tls, 1, 'only the insecure-TLS call is reported, not the comments about it')
	or diag($fx_json);
is($fx_tls[0]{'line'}, 7, 'the call with a trailing comment is the hit')
	or diag($fx_json);

# --- allowlist evidence pinning -----------------------------------------------
# An evidence-pinned entry names the accepted code, wherever a reflow pushed it.
# A second eval in the same file, with different code, must stay new: the pin is
# the line's text, not its number.
my $al = tempdir(CLEANUP => 1);
make_path("$al/public/js", "$al/qa/security");
write_file("$al/public/js/fixture.js", join "\n",
	"var pad = 1;",
	"var pad = 2;",
	"var pad = 3;",
	"var a = eval('one');",
	"var b = eval('two');",
	"");
write_file("$al/qa/security/allowlist.json", JSON::PP->new->canonical->pretty->encode([
	{ id => 'js.eval', path => 'public/js/fixture.js', evidence => "eval('one')", reason => 'fixture' },
]));
system('git', '-C', $al, 'init', '-q');
system('git', '-C', $al, 'config', 'user.email', 'test@example.invalid');
system('git', '-C', $al, 'config', 'user.name', 'JawnOS test');
system('git', '-C', $al, 'add', '-A');
is(system('git', '-C', $al, 'commit', '-q', '-m', 'fixture'), 0, 'the allowlist fixture repo commits');
my $al_json = `perl "$root/scripts/security_audit.pl" --check --json --root "$al" 2>&1`;
my $al_report = eval { JSON::PP->new->decode($al_json) } || {};
my @al_evals = grep { $_->{'id'} eq 'js.eval' } @{ $al_report->{'findings'} || [] };
my ($pinned) = grep { index($_->{'evidence'}, "eval('one')") >= 0 } @al_evals;
my ($loose)  = grep { index($_->{'evidence'}, "eval('two')") >= 0 } @al_evals;
ok($pinned && $pinned->{'line'} == 4, 'the accepted eval is found three lines below the file head');
ok($pinned && $pinned->{'known'}, 'a shifted finding matching the evidence stays known')
	or diag($al_json);
ok($loose && !$loose->{'known'}, 'a different eval at a new line in the same file is new')
	or diag($al_json);

# --no-host-packages skips the slow dpkg -V; the default host pass runs it.
{
	my $bin = tempdir(CLEANUP => 1);
	my $marker = "$bin/dpkg-ran";
	write_file("$bin/dpkg", "#!/bin/sh\ntouch \"$marker\"\nexit 0\n");
	chmod 0755, "$bin/dpkg";
	my $keys = "$bin/authorized_keys";
	write_file($keys, '');
	my $ss = "$bin/ss.txt";
	write_file($ss, '');
	local $ENV{'PATH'} = "$bin:$ENV{'PATH'}";
	my $skipped = `$^X "$root/scripts/security_audit.pl" --host --no-host-packages --json --root "$fx" --authorized-keys-file "$keys" --ss-file "$ss" 2>/dev/null`;
	my $rep = eval { JSON::PP->new->decode($skipped) };
	ok(ref $rep eq 'HASH', 'the audit reports with host packages off');
	ok(!-e $marker, 'and skips dpkg -V');
	my $ran = `$^X "$root/scripts/security_audit.pl" --host --json --root "$fx" --authorized-keys-file "$keys" --ss-file "$ss" 2>/dev/null`;
	$rep = eval { JSON::PP->new->decode($ran) };
	ok(ref $rep eq 'HASH', 'the default host audit still reports');
	ok(-e $marker, 'and invokes dpkg -V');
}

done_testing();
