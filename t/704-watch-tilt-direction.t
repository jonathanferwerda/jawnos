# tests-for: jw/jw_12_wrist.ino jw/jw_13_serial_lowpower.ino
# covers:    A wrist raise lights the screen only when the wrist turns toward the
#            face. The old machine fired on the return to rest too: a rejected
#            turn never rebased the settled pose, so the arm coming down was
#            measured as another turn from the stale pre-raise pose, and the z
#            window alone (taken from captures that read the opposite way) let
#            an away turn through. This pins the three structural fixes: every
#            settled turn rebases the pose, the re-arm gate is actually read,
#            and a direction guard (the sign of the z delta) must agree before a
#            turn can qualify. The band and direction stay named constants so a
#            live capture can tune them after flashing.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root     = repo_root();
my $jw_wrist = read_file("$root/jw/jw_12_wrist.ino");
my $jw_sleep = read_file("$root/jw/jw_13_serial_lowpower.ino");

# --- a rejected settle rebases the settled pose ------------------------------
# The assignment has to sit after wrist_rose is cleared and before the accepted
# branch, so the reject path runs it too. If it were only inside the accept
# branch the "before" stayed at the pre-raise pose and the return to rest was
# re-measured as a fresh turn (the reported "resting lights the screen").
like( $jw_wrist,
	qr/wrist_rose = false;[\s\S]{0,900}?wrist_sx = wrist_lx; wrist_sy = wrist_ly; wrist_sz = wrist_lz;[\s\S]{0,300}?if \(toward_face && in_band\)/,
	'a settled turn rebases the settled pose before the accept/reject branch' );
like( $jw_wrist,
	qr/Rebase the settled pose on EVERY settled turn, accepted or rejected\./,
	'and the code says the reject path shares it' );
unlike( $jw_wrist,
	qr/if \(toward_face && in_band\) \{[\s\S]{0,600}?wrist_sx = wrist_lx; wrist_sy = wrist_ly; wrist_sz = wrist_lz;[\s\S]{0,120}?return true;/,
	'the rebase is not stranded inside the accepted branch only' );

# --- the re-arm gate is read, not just assigned ------------------------------
like( $jw_wrist, qr/#define WRIST_REARM_DEG\s+[\d.]+f/,
	'the re-arm angle exists' );
like( $jw_wrist, qr/if \(!wrist_rose && wrist_armed\)/,
	'a new turn is gated on wrist_armed, so the flag is actually read' );
like( $jw_wrist, qr/if \(wrist_had_look\) \{/,
	'and a look marks the machine as waiting to re-arm' );
like( $jw_wrist,
	qr/float off = wrist_angle\(wrist_gx, wrist_gy, wrist_gz,[^\n]*\);\s*\n\s*if \(off > WRIST_REARM_DEG\)/,
	'the arm must swing WRIST_REARM_DEG off the read pose to re-arm' );
like( $jw_wrist,
	qr/off > WRIST_REARM_DEG\) \{[\s\S]{0,160}?wrist_had_look = false;[\s\S]{0,80}?wrist_armed = true;/,
	'and swinging clear clears the wait and arms the next turn' );

# --- a direction guard exists -----------------------------------------------
like( $jw_wrist, qr/#define WRIST_RAISE_Z_SIGN\s+\([-+]?1\.0f\)/,
	'the raise direction has one compiled default' );
like( $jw_wrist, qr/static float wrist_raise_sign = WRIST_RAISE_Z_SIGN;/,
	'and a runtime copy a capture can flip' );
like( $jw_wrist, qr/float pre_z = wrist_sz;/, 'the settled pre-pose z is kept' );
like( $jw_wrist, qr/float dz = wrist_lz - pre_z;/, 'the z delta is measured from it' );
like( $jw_wrist, qr/bool toward_face = dz \* wrist_raise_sign > 0\.0f;/,
	'and only the matching sign counts as a turn toward the face' );
like( $jw_wrist, qr/if \(toward_face && in_band\) \{/,
	'acceptance requires both the direction and the band' );

# --- the band stays present and tunable -------------------------------------
like( $jw_wrist, qr/#define WRIST_LOOK_ZLOW\s+\(-3\.0f\)/, 'the field-capture band lower bound is baked in' );
like( $jw_wrist, qr/#define WRIST_LOOK_ZHIGH\s+5\.0f/, 'and so is the upper bound' );
like( $jw_wrist, qr/static float wrist_look_zlow = WRIST_LOOK_ZLOW;/,
	'with a runtime copy for a capture' );
like( $jw_wrist, qr/static float wrist_look_zhigh = WRIST_LOOK_ZHIGH;/,
	'for both bounds' );
like( $jw_wrist, qr/bool in_band = wrist_lz > wrist_look_zlow && wrist_lz < wrist_look_zhigh;/,
	'and the settled z is tested against both' );

# --- the two field knobs are tunable from the console -----------------------
# No serial device was available to capture the field watch, so the lead can
# set the sign and band live ("tilt sign 1|-1", "tilt band <low> <high>") and
# bake the settled values into the macros afterwards. tiltsim keeps its old
# capture poses (z up) by pinning +1 for the replay.
like( $jw_sleep, qr/line\.startsWith\("tilt sign"\)/, 'the console sets the raise sign' );
like( $jw_sleep, qr/wrist_raise_sign = s;/, 'which writes the runtime copy' );
like( $jw_sleep, qr/line\.startsWith\("tilt band"\)/, 'and the look band' );
like( $jw_sleep, qr/wrist_look_zlow = lo;\s*wrist_look_zhigh = hi;/, 'which writes both bounds' );
like( $jw_sleep, qr/float saved_sign = wrist_raise_sign;\s*wrist_raise_sign = -1\.0f;/,
	'tiltsim pins its field capture sign so the replay stays meaningful' );
like( $jw_sleep, qr/sign=%\+\.0f band=%.1f\.\.%.1f/, 'tilt status reports the current knobs' );

# --- a live capture can read the decision -----------------------------------
# tiltdbg on must print the settled pre-pose z, the look z, the delta and the
# reason, so the lead can tune the band and the direction sign on the watch.
like( $jw_wrist,
	qr/if \(tiltDbg\) \{\s*Serial\.printf\("\[tilt\] rejected:[^\n]*pre z=%.1f look z=%.1f dz=%\+\.1f -> reject \(%s\)/,
	'the reject log names the pre z, look z, delta and reason' );
like( $jw_wrist,
	qr/if \(tiltDbg\) \{\s*Serial\.printf\("\[tilt\] look:[^\n]*pre z=%.1f look z=%.1f dz=%\+\.1f/,
	'and the accept log prints the same numbers' );

done_testing();
