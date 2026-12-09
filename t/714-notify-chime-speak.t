# tests-for: lib/JawnOS/Domain/Notify.pm
# covers:    The chime and the voice are independent deliveries. A notice can
#            chime only, speak only, do both, or do neither; an explicit chime
#            or speak wins over the legacy `silent` master (the phone's alarm
#            keeps its Android notice quiet while the phone still speaks), and a
#            whitespace-only `words` leaves the voice off.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Notify;

# The notice's dependencies are the service layer's: it reads the machine and
# the settings through them, forks the player, and talks to Android through the
# device bridge. Stub them so a case only sees the chime/voice decision, then
# hand back what it did.
sub run_notice {
	my ($extra, %opt) = @_;
	my (@said, @commands, @frames, @argv, @subprocessors, @device_calls);

	local $ENV{PORT_AHOY} = '3000';
	local $subs::device = $opt{device} || 'PC';
	local *subs::config_reader = sub { return { name => 'House' } };
	local *subs::format_name = sub { return $_[0] };
	local *subs::shorthand_name = sub { return $_[0] };
	local *subs::unformat_name = sub { return $_[0] };
	local *subs::machine_hostname = sub { return 'host' };
	local *subs::vacation_active = sub { return 0 };
	local *subs::rightNow = sub { return 1_700_000_000_000 };
	local *subs::random_string_creator = sub { return 'randuuid' };
	local *subs::settings_grabber = sub { return {} };
	local *subs::setting_grabber = sub {
		my ($args) = @_;
		return $opt{chime_list}
			if ref $args eq 'HASH' && ($args->{'setting'} || '') eq 'notification_devices';
		return '';
	};
	local *subs::sound_muted_for = sub { return $opt{muted} ? 1 : 0 };
	local *subs::device_setter = sub { return 'PC' };
	local *subs::signatorial_designer = sub { return 'PC' };
	local *subs::device_lister = sub { return {} };
	local *subs::icon_for = sub { return $_[0] };
	local *subs::main_image_inline_b64 = sub { return undef };
	local *subs::db_query = sub { return bless {}, 'NotifyTest::Rows' };
	local *subs::db_insert = sub { return 1 };
	local *subs::db_update = sub { return 1 };
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	local *subs::subprocessor = sub {
		my ($cb, $opts) = @_;
		push @subprocessors, $opts->{name};
		$cb->();
		return 1;
	};
	local *subs::run_command = sub { push @commands, [@_]; return 1 };
	local *subs::say_it = sub { push @said, $_[0]; return 1 };
	local *subs::device_call = sub { push @device_calls, [@_]; return 1 };
	local *subs::app_component = sub { return 'component' };
	local *subs::app_action = sub { return 'action' };
	local *JawnOS::Platform::Audio::player_available = sub { return $opt{player} ? 1 : 0 };
	local *JawnOS::Platform::Audio::player_argv = sub {
		push @argv, $_[0];
		return ();
	};
	local *Websocket::send = sub { push @frames, [@_]; return 1 };

	subs::notification_sender({
		app => 'testing',
		role => 'citizen',
		type => 'testing',
		title => 'Title',
		message => 'The message',
		%{$extra},
	}, undef);

	return {
		said => \@said,
		commands => \@commands,
		frames => \@frames,
		argv => \@argv,
		subprocessors => \@subprocessors,
		device_calls => \@device_calls,
	};
}

# --- chime only --------------------------------------------------------------
my $r = run_notice({ chime => 1, speak => 0, words => 'Not spoken' }, player => 0);
is(scalar @{ $r->{frames} }, 1, 'chime only: the web path sends one sound frame');
is($r->{frames}[0][0], 'server', 'on the server channel');
is($r->{frames}[0][1]{'type'}, 'sound', 'the frame names the sound');
is(scalar @{ $r->{said} }, 0, 'and says nothing');

$r = run_notice({ chime => 1, speak => 0, words => 'Not spoken' }, player => 1);
is(scalar @{ $r->{argv} }, 1, 'chime only: the local path asks the player for the sound');
is(scalar @{ $r->{said} }, 0, 'and still says nothing');

# --- voice only --------------------------------------------------------------
$r = run_notice({ chime => 0, speak => 1, words => 'Call Casey' }, player => 0);
is(scalar @{ $r->{frames} }, 0, 'voice only: no sound frame');
is_deeply($r->{said}, ['Call Casey'], 'the words are spoken');

$r = run_notice({ chime => 0, speak => 1, words => 'Call Casey' }, player => 1);
is(scalar @{ $r->{argv} }, 0, 'voice only on the local path: no player');
is_deeply($r->{said}, ['Call Casey'], 'and the words are still spoken');

# --- both --------------------------------------------------------------------
$r = run_notice({ chime => 1, speak => 1, words => 'Both please' }, player => 0);
is(scalar @{ $r->{frames} }, 1, 'both: the sound frame leaves');
is_deeply($r->{said}, ['Both please'], 'and the words are spoken');

# --- neither -----------------------------------------------------------------
$r = run_notice({ chime => 0, speak => 0, words => 'Nothing' }, player => 0);
is(scalar @{ $r->{frames} }, 0, 'neither: no sound frame');
is(scalar @{ $r->{said} }, 0, 'and no speech');

# --- silent with no flags is both off ---------------------------------------
$r = run_notice({ silent => 1 }, player => 0);
is(scalar @{ $r->{frames} }, 0, 'silent with no flags: no chime');
is(scalar @{ $r->{said} }, 0, 'and no speech');

# --- silent is only the default, an explicit flag overrides it ---------------
# The phone's alarm sends this so the Android notice is quiet while the phone
# still speaks.
$r = run_notice({ silent => 1, chime => 0, speak => 1, words => 'Call from Casey' }, device => 'mobile');
is(scalar @{ $r->{frames} }, 0, 'the mobile case sends no sound frame');
is(scalar @{ $r->{argv} }, 0, 'and plays no local chime');
is(scalar @{ $r->{commands} }, 0, 'and runs no synth command');
is_deeply($r->{said}, ['Call from Casey'], 'the phone still speaks');
is(scalar @{ $r->{device_calls} }, 1, 'and posts one Android notice');
is($r->{device_calls}[0][0], 'notification.post', 'through the bridge');
is($r->{device_calls}[0][1]{'silent'}, 1, 'with the quiet flag from silent => 1');

# --- whitespace-only words says nothing --------------------------------------
$r = run_notice({ chime => 0, speak => 1, words => " \t\n" }, player => 0);
is(scalar @{ $r->{said} }, 0, 'a whitespace-only words is no speech');

# --- a muted house or a chime list that leaves this machine out forces both ---
$r = run_notice({ chime => 1, speak => 1, words => 'Muted' }, player => 0, muted => 1);
is(scalar @{ $r->{frames} }, 0, 'a muted house chimes nothing');
is(scalar @{ $r->{said} }, 0, 'and speaks nothing');

$r = run_notice({ chime => 1, speak => 1, words => 'Elsewhere' }, player => 0,
	chime_list => '["Other machine"]');
is(scalar @{ $r->{frames} }, 0, 'a chime list that leaves this machine out chimes nothing');
is(scalar @{ $r->{said} }, 0, 'and speaks nothing');

# --- the synth is a chime, not a reading -------------------------------------
$r = run_notice({ synth => 'play beep.mp3', message => 'read me' }, player => 0);
is_deeply($r->{subprocessors}, ['Audio file player'], 'the synth runs on its own player');
is(scalar @{ $r->{commands} }, 1, 'and runs the synth command');
is(scalar @{ $r->{said} }, 0, 'a synth with no words does not read the message');

$r = run_notice({ synth => 'play beep.mp3', chime => 0, speak => 1, words => 'Spoken' }, player => 0);
is(scalar @{ $r->{commands} }, 0, 'the synth is skipped when the chime is off');
is_deeply($r->{said}, ['Spoken'], 'but the voice still goes out');

# A caller that names the voice gets the message read even beside a synth; one
# that passes no words and no speak keeps the old silent synth.
$r = run_notice({ synth => 'play beep.mp3', speak => 1 }, player => 0);
is(scalar @{ $r->{commands} }, 1, 'a synth with speak asked for still plays the chime');
is_deeply($r->{said}, ['The message'], 'and reads the message');

done_testing();

package NotifyTest::Rows;

sub hashes { return [] }
