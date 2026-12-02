# tests-for: perl/Music/03_remote_video.pl perl/Music/04_music_websockets.pl
#            public/js/music.js public/css/music.css templates/apps/music/audio.html.ep perl/help/topics_apps.pl
# covers:    the Music engine broadcast's shared quality ladder and per-peer cap:
#            the four tiers and their q/scale, the Auto/High/Medium/Low/Lowest
#            cap parse (including the legacy 'on'/'off'), the cap floor across
#            peers, the 2-of-3-window / 10 s-down / 30 s-clean-up ladder, the
#            status text naming the forcing peer, and the drawer select and
#            player half that carry the choice. The Perl half loads the real
#            remote-video file with a stubbed setting and route table; the
#            template and JavaScript half is pinned by its on-screen contract.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Cwd qw(abs_path);
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

# --- the setting the file reads ---------------------------------------------
package subs;
our $mvo_json;
our $machines_list;
sub setting_grabber {
	my ($args) = @_;
	return $mvo_json if ref $args eq 'HASH' && ($args->{'setting'} || '') eq 'mvo';
	return '{}';
}
sub random_string_creator { return 'quality-test' }
sub media_path_allowed { return 1 }
sub rightNow { return int(time * 1000) }
sub peer_live_manager { return '' }
sub peer_secure_url { my ($rm, $url) = @_; return ($url, 0, undef) }
sub remote_machine_lister { return $machines_list }
sub signatorial_designer { return '' }
sub device_hostname_better { my ($a, $b, $c) = @_; return $a || $c || '' }

package main;

# --- load the real file -----------------------------------------------------
# It registers routes, so the fake route table exists before it is compiled.
{
	package QualityFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub get  { my ($self, $path, $cb) = @_; $self->{app}{routes}{$path} = $cb; return $self }
	sub post { my ($self, $path, $cb) = @_; $self->{app}{routes}{$path} = $cb; return $self }
	sub websocket { my ($self, $path, $cb) = @_; $self->{app}{routes}{$path} = $cb; return $self }
}
{
	package QualityFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return QualityFakeRoutes->new(shift) }
}

my $app = QualityFakeApp->new;
*Manager::app = sub { $app };

my $loaded = do "$root/perl/Music/03_remote_video.pl";
is($@, '', 'the remote-video file compiles');
ok($loaded, 'the remote-video file loads');

# --- table: the four tiers and their ffmpeg arguments -----------------------
my @tier_cases = (
	[ 'high',   0, 5,  720 ],
	[ 'medium', 1, 10, 720 ],
	[ 'low',    2, 12, 480 ],
	[ 'lowest', 3, 15, 360 ],
);
for my $case (@tier_cases) {
	my ($name, $index, $q, $height) = @$case;
	my $tier = Manager::music_video_quality_tier($index);
	is($tier->{'name'}, $name, "tier $index is $name");
	is($tier->{'q'}, $q, "$name q");
	is($tier->{'height'}, $height, "$name height");
	is(Manager::music_video_quality_tier_index($name), $index, "$name maps back to its index");
}

# --- table: mvo entries read both the legacy string and the object ----------
my @entry_cases = (
	[ 'legacy on',                         'on',                       1, 'auto' ],
	[ 'legacy off',                        'off',                      0, 'auto' ],
	[ 'a missing entry is off',            undef,                      0, 'auto' ],
	[ 'an object on with a low cap',       { on => 1, cap => 'low' },  1, 'low' ],
	[ 'an object off with a medium cap',   { on => 0, cap => 'medium' }, 0, 'medium' ],
	[ 'an unknown cap falls back to Auto', { on => 1, cap => 'ultra' }, 1, 'auto' ],
);
for my $case (@entry_cases) {
	my ($name, $value, $want_on, $want_cap) = @$case;
	my ($on, $cap) = Manager::music_video_entry($value);
	is($on, $want_on, "$name: enabled");
	is($cap, $want_cap, "$name: cap");
}

is(Manager::music_video_entry_value(1, 'auto'), 'on', 'Auto on is written as the legacy on');
is(Manager::music_video_entry_value(0, 'auto'), 'off', 'Auto off is written as the legacy off');
is_deeply(Manager::music_video_entry_value(1, 'low'), { on => 1, cap => 'low' },
	'a real cap is written as an object');

# --- table: the cap floor takes the lowest quality among the peers ----------
my @cap_cases = (
	[ 'all Auto',                       [qw(auto)],              0 ],
	[ 'one Low among Autos',            [qw(auto low)],          2 ],
	[ 'two different caps take the lower', [qw(medium lowest)],  3 ],
	[ 'a High cap does not lower Auto', [qw(auto high)],         0 ],
);
for my $case (@cap_cases) {
	my ($name, $caps, $want) = @$case;
	is(Manager::music_video_quality_cap_floor($caps), $want, "floor: $name");
}
is(Manager::music_video_quality_effective(0, 2), 2, 'the cap floor wins when it is worse');
is(Manager::music_video_quality_effective(3, 0), 3, 'the automatic tier wins when it is worse');

# --- table: the ladder ------------------------------------------------------
# Each row is one 2 s evaluation. `peers` are the last windows, newest last.
my @ladder_cases = (
	[ 'one clean window holds',              { auto => 0, floor => 0, last_step => 0, peers => { A => [0] } }, 5000, 0, 0, '' ],
	[ 'one behind window does not step',     { auto => 0, floor => 0, last_step => 0, peers => { A => [1] } }, 5000, 0, 0, '' ],
	[ 'two behind windows step down',        { auto => 0, floor => 0, last_step => 0, peers => { A => [1, 1] } }, 5000, 1, 1, 'A' ],
	[ 'a later down step holds 10 s',        { auto => 1, floor => 0, last_step => 4000, peers => { A => [1, 1, 1] } }, 9000, 1, 1, 'A' ],
	[ 'a later down step lands after 10 s',  { auto => 1, floor => 0, last_step => 4000, peers => { A => [1, 1, 1] } }, 14000, 2, 2, 'A' ],
	[ 'recovery starts clean after the step',{ auto => 1, floor => 0, last_step => 4000, peers => { A => [1, 0, 0] } }, 8000, 1, 1, '' ],
	[ 'recovery at 29 s still holds',        { auto => 1, floor => 0, last_step => 4000, clean_since => 8000, peers => { A => [0, 0, 0] } }, 37000, 1, 1, '' ],
	[ 'recovery after 30 s clean steps up',  { auto => 1, floor => 0, last_step => 4000, clean_since => 8000, peers => { A => [0, 0, 0] } }, 38000, 0, 0, '' ],
	[ 'a cap is never exceeded',             { auto => 0, floor => 2, last_step => 0, clean_since => 0, peers => { A => [0, 0, 0] } }, 40000, 0, 2, '' ],
	[ 'a low tier cannot step below the cap',{ auto => 2, floor => 2, last_step => 0, clean_since => 0, peers => { A => [0, 0, 0] } }, 40000, 2, 2, '' ],
);
for my $case (@ladder_cases) {
	my ($name, $state, $now, $want_auto, $want_effective, $want_forced) = @$case;
	my %st = %$state;
	my $auto = Manager::music_video_quality_ladder(\%st, $now);
	is($auto, $want_auto, "$name: auto tier");
	is($st{'effective'}, $want_effective, "$name: effective tier");
	is($st{'forced_by'}, $want_forced, "$name: forcing peer");
}

# --- the status text names the forcing peer --------------------------------
my %status = (effective => 1, forced_by => 'Phone');
is(Manager::music_video_quality_status(\%status), 'Medium (Phone is behind)',
	'the status text names the forcing peer');
delete $status{'forced_by'};
is(Manager::music_video_quality_status(\%status), 'Medium', 'with no forcing peer it is the tier alone');

# --- the machine list carries the cap --------------------------------------
$subs::mvo_json = '{"table.example":{"on":1,"cap":"low"}}';
$subs::machines_list = [ {
	hostname => 'Table', fqdn => 'table.example', ip => '10.0.0.9',
	device => 'computer', uuid => 'u-1', connection => 'active',
} ];
my $machines = Manager::music_video_machines();
is($machines->[0]{'enabled'}, 1, 'an object entry still enables the machine');
is($machines->[0]{'cap'}, 'low', 'the machine list carries its cap');

# --- the on-screen contract -------------------------------------------------
my $audio = read_file("$root/templates/apps/music/audio.html.ep");
my $js = read_file("$root/public/js/music.js");
my $css = read_file("$root/public/css/music.css");
my $help = read_file("$root/perl/help/topics_apps.pl");

like($audio, qr/class="music_video_quality_select"/, 'the drawer has a per-machine quality select');
like($audio, qr/qw\/auto high medium low lowest\//, 'the select offers every tier');
like($audio, qr/class="music_video_quality_state"/, 'the drawer shows the live state');

like($js, qr/function musicVideoCapFor\(m\)/, 'the cap reader exists');
like($js, qr/\(m && m\.cap\) \|\| 'auto'/, 'an old on/off value reads as Auto');
like($js, qr/function musicVideoOutputEntry\(on, cap\)/, 'the mvo writer exists');
like($js, qr/mvo\[m\.key\] = musicVideoOutputEntry\(on, cap\)/,
	'the chosen cap is saved with the peer');
like($js, qr/'change', '\.music_video_quality_select'/, 'a cap change is handled');
like($js, qr/type == 'quality'/, 'the player reads the live tier message');
like($js, qr/forced_by/, 'the player shows the peer that forced the tier');
like($js, qr/quality_state: null/, 'the live state starts empty');

# --- the drawer keeps the cap visible for every peer ------------------------
# The template renders the select once, inside the peer loop's non-server
# guard; Me's box and the server row have none. The JavaScript must not hide
# it again when the peer's picture is off: the cap is a preference, so it is
# on screen (greyed with state="off") whether the TV is on or off.
my $i_foreach = index($audio, '<% foreach my $rm ( @machines ) {');
my $i_unless  = index($audio, '<% unless ($is_server) {');
my $i_select  = index($audio, 'class="music_video_quality_select"');
my $i_group   = index($audio, 'class="music_output_group"', $i_unless > 0 ? $i_unless : 0);
ok($i_foreach >= 0 && $i_unless > $i_foreach && $i_select > $i_unless
	&& $i_group > $i_select,
	'the select is a peer control inside the non-server guard');

my $me_start = index($audio, '<span class="music_output_box" value="me">');
my $me_end   = index($audio, '<% foreach my $rm ( @machines ) {');
my $me_box   = ($me_start >= 0 && $me_end > $me_start)
	? substr($audio, $me_start, $me_end - $me_start) : '';
is(index($me_box, 'music_video_quality_select'), -1,
	'Me has no quality select');

my $peer_select_rendered = ($i_select > $i_unless && $i_group > $i_select) ? 1 : 0;
my $renders_select = sub {
	my ($where) = @_;
	return 0 if $where eq 'me' || $where eq 'server';
	return $peer_select_rendered;
};
my $js_hides_by_enabled = ($js =~ /sel\.css\('display'/ ? 1 : 0);
my $js_writes_select = ($js =~ /sel\.val\(musicVideoCapFor\(m\)\)\.attr\('state', on\)/ ? 1 : 0);

# Each row is one machine in the drawer, whichever way its TV toggle sits.
my @drawer_cases = (
	[ 'Me never shows a peer quality select',           'me',     1, 0 ],
	[ 'the server never shows a peer quality select',   'server', 1, 0 ],
	[ 'a peer with video on shows the quality select',  'peer',   1, 1 ],
	[ 'a peer with video off still shows the select',   'peer',   0, 1 ],
);
for my $case (@drawer_cases) {
	my ($name, $where, $enabled, $want) = @$case;
	my $rendered = $renders_select->($where);
	my $visible = $rendered ? ($enabled || $js_writes_select) : 0;
	$visible = 0 if $rendered && !$enabled && $js_hides_by_enabled;
	is($visible, $want, $name);
}

like($audio, qr/if \(\$machine_cap eq \$qc\)/, 'the drawer marks the saved cap selected');
like($audio, qr/state="<%= \$vstate %>" hint="<%= &subs::ui\('Picture quality/,
	'the select carries the video on/off state');
like($js, qr/sel\.val\(musicVideoCapFor\(m\)\)/, 'the drawer shows the saved cap');

# --- the live state text: empty, or the tier and the forcing peer ----------
like($js, qr/if \(!qs \|\| !qs\.tier\) \{ return ''; \}/,
	'with no live tier the state text is empty');
like($js, qr/qstate\.text\(musicVideoQualityStateText\(m\)\)/,
	'the state text is written for every peer');
like($js, qr/if \(qs\.forced_by\) \{ text \+= ' \(' \+ qs\.forced_by/,
	'the state text names the peer that forced the tier');
unlike($js, qr/qstate\.css\('display'/,
	'the state text is never hidden by the video state');

# --- the chip styling ------------------------------------------------------
like($css, qr/\.music_cfg_drawer \.music_video_quality_select \{/,
	'the select has drawer chip styling');
like($css, qr/border: 1px solid var\(--music-line\);/, 'the select wears the drawer border');
like($css, qr/\.music_cfg_drawer \.music_video_quality_select:focus \{/,
	'the select picks up the accent on focus');
like($css, qr/max-width: 132px;/, 'the select is capped to the drawer width');
like($css, qr/\.music_cfg_drawer \.music_video_quality_state:empty \{ display: none; \}/,
	'an empty state line takes no space');

like($help, qr/'Picture quality for this machine'/, 'the help inventory lists the new control');
like($help, qr/Medium \(Phone is behind\)/, 'the help topic names the forcing peer');

# --- the explicit 4K/8K quality tier ---------------------------------------
# The local Quality select is a different control from the per-peer cap above:
# it picks the picture size this machine sends, including the engine's high
# tier, while the compatible pump stays at 1080.
like($audio, qr/<option value="2160p".*?>4K \(2160p\)<\/option>/,
	'the drawer offers the 4K tier as 2160p');
like($audio, qr/<option value="4320p".*?>8K \(4320p\)<\/option>/,
	'the drawer offers the 8K tier as 4320p');
like($audio, qr/\\A\(\?:720p\|1080p\|2160p\|4320p\)\\z/,
	'the template validates every quality tier');

like($js, qr/\(v\.quality == '1080p' \|\| v\.quality == '2160p' \|\| v\.quality == '4320p'\)/,
	'musicVideoSet accepts the 4K and 8K tiers');
like($js, qr{/\^\(720p\|1080p\|2160p\|4320p\)\$/\.test\(q\)},
	'the Quality change handler validates every tier');
like($js, qr/music_video\.quality == '2160p'\) \? 2160/,
	'the pump target reads 4K as 2160');
like($js, qr/music_video\.quality == '4320p'\) \? 4320/,
	'the pump target reads 8K as 4320');
like($js, qr/if \(targetH > 1080\) \{ targetH = 1080; \}/,
	'the compatible pump is capped at 1080');

done_testing();
