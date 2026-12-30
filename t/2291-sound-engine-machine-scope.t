# tests-for: perl/gb/01_state_and_defaults.pl lib/JawnOS/Domain/Audio.pm lib/JawnOS/Domain/Name.pm
# covers:    the sound engine's device and card profile are machine settings, not
#            device-class ones: two computers are both 'computer', and a picker
#            choice on one machine (its own ALSA card) must not sync onto the
#            other and point its engine at a card it does not have. A local write
#            lands on the signatorial row, a peer's class row cannot override it,
#            the class row still answers for a machine that has never chosen, and
#            the domain read/write use the machine row.
#
#            The database is a throwaway SQLite file this test creates, so the
#            live database is never touched.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile tempdir);
use File::Slurp qw(read_file);
use JSON::PP ();
use Mojo::SQLite;

require JawnOS::Domain::Audio;

my $machine = 'aaaabbbbccccddddeeeeffff00001111';
$gb::signatorial = $machine;

ok(&subs::setting_is_machine('sound', 'audio_engine_device'),
	'the engine device is a machine setting');
ok(&subs::setting_is_machine('sound', 'audio_engine_profile'),
	'and so is the engine card profile');
ok(!&subs::setting_is_machine('sound', 'audio_plan'),
	'while the house patchbay plan stays device-class');

my ($fh, $dbfile) = tempfile('jawnos-sound-machine-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text, seed text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

# The boot plan goes to a scratch file so no domain write touches the real one,
# and the absent socket keeps the engine client out of this test.
my $scratch = tempdir(CLEANUP => 1);
local $ENV{JAWNOS_AUDIO_PLAN}   = "$scratch/audio-plan.json";
local $ENV{JAWNOS_AUDIO_SOCKET} = "$scratch/audio.sock";

my $now = &subs::rightNow();
my $put = sub {
	my ($setting, $value, $device, $when) = @_;
	&subs::db_insert('settings', {
		app => 'sound', setting => $setting, value => $value, device => $device,
		timestamp => $when, server_time => $when,
		uuid => &subs::random_string_creator(20),
	});
};
my $get = sub {
	my ($setting, $device) = @_;
	my $rows = $db->query('select value from settings where app = ? and setting = ? and device = ? order by id',
		'sound', $setting, $device)->hashes;
	return @$rows ? $rows->[-1]->{'value'} : undef;
};

# --- another computer's choice synced onto the shared class row -------------
# The studio desktop picked its UM2 (PCM2902 USB Audio CODEC, ALSA id CODEC) and
# the write landed on the device-class row every computer reads.
$put->('audio_engine_device', 'alsa|hw:CODEC,0', 'computer', $now);
is(&subs::setting_grabber({ app => 'sound', setting => 'audio_engine_device' }),
	'alsa|hw:CODEC,0', 'a machine with no row of its own still reads the class row');
is_deeply(&subs::_audio_engine_device_setting_read(),
	{ backend => 'alsa', device => 'hw:CODEC,0' },
	'and the domain read falls back to it while the machine has not chosen');

# --- this machine picks its own card ----------------------------------------
my $saved = &subs::audio_engine_device_write('alsa', 'hw:PCH,0');
is($saved->{ok}, 1, 'this machine chooses its own ALSA card');
is($get->('audio_engine_device', $machine), 'alsa|hw:PCH,0',
	'the choice lands on the machine row');
is($get->('audio_engine_device', 'computer'), 'alsa|hw:CODEC,0',
	'and the shared class row is left alone for the other computer');
is_deeply(&subs::audio_engine_device_read(),
	{ backend => 'alsa', device => 'hw:PCH,0' },
	'so this machine reads its own card back');
my $boot = JSON::PP::decode_json(read_file($ENV{JAWNOS_AUDIO_PLAN}));
is($boot->{device}, 'hw:PCH,0', 'and the startup copy names the machine\'s own card');

# a newer peer sync of the class row does not repoint this machine
&subs::setting_setter({
	app => 'sound', setting => 'audio_engine_device',
	value => 'alsa|hw:CODEC,0', device => 'computer', sync => 1,
	timestamp => $now + 5000,
});
is_deeply(&subs::audio_engine_device_read(),
	{ backend => 'alsa', device => 'hw:PCH,0' },
	'a synced class row cannot repoint a machine that has chosen');

# --- the card profile follows the same machine row --------------------------
&subs::_audio_engine_profile_write('alsa_card.usb-UMC202HD', 'pro-audio');
is($get->('audio_engine_profile', $machine), 'alsa_card.usb-UMC202HD|pro-audio',
	'a profile choice lands on the machine row');
is($get->('audio_engine_profile', 'computer'), undef,
	'and not on the shared class row');
is_deeply(&subs::_audio_engine_profile_read(),
	{ card => 'alsa_card.usb-UMC202HD', profile => 'pro-audio' },
	'and the domain reads this machine\'s profile back');

$put->('audio_engine_profile', 'alsa_card.usb-OTHER|pro-audio', 'computer', $now + 5000);
is_deeply(&subs::_audio_engine_profile_read(),
	{ card => 'alsa_card.usb-UMC202HD', profile => 'pro-audio' },
	'a peer class profile cannot override this machine\'s card profile');

&subs::_audio_engine_profile_clear();
is($get->('audio_engine_profile', $machine), '',
	'the clear blanks the machine row');
is($get->('audio_engine_profile', 'computer'), 'alsa_card.usb-OTHER|pro-audio',
	'and leaves the peer class row alone');
is(&subs::_audio_engine_profile_read(), undef,
	'so this machine reads no profile');

# --- the domain calls pass no device, letting the gate scope them -----------
{
	my $audio = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Audio.pm");
	my ($read) = $audio =~ /(sub _audio_engine_device_setting_read \{.*?setting_grabber\(\{.*?\}\))/s;
	ok($read && $read !~ /device\s*=>/, 'the device read passes no device argument');
	my ($profile) = $audio =~ /(sub _audio_engine_profile_read \{.*?setting_grabber\(\{.*?\}\))/s;
	ok($profile && $profile !~ /device\s*=>/, 'and neither does the profile read');
	my ($write) = $audio =~ /(sub audio_engine_device_write \{.*?\n\}\n)/s;
	ok($write && $write !~ /audio_engine_device_setting,\s*\n\s*device\s*=>/,
		'and the device write leaves the key to the settings gate');
}

done_testing();
