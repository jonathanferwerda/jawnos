# tests-for: lib/JawnOS/Manager/Part35.pm templates/embedded/body.html.ep public/js/manager/embedded.js
# covers:    The Embedded panel exposes the GPS choices a T-Deck applies itself
#            and the LoRa mesh choices the deck and the watch share. The controls
#            save like every other embedded_setting and push a fresh Now Me;
#            now_me carries the raw tokens with defaults for both device types.
#            GPS renders only for a T-Deck; the LoRa mesh also renders for the
#            watch (both are 433 MHz). No new JavaScript is needed: the generic
#            .embedded_setting handler posts the setting and calls
#            embeddedNowMePush() when push="now_me" is present.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $p35  = read_file("$root/lib/JawnOS/Manager/Part35.pm");
my $tpl  = read_file("$root/templates/embedded/body.html.ep");
my $js   = read_file("$root/public/js/manager/embedded.js");

# --- now_me carries the deck's GPS choices and the shared LoRa choices ------
my ($teletype) = $p35 =~ /(\n\tif \(\$edt eq 'teletype'\) \{.*?\n\t\})/s;
ok($teletype, 'the now_me teletype block was found');
my ($lora_push) = $p35 =~ /(\n\tif \(\$edt eq 'teletype' \|\| \$edt eq 'watch'\) \{.*?\n\t\})/s;
ok($lora_push, 'the shared LoRa now_me block was found');

my %gps_params = (
	gps_enabled       => 'on',
	gps_constellation => 'gps_glonass',
	gps_rate          => '1',
);
for my $key ( sort keys %gps_params ) {
	like($teletype, qr/\$params->\{$key\}\s*=/, "now_me sends $key");
	like($teletype, qr/\$params->\{$key\}\s*=.*?\/\/\s*'\Q$gps_params{$key}\E'/,
		"now_me defaults $key to $gps_params{$key}");
}

my %lora_params = (
	lora_frequency        => '433.0',
	lora_spreading_factor => '9',
	lora_bandwidth        => '125.0',
	lora_tx_power         => '22',
);
for my $key ( sort keys %lora_params ) {
	like($lora_push, qr/\$params->\{$key\}\s*=/, "now_me sends $key to the watch too");
	like($lora_push, qr/\$params->\{$key\}\s*=.*?\/\/\s*'\Q$lora_params{$key}\E'/,
		"now_me defaults $key to $lora_params{$key}");
}

# --- the panel marks every control as a pushing embedded_setting -------------
my @settings = qw(
	gps_enabled gps_constellation gps_rate
	lora_frequency lora_spreading_factor lora_bandwidth lora_tx_power
);
for my $setting (@settings) {
	like($tpl, qr/class="embedded_setting"[^>]*setting="\Q$setting\E"[^>]*push="now_me"[^>]*chip_id="/,
		"$setting is an embedded_setting that pushes now_me with a chip_id");
	like($tpl, qr/class="embedded_setting"[^\n]*setting="\Q$setting\E"[^\n]*edt="/,
		"$setting also carries the edt the save route reads");
}

# --- the GPS choices are a T-Deck's; the LoRa mesh choices are shared -------
# The guards nest other <% if/foreach/unless %> blocks, so scan template chunks
# to find the brace matching each guard rather than the first close.
sub guarded_region {
	my ($open) = @_;
	my $start = index($tpl, $open);
	return '' if $start < 0;
	my $pos   = $start + length($open);
	my $depth = 1;
	while ($pos < length($tpl)) {
		my $o = index($tpl, '<%', $pos);
		last if $o < 0;
		my $c = index($tpl, '%>', $o + 2);
		last if $c < 0;
		my $code = substr($tpl, $o + 2, $c - $o - 2);
		if ($code =~ /\{\s*$/ && $code !~ /^\s*[#=]/) {
			$depth++;
		}
		elsif ($code =~ /^\s*\}\s*$/) {
			$depth--;
			last if $depth == 0;
		}
		$pos = $c + 2;
	}
	return substr($tpl, $start, $pos - $start) if $depth == 0;
	return '';
}

my $gps_region = guarded_region("if (\$edt eq 'teletype') {");
ok(length($gps_region), 'the template guards the GPS choices on a T-Deck');
like($gps_region, qr/&subs::ui\('GPS'\)/, 'the guard encloses the GPS heading');
for my $setting (qw(gps_enabled gps_constellation gps_rate)) {
	like($gps_region, qr/setting="\Q$setting\E"/, "$setting lives inside the T-Deck guard");
}

my $mesh_region = guarded_region("if (\$edt eq 'teletype' || \$edt eq 'watch') {");
ok(length($mesh_region), 'the template guards the shared LoRa mesh choices on a deck or watch');
like($mesh_region, qr/&subs::ui\('LoRa mesh'\)/, 'the guard encloses the LoRa mesh heading');
like($mesh_region, qr/&subs::ui\(q\{The radio must match this board's band\.\}\)/,
	'and the hardware-band note');
for my $setting (qw(lora_frequency lora_spreading_factor lora_bandwidth lora_tx_power)) {
	like($mesh_region, qr/setting="\Q$setting\E"/, "$setting lives inside the shared mesh guard");
}

# --- the generic handler still makes the controls work without new JS --------
like($js, qr/\$\(document\)\.on\('change', '\.embedded_setting', function/,
	'the generic embedded_setting change handler is present');
like($js, qr|url: '/manager/embedded/setting'|,
	'it posts to the embedded setting route');
like($js, qr/if \(\$\(el\)\.attr\('push'\)\) \{ embeddedNowMePush\(\); \}/,
	'and a push="now_me" control asks for a fresh Now Me');

done_testing();
