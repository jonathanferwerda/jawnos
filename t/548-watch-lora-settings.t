# tests-for: lib/JawnOS/Manager/Part35.pm templates/embedded/body.html.ep perl/help/topics_devices.pl
# covers:    The watch shares the deck's LoRa mesh settings. Now Me pushes the
#            four lora_* specs to a watch as well as a deck, the Embedded row
#            renders them for either while the GPS controls stay the deck's,
#            and the help says so on both devices.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part = read_file("$root/lib/JawnOS/Manager/Part35.pm");
my $body = read_file("$root/templates/embedded/body.html.ep");
my $help = read_file("$root/perl/help/topics_devices.pl");

# `(?<![\w])` keeps `elsif ($edt eq 'teletype')` from counting as the gate.
my $teletype_gate = qr/(?<![\w])if\s*\(\s*\$edt\s+eq\s+'teletype'\s*\)\s*\{/;
my $shared_gate   = qr/(?<![\w])if\s*\(\s*\$edt\s+eq\s+'teletype'\s*\|\|\s*\$edt\s+eq\s+'watch'\s*\)\s*\{/;

# --- 1. Part35 sends the LoRa specs to both devices --------------------------
my ($tt_start, $tt_end) = (-1, -1);
($tt_start, $tt_end) = ($-[0], $+[0]) if $part =~ /$teletype_gate/g;
ok($tt_start >= 0, 'Part35 still has the teletype-only block');

my ($sh_start, $sh_end) = (-1, -1);
($sh_start, $sh_end) = ($-[0], $+[0]) if $part =~ /$shared_gate/g;
ok($sh_start >= 0, 'Part35 gates the LoRa push on teletype or watch');
ok($sh_start > $tt_start, 'the shared LoRa gate is separate from the teletype block');

my $tt_region = $tt_start >= 0 && $sh_start > $tt_start
	? substr($part, $tt_start, $sh_start - $tt_start)
	: '';
like($tt_region, qr/gps_enabled/, 'the GPS settings stay in the teletype-only block');
unlike($tt_region, qr/lora_frequency/, 'the LoRa settings left the teletype-only block');

for my $param (qw(lora_frequency lora_spreading_factor lora_bandwidth lora_tx_power)) {
	like($part, qr/\$params->\{$param\}\s*=\s*\$op_d->\{'__specs'\}->\{'$param'\}\s*\/\/\s*'[^']+';/,
		"Part35 still sends $param from __specs");
	my $at = index($part, "\$params->{$param}");
	ok($at > $sh_start, "$param is assigned after the shared gate opens");
}

# --- 2. the template renders the LoRa controls for the watch too -------------
like($body, $shared_gate, 'the Embedded row gates the LoRa controls on teletype or watch');
like($body, $teletype_gate, 'the Embedded row still gates the GPS controls on teletype alone');

my $gps_gate_end = -1;
pos($body) = undef;
$gps_gate_end = $+[0] if $body =~ /$teletype_gate/g;
my $gps_at = index($body, 'setting="gps_enabled"');
ok($gps_gate_end >= 0 && $gps_at > $gps_gate_end, 'gps_enabled sits inside the teletype gate');
my $gps_between = $gps_gate_end >= 0 && $gps_at > $gps_gate_end
	? substr($body, $gps_gate_end, $gps_at - $gps_gate_end)
	: '';
unlike($gps_between, qr/<%\s*\}\s*%>/, 'no teletype gate closes before the GPS control');

my $body_sh_end = -1;
pos($body) = undef;
$body_sh_end = $+[0] if $body =~ /$shared_gate/g;
my $lora_at = index($body, 'setting="lora_frequency"');
ok($body_sh_end >= 0 && $lora_at > $body_sh_end, 'lora_frequency sits inside the shared gate');
my $lora_between = $body_sh_end >= 0 && $lora_at > $body_sh_end
	? substr($body, $body_sh_end, $lora_at - $body_sh_end)
	: '';
unlike($lora_between, qr/<%\s*\}\s*%>/, 'no gate closes before the LoRa frequency control');
like($body, qr/'LoRa mesh'/, 'the LoRa mesh section is still labelled');

# --- 3. the help names the watch's Radio tab and the shared settings ---------
my $watch_start = index($help, "\$topic{'watch'}");
my $watch_end   = index($help, "\$topic{'tdeck'}");
ok($watch_start >= 0 && $watch_end > $watch_start, 'the watch topic is present');
my $watch_help = $watch_start >= 0 && $watch_end > $watch_start
	? substr($help, $watch_start, $watch_end - $watch_start)
	: '';
like($watch_help,
	qr/Radio tab\s+shows\s+the\s+channel\s+and\s+the\s+last\s+packet\\?'s\s+RSSI\s+and\s+SNR/s,
	'the watch help names the Radio tab signal');
like($watch_help,
	qr/same\s+Frequency,\s+Spreading\s+factor,\s+Bandwidth\s+and\s+Transmit\s+power\s+settings\s+as\s+the\s+deck/s,
	'the watch help says its row carries the deck\'s LoRa settings');
like($watch_help, qr/delivered\s+by\s+Now\s+Me/s, 'and that Now Me delivers them');

my $deck_start = index($help, "\$topic{'tdeck'}");
my $deck_end   = index($help, "\$topic{'pico'}");
ok($deck_start >= 0 && $deck_end > $deck_start, 'the deck topic is present');
my $deck_help = $deck_start >= 0 && $deck_end > $deck_start
	? substr($help, $deck_start, $deck_end - $deck_start)
	: '';
like($deck_help,
	qr/LoRa\s+mesh\s+controls,\s+shared\s+with\s+the\s+watch\s+on\s+the\s+same\s+433\s*MHz\s+band/s,
	'the deck help says the LoRa controls are shared with the watch');
unlike($deck_help, qr/deck[- ]only|deck's own hardware/i,
	'the deck help no longer claims the LoRa controls are deck-only');

done_testing();
