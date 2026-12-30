#!/usr/bin/perl
# tests-for: lib/JawnOS/Audio/Plan.pm lib/JawnOS/Domain/Audio.pm engine/src/zone.rs lib/JawnOS/Platform/Mdns.pm
# covers:    P6 zones (job 00000198): the live mDNS discovery wire and the
#            declared-latency zone sink a room bus is played to. A discovered
#            amp/watch record becomes a plan `zone` sink (address, declared
#            latency, rate, channels) plus its bus route; Plan.pm normalises and
#            validates it, and `engine/src/zone.rs` is the engine half (stream
#            ids, declared placement, PCM16 zone sender) pinned by its cargo
#            tests. The TXT an amp node advertises and the publish argv round
#            out the wire. Fixture records are the seam: no avahi runs here.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Audio::Plan;
require JawnOS::Platform::Mdns;
require JawnOS::Domain::Audio;

sub normalize { return JawnOS::Audio::Plan::audio_plan_normalize(@_); }
sub valid     { return JawnOS::Audio::Plan::audio_plan_valid(@_); }

# The same avahi `=;` fixture shape t/2289 uses: one amp and one watch on
# the house zone bus, plus an unrelated printer.
my $fixture = join("\n",
	'=;eth0;IPv4;Living Amp;_jawn._tcp;local;amp.local;10.0.0.30;7060;"audio=1" "role=amp" "latency=50" "zone=house" "rate=48000" "ch=2" "id=amp1" "name=Living Amp"',
	'=;eth0;IPv4;House Watch;_jawn._tcp;local;watch.local;10.0.0.31;7061;"audio=1" "class=E" "latency=80" "zone=house" "id=watch1" "name=House Watch"',
	'=;eth0;IPv4;OfficeJet;_ipp._tcp;local;printer.local;10.0.0.40;631;"ty=OfficeJet Pro" "product=(HP)" "note=printer"',
	''
);
my $records = JawnOS::Platform::Mdns::parse_browse($fixture);
my $nodes = subs::audio_mdns_zone_nodes($records);
my %node = map { $_->{id} => $_ } @$nodes;
my $amp = $node{amp1};
ok($amp, 'the amp record classifies into a zone node');

# --- the discovery wire (fixture seam) --------------------------------------
my $found = subs::audio_zone_discover({ records => $records, routed => 1, active => 1 });
is($found->{ok}, 1, 'the discovery wire answers ok');
is($found->{live}, 0, 'fixture records are not a live browse');
is($found->{count}, 2, 'two audio zone nodes discovered');
my %got = map { $_->{node} => $_ } @{ $found->{sinks} };
is($got{amp1}{state}, 'active', 'the amp sink is active once routed');
is($got{amp1}{buffer_frames}, 2400, '50 ms declared latency at 48 kHz');
is($got{watch1}{buffer_frames}, 1280, '80 ms at the watch 16 kHz -> 1280 frames');

# --- the plan sink + its bus route ------------------------------------------
my $entry = subs::audio_zone_plan_sink($amp, 'house');
is($entry->{ok}, 1, 'the amp becomes a plan sink');
is($entry->{sink}{kind}, 'zone', 'the plan sink is a zone sink');
is($entry->{sink}{address}, '10.0.0.30:7060', 'the node endpoint goes into the plan');
is($entry->{sink}{latency_ms}, 50, 'the declared latency goes into the plan');
is($entry->{sink}{rate}, 48000, 'the declared rate');
is($entry->{sink}{channels}, 2, 'the declared channel count');
is($entry->{sink}{machine}, '', 'a zone node is not pinned to another machine');
is_deeply($entry->{route},
	{ from => 'house', to => 'amp1', gain => 1, pan => 0, mute => 0 },
	'and the room bus gets one route to it');

my $refused = subs::audio_zone_plan_sink({ id => 'x', class => 'amp', zone => 'house', ip => '10.0.0.9', port => '7000' }, 'house');
is($refused->{ok}, 0, 'a node with no declared latency never lands in the plan');

# --- Plan.pm: the zone sink is normalised and validated ---------------------
my $plan = JawnOS::Audio::Plan::audio_plan_default();
$plan->{buses} = [ { id => 'house', label => 'House' } ];
$plan->{sinks} = [ $entry->{sink} ];
$plan->{routes} = [ $entry->{route} ];
is(valid($plan), 1, 'a plan with a zone sink and its bus route validates');

my $clean = normalize($plan);
my ($clean_sink) = @{ $clean->{sinks} };
is($clean_sink->{kind}, 'zone', 'normalise keeps the zone sink');
is($clean_sink->{address}, '10.0.0.30:7060', 'and its endpoint');
is($clean_sink->{latency_ms}, 50, 'and its declared latency');
is($clean_sink->{rate}, 48_000, 'and its rate');
is($clean_sink->{channels}, 2, 'and its channels');

# A malformed endpoint is dropped on the read path (the engine leaves a sink
# with no address silent) and refused on the write path.
my $bad = normalize({
	sources => [], buses => [ { id => 'house', label => 'House' } ],
	sinks => [ { id => 'amp1', label => 'amp1', kind => 'zone', rate => 48_000, channels => 2,
		latency_ms => 50, address => 'not-an-ip' } ],
	routes => [ { from => 'house', to => 'amp1', gain => 1, pan => 0, mute => 0, delay_ms => 0 } ],
});
ok(!exists $bad->{sinks}[0]{address} || $bad->{sinks}[0]{address} eq '',
	'a malformed zone endpoint is dropped on normalise');
ok(!valid({
	sources => [], buses => [ { id => 'house', label => 'House' } ],
	sinks => [ { id => 'amp1', label => 'amp1', kind => 'zone', rate => 48_000, channels => 2,
		latency_ms => 50, address => 'not-an-ip' } ],
	routes => [ { from => 'house', to => 'amp1', gain => 1, pan => 0, mute => 0, delay_ms => 0 } ],
}), 'a malformed zone endpoint is refused on the write path');
ok(!valid({
	sources => [], buses => [ { id => 'house', label => 'House' } ],
	sinks => [ { id => 'amp1', label => 'amp1', kind => 'zone', rate => 48_000, channels => 2,
		latency_ms => 5000, address => '10.0.0.30:7060' } ],
	routes => [ { from => 'house', to => 'amp1', gain => 1, pan => 0, mute => 0, delay_ms => 0 } ],
}), 'a zone latency past the shared sanity bound is refused');
ok(!valid({
	sources => [ { id => 'in0', label => 'in0', kind => 'input', rate => 48_000, channels => 1,
		latency_ms => 0, address => '10.0.0.30:7060' } ],
	buses => [], sinks => [], routes => [],
}), 'only a zone sink may carry an endpoint');
is(JawnOS::Audio::Plan::audio_plan_zone_address_valid('10.0.0.30:7060'), 1, 'a dotted quad and port is valid');
is(JawnOS::Audio::Plan::audio_plan_zone_address_valid('10.0.0.30:0'), 0, 'port zero is refused');
is(JawnOS::Audio::Plan::audio_plan_zone_address_valid('::1:7060'), 0, 'IPv6 is not a discovery row');

# --- the TXT an amp node advertises, and its publish argv -------------------
my $txt = subs::audio_zone_txt($amp);
is_deeply($txt,
	[ 'audio=1', 'role=amp', 'latency=50', 'zone=house', 'rate=48000', 'ch=2',
		'id=amp1', 'name=Living Amp' ],
	'the amp TXT is what the classifier reads back');
my $watch_txt = subs::audio_zone_txt($node{watch1});
is($watch_txt->[1], 'role=watch', 'the watch advertises its own class');

# --- the watch (class E) is the same bus, 16 kHz mono ------------------------
my $watch_entry = subs::audio_zone_plan_sink($node{watch1}, 'house');
is($watch_entry->{ok}, 1, 'the watch becomes a plan sink from the same declaration');
is($watch_entry->{sink}{kind}, 'zone', 'the watch is a zone sink too');
is($watch_entry->{sink}{rate}, 16000, 'the watch node defaults to its 16 kHz rate');
is($watch_entry->{sink}{channels}, 1, 'and to mono, with no rate/ch in the TXT');
is_deeply($watch_entry->{route},
	{ from => 'house', to => 'watch1', gain => 1, pan => 0, mute => 0 },
	'the same house bus reaches the watch with no second configuration');
my $watch_plan = JawnOS::Audio::Plan::audio_plan_default();
$watch_plan->{buses} = [ { id => 'house', label => 'House' } ];
$watch_plan->{sinks} = [ $watch_entry->{sink} ];
$watch_plan->{routes} = [ $watch_entry->{route} ];
is(valid($watch_plan), 1, 'the watch zone sink validates in the same plan shape');
is(subs::audio_zone_sink_state($node{watch1}, { routed => 0, idle_ms => 20_000 })->{state},
	'idle_zero', 'an unrouted watch goes idle to zero');
is(subs::audio_zone_sink_state($node{watch1}, { routed => 1, active => 1 })->{state},
	'active', 'a routed active watch is active');
is(JawnOS::Platform::Mdns::audio_record($records->[1]), 1, 'Mdns::audio_record accepts the watch TXT');
is(JawnOS::Platform::Mdns::audio_record($records->[2]), 0,
	'and skips a printer');

my @argv = subs::audio_zone_publish_argv($amp);
if (JawnOS::Platform::Mdns::available('publish')) {
	ok(scalar @argv > 0, 'a machine with avahi publishes the zone service');
	ok(grep({ $_ eq 'audio=1' } @argv), 'and its TXT carries the audio flag');
}
else {
	is(scalar @argv, 0, 'a machine without a responder gets no argv');
}

done_testing();
