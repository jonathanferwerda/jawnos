#!/usr/bin/perl
# tests-for: perl/utility_jobs.pl lib/JawnOS/Domain/Render.pm
# covers:    every utility run records the CPU milliseconds it burned beside
#            its wall time, and the tick line names each job that ran, so a
#            power audit can see which interval job is worth slowing without
#            opening the tree.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON ();
use RepoSource;

my $root = repo_root();

# ---- the tick's cost note --------------------------------------------------
my $render = read_file("$root/lib/JawnOS/Domain/Render.pm");
my ($note_body) = $render =~ /(sub utility_cost_note\s*\{.*?\n\})/s;
ok($note_body, 'Render.pm defines utility_cost_note') or BAIL_OUT('cannot pin the cost note');
{
	no warnings 'redefine';
	eval $note_body;
	is($@, '', 'the cost note compiles') or diag($@);
}

SKIP: {
	skip 'utility_cost_note did not compile', 5 unless defined &main::utility_cost_note;

	is(main::utility_cost_note(undef), '', 'no runs means no note');
	is(main::utility_cost_note({}), '', 'an empty tick adds nothing');
	is(main::utility_cost_note({ git_sync => '42/31' }), 'git_sync 42/31ms',
		'a run names its wall and CPU milliseconds');
	is(main::utility_cost_note({ land_queue_watch => '18/9', git_sync => '42/31' }),
		'git_sync 42/31ms; land_queue_watch 18/9ms', 'runs are named in a stable order');
	is(main::utility_cost_note({ idle => '0/0' }), 'idle 0/0ms',
		'a job that did no work is still attributed');
}

# ---- the runner measures CPU beside wall time ------------------------------
my $scheduler = read_file("$root/perl/utility_jobs.pl");
like($scheduler, qr/use Time::HiRes \(\)/, 'the runner loads Time::HiRes');
like($scheduler, qr/sub utility_cpu_ms\s*\{/, 'and has a process-CPU reader');
like($scheduler, qr/CLOCK_PROCESS_CPUTIME_ID/, 'which asks the high-resolution process clock');
like($scheduler, qr/my \@cpu = times\(\);/, 'with a portable times() fallback');
like($scheduler, qr/my \$cpu_started = &utility_cpu_ms\(\);/, 'the CPU clock starts with the job');
like($scheduler, qr/my \$run_cpu = &utility_cpu_ms\(\) - \$cpu_started;/, 'and stops when it returns');
like($scheduler, qr/\$u->\{'last_cpu'\} = \$run_cpu;/, 'the run stores its CPU milliseconds');
like($scheduler, qr/\$ran_jobs\{\$t\} = \$u->\{'last_runtime'\} \. '\/' \. \$run_cpu;/,
	'and the tick remembers the wall/CPU pair');
like($scheduler, qr/\$u->\{'cpu_avg'\} = \$cpu_average;/, 'a rolling CPU average is kept too');
like($scheduler, qr/if \(\$trace \|\| \$ran\)/, 'the tick line is written whenever a job ran');
like($scheduler, qr/utility_cost_note\(\\%ran_jobs\)/, 'and it names each job through the cost note');
like($scheduler, qr/\$controls->\{\$signatorial\}->\{\$t\}->\{'last_cpu'\} = \$gb::timeouts->\{\$t\}->\{'last_cpu'\}/,
	'the controller banks the CPU time in the stored row');
like($scheduler, qr/\$controls->\{\$signatorial\}->\{\$t\}->\{'cpu_avg'\} = \$gb::timeouts->\{\$t\}->\{'cpu_avg'\}/,
	'with the rolling average');

# ---- an unchanged idle tick skips decode, fingerprint and encode -----------
# The controller blob carries every machine's job row, so a house with a few
# machines stores tens to hundreds of KB. Parsing it (Mojo::JSON is pure Perl),
# fingerprinting the stable tree with JSON::PP canonical and re-encoding it was
# measured at ~52ms of CPU on every five-second tick even when the stored string
# was exactly what the controller already held. Cache the decoded tree by its raw
# string and skip the fingerprint and encode unless something moved; the stored
# bytes and persist conditions stay identical to the uncached path.
{
	require "$root/lib/JawnOS/Domain/Render.pm";

	my ($ctl) = $scheduler =~ /(sub utility_controller\(\) \{.*?\n\t\})/s;
	ok($ctl, 'utility_controller is still one sub');
	SKIP: {
		skip 'utility_controller did not extract', 24 unless $ctl;

		my $pkg = 'JawnOS::Test::UtilityIdleTick';
		our %COUNT;
		{
			no strict 'refs';
			*{"${pkg}::decode_json"} = sub { $COUNT{'decode'}++; return Mojo::JSON::decode_json($_[0]); };
			*{"${pkg}::encode_json"} = sub { $COUNT{'encode'}++; return Mojo::JSON::encode_json($_[0]); };
			*{"${pkg}::utility_definer"} = sub { $COUNT{'definer'}++; };
			# The controller calls the Rust adopt helpers behind the flag; this
			# harness stubs the core as unavailable so the Perl migrations and status
			# comparisons run unchanged (Slice F9).
			*{"${pkg}::utility_rust_adopt_row"} = sub { return (0, 0); };
			*{"${pkg}::utility_rust_status"} = sub { return undef; };
			*{"${pkg}::utility_rust_prune"} = sub { return (0, 0); };
		}
		my $decl = 'our ($utility_controls_json, $utility_controls_stable, $utility_controls_saved_at, $utility_controls_refresh_ms, $utility_controls_decoded_raw, $utility_controls_decoded, $utility_controls_pending, $utility_runtime_changed, %utility_nav_seen);';
		my $compiled = eval "package $pkg; no warnings 'once'; $decl \$utility_controls_refresh_ms = 60_000; $ctl\n1;";
		is($@, '', 'the extracted controller compiles under strict') or diag($@);
		ok($compiled, 'and loads');
		my $controller = $pkg->can('utility_controller');
		ok($controller, 'the harness can call it');

		my $clock = 1_700_000_000_000;
		my $stored;
		my $setter_n = 0;
		{
			no warnings 'redefine', 'once';
			*subs::database_grabber = sub { return (1, 'test', 'sqlite'); };
			*subs::signatorial_designer = sub { return 'sig'; };
			*subs::device_setter = sub { return 'computer'; };
			*subs::setting_grabber = sub { return $stored; };
			*subs::setting_setter = sub { my ($a) = @_; $stored = $a->{'value'}; $setter_n++; return 1; };
			*subs::rightNow = sub { return $clock; };
			*subs::sync_update_interval_get = sub { return 0; };
			*subs::batch_interval = sub { return undef; };
			*subs::log_writer = sub { return; };
			*Websocket::send = sub { return; };
			my $real_fp = \&subs::utility_controller_fingerprint;
			*subs::utility_controller_fingerprint = sub { $COUNT{'fp'}++; return $real_fp->(@_); };
		}
		$gb::timeouts = {
			__settings => { last_change => 999 },
			alpha => { toggle => 'on', interval => 60, last_run => $clock - 1000 },
			beta => { toggle => 'off', interval => 60 },
		};
		@gb::device_types = ();
		$gb::utility_defaults = {
			alpha => { toggle => 'on', interval => 60 },
			beta => { toggle => 'off', interval => 60 },
		};
		$gb::utility_adopted = 1;
		$gb::utility_running = 1;
		$stored = Mojo::JSON::encode_json({
			sig => {
				__settings => { last_change => 100 },
				alpha => { toggle => 'on', interval => 60, status => 'good', last_run => $clock - 1000 },
				beta => { toggle => 'off', interval => 60 },
			},
		});
		my $tick = sub {
			%COUNT = ();
			my $before = $setter_n;
			$controller->({});
			return ($COUNT{'decode'} || 0, $COUNT{'fp'} || 0, $COUNT{'encode'} || 0, $setter_n - $before);
		};

		my @boot = $tick->();
		is($boot[0], 1, 'the first tick decodes the stored blob once');
		ok($boot[1] >= 1, 'and fingerprints it');
		is($boot[3], 1, 'and persists the stamped row');

		my @after = $tick->();
		is($after[0], 1, 'the tick after a persist decodes the newly stored string once');
		is($after[2], 0, 'and writes nothing when nothing changed');
		is($after[3], 0, 'with no settings write');

		my @idle = $tick->();
		is_deeply(\@idle, [0, 0, 0, 0], 'an unchanged idle tick does no decode, fingerprint, encode or write');

		$clock += 5000;
		my $ran_at = $clock - 1000;
		$gb::timeouts->{alpha}->{'last_run'} = $ran_at;
		my @volatile = $tick->();
		is($volatile[0], 0, 'a job that ran reuses the decoded tree');
		ok($volatile[1] >= 1, 'still checks the stable fingerprint');
		is($volatile[3], 0, 'and holds the volatile stamp for the slower refresh');

		$clock += 60000;
		my @stale = $tick->();
		is($stale[3], 1, 'the refresh writes the ran job stamps');
		my $persisted = Mojo::JSON::decode_json($stored);
		is($persisted->{'sig'}->{'alpha'}->{'last_run'}, $ran_at, 'and the stored row carries the new last_run');

		$tick->();
		$clock += 60000;
		my @quiet_stale = $tick->();
		is($quiet_stale[2], 0, 'a refresh with no change does not encode');
		is($quiet_stale[3], 0, 'and does not write the stored string');

		# A peer edit arrives as a different stored string: it must be decoded and
		# persisted as before even when nothing local changed.
		my $blob = Mojo::JSON::decode_json($stored);
		$blob->{'sig'}->{'beta'}->{'toggle'} = 'on';
		$stored = Mojo::JSON::encode_json($blob);
		my @peer = $tick->();
		is($peer[0], 1, 'a changed stored string is decoded');
		is($peer[3], 1, 'and its stable change is persisted');

		# The cached tree is the live runtime row after adoption, and
		# utility_definer attaches subroutine CODE refs to it. The fingerprint
		# and the stored blob must stay JSON-safe instead of dying every tick.
		{
			no warnings 'redefine';
			no strict 'refs';
			*{"${pkg}::utility_definer"} = sub {
				$COUNT{'definer'}++;
				$gb::timeouts->{'alpha'}->{'subroutine'} = sub { 1 }
					if ref $gb::timeouts eq 'HASH' && ref $gb::timeouts->{'alpha'} eq 'HASH';
			};
		}
		$clock += 5000;
		$gb::timeouts->{'__settings'}->{'last_change'} = 999;
		$gb::utility_adopted = 0;
		$gb::utility_running = 0;
		$stored = Mojo::JSON::encode_json({
			sig => {
				__settings => { last_change => $clock },
				alpha => { toggle => 'on', interval => 60, last_run => $clock - 1000 },
				beta => { toggle => 'off', interval => 60 },
			},
		});
		my $adopt_ok = eval { $controller->({}); 1 };
		ok($adopt_ok, 'an adopted cached row with live subroutine CODE refs does not kill the tick') or diag($@);
		unlike($stored, qr/"subroutine"/, 'and the persisted blob never carries the live subroutine refs');
		my $fp_code = eval { &subs::utility_controller_fingerprint({ sig => { alpha => { toggle => 'on', subroutine => sub { 1 }, last_run => 1 } } }) };
		is($@, '', 'the controller fingerprint tolerates a subroutine CODE ref');
		like($fp_code // '', qr/"toggle":"on"/, 'and keeps the stable job fields');
		unlike($fp_code // '', qr/subroutine/, 'without leaking the subroutine');
	}
}

done_testing();
