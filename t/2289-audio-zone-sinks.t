#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Audio.pm
# covers:    P6 zones (job 00000198): amp/watch nodes discovered over mDNS as
#            declared-latency zone sinks. avahi-browse -rtp fixtures go through
#            Platform::Mdns::parse_browse, then the Audio zone classifier and
#            sink-state projection: audio TXT selection (printers skipped),
#            amp/watch class + latency/zone normalization, declared-latency
#            buffer frames, and active/idle/idle_zero/sleep/unavailable states.
#            The live browse/publish wire, engine zone-bus playback and watch
#            sleep timing are the distributed/hardware tail; this is the pure
#            decision the controller and Sound/zone page consume.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Audio::Engine;
require JawnOS::Audio::SystemMix;
require JawnOS::Platform::Mdns;
require JawnOS::Domain::Audio;

# Audio.pm is the shared subs:: domain package; the zone functions are pure and
# do not read settings, but the low-level fakes keep the package load identical
# to the other audio domain tests.
our %STORE;
{
	package subs;
	sub device_setter { return 'test-computer' }
	sub setting_setter {
		my ($s) = @_;
		my $key = join '/', $s->{app} // '', $s->{setting} // '', $s->{device} // '';
		$main::STORE{$key} = $s->{value};
		return;
	}
	sub setting_grabber {
		my ($s) = @_;
		my $key = join '/', $s->{app} // '', $s->{setting} // '', $s->{device} // '';
		return $main::STORE{$key};
	}
}

# One `=;` avahi parsable line per resolved instance:
# =;iface;proto;name;type;domain;host;address;port;txt
my $fixture = join("\n",
	'=;eth0;IPv4;Living Amp;_jawn._tcp;local;amp.local;10.0.0.30;7060;"audio=1" "role=amp" "latency=50" "zone=house" "rate=48000" "ch=2" "id=amp1" "name=Living Amp"',
	'=;eth0;IPv4;House Watch;_jawn._tcp;local;watch.local;10.0.0.31;7061;"audio=1" "class=E" "latency=80" "zone=house" "id=watch1" "name=House Watch"',
	'=;eth0;IPv4;OfficeJet;_ipp._tcp;local;printer.local;10.0.0.40;631;"ty=OfficeJet Pro" "product=(HP)" "note=printer"',
	''
);

my $records = JawnOS::Platform::Mdns::parse_browse($fixture);
is(scalar @$records, 3, 'fixture parses three mDNS records (amp, watch, printer)');

my $nodes = subs::audio_mdns_zone_nodes($records);
is(scalar @$nodes, 2, 'only the two audio zone nodes are selected; the printer is skipped');

my %node;
$node{ $_->{id} } = $_ for @$nodes;

# --- amp classification + declared-latency normalization --------------------
my $amp = $node{amp1};
ok($amp, 'amp node present');
is($amp->{class}, 'amp', 'role=amp classifies as an amp node (F)');
is($amp->{name}, 'Living Amp', 'amp name from TXT/record');
is($amp->{ip}, '10.0.0.30', 'amp address');
is($amp->{port}, '7060', 'amp port');
is($amp->{zone}, 'house', 'amp zone/bus');
is($amp->{latency_ms}, 50, 'declared latency parsed (ms)');
is($amp->{rate}, 48000, 'amp rate');
is($amp->{channels}, 2, 'amp channels');

# --- watch classification via the E class letter -----------------------------
my $watch = $node{watch1};
ok($watch, 'watch node present');
is($watch->{class}, 'watch', 'class=E / watch role classifies as the watch (E)');
is($watch->{id}, 'watch1', 'watch id');
is($watch->{latency_ms}, 80, 'watch declared latency');
is($watch->{zone}, 'house', 'watch reaches the same house bus/zone');

# --- dedup by stable id -------------------------------------------------------
my $dedup = subs::audio_mdns_zone_nodes([ $records->[0], $records->[0] ]);
is(scalar @$dedup, 1, 'the same amp record twice merges to one node');

# --- summary projection: routed + active sinks play the room bus --------------
my $active = subs::audio_zone_sinks({ records => $fixture ? $records : [], routed => 1, active => 1 });
is($active->{ok}, 1, 'zone sinks summary is ok');
is($active->{count}, 2, 'two projected sinks');
my %sink;
$sink{ $_->{node} } = $_ for @{ $active->{sinks} };

is($sink{amp1}{state}, 'active', 'a routed, active amp sink is active');
is($sink{amp1}{buffer_frames}, 2400, '50 ms declared latency -> 2400 frames at 48 kHz');
is($sink{amp1}{buffer_in_range}, 1, '50 ms is inside the P6 30-80 ms amp buffer range');
is($sink{amp1}{address}, '10.0.0.30:7060', 'amp sink address:port');
is($sink{amp1}{zone}, 'house', 'amp sink on the house zone bus');

is($sink{watch1}{state}, 'active', 'a routed, active watch sink is active');
is($sink{watch1}{buffer_frames}, 1280, '80 ms at the watch 16 kHz -> 1280 frames');
is($sink{watch1}{buffer_in_range}, 1, '80 ms is the top of the P6 range');

# --- sleep / idle-to-zero state machine (pure, explicit idle durations) ------
is(subs::audio_zone_sink_state($amp, { routed => 1, active => 1 })->{state},
	'active', 'routed + active stays active');
is(subs::audio_zone_sink_state($amp, { routed => 0, idle_ms => 0 })->{state},
	'idle', 'an unrouted fresh node is idle');
is(subs::audio_zone_sink_state($amp, { routed => 0, idle_ms => 20_000 })->{state},
	'idle_zero', 'an unrouted node past 10 s goes idle-to-zero');
is(subs::audio_zone_sink_state($amp, { routed => 1, active => 0, idle_ms => 700_000 })->{state},
	'sleep', 'a long-silent sink past 10 min sleeps');
is(subs::audio_zone_sink_state($amp, { routed => 0, idle_ms => 700_000 })->{state},
	'sleep', 'an unrouted long-idle node sleeps');

# --- unavailable: missing address or declared latency ------------------------
my $no_latency = { id => 'x', class => 'amp', zone => 'house', ip => '10.0.0.9', port => '7000' };
my $unavail = subs::audio_zone_sink_state($no_latency, { routed => 1 });
is($unavail->{ok}, 0, 'a node without latency is not placeable');
is($unavail->{state}, 'unavailable', 'missing latency reports unavailable');

my $no_addr = { id => 'y', class => 'amp', zone => 'house', latency_ms => 50 };
is(subs::audio_zone_sink_state($no_addr, {})->{state},
	'unavailable', 'a node without address/port is unavailable');

my $no_node = subs::audio_zone_sink_state(undef, {});
is($no_node->{ok}, 0, 'no node is a structured error, not a crash');

# --- live browse/publish process wire (hermetic stub Avahi, no daemon/hardware)
# The $fixture above is exactly what `avahi-browse -rtp` prints. Run the real
# Mdns tool path against stub avahi-browse / avahi-publish-service executables on
# a private PATH so the live spawn/argv/parse wire is pinned without an Avahi
# daemon, a LAN mDNS announcement or an ESP32/watch node. The real amp/watch
# hardware run (sleep/idle timing, a room bus heard with a stable buffer) stays
# the open P6 tail; no end-to-end hardware result is claimed (docs/studio-audio-roadmap.md P6).
SKIP: {
	skip 'the live avahi process wire is Linux-only', 11 unless $^O eq 'linux';

	require File::Temp;
	my $bin = File::Temp::tempdir('jawnos-mdns-wire-XXXX', CLEANUP => 1, TMPDIR => 1);

	# fake avahi-browse: emit the same parsable fixture regardless of its argv
	my $browse_out = "$bin/browse.out";
	open(my $bfh, '>', $browse_out) or die "write $browse_out: $!";
	print $bfh $fixture;
	close($bfh);
	my $browse = "$bin/avahi-browse";
	open(my $sh, '>', $browse) or die "write $browse: $!";
	print $sh "#!/bin/sh\n";
	print $sh "DIR=\$(dirname \"\$0\")\n";
	print $sh "cat \"\$DIR/browse.out\"\n";
	close($sh);
	chmod 0755, $browse;

	# fake avahi-publish-service: record the argv it was launched with, then exit 0
	my $pub = "$bin/avahi-publish-service";
	open(my $ph, '>', $pub) or die "write $pub: $!";
	print $ph "#!/bin/sh\n";
	print $ph "DIR=\$(dirname \"\$0\")\n";
	print $ph "printf '%s\\n' \"\$@\" > \"\$DIR/publish.argv\"\n";
	print $ph "exit 0\n";
	close($ph);
	chmod 0755, $pub;

	local $ENV{PATH} = "$bin:$ENV{PATH}";

	is(JawnOS::Platform::Mdns::available('browse'), $browse,
		'available(browse) resolves the stub avahi-browse on the private PATH');
	is(JawnOS::Platform::Mdns::available('publish'), $pub,
		'available(publish) resolves the stub avahi-publish-service on the private PATH');

	# one live browse pass through the real spawn + timeout + parse wire
	my $live = JawnOS::Platform::Mdns::browse('_jawn._tcp', timeout => 3);
	is(scalar @$live, 3, 'live Mdns::browse spawns avahi-browse and parses the three fixture records');
	my $live_nodes = subs::audio_mdns_zone_nodes($live);
	is(scalar @$live_nodes, 2, 'the live browse pass feeds the same two amp/watch zone nodes');

	# live publish wire: build the zone responder argv and actually spawn the stub
	my @pub_argv = subs::audio_zone_publish_argv($amp);
	ok(scalar @pub_argv > 0, 'audio_zone_publish_argv builds a responder argv for the amp node');
	is($pub_argv[0], $pub, 'publish argv[0] is the stub avahi-publish-service');
	my $rc = system(@pub_argv);
	is($rc, 0, 'the publish responder argv runs against the stub avahi-publish-service');

	my $argv_text = '';
	if (open(my $afh, '<', "$bin/publish.argv")) {
		local $/;
		$argv_text = <$afh>;
		close($afh);
	}
	like($argv_text, qr/_jawn\._tcp/, 'publish wire advertises the _jawn._tcp service');
	like($argv_text, qr/audio=1/, 'publish wire carries the audio zone TXT flag');
	like($argv_text, qr/zone=house/, 'publish wire carries the house zone bus');
	like($argv_text, qr/(?:role=amp|class=F|class=amp|role=F)/,
		'publish wire carries the amp role/class TXT the classifier reads');
}

done_testing();
