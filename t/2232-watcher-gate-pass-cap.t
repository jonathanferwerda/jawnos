# tests-for: perl/utility_jobs.pl
# covers:    A watcher tick that only returns its gate verdict ("not the coding
#           box", "not in view") must not take one of the two pass slots or
#           count as a busy tick. Two 4-5s watchers filling the cap every tick
#           stopped remote_machine_sync on a laptop or phone that adopted the
#           default intervals, so the house's ten-minute ai_balance reading
#           never reached the Cost page there.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $src = read_file(repo_root() . '/perl/utility_jobs.pl');

my ($gate_sub) = $src =~ /(sub utility_gate_verdict \{.*?\n\})/s;
ok($gate_sub, 'utility_gate_verdict is one sub');

{
	my $pkg = 'JawnOS::Test::UtilityGateVerdict';
	my $ok = eval "package $pkg; $gate_sub\n1;";
	is($@, '', 'the helper compiles under strict');
	ok($ok, 'and loads');
	my $verdict = $pkg->can('utility_gate_verdict');
	ok($verdict, 'the harness can call it');

	is($verdict->('land_queue_watch', 'land queue: not a computer or server'), 1,
		'a phone or tablet landing watcher is a gate verdict');
	is($verdict->('land_queue_watch', 'land queue: not the coding box'), 1,
		'a non-coding-box landing watcher is a gate verdict');
	is($verdict->('land_queue_watch', 'land queue: not in view'), 1,
		'no open Land pane is a gate verdict');
	is($verdict->('intelligence_claim_watch', 'claim board: not a computer or server'), 1,
		'a phone or tablet claim watcher is a gate verdict');
	is($verdict->('intelligence_claim_watch', 'claim board: not the coding box'), 1,
		'a non-coding-box claim watcher is a gate verdict');
	is($verdict->('intelligence_claim_watch', 'claim board: not in view'), 1,
		'no open Agents pane is a gate verdict');
	is($verdict->('intelligence_claim_watch', 'claim board: not a checkout'), 1,
		'a machine without a checkout is a gate verdict');

	is($verdict->('land_queue_watch', 'land queue: 3 rows, pushed to Laptop'), 0,
		'a real landing watcher pass is work');
	is($verdict->('intelligence_claim_watch', 'claim board: idle'), 0,
		'a checked idle board is work');
	is($verdict->('remote_machine_sync', 'land queue: not the coding box'), 0,
		'only the watchers get the gate-verdict release');
	is($verdict->('land_queue_watch', undef), 0, 'no line is not a verdict');
	is($verdict->('land_queue_watch', 'land queue: not the coding boxed'), 0,
		'the verdict is matched whole');
}

my ($runner) = $src =~ /(sub utility_runner\(\) \{.*?\n\}\n)/s;
ok($runner, 'utility_runner is still one sub');
like($runner, qr/\$started--;/, 'a gate verdict gives its pass slot back');
like($runner, qr/delete \$ran_jobs\{\$t\};/, 'and is not counted as a ran job');
like($runner, qr/\$ran = 0 unless keys %ran_jobs;/, 'a gate-only tick leaves the idle marker alone');
like($runner, qr/\$slot->\{'due'\} = \$done \+ \$utility_gate_hold_ms/,
	'a standing gate verdict holds the watcher a minute out');
like($src, qr/our \$utility_gate_hold_ms = 60 \* 1000;/,
	'the hold is a minute');

done_testing();
