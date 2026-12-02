# tests-for: scripts/where.pl lib/JawnOS/Routes/ perl/help/
# covers:    JavaScript, firmware and Perl declarations and the bodies they
#            carry, plus the mention lines an undeclared name prints

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/where.pl";

# The locator records every lookup in the live database. A test that runs it must
# not write into the house ledger; the one test that checks the row turns this off
# for itself and points JAWNOS_WHERE_DB at a fixture.
local $ENV{'JAWNOS_WHERE_LOG_OFF'} = 1;

sub where {
	my @args = @_;
	my $err  = gensym;
	my $pid  = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# --- a JavaScript declaration ---------------------------------------------
{
	my ($code, $out) = where('jawnosAgentsPanel');
	is($code, 0, 'a JS function resolves outside the Perl maps');
	like($out, qr{^jawnosAgentsPanel\tpublic/js/manager/agents\.js:(\d+)$}m,
		'with its script and line');

	my ($line) = $out =~ /agents\.js:(\d+)/;
	my @src = split /\n/, read_file("$root/public/js/manager/agents.js");
	like($src[$line - 1], qr/^\s*function\s+jawnosAgentsPanel\b/,
		'the line is the declaration, not a call');
}

# --- a single declaration brings its body ----------------------------------
{
	my ($code, $out) = where('jawnosAgentsPanel');
	is($code, 0, 'a single JS declaration resolves');
	like($out, qr{^  var panel = \$\('#jawnos_agents'\);$}m,
		'and its first body line arrives by default, dedented');
	like($out, qr{^  \.\.\.$}m, 'a long body is capped and the cut is marked');
	unlike($out, qr{^\s*function\s+jawnosAgentsPanel\b}m,
		'the declaration line is not repeated in the body');

	(undef, $out) = where('--no-body', 'jawnosAgentsPanel');
	is(scalar(grep { /^  / } split /\n/, $out), 0, '--no-body prints no code');

	(undef, $out) = where('--body-lines', 3, 'jawnosAgentsPanel');
	my @body = grep { /^  / } split /\n/, $out;
	is(scalar @body, 4, '--body-lines 3 prints three lines and the cut');

	(undef, $out) = where('--terse', 'jawnosAgentsPanel');
	like($out, qr{^public/js/manager/agents\.js:\d+\n\z}, '--terse still suppresses the body');
}

# --- a short body ends at its brace, not at the cap ------------------------
{
	my (undef, $out) = where('now_ms');
	like($out, qr{^    return epoch_ms \+ \(uint32_t\)\(millis\(\) - epoch_ref\);$}m,
		'the sketch body comes through');
	like($out, qr{^  \}$}m, 'and stops on its closing brace');
	unlike($out, qr{offset_sane}, 'the next function is not pulled in');

	(undef, $out) = where('load_clock_font');
	like($out, qr{^  src = open\(path\)\.read\(\)$}m,
		'a python def brings its body, dedented');
}

# --- a body is opt-in for Perl, and several hits stay locations ------------
{
	my (undef, $out) = where('--body', 'guide_find_target');
	like($out, qr{^  \$opts = \{\} unless ref \$opts eq 'HASH';$}m,
		'--body works for a Perl map hit too, dedented');

	(undef, $out) = where('loop');
	is(scalar(grep { /^  / } split /\n/, $out), 0,
		'several declarations print locations only, not a wall of bodies');
}

# --- a firmware declaration, and no generated tree -------------------------
{
	my ($code, $out) = where('now_ms');
	is($code, 0, 'a sketch function resolves');
	like($out, qr{^now_ms\tjp/alarmclock/alarmclock_01_globals_clock_ble\.ino:\d+$}m,
		'to the sketch that defines it');
	unlike($out, qr{music\.js}, 'a local variable of the same name does not win');
	unlike($out, qr{/\.pio/|/build/}, 'generated trees are not searched');

	(undef, $out) = where('HOUSE_MAX');
	like($out, qr{^HOUSE_MAX\tjp/alarmclock/\S+\.ino:\d+$}m, 'a firmware #define resolves');

	(undef, $out) = where('load_clock_font');
	like($out, qr{^load_clock_font\tjw/tools/face_preview\.py:\d+$}m, 'a firmware tool def resolves');
}

# --- a mention prints the matching line, grep-style ------------------------
{
	my ($code, $out) = where('chat_method_label');
	is($code, 0, 'an undeclared name still resolves');
	like($out, qr{^  public/js/manager/chat\.js:\d+: .*chat_method_label}m,
		'a JS mention comes with its line');
	like($out, qr{^  templates/apps/chat\.html\.ep:\d+: .*chat_method_label}m,
		'and so does a template mention');
}

done_testing();
