# tests-for: scripts/stage_logic.pl
# covers:    The dev-only Datalog specification of Stage's mode/level resolver.
#            `--check` must agree with lib/JawnOS/Stage/Mode.pm on every golden
#            case, and `--explain` must print a proof tree. It is plain Perl:
#            no SWI-Prolog, no runtime dependency.

use strict;
use warnings;

use FindBin;
use Test::More;

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/stage_logic.pl";

ok(-f $script, 'scripts/stage_logic.pl exists');

my $check_output = qx{"$^X" "$script" --check 2>&1};
my $check_status = $?;

is($check_status, 0, '--check exits 0')
	or diag($check_output);
like($check_output, qr/all \d+ cases agree with JawnOS::Stage::Mode/,
	'--check reports agreement with the compiled resolver');
like($check_output, qr/^ok\s/m,
	'--check prints one ok line per golden case');
unlike($check_output, qr/\bFAIL\b/,
	'--check prints no disagreeing case');

my $explain_output = qx{"$^X" "$script" --explain 'movie+action+night 25' 2>&1};
my $explain_status = $?;

is($explain_status, 0, '--explain exits 0 for a known case')
	or diag($explain_output);
like($explain_output, qr/final\(25\)/, 'the derivation reaches the capped volume');
like($explain_output, qr/night_cap\(25\)/, 'the derivation names the night cap');
like($explain_output, qr/\bcheck: gt\(38,25\)/,
	'the derivation records the cap comparison');

done_testing();
