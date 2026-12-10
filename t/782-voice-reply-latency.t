# tests-for: lib/JawnOS/Domain/Say.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm perl/watch.pl
# covers:    the server half of the BLE prompt latency work. say_audio parts
#            ride at 768 PCM bytes - the largest part both firmwares decode
#            whole (the deck's decoder truncates silently past its fixed
#            768-byte buffer) - and name the firmwares' preload floor beside
#            the clip estimate; the stream pipe flushes per part instead of
#            per bufferful; a device's WiFi address, once proved by the
#            device itself (a WiFi clip peer, an authenticated /watch/reply
#            poll), is remembered for an hour so a later BLE clip's reply can
#            still take the WiFi road; the warm whisper server is probed
#            before any ffmpeg convert is paid for, and a clip already in the
#            exact WAV shape skips the convert; /watch/reply_audio no longer
#            deletes the answer the moment the body is sent (a fetch that
#            died mid-transfer kept the file for a re-fetch within the sweep
#            window); /watch/voice caps the whole-clip body, mirroring the
#            stream route's bound. The RX framer in Ble2.pm needed no change:
#            it already hands each part on the moment it lands (t/469).
use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use IO::Socket::INET ();
use MIME::Base64 qw(decode_base64);
use Mojo::JSON qw(decode_json encode_json);

require(root() . '/lib/JawnOS/Domain/Say.pm') unless defined &subs::watch_reply_stream;
require(root() . '/lib/JawnOS/Domain/Ai.pm') unless defined &subs::whisper_server_wav;

# --- say_audio parts: 768 bytes, the preload named, nothing lost ------------
{
	my @sent;
	my $payload = 'P' x 5000;
	{
		no warnings 'redefine';
		local *TLog::info = sub { return 1 };
		local $subs::log = bless {}, 'TLog';
		local *subs::reply_pcm_8k_stream = sub {
			my (undef, $emit) = @_;
			$emit->($payload);
			return ('piper@peer', undef);
		};
		local *subs::bluetooth_stream_open = sub { return undef };
		local *subs::bluetooth_sender = sub { push @sent, $_[0]{'message'} };
		my $ok = &subs::watch_reply_stream({ chip_id => 'watch-chip', edt => 'watch' }, 'hello');
		is($ok, 1, 'the peer render still reaches the watch');
	}
	my @audio = grep { ($_->{'type'} || '') eq 'say_audio' } @sent;
	# 5000 bytes at 768 a part: six full parts, one 392-byte remainder, one last.
	is(scalar(@audio), 8, '5000 bytes ride as 768-byte parts (6 full + remainder + last)');
	my $joined = '';
	my $biggest = 0;
	foreach my $i (0 .. $#audio) {
		my $d = $audio[$i]{'data'};
		is($d->{'seq'}, $i, "part $i runs in sequence");
		$joined .= decode_base64($d->{'audio'} // '');
		my $len = length(decode_base64($d->{'audio'} // ''));
		$biggest = $len if $len > $biggest;
	}
	is($joined, $payload, 'and every byte arrives, in order, under the part size');
	ok($biggest <= 768, 'no part exceeds the deck decoder\'s fixed 768-byte buffer');
	is($audio[0]{'data'}{'pre'}, 12000, 'the first part names the firmwares\' preload floor');
	is($audio[-1]{'data'}{'last'}, 1, 'and the empty last part still closes the clip');
}

# --- the stream pipe flushes per part, not per bufferful --------------------
{
	my $cat = `command -v cat 2>/dev/null`;
	chomp $cat;
	SKIP: {
		skip 'no cat on PATH', 2 unless length $cat;
		my $tmp = tempdir(CLEANUP => 1);
		my $sink = "$tmp/parts.jsonl";
		my $saw_early = 0;
		{
			no warnings 'redefine';
			local *TLog::info = sub { return 1 };
			local $subs::log = bless {}, 'TLog';
			local *subs::bluetooth_stream_open = sub {
				open(my $fh, '|-', "$cat > $sink") or return undef;
				return $fh;
			};
			local *subs::reply_pcm_8k_stream = sub {
				my (undef, $emit) = @_;
				$emit->('Q' x 768);   # one part: far below any pipe buffer
				Time::HiRes::sleep(0.5);
				$saw_early = (-s $sink || 0) > 0 ? 1 : 0;
				return ('piper@peer', undef);
			};
			local *subs::bluetooth_sender = sub { return 1 };
			my $ok = &subs::watch_reply_stream({ chip_id => 'watch-chip', edt => 'watch' }, 'hello');
			is($ok, 1, 'a streamed render completes');
		}
		ok($saw_early, 'and the first part reached the bridge before the stream closed (per-part flush)');
	}
}

# --- the WiFi proof: noted from the device, consulted on the BLE road -------
{
	my $tmp = tempdir(CLEANUP => 1);
	my $proof_file = "$tmp/proof.json";
	my $write_proof = sub {
		my ($ip, $age_ms) = @_;
		write_file($proof_file, encode_json({ ip => $ip, ts => &subs::rightNow() - ($age_ms || 0) }));
	};

	# A WiFi clip's peer address is noted as proof for the next turn.
	{
		unlink $proof_file;
		no warnings 'redefine';
		local *subs::device_wifi_proof_file = sub { return $proof_file };
		local *subs::network_interface_reporter = sub { return { eth0 => { ip => '192.168.1.50' } } };
		local *subs::device_lister = sub { return {} };
		my $wifi = &subs::device_wifi_reply({
			chip_id => 'watch-chip', edt => 'watch', peer_ip => '192.168.1.77',
		});
		ok($wifi, 'a peer address still answers over WiFi at once');
		my $d = eval { decode_json(read_file($proof_file)) } || {};
		is($d->{'ip'}, '192.168.1.77', 'and the address is kept as proof');
	}

	# A BLE clip (no peer) with a fresh proof and no list address: the probe
	# settles on the proof address instead of falling to BLE parts.
	{
		$write_proof->('192.168.1.66', 60000);
		no warnings 'redefine';
		local *subs::device_wifi_proof_file = sub { return $proof_file };
		local *subs::network_interface_reporter = sub { return { eth0 => { ip => '192.168.1.50' } } };
		local *subs::device_lister = sub { return {} };
		local *IO::Socket::INET::new = sub { open(my $fh, '<', '/dev/null') or return; return $fh };
		my $wifi = &subs::device_wifi_reply({ chip_id => 'watch-chip', edt => 'watch' });
		ok($wifi, 'a fresh proof carries a peerless (BLE) clip\'s reply over WiFi');
		like($wifi->{'base'}, qr{\Ahttps://192\.168\.1\.50:\d*\z}, 'on the proof address\'s subnet');
	}

	# The proof is a probe target, not a blind trust: when it no longer
	# answers, the listed address is tried and, answering, replaces it.
	{
		$write_proof->('192.168.1.66', 60000);
		my $tries = 0;
		no warnings 'redefine';
		local *subs::device_wifi_proof_file = sub { return $proof_file };
		local *subs::network_interface_reporter = sub { return { eth0 => { ip => '192.168.1.50' } } };
		local *subs::device_lister = sub { return { ip => '192.168.1.99' } };
		local *IO::Socket::INET::new = sub {
			$tries++;
			return undef if $tries == 1;
			open(my $fh, '<', '/dev/null') or return; return $fh;
		};
		my $wifi = &subs::device_wifi_reply({ chip_id => 'watch-chip', edt => 'watch' });
		ok($wifi, 'a dead proof address falls through to the listed one');
		my $d = eval { decode_json(read_file($proof_file)) } || {};
		is($d->{'ip'}, '192.168.1.99', 'and the answering address becomes the new proof');
	}

	# An hour-old proof is no proof: with nothing listed, the reply is BLE.
	{
		$write_proof->('192.168.1.66', 7200000);
		no warnings 'redefine';
		local *subs::device_wifi_proof_file = sub { return $proof_file };
		local *subs::network_interface_reporter = sub { return { eth0 => { ip => '192.168.1.50' } } };
		local *subs::device_lister = sub { return {} };
		is(&subs::device_wifi_reply({ chip_id => 'watch-chip', edt => 'watch' }), undef,
			'a stale proof alone does not claim WiFi');
	}

	# A non-LAN address is never proof, whatever route repeats it.
	{
		no warnings 'redefine';
		local *subs::device_wifi_proof_file = sub { return $proof_file };
		&subs::device_wifi_proof_note('watch-chip', '8.8.8.8');
		my $d = eval { decode_json(read_file($proof_file)) } || {};
		isnt($d->{'ip'}, '8.8.8.8', 'and a public address is refused as proof');
	}
}

# --- whisper: exact-shape WAVs skip the convert; a down server skips both ---
{
	my $pcm = "\x00\x00" x 1600;
	my $wav16 = 'RIFF' . pack('V', 36 + length($pcm))
		. 'WAVEfmt ' . pack('VvvVVvv', 16, 1, 1, 16_000, 32_000, 2, 16)
		. 'data' . pack('V', length($pcm)) . $pcm;
	is(&subs::whisper_server_wav($wav16), $wav16,
		'a 16 kHz mono PCM WAV is handed to the warm server unchanged');

	my $converted = 0;
	{
		no warnings 'redefine';
		local *subs::whisper_server_wanted = sub { return 0 };
		local *subs::whisper_server_wav = sub { $converted++; return '' };
		local *IO::Socket::INET::new = sub { return undef };
		is(&subs::whisper_server_transcribe('raw-bytes', 'auto'), '',
			'a server that is not listening answers empty at once');
		is($converted, 0, 'and no ffmpeg convert is paid for a request that will fail');
	}
	{
		$converted = 0;
		no warnings 'redefine';
		local *subs::whisper_server_wanted = sub { return 0 };
		local *subs::whisper_server_wav = sub { $converted++; return '' };
		local *IO::Socket::INET::new = sub { open(my $fh, '<', '/dev/null') or return; return $fh };
		my $text = &subs::whisper_server_transcribe('raw-bytes', 'auto');
		is($converted, 1, 'a listening server still gets the convert and the POST');
		like($text // '', qr/\A.*\z/s, 'and the (refused) POST simply answers empty here');
	}
}

# --- the routes: reply grace, the whole-clip cap, the poll's proof ----------
{
	my $watch = read_file('perl/watch.pl');
	unlike($watch, qr/on\(finish => sub \{ unlink \$path \}\)/,
		'/watch/reply_audio no longer deletes the answer on finish');
	like($watch, qr/voice: wifi clip too large/, 'an over-cap whole clip is refused by name');
	like($watch, qr/rendered\(413\)/, '... with 413, before ingest');
	like($watch, qr/4 \* 1024 \* 1024/, 'at the stream route\'s 4 MB bound');
	like($watch, qr/device_wifi_proof_note\(\$chip_id, \$c->tx->remote_address\)/,
		'and an authenticated /watch/reply poll notes the device\'s proof address');
	like($watch, qr/re-fetch of the same id/,
		'the reply file outlives a single fetch, inside the sweep window');
}

done_testing();
