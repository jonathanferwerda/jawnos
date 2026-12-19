# tests-for: jw/jw_20_chirp.ino jw/jw_13_serial_lowpower.ino jw/jw_01_globals.ino lib/JawnOS/Domain/ChirpAudio.pm lib/JawnOS/Domain/Loader.pm
# covers:    The watch's send half of the chirp link. The house packs the frame
#            and sends one hex digit per symbol over the console; the watch
#            renders the 18.5-20 kHz tones on its 48 kHz codec, so a frame is
#            about ninety characters instead of a PCM upload. The watch cannot
#            hear the band, so there is no receive side here.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use RepoSource;

require JawnOS::Domain::Chirp;
require JawnOS::Domain::ChirpTransport;
require JawnOS::Domain::ChirpAudio;

my $root = repo_root();
my $dir  = tempdir(CLEANUP => 1);
my $key  = 'chirp-watch-key';
local $ENV{'JAWNOS_CHIRP_NEIGHBOURS'} = "$dir/neighbours.json";

my $jw01 = read_file("$root/jw/jw_01_globals.ino");
my $jw13 = read_file("$root/jw/jw_13_serial_lowpower.ino");
my $jw20 = read_file("$root/jw/jw_20_chirp.ino");

like($jw01, qr/static void chirp_symbols\(uint32_t tone_ms, uint32_t gap_ms, const String &hex\);/,
	'the symbol renderer is declared before the console parser');
like($jw13, qr/line\.startsWith\("syms "\)/, 'the console accepts a symbol line (the parser lowercases every line)');
like($jw20, qr/static void chirp_symbols\(uint32_t tone_ms, uint32_t gap_ms, const String &hex\)/,
	'the renderer lives with the chirp helpers');
like($jw20, qr/18500\.0f, 19000\.0f, 19500\.0f, 20000\.0f/, 'it plays the ultrasonic tone table');
like($jw20, qr/codec->open\(16, 1, 48000\)/, 'it opens the codec at 48 kHz');
like($jw20, qr/hex\[k\] - '0'/, 'each digit indexes a tone');
like($jw20, qr/voice_speaker_take\(500\)/, 'it takes the speaker from the voice ack');
like($jw20, qr/delay\(40\);\s*\n\s*codec->close\(\)/, 'it drains the codec queue before closing');
like($jw13, qr/line\.startsWith\("volset "\)/, 'a bench command sets the local codec volume');
like($jw20, qr/while \(sent < olen\)/, 'a dump sends the whole base64 line, not one TX ring');
my ($cap) = $jw13 =~ /line\.length\(\) < (\d+)/;
ok($cap && $cap >= 96, 'the console line buffer holds a whole symbol line');

# --- device discovery -------------------------------------------------------
{
	package FakeWatchRows;
	sub hashes { return $_[0]->{'rows'}; }
	package main;
	my $rows = bless([
		{ chip_ids => '[{"id":"w-1","purpose":"watch","bluetooth":"AA:BB:CC:DD:EE:FF"}]' },
		{ chip_ids => '[{"id":"d-1","purpose":"teletype","name":"Deck","bluetooth":"11:22:33:44:55:66"}]' },
	], 'FakeWatchRows');
	local *subs::db_select = sub { return bless({ rows => $rows }, 'FakeWatchRows'); };
	my $watches = subs::chirp_watch_devices();
	is(scalar @{$watches}, 1, 'a blessed row collection still yields the watch');
	is($watches->[0]{'chip_id'}, 'w-1', 'with its chip id');
	is($watches->[0]{'name'}, 'T-Watch', 'with a default watch name');
	is($watches->[0]{'kind'}, 'watch', 'and kind watch');
	is($watches->[0]{'purpose'}, 'watch', 'and purpose watch');
	my $embedded = subs::chirp_embedded_devices();
	is(scalar @{$embedded}, 2, 'embedded devices include deck and watch');
	my ($watch_row) = grep { $_->{'kind'} eq 'watch' } @{$embedded};
	my ($deck_row)  = grep { $_->{'kind'} eq 'deck' } @{$embedded};
	is($watch_row->{'chip_id'}, 'w-1', 'the watch row is in the embedded list');
	is($watch_row->{'purpose'}, 'watch', 'and keeps its purpose');
	is($deck_row->{'chip_id'}, 'd-1', 'the deck row is in the embedded list');
	is($deck_row->{'purpose'}, 'teletype', 'and keeps its purpose');
	my $decks = subs::chirp_deck_devices();
	is(scalar @{$decks}, 1, 'the deck list still excludes the watch');
	is($decks->[0]{'chip_id'}, 'd-1', 'and keeps the deck');
}

# --- the watch renders the frame over its USB console ----------------------
{
	my $port = "$dir/watch.tty";
	open(my $pf, '>', $port) or die $!;
	close $pf;
	my $fakebin = "$dir/fakebin";
	mkdir($fakebin) or die $!;
	open(my $st, '>', "$fakebin/stty") or die $!;
	print {$st} "#!/bin/sh\nexit 0\n";
	close $st;
	chmod 0755, "$fakebin/stty";
	local $ENV{'PATH'} = "$fakebin:$ENV{'PATH'}";
	local $ENV{'JAWNOS_CHIRP_SENT'} = "$dir/watch-sent.json";
	my $res = subs::chirp_watch_send({
		watch => { port => $port, chip_id => 'watch-42', name => 'T-Watch' },
		slot => 556, origin => 47884, key => $key, rating => 1, volume => 7,
	});
	ok($res->{'ok'}, 'the watch frame is written to the console');
	is($res->{'symbols'}, 96, 'the result names 96 symbols');
	is($res->{'device'}, 'watch:watch-42', 'the result names the watch device');
	my $line = scalar read_file($port);
	like($line, qr/^syms 12 8 [0-3]+\n$/, 'the watch console line uses the lower-case syms bench command');
	my ($hex) = $line =~ /^syms 12 8 ([0-3]+)\n$/;
	is(length($hex // ''), 96, 'the watch frame carries 96 symbols');
	my $sent = subs::chirp_sent_read();
	is(scalar @{$sent}, 1, 'the watch send is recorded for the map');
	is($sent->[0]{'device'}, 'watch:watch-42', 'with the watch device id');
	is($sent->[0]{'chip_id'}, 'watch-42', 'and its chip id');
	is($sent->[0]{'name'}, 'T-Watch', 'and its name');
	is($sent->[0]{'place'}, 'private', 'and the place it sent');
}

# --- the watch device is found through the env port ------------------------
{
	my $port = "$dir/watch-env.tty";
	local $ENV{'JAWNOS_CHIRP_WATCH_PORT'} = $port;
	local *subs::db_select = sub {
		return bless({ rows => [ {
			chip_ids => '[{"id":"watch-env","purpose":"watch","name":"Wrist","bluetooth":"AA:BB:CC:DD:EE:FF"}]',
		} ] }, 'FakeWatchRows');
	};
	my $watch = subs::chirp_watch_device();
	ok($watch, 'the watch device is discovered through the env port');
	is($watch->{'port'}, $port, 'the env port wins');
	is($watch->{'chip_id'}, 'watch-env', 'with the discovered chip id');
	is($watch->{'name'}, 'Wrist', 'and its name');
}

# --- beacon senders keep the deck slot and give the watch its own ----------
{
	local $ENV{'JAWNOS_CHIRP_NEIGHBOURS'} = "$dir/beacon-neighbours.json";
	open(my $nf, '>', "$dir/beacon-neighbours.json") or die $!;
	print {$nf} '{"47883":{"origin":47883,"until":9999999999999}}';
	close $nf;
	local *subs::signatorial_designer = sub { 'de3f1c63ba2b3cfe3910ad2742c5a556' };
	local *subs::db_select = sub {
		return bless({ rows => [
			{ signatorial => 'e397332d658f988006abc0dbc57e6f9b' },
		] }, 'FakeWatchRows');
	};
	my $senders = subs::chirp_beacon_senders($key, 1, {
		deck  => { port => '/dev/null', chip_id => '13495436', name => 'Deck' },
		watch => { port => '/dev/null', chip_id => 'watch-77' },
	});
	my ($deck_sender)  = grep { ($_->{'kind'} // '') eq 'deck' } @{$senders};
	my ($watch_sender) = grep { ($_->{'kind'} // '') eq 'watch' } @{$senders};
	ok($deck_sender, 'the deck has its own sender');
	is($deck_sender->{'origin'}, 47883, 'the deck keeps its expected origin');
	is($deck_sender->{'phase'}, 11, 'and stays in its expected phase');
	ok($watch_sender, 'the watch has its own sender');
	is($watch_sender->{'device'}, 'watch:watch-77', 'the watch sender names its device');
	is($watch_sender->{'name'}, 'T-Watch', 'the watch sender defaults to T-Watch');
	isnt($watch_sender->{'phase'}, 1, 'the watch avoids the host phase');
	isnt($watch_sender->{'phase'}, 3, 'the watch avoids the roster phone phase');
	isnt($watch_sender->{'phase'}, $deck_sender->{'phase'}, 'the watch avoids the deck phase');
	is($watch_sender->{'phase'}, $watch_sender->{'origin'} % subs::chirp_send_period(),
		'the watch phase follows its origin');
}

# --- the domain loader exports the new names --------------------------------
{
	require JawnOS::Domain::Loader;
	for my $name (qw(chirp_watch_devices chirp_watch_port chirp_watch_device
		chirp_watch_send chirp_embedded_devices)) {
		ok(subs::provides($name), "the domain loader provides $name");
	}
}

done_testing();
