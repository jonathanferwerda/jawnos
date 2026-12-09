# tests-for: jw/jw_12_wrist.ino jw/jw_13_serial_lowpower.ino
# covers:    A wrist raise lights the screen only when the wrist turns toward the
#            face. The old machine fired on the return to rest too: a rejected
#            turn never rebased the settled pose, so the arm coming down was
#            measured as another turn from the stale pre-raise pose. Two further
#            fixes: every settled turn rebases the pose, and the release is judged
#            on the pose tracked as the arm drops (away from the one that was
#            read), not on a mid-swing sample. The direction is chosen from the rest: a face-up
#            rest (laptop/leg/desk, z ~+9-11) turns z DOWN into the look, the arm
#            at the side (z ~-1) turns it UP to the worn look, so one global sign
#            cannot serve both. Arming and re-arming are stillness-free (a time
#            grace and an angle from the read pose), because a walking arm never
#            holds still and a still-pose gate ignored every raise while walking
#            (2026-12-09). The band and thresholds stay named constants so a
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
	qr/wrist_rose = false;[\s\S]{0,900}?wrist_sx = wrist_lx; wrist_sy = wrist_ly; wrist_sz = wrist_lz;[\s\S]{0,2000}?if \(toward_face && in_band\)/,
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

# --- arming and the release are stillness-free -------------------------------
# A walking arm never holds still. Gating either the first arming or the re-arm
# on `now - wrist_moved_at` left the machine disarmed for the whole walk, so the
# raise was never even looked for (the 2026-12-09 report).
like( $jw_wrist, qr/static uint32_t wrist_arm_at = 0;/, 'the arming grace has a clock' );
like( $jw_wrist, qr/wrist_arm_at = now;/, 'the first pose starts the grace' );
like( $jw_wrist,
	qr/else if \(!wrist_armed\) \{[\s\S]{0,400}?wrist_sx = wrist_lx; wrist_sy = wrist_ly; wrist_sz = wrist_lz;[\s\S]{0,200}?if \(now - wrist_arm_at > WRIST_ARM_MS\)/,
	'arming waits on time while tracking the pose, so a walking arm arms it' );
unlike( $jw_wrist, qr/else if \(!wrist_armed\) \{[\s\S]{0,300}?now - wrist_moved_at/,
	'arming is not gated on the wrist holding still' );
like( $jw_wrist,
	qr/if \(wrist_had_look\) \{[\s\S]{0,600}?wrist_armed = false;[\s\S]{0,200}?wrist_sx = wrist_lx;[\s\S]{0,400}?float off = wrist_angle\(wrist_gx, wrist_gy, wrist_gz,[^\n]*\);\s*\n\s*if \(off > WRIST_REARM_DEG\)/,
	'the drop is tracked and the re-arm is judged on the angle alone' );
unlike( $jw_wrist, qr/if \(wrist_had_look\) \{[\s\S]{0,900}?now - wrist_moved_at/,
	're-arming does not wait for a still pose (walking never holds still)' );

# --- the direction is chosen from the rest pose ------------------------------
like( $jw_wrist, qr/#define WRIST_FACEUP_Z\s+[\d.]+f/,
	'the face-up rest threshold is a named constant' );
like( $jw_wrist, qr/static float wrist_raise_sign = 0\.0f;/,
	'the runtime sign defaults to auto (0)' );
like( $jw_wrist, qr/float pre_z = wrist_sz;/, 'the settled pre-pose z is kept' );
like( $jw_wrist, qr/float dz = wrist_lz - pre_z;/, 'the z delta is measured from it' );
like( $jw_wrist,
	qr/float expect = \(pre_z >= WRIST_FACEUP_Z\) \? -1\.0f : 1\.0f;/,
	'a face-up rest turns z down and the arm at the side turns it up' );
like( $jw_wrist, qr/if \(wrist_raise_sign != 0\.0f\) \{\s*expect = wrist_raise_sign;/,
	'and a console sign still overrides it' );
like( $jw_wrist, qr/bool toward_face = dz \* expect > 0\.0f;/,
	'only a turn in the expected direction counts as toward the face' );
like( $jw_wrist, qr/if \(toward_face && in_band\) \{/,
	'acceptance requires both the direction and the band' );

# --- the release is folded into the stillness-free section above -------------
# (the had_look branch tracks the dropping arm and re-arms on the angle from the
# read pose, so no still pose is needed.)

# --- the band stays present and tunable -------------------------------------
like( $jw_wrist, qr/#define WRIST_LOOK_ZLOW\s+\(-3\.0f\)/, 'the field-capture band lower bound is baked in' );
like( $jw_wrist, qr/#define WRIST_LOOK_ZHIGH\s+8\.5f/, 'and so is the upper bound' );
like( $jw_wrist, qr/static float wrist_look_zlow = WRIST_LOOK_ZLOW;/,
	'with a runtime copy for a capture' );
like( $jw_wrist, qr/static float wrist_look_zhigh = WRIST_LOOK_ZHIGH;/,
	'for both bounds' );
like( $jw_wrist, qr/bool in_band = wrist_lz > wrist_look_zlow && wrist_lz < wrist_look_zhigh;/,
	'and the settled z is tested against both' );

# --- the two field knobs are tunable from the console -----------------------
# No serial device was available to capture the field watch, so the lead can
# set the sign and band live ("tilt sign 0|1|-1", "tilt band <low> <high>") and
# bake the settled values into the macros afterwards. tiltsim replays both rest
# classes (the laptop/lap raise and the standing arm-at-side raise) with the auto
# direction, so the regression the laptop capture introduced is caught here.
like( $jw_sleep, qr/line\.startsWith\("tilt sign"\)/, 'the console sets the raise sign' );
like( $jw_sleep, qr/wrist_raise_sign = s;/, 'which writes the runtime copy' );
like( $jw_sleep, qr/line\.startsWith\("tilt band"\)/, 'and the look band' );
like( $jw_sleep, qr/wrist_look_zlow = lo;\s*wrist_look_zhigh = hi;/, 'which writes both bounds' );
like( $jw_sleep, qr/phase 1b: the standing raise/, 'tiltsim replays the standing (arm-at-side) raise' );
like( $jw_sleep, qr/wristPollStep\(-6\.2f, 1\.6f, 7\.4f, millis\(\)\)/,
	'using the worn look pose the laptop capture did not cover' );
like( $jw_sleep, qr/side=%s/, 'and the sim reports that phase' );
like( $jw_sleep, qr/phase 2: the walk -- the arm swinging at the side with no still pose/,
	'tiltsim walks with no still pose to arm from, the 2026-12-09 regression' );
like( $jw_sleep, qr/0\.5f \* sinf\(\(float\)i \* 0\.1885f\)/,
	'and swings the arm continuously instead of holding a rest pose' );
like( $jw_sleep, qr/sign=%s band=%.1f\.\.%.1f/, 'tilt status reports the current knobs' );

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
