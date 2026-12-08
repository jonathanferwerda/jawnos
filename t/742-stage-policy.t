# tests-for: lib/JawnOS/Stage/Mode.pm lib/JawnOS/Stage/Runner.pm lib/JawnOS/Stage/Store.pm lib/JawnOS/Stage/Facts.pm
# covers:    The live-fact and stored-mode slice: JawnOS::Stage::Facts reads the
#            Silence/house level, the padlock and the clock ring file and marks a
#            probe it cannot read; the resolver lets a valid stored mode override
#            a compiled one and ignores an invalid entry with definition_errors;
#            live silence/mute/alarm block while a call defers; a fresh gateway
#            status file supplies the call fact without a pactl/Mixer probe; the
#            padlock is carried but does not block media; a scene's mode/device step carries
#            substituted resolved values and reasons; and a step whose driver
#            module is absent is unsupported rather than a crash.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json);

use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Mode ();
use JawnOS::Stage::Runner ();
use JawnOS::Stage::Facts ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name sound_house_level silence_active clock_rings_read
	setting_grabber setting_setter rightNow signatorial_designer
);

# The store keys runs by machine; a fixed identity keeps this file's rows apart.
local *subs::signatorial_designer = sub { return 'stage-policy-test-machine' };

# Facts must not consult the host: pin the live probes to quiet defaults here and
# vary the one each block is about. A padlock local also keeps the test off the
# sandbox security table.
local *subs::silence_active = sub { return 0 };
local *subs::sound_house_level = sub { return 'sound' };
local *subs::clock_rings_read = sub { return {} };
local *Manager::padlock_global_locked = sub { return 0 };

# The call fact is read from the gateway's status file. Point every Facts call
# in this file at a temp path so the machine's real ~/.president/sco.json can
# never answer; each block writes or removes that file itself.
my $sco_dir  = tempdir(CLEANUP => 1);
my $sco_path = "$sco_dir/sco.json";
local $ENV{'JAWNOS_SCO_STATUS_FILE'} = $sco_path;

sub write_sco_status {
	my ($data) = @_;
	open(my $fh, '>', $sco_path) or die "open $sco_path: $!";
	print {$fh} encode_json($data);
	close $fh;
	return $sco_path;
}

{
	package FakeStagePolicyC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } } }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
}
package main;

# --------------------------------------------------- stored mode overrides compiled
my $save = JawnOS::Stage::Store::stage_mode_save({ name => 'movie', volume => 42 });
ok($save->{'ok'}, 'a stored mode saves');
is($save->{'mode'}{'volume'}, 42, 'with the stored volume');

my $run = JawnOS::Stage::Runner::stage_run_scene(
	FakeStagePolicyC->new(), 'watch_movie', { room => 'living room', mode => 'movie' },
);
ok($run->{'ok'}, 'the scene runs');
is($run->{'mode'}{'volume'}, 42, 'the stored movie override reaches the resolver');
is($run->{'resolved'}{'volume'}, 42, 'and the resolved view');

# --------------------------------------------------- an invalid stored mode is ignored
my $modes = JawnOS::Stage::Store::stage_mode_list();
push @{ $modes }, { name => 'broken', layer => 'nowhere', volume => 99 };
my $written = subs::setting_setter({
	app => 'stage', setting => 'stage_mode', device => 'all', value => encode_json($modes),
});
ok($written, 'a deliberately invalid stored row is written for the test');

$run = JawnOS::Stage::Runner::stage_run_scene(
	FakeStagePolicyC->new(), 'watch_movie', { mode => 'movie' },
);
ok($run->{'ok'}, 'an invalid stored mode does not crash the run');
is($run->{'mode'}{'volume'}, 42, 'the valid stored mode still answers');
my ($bad) = grep { ($_->{'name'} // '') eq 'broken' } @{ $run->{'definition_errors'} || [] };
ok($bad, 'the invalid entry is reported');
like($bad ? $bad->{'error'} : '', qr/unknown layer 'nowhere'/, 'with the validation reason');

# --------------------------------------------------- live silence blocks
{
	local *subs::silence_active = sub { return 1 };
	my $silent = JawnOS::Stage::Runner::stage_run_scene(
		FakeStagePolicyC->new(), 'watch_movie', { mode => 'movie' },
	);
	ok($silent->{'mode'}{'blocked'}, 'live silence blocks the media');
	ok(!defined $silent->{'mode'}{'volume'}, 'with no volume');
	is($silent->{'facts'}{'silence'}, 1, 'and the fact is carried');
	is($silent->{'mode'}{'reasons'}[0]{'source'}, 'silence', 'the reason names silence');
}

# --------------------------------------------------- live mute blocks
{
	local *subs::sound_house_level = sub { return 'mute' };
	my $muted = JawnOS::Stage::Runner::stage_run_scene(
		FakeStagePolicyC->new(), 'watch_movie', { mode => 'movie' },
	);
	ok($muted->{'mode'}{'blocked'}, 'a live mute level blocks the media');
	is($muted->{'facts'}{'house_level'}, 'mute', 'the house level is carried');
	is($muted->{'mode'}{'reasons'}[0]{'source'}, 'house_level', 'the reason names the level');
}

# --------------------------------------------------- a ringing alarm blocks
{
	local *subs::clock_rings_read = sub { return { alarm_1 => { ringing => 1 } } };
	my $alarmed = JawnOS::Stage::Runner::stage_run_scene(
		FakeStagePolicyC->new(), 'watch_movie', { mode => 'movie' },
	);
	ok($alarmed->{'facts'}{'alarm_active'}, 'the ring file supplies the alarm fact');
	ok($alarmed->{'mode'}{'blocked'}, 'a ringing alarm blocks the media');
	is($alarmed->{'mode'}{'reasons'}[0]{'source'}, 'alarm_active', 'the reason names the alarm');
}

# --------------------------------------------------- a call defers
{
	my $called = JawnOS::Stage::Runner::stage_run_scene(
		FakeStagePolicyC->new(), 'watch_movie', { mode => 'movie', call_active => 1 },
	);
	ok($called->{'mode'}{'deferred'}, 'a live call defers the media');
	ok(!$called->{'mode'}{'blocked'}, 'rather than blocking it');
	is($called->{'facts'}{'call_active'}, 1, 'the call fact is carried');
	is($called->{'mode'}{'reasons'}[0]{'source'}, 'call_active', 'the reason names the call');
}

# --------------------------------------------------- a fresh status file defers
{
	write_sco_status({ ok => 1, state => 'in_call', updated => time });
	my $mixer_calls = 0;
	local *JawnOS::Sco::Mixer::call_active = sub { $mixer_calls++; return 1 };
	my $called = JawnOS::Stage::Runner::stage_run_scene(
		FakeStagePolicyC->new(), 'watch_movie', { mode => 'movie' },
	);
	ok($called->{'mode'}{'deferred'}, 'a live call status file defers the media');
	ok(!$called->{'mode'}{'blocked'}, 'rather than blocking it');
	is($called->{'facts'}{'call_active'}, 1, 'the status file supplies the call fact');
	is($called->{'mode'}{'reasons'}[0]{'source'}, 'call_active', 'the reason names the call');
	is($mixer_calls, 0, 'and the fact cost no pactl/Mixer probe');
	unlink $sco_path;
}

# --------------------------------------------------- padlock is carried, not a veto
{
	local *Manager::padlock_global_locked = sub { return 1 };
	my $locked = JawnOS::Stage::Runner::stage_run_scene(
		FakeStagePolicyC->new(), 'watch_movie', { mode => 'movie' },
	);
	ok($locked->{'ok'}, 'a locked padlock still resolves the media');
	ok(!$locked->{'mode'}{'blocked'}, 'the padlock does not block media');
	is($locked->{'mode'}{'volume'}, 42, 'and leaves the level alone');
	is($locked->{'facts'}{'padlock_locked'}, 1, 'the padlock is carried as a fact');
	my ($reason) = grep { ($_->{'source'} // '') eq 'padlock_locked' }
		@{ $locked->{'mode'}{'reasons'} || [] };
	ok($reason, 'and as a reason');
}

# --------------------------------------------------- device/mode steps resolve
{
	JawnOS::Stage::Store::stage_scene_save({
		name  => 'resolved_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [
			{ type => 'mode' },
			{
				type   => 'device',
				device => 'receiver',
				set    => { volume => '{volume}', mode => '{mode}' },
			},
		],
	});
	my $probe = JawnOS::Stage::Runner::stage_run_scene(
		FakeStagePolicyC->new(), 'resolved_probe', {},
	);
	is($probe->{'resolved'}{'values'}{'volume'}, 42, 'the run carries the effective values');
	is($probe->{'resolved'}{'steps'}[0]{'type'}, 'mode', 'the first resolved step is the mode');
	is($probe->{'resolved'}{'steps'}[0]{'volume'}, 42, 'with the resolved volume');
	ok(ref $probe->{'resolved'}{'steps'}[0]{'reasons'} eq 'ARRAY', 'and its reasons');
	ok(ref $probe->{'resolved'}{'steps'}[0]{'trace'} eq 'ARRAY', 'and its trace');
	is($probe->{'resolved'}{'steps'}[1]{'type'}, 'device', 'the device step is resolved');
	is($probe->{'resolved'}{'steps'}[1]{'device'}, 'receiver', 'with its device name');
	is($probe->{'resolved'}{'steps'}[1]{'set'}{'volume'}, 42,
		'with {volume} substituted from the resolution');
	is($probe->{'resolved'}{'steps'}[1]{'set'}{'mode'}, 'movie',
		'and {mode} substituted too');
	ok(ref $probe->{'resolved'}{'steps'}[1]{'reasons'} eq 'ARRAY', 'the device step carries reasons');
}

# --------------------------------------------------- a blocked scene skips device steps
{
	my $driver_calls = 0;
	local *JawnOS::Stage::Driver::stage_apply_step = sub {
		$driver_calls++;
		return { ok => 1, applied => 1, skipped => 0 };
	};

	{
		local *subs::silence_active = sub { return 1 };
		my $blocked = JawnOS::Stage::Runner::stage_run_scene(
			FakeStagePolicyC->new(), 'resolved_probe', {},
		);
		my $step = $blocked->{'steps'}[1];
		is($driver_calls, 0, 'a blocked scene never calls the device driver');
		is($step->{'skipped'}, 1, 'the device step is skipped');
		is($step->{'ok'}, 1, 'as a resolved answer, not a failure');
		is($step->{'applied'}, 0, 'and applies nothing');
		ok($step->{'blocked'}, 'the blocked fact is carried');
		like($step->{'speech'}, qr/the house is blocking sound/, 'and says why');
	}

	{
		my $deferred = JawnOS::Stage::Runner::stage_run_scene(
			FakeStagePolicyC->new(), 'resolved_probe', { call_active => 1 },
		);
		my $step = $deferred->{'steps'}[1];
		is($driver_calls, 0, 'a deferred scene never calls the device driver');
		is($step->{'skipped'}, 1, 'the device step is skipped');
		ok($step->{'deferred'}, 'the deferral is carried');
		like($step->{'speech'}, qr/a call is holding the sound/, 'and says why');
	}
}

# --------------------------------------------------- absent driver is unsupported
{
	my $driver_ready = eval {
		require JawnOS::Stage::Driver;
		JawnOS::Stage::Driver->can('stage_apply_step') ? 1 : 0;
	};
	SKIP: {
		skip 'the Stage driver module is in this tree; its own slice pins its result', 3
			if $driver_ready;
		my $probe = JawnOS::Stage::Runner::stage_run_scene(
			FakeStagePolicyC->new(), 'resolved_probe', {},
		);
		is($probe->{'steps'}[1]{'unsupported'}, 1, 'a device step without its driver is unsupported');
		is($probe->{'steps'}[1]{'ok'}, 0, 'and does not claim success');
		like($probe->{'steps'}[1]{'error'}, qr/unsupported step type 'device'/,
			'with the type named');
	}
}

# --------------------------------------------------- facts mark what they cannot read
{
	my $facts = JawnOS::Stage::Facts::stage_facts(FakeStagePolicyC->new());
	ok(!defined $facts->{'call_active'}, 'a call is unknown without a caller reading');
	ok((grep { $_ eq 'call_active' } @{ $facts->{'unknown'} || [] }),
		'and the name is marked unknown');
	is($facts->{'alarm_active'}, 0, 'the ring file answers the alarm fact');
	ok(!(grep { $_ eq 'alarm_active' } @{ $facts->{'unknown'} || [] }),
		'so the alarm is not marked unknown');
}

{
	local *subs::clock_rings_read = sub { die "no ring file\n" };
	my $facts = JawnOS::Stage::Facts::stage_facts(FakeStagePolicyC->new());
	ok(!defined $facts->{'alarm_active'}, 'an unreadable ring file fails open to unknown');
	ok((grep { $_ eq 'alarm_active' } @{ $facts->{'unknown'} || [] }),
		'and the name is marked unknown');
}

{
	my $facts = JawnOS::Stage::Facts::stage_facts(
		FakeStagePolicyC->new(), { call_active => 1, alarm_active => 0 },
	);
	is($facts->{'call_active'}, 1, 'a caller-supplied call reading is honoured');
	is($facts->{'alarm_active'}, 0, 'and a caller-supplied alarm reading too');
	ok(!(grep { $_ eq 'call_active' } @{ $facts->{'unknown'} || [] }),
		'a supplied reading is not marked unknown');
}

done_testing();
