# tests-for: lib/JawnOS/Domain/HealthInitiative.pm lib/JawnOS/Controller/manager_health_app.pm public/js/manager/health.js templates/apps/health.html.ep perl/help/topics_apps.pl
# covers:    The per-person machine picker for the once-a-day Health rest hint.
#            The tick reads health/initiative_voice_machines (a house-wide map
#            of person app -> machine name) and speaks only on the chosen
#            machine; an absent map or an empty entry keeps the old speaker
#            gate. The Mood panel saves the choice through the wellness route,
#            which normalises the person and the machine name. The settings
#            store, the speaker gate, the clock, the hint and the speaker are
#            all stubbed, so this test reads no live database and no speaker.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use POSIX ();
use Time::Local qw(timegm);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
use RepoSource;

require JawnOS::Domain::HealthInitiative;

my $root = repo_root();

# The tick's per-machine lock lives under runtime_dir; give it a throwaway dir.
my $LOCK_DIR = tempdir(CLEANUP => 1);

# 2026-12-08 10:00 UTC; the house clock is stubbed to UTC below.
my $NOW = timegm(0, 0, 10, 8, 11, 126) * 1000;
my $DAY = '2026-12-08';

# --- the world the tick runs in -----------------------------------------------
my %SETTINGS;
my @WRITES;
my @SAID;
my @HINT_CALLS;
my $HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };
my $SUBJECT = 'jon';
my $HERE = 'Laptop';

sub key_for {
	my ($app, $setting, $device) = @_;
	return join("\x1f", $app, $setting, $device);
}

sub set_setting {
	my ($app, $setting, $device, $value) = @_;
	$SETTINGS{ key_for($app, $setting, $device) } = $value;
	return;
}

sub reset_world {
	%SETTINGS = ();
	@WRITES = ();
	@SAID = ();
	@HINT_CALLS = ();
	$SUBJECT = 'jon';
	$HERE = 'Laptop';
	$HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };
	return;
}

sub house_utc {
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = 'UTC';
	POSIX::tzset();
	return sub {
		if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
		POSIX::tzset();
	};
}

# --- the tick's machine gate --------------------------------------------------
{
	local *subs::rightNow = sub { $NOW };
	local *subs::runtime_dir = sub { $LOCK_DIR };
	local *subs::_hint_claim_settle = sub { };
	local *subs::day_key = sub {
		return POSIX::strftime('%Y-%m-%d', localtime(int($_[0] / 1000)));
	};
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { return house_utc(); };
	local *subs::device_setter = sub { 'server' };
	local *subs::sound_muted_for = sub { 0 };
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		return $SETTINGS{ key_for($opts->{'app'}, $opts->{'setting'}, $device) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		push @WRITES, { %{$opts}, device => $device };
		$SETTINGS{ key_for($opts->{'app'}, $opts->{'setting'}, $device) } = $opts->{'value'};
		return {};
	};
	local *subs::health_initiative_hint = sub {
		my ($opts) = @_;
		push @HINT_CALLS, $opts;
		return $HINT;
	};
	local *subs::say_it = sub {
		my ($text) = @_;
		push @SAID, $text;
		return;
	};
	local *subs::health_subject = sub { $SUBJECT };
	local *subs::machine_name = sub { $HERE };
	local *Manager::padlock_global_locked = sub { 0 };

	my $GATE = 1;
	local *subs::health_initiative_speaks_here = sub { $GATE };

	my $tick = \&subs::health_initiative_speak_tick;

	# No map at all: the old speaker gate decides.
	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	is($tick->($NOW), 1, 'no machine map -> the speaker gate still speaks');
	is(scalar @SAID, 1, 'and the hint is said once');

	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	$GATE = 0;
	is($tick->($NOW), 0, 'no machine map -> the speaker gate can still refuse');
	is(scalar @SAID, 0, 'and nothing is said');
	$GATE = 1;

	# An empty entry is "any speaker machine".
	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	set_setting('health', 'initiative_voice_machines', 'all', encode_json({ jon => '' }));
	is($tick->($NOW), 1, 'an empty entry falls back to the speaker gate');

	# The chosen machine is this one.
	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	set_setting('health', 'initiative_voice_machines', 'all', encode_json({ jon => 'Laptop' }));
	is($tick->($NOW), 1, 'the chosen machine being this one speaks');
	is(scalar @SAID, 1, 'and the hint is said');
	is($HERE, 'Laptop', 'the machine name is this machine');

	# The chosen machine is another one: the gate never even runs.
	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	set_setting('health', 'initiative_voice_machines', 'all', encode_json({ jon => 'Kitchen' }));
	is($tick->($NOW), 0, 'a chosen other machine does not speak');
	is(scalar @SAID, 0, 'and nothing is said');
	is(scalar @HINT_CALLS, 0, 'and the hint is not asked for');

	# Another person's choice does not apply to this subject.
	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	set_setting('health', 'initiative_voice_machines', 'all', encode_json({ sue => 'Kitchen' }));
	is($tick->($NOW), 1, 'a choice for another person leaves this subject on the gate');

	# The legacy per-device row is read when the house row is absent.
	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	$SETTINGS{ key_for('health', 'initiative_voice_machines', 'server') } = encode_json({ jon => 'Kitchen' });
	is($tick->($NOW), 0, 'a legacy per-device map still aims the hint');

	# A malformed map is ignored, not fatal.
	reset_world();
	set_setting('health', 'initiative_voice', 'all', 'on');
	set_setting('health', 'initiative_voice_machines', 'all', '{not json');
	is($tick->($NOW), 1, 'a malformed map falls back to the speaker gate');
}

# --- the save normalises and writes house-wide -------------------------------
{
	require 'JawnOS/Controller/manager_health_app.pm';

	package FakeHealthRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { $_[0]->{'rows'} }
	package FakeHealthC;
	sub new { my ($class, $params) = @_; return bless { params => $params || {}, json => undef }, $class }
	sub param { my ($s, $k) = @_; return $s->{'params'}{$k} }
	sub render { my ($s, %how) = @_; $s->{'json'} = $how{'json'}; return }
	package main;

	my %living = (jon => 1, sue => 1);

	local *Manager::media_unlock_open = sub { 1 };
	local *subs::unformat_name = sub {
		my ($name) = @_;
		my $app = lc($name // '');
		$app =~ s/[^a-z0-9]+/_/g;
		$app =~ s/^_+|_+$//g;
		return $app;
	};
	local *subs::voice_funnel_self_app = sub { 'jon' };
	local *subs::db_select = sub {
		my ($table, $where, $opts) = @_;
		my $app = (ref $opts eq 'HASH' && defined $opts->{'app'}) ? $opts->{'app'} : '';
		my @rows = $living{$app} ? ({ app => $app, name => $app, status => 'active' }) : ();
		return FakeHealthRows->new(\@rows);
	};
	local *subs::machine_name = sub { 'Laptop' };
	local *subs::house_nodes_list = sub {
		return [
			{ name => 'Laptop', ip => '10.0.0.1' },
			{ name => 'Kitchen', ip => '10.0.0.2' },
			{ name => 'Kitchen', ip => '10.0.0.3' },
			{ name => '', ip => '10.0.0.4' },
		];
	};
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		return $SETTINGS{ key_for($opts->{'app'}, $opts->{'setting'}, $device) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		push @WRITES, { %{$opts}, device => $device };
		$SETTINGS{ key_for($opts->{'app'}, $opts->{'setting'}, $device) } = $opts->{'value'};
		return {};
	};

	# The offered list is this machine and each peer once, with blanks dropped.
	my $offered = [ @{ Manager::_health_initiative_machines() } ];
	is_deeply($offered, [ 'Laptop', 'Kitchen' ], 'the picker offers this machine and each peer once');

	# A valid person and an offered machine are stored house-wide.
	reset_world();
	my $c = FakeHealthC->new({ op => 'initiative_voice_machine', person => 'jon', machine => 'Kitchen' });
	Manager::action_92331($c);
	is($c->{'json'}{'ok'}, 1, 'the machine choice saves');
	is($c->{'json'}{'person'}, 'jon', 'the living person is kept');
	is($c->{'json'}{'machine'}, 'Kitchen', 'the offered machine is kept');
	is_deeply($c->{'json'}{'machines'}, { jon => 'Kitchen' }, 'the returned map carries the choice');
	is(scalar @WRITES, 1, 'one setting is written');
	is($WRITES[0]{'app'}, 'health', 'the choice is a Health setting');
	is($WRITES[0]{'setting'}, 'initiative_voice_machines', 'it names the machine map');
	is($WRITES[0]{'device'}, 'all', 'and it is house-wide');
	is_deeply(decode_json($WRITES[0]{'value'}), { jon => 'Kitchen' }, 'the stored map is the JSON map');

	# A machine that was not offered normalises to Any and drops the entry.
	$c = FakeHealthC->new({ op => 'initiative_voice_machine', person => 'jon', machine => 'Nowhere' });
	Manager::action_92331($c);
	is($c->{'json'}{'machine'}, '', 'an unoffered machine normalises to any');
	is_deeply(decode_json($WRITES[-1]{'value'}), {}, 'and the empty entry is dropped from the map');

	# Any speaker machine also drops the entry.
	set_setting('health', 'initiative_voice_machines', 'all', encode_json({ jon => 'Kitchen', sue => 'Laptop' }));
	$c = FakeHealthC->new({ op => 'initiative_voice_machine', person => 'jon', machine => '' });
	Manager::action_92331($c);
	is_deeply(decode_json($WRITES[-1]{'value'}), { sue => 'Laptop' },
		'Any machine removes only this person, keeping the others');

	# A name that is not a living person falls back to the current subject.
	$c = FakeHealthC->new({ op => 'initiative_voice_machine', person => 'Ghost Name', machine => 'Laptop' });
	Manager::action_92331($c);
	is($c->{'json'}{'person'}, 'jon', 'a non-living person normalises to the current subject');
	is_deeply(decode_json($WRITES[-1]{'value'}), { jon => 'Laptop', sue => 'Laptop' },
		'and the machine is saved for that living person');

	# The new op is handled before the appointment branches.
	my $controller = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
	my ($action) = $controller =~ /(sub action_92331 \{.*?)(?=^sub |\z)/ms;
	my $machine_op = index($action // '', "op eq 'initiative_voice_machine'");
	my $private = index($action // '', 'my $private_open =');
	ok($machine_op >= 0, 'the controller handles the machine op');
	ok($private >= 0 && $machine_op < $private, 'and does so before the appointment branches');
}

# --- the template, the script and the help ------------------------------------
{
	my $template = read_file("$root/templates/apps/health.html.ep");
	like($template, qr/id="health_initiative_machine"/, 'the Mood panel draws the machine picker');
	like($template, qr/Any speaker machine/, 'the picker offers Any speaker machine');
	like($template, qr/Machine that speaks the rest hint/, 'the picker is labelled in on-screen words');
	like($template, qr/initiative_machines/, 'the template draws the offered machines');
	like($template, qr/\$initiative_machine\s*\|\|\s*''/, 'the saved choice is selected');

	my $js = read_file("$root/public/js/manager/health.js");
	like($js, qr/#health_initiative_machine/, 'the script listens to the machine picker');
	like($js, qr/op:\s*'initiative_voice_machine'/, 'and posts the machine op');
	like($js, qr/person:\s*healthSelect\(win, '#health_subject'\)\.val\(\)/, 'the post carries the current person');
	like($js, qr/machine:\s*\$\(this\)\.val\(\)/, 'and the chosen machine');
	like($js, qr/#health_subject[\s\S]{0,400}healthFetch\(win\)/, 'a person change redraws the machine choice');

	my $help = read_file("$root/perl/help/topics_apps.pl");
	like($help, qr/Machine that speaks the rest hint/, 'the help names the picker');
	like($help, qr/Any speaker machine keeps the old behaviour/, 'and says what Any speaker machine means');
	like($help, qr/heard only there/, 'and says a chosen machine is the only one heard');
}

my $init_src = read_file("$root/lib/JawnOS/Domain/HealthInitiative.pm");
like($init_src, qr/ble_manager_file/, 'a peer is also matched by its manager file');

done_testing();
