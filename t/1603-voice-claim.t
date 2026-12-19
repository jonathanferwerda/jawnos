# tests-for: lib/JawnOS/Domain/VoiceClaim.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Routes/manager_sound.pm perl/watch.pl lib/JawnOS/Domain/Ai.pm public/js/manager/help/01_music_speech.js
# covers:    the voice claim/lease arbiter: one listener owns the room's
#            microphone, the claim window elects deterministically from the
#            claims that arrive, the loser receives yield, an explicit action
#            takes the room, the lease expires/releases, and the ingest guard
#            drops a second device's clip when a claim was skipped. The route
#            and controller rows are present for the manager and the boards.

use strict;
use warnings;

use FindBin;
use File::Temp qw(tempdir);
use JSON::PP ();
use Test::More;
use Time::HiRes qw(time);

use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib";

my $tmp = tempdir(CLEANUP => 1);
local $ENV{XDG_CONFIG_HOME} = "$tmp/config";
local $ENV{XDG_STATE_HOME} = "$tmp/state";
local $ENV{JAWNOS_VOICE_CLAIMS} = "$tmp/claims";
local $ENV{JAWNOS_VOICE_ARBITER} = 'local';

require JawnOS::Domain::VoiceClaim;

my $root = "$FindBin::Bin/..";

# ---- one claim, then the other device yields --------------------------------
my $first = subs::voice_claim_request({
	device => 'deck-1', kind => 'deck', confidence => 0.8, snr => 20,
	window_ms => 30,
});
ok($first->{ok}, 'the first claim answers');
is($first->{decision}, 'go', 'the first listener gets the room');
is($first->{holder}, 'deck-1', 'the holder is the claimant');
ok(length($first->{lease}), 'the grant carries a lease token');
ok(($first->{until} || 0) > time() * 1000, 'the lease expires in the future');
is(subs::voice_claim_holder('house'), 'deck-1',
	'the holder reading names the device');

my $second = subs::voice_claim_request({
	device => 'desktop-vivotop', kind => 'desktop', confidence => 1, snr => 40,
	ui_focused => 1, window_ms => 30,
});
is($second->{decision}, 'yield', 'a second listener yields while the lease is live');
is($second->{holder}, 'deck-1', 'the yield names the holder');

my $renew = subs::voice_claim_request({
	device => 'deck-1', kind => 'deck', window_ms => 30,
});
is($renew->{decision}, 'go', 'the holder renews its own lease');
ok($renew->{renewed}, 'and the answer marks it as a renewal');

# ---- release frees the room -------------------------------------------------
my $released = subs::voice_claim_request({
	action => 'release', device => 'deck-1',
});
ok($released->{ok} && $released->{released}, 'the holder can release the room');
is(subs::voice_claim_holder('house'), '',
	'no holder remains after release');

my $now = subs::voice_claim_request({
	device => 'desktop-vivotop', kind => 'desktop', window_ms => 30,
});
is($now->{decision}, 'go', 'the next listener claims the freed room');

# ---- an explicit action takes the room from a passive wake ------------------
subs::voice_claim_request({ action => 'release', device => 'desktop-vivotop' });
subs::voice_claim_request({ device => 'deck-1', kind => 'deck', window_ms => 20 });
my $phone = subs::voice_claim_request({
	device => 'phone-u0', kind => 'phone', explicit => 1, ui_focused => 1,
	window_ms => 20,
});
is($phone->{decision}, 'go', 'an explicit phone listen takes the room');
is($phone->{holder}, 'phone-u0', 'the phone is the new holder');
is($phone->{superseded}, 'deck-1', 'the answer names the superseded device');
my $deck_after = subs::voice_claim_request({
	device => 'deck-1', kind => 'deck', window_ms => 20,
});
is($deck_after->{decision}, 'yield', 'the passive wake yields after the takeover');

# ---- simultaneous claims: the window elects one, deterministically ----------
my $seq = 0;
sub claim_async {
	my ($args) = @_;
	$seq++;
	my $file = "$tmp/claim-$seq.json";
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		my $result = subs::voice_claim_request($args);
		open my $fh, '>', $file or exit 1;
		print {$fh} JSON::PP::encode_json($result);
		close $fh;
		exit 0;
	}
	return ($pid, $file);
}
sub collect_claims {
	my ($pairs) = @_;
	my @out;
	foreach my $pair (@$pairs) {
		waitpid($pair->[0], 0);
		open my $fh, '<', $pair->[1] or die "$pair->[1]: $!";
		local $/;
		my $raw = <$fh>;
		close $fh;
		push @out, JSON::PP::decode_json($raw);
	}
	return @out;
}

# Closer wins: both are decks with no focused surface, so confidence and SNR
# decide even when the weaker claim is issued first.
my ($p1, $f1) = claim_async({
	device => 'deck-far', kind => 'deck', group => 'kitchen',
	confidence => 0.2, snr => 4, window_ms => 120,
});
my ($p2, $f2) = claim_async({
	device => 'deck-near', kind => 'deck', group => 'kitchen',
	confidence => 0.95, snr => 40, window_ms => 120,
});
my @closer = collect_claims([[$p1, $f1], [$p2, $f2]]);
my @closer_go = grep { ($_->{decision} || '') eq 'go' } @closer;
my @closer_yield = grep { ($_->{decision} || '') eq 'yield' } @closer;
is(scalar(@closer_go), 1, 'exactly one simultaneous claim is granted');
is(scalar(@closer_yield), 1, 'and exactly one yields');
is(($closer_go[0] || {})->{holder}, 'deck-near', 'the closer (higher confidence/SNR) listener wins');
is(($closer_yield[0] || {})->{holder}, 'deck-near', 'the loser is told who holds the room');

# A focused page beats a closer unfocused device in the same room.
my ($p3, $f3) = claim_async({
	device => 'deck-loud', kind => 'deck', group => 'office',
	confidence => 0.99, snr => 50, window_ms => 120,
});
my ($p4, $f4) = claim_async({
	device => 'desktop-vivotop', kind => 'desktop', group => 'office',
	confidence => 0.3, snr => 5, ui_focused => 1, window_ms => 120,
});
my @focus = collect_claims([[$p3, $f3], [$p4, $f4]]);
my ($focus_go) = grep { ($_->{decision} || '') eq 'go' } @focus;
is(($focus_go || {})->{holder}, 'desktop-vivotop',
	'the focused web page wins over a closer unfocused device');

# Same closeness: the more capable device wins.
my ($p5, $f5) = claim_async({
	device => 'watch-1', kind => 'watch', group => 'hall',
	confidence => 0.8, snr => 20, window_ms => 120,
});
my ($p6, $f6) = claim_async({
	device => 'deck-2', kind => 'deck', group => 'hall',
	confidence => 0.8, snr => 20, window_ms => 120,
});
my @cap = collect_claims([[$p5, $f5], [$p6, $f6]]);
my ($cap_go) = grep { ($_->{decision} || '') eq 'go' } @cap;
is(($cap_go || {})->{holder}, 'deck-2', 'the deck outranks the watch at equal closeness');

# A per-device preference: Prefer this device wins even when a closer
# automatic device heard the phrase first; Avoid steps back for an automatic
# listener even when it is closer.
my ($p7, $f7) = claim_async({
	device => 'deck-auto', kind => 'deck', group => 'pref-room',
	confidence => 0.99, snr => 50, preference => 'auto', window_ms => 120,
});
my ($p8, $f8) = claim_async({
	device => 'watch-preferred', kind => 'watch', group => 'pref-room',
	confidence => 0.2, snr => 4, preference => 'prefer', window_ms => 120,
});
my @pref = collect_claims([[$p7, $f7], [$p8, $f8]]);
my ($pref_go) = grep { ($_->{decision} || '') eq 'go' } @pref;
is(($pref_go || {})->{holder}, 'watch-preferred',
	'a preferred device outranks a closer automatic one');

my ($p9, $f9) = claim_async({
	device => 'desktop-avoid', kind => 'desktop', group => 'avoid-room',
	confidence => 1, snr => 50, preference => 'avoid', window_ms => 120,
});
my ($p10, $f10) = claim_async({
	device => 'watch-auto', kind => 'watch', group => 'avoid-room',
	confidence => 0.1, snr => 1, preference => 'auto', window_ms => 120,
});
my @avoid = collect_claims([[$p9, $f9], [$p10, $f10]]);
my ($avoid_go) = grep { ($_->{decision} || '') eq 'go' } @avoid;
is(($avoid_go || {})->{holder}, 'watch-auto',
	'an avoided device yields to an automatic one');

# ---- the ingest guard catches a device that could not claim -----------------
subs::voice_claim_request({
	action => 'release', device => 'deck-near', group => 'kitchen',
});
my $g1 = subs::voice_claim_ingest_guard('deck-a', 'garage', 1000);
is($g1->{yield}, 0, 'the first clip in a group is allowed');
my $g2 = subs::voice_claim_ingest_guard('desktop-b', 'garage', 1001);
is($g2->{yield}, 1, 'a second device in the same group is yielded');
is($g2->{holder}, 'deck-a', 'the guard names the holder whose clip stood');
my $g3 = subs::voice_claim_ingest_guard('deck-a', 'garage', 1002);
is($g3->{yield}, 0, 'the same device is not yielded to itself');
my $g4 = subs::voice_claim_ingest_guard('desktop-b', 'office', 1003);
is($g4->{yield}, 0, 'a different speaking group is independent');

# An old entry is no longer a duplicate.
my $ingest_path = subs::_voice_claim_ingest_path();
my $state = JSON::PP::decode_json(do { open my $fh, '<', $ingest_path or die $!; local $/; <$fh> });
$state->{groups}{garage}{at} = int(time() * 1000) - 20000;
open my $out, '>', $ingest_path or die $!;
print {$out} JSON::PP::encode_json($state);
close $out;
my $g5 = subs::voice_claim_ingest_guard('desktop-b', 'garage', 1004);
is($g5->{yield}, 0, 'an aged entry no longer yields the next device');

# ---- the routes exist -------------------------------------------------------
my $routes = do { open my $fh, '<', "$root/lib/JawnOS/Routes/manager_sound.pm" or die $!; local $/; <$fh> };
like($routes, qr{/manager/sound/wake/claim}, 'the manager claim route is registered');
my $controller = do { open my $fh, '<', "$root/lib/JawnOS/Controller/manager_sound.pm" or die $!; local $/; <$fh> };
like($controller, qr{sub action_53064\b}, 'the claim action is defined');
like($controller, qr{voice_claim_request}, 'the action calls the arbiter');
my $watch = do { open my $fh, '<', "$root/perl/watch.pl" or die $!; local $/; <$fh> };
like($watch, qr{post '/watch/voice/claim'}, 'the board claim route is registered');
my $page = do { open my $fh, '<', "$root/public/js/manager/help/01_music_speech.js" or die $!; local $/; <$fh> };
unlike($page, qr{jawnClipChime}, 'the page clip listener has no listening chime');
like($page, qr{function jawnClipClaim}, 'the page claims the room on a deliberate listen');
like($page, qr{/manager/sound/wake/claim}, 'the page posts the claim route');

# ---- the desktop listener claims without a chime ----------------------------
my $desk = do { open my $fh, '<', "$root/desktop/jawnos_desktop/voice.py" or die $!; local $/; <$fh> };
unlike($desk, qr{chime_pcm|_chime\(}, 'the desktop has no listening chime');
like($desk, qr{/manager/sound/wake/claim}, 'the desktop posts the claim route');
like($desk, qr{def _claim_wake}, 'the desktop has the wake claim');
like($desk, qr{decision == "yield"}, 'the desktop drops a yielded capture');
like($desk, qr{def _announce_capture}, 'the desktop announces the listening ring at wake');
my $deck = do { open my $fh, '<', "$root/jt/jt_14_voice_notes_clips.ino" or die $!; local $/; <$fh> };
like($deck, qr{static int deck_voice_claim}, 'the deck asks the arbiter before its chime');
like($deck, qr{/watch/voice/claim}, 'the deck posts the board claim route');
my $watchfw = do { open my $fh, '<', "$root/jw/jw_08_voice.ino" or die $!; local $/; <$fh> };
like($watchfw, qr{static int voice_claim}, 'the watch asks the arbiter before its chime');
like($watchfw, qr{/watch/voice/claim}, 'the watch posts the board claim route');

done_testing();
