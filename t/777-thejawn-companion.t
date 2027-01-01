# tests-for: public/js/manager/thejawn_companion.js templates/manager.html.ep templates/layouts/manager.html.ep lib/JawnOS/Manager/Core1_tables_hooks.pm templates/apps/health.html.ep public/js/manager/health.js lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Domain/TheJawn.pm desktop/jawnos_desktop/widget.py perl/help/topics_apps.pl perl/gb/01_state_and_defaults.pl
# covers:    The draggable desktop Jawn (personality roadmap slice 6): the
#            Health Guide pill's opt-in switch (per-machine health/
#            thejawn_companion, off by default), the face mounted on the
#            manager shell by the same persona rig Health uses, a pointer
#            drag that remembers its spot in the panels store and never
#            counts as a click, a click/Enter that toggles his speech
#            bubble, and a double-click that arms the wake listener instead
#            of opening the Guide (slice 9), and the living-desktop manners: the eyes follow
#            the pointer, a tickle builds from perturbed to annoyed to raging and then he hides, and a window
#            that covers him sends him to the nearest free spot (or the nearest
#            window spot when the desktop is full). Slice 15 adds the living desktop: a
#            short conversational hello, a shake judged over a margin around him,
#            idle acts suspended by hover, eyes that return when the pointer rests,
#            and a visual-viewport step above a phone's soft keyboard, returning
#            to his usual spot when it closes. Plus the
#            audit fix it shipped with: more than one example pair now reaches the
#            persona block. The companion also learns up to three usual spots from
#            a drop, ranked by the drops in the last week; a drop over a window
#            or a clickable control only saves the position and does not vote.
#            A covering window or control pushes him off a manual drop
#            and the ranking takes over until it clears again, and no
#            automatic pass relocates him mid-press/mid-drag,
#            covers text or a picture: it was the person's own choice and it
#            counts. After a kick the ranking chooses, highest clear first, then
#            second and third. Clickables (buttons, links, desktop icons) are
#            never stood on; text and pictures are stepped off automatically when
#            a clear spot exists; an idle text field may be stood on, and pushes
#            him away the moment it is used. A drag never opens the bubble.
#            A step aside looks before it moves: a usual spot that is clear is
#            chosen up front so one obstruction costs one move, and the step is
#            judged from the place he is settling into, not the pixels of the
#            transition still crossing the window he just left. A saved spot is a
#            place on a screen: it records the viewport it was made on, and one
#            from a materially different screen (a desktop onto a phone, a
#            rotation) is not carried over and clamped into a strange corner.
#            An open start menu is one window: its scrolled-out rows are not
#            separate obstacles below it, so the clear band under the sheet reads
#            clear and he steps down into it instead of onto the menu.
#            A chase meter fills under rapid pointer movement over him; at full
#            he hides off the glass, peeks back from a corner, hides again to a
#            different corner while the pointer keeps at him, and walks slowly
#            home once it stops.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JawnOSTest;

my $root = JawnOSTest::root();
my $companion_js_path = "$root/public/js/manager/thejawn_companion.js";
my $manager_ep_path   = "$root/templates/manager.html.ep";
my $core_path         = "$root/lib/JawnOS/Manager/Core1_tables_hooks.pm";
my $health_ep_path    = "$root/templates/apps/intelligence/guide.html.ep";
my $health_js_path    = "$root/public/js/manager/guide.js";
my $controller_path   = "$root/lib/JawnOS/Controller/manager_health_app.pm";
my $misc_path         = "$root/lib/JawnOS/Controller/manager_misc13.pm";
my $defaults_path     = "$root/perl/gb/01_state_and_defaults.pl";
my $help_path         = "$root/perl/help/topics_apps.pl";

ok(-f $_, "the file exists: $_") for
	$companion_js_path, $manager_ep_path, $core_path, $controller_path, $misc_path, $defaults_path;

my $companion = js_source('public/js/manager/thejawn_companion.js');
my $companion_widget = read_file("$root/desktop/jawnos_desktop/widget.py");
my $manager_ep = read_file($manager_ep_path);
my $core = read_file($core_path);
my $health_ep = read_file($health_ep_path);
my $health_js = read_file($health_js_path);
my $controller = read_file($controller_path);
my $intel_controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $misc = read_file($misc_path);
my $defaults = read_file($defaults_path);
my $help = read_file($help_path);

# ---------------------------------------------------------------- the script
like($companion, qr/var input = bubble\.find\('\.thejawn_bubble_input'\);\s*\n\s*input\.val\(''\);/,
	'sending from the bubble clears its input, so a sent line does not reopen');
like($companion, qr{url:\s*'/manager/help/act'}, 'the bubble runs the Guide action turn');
like($companion, qr/helpDoAction\(a,/, 'and executes it through the shared whitelist');
unlike($companion, qr{url:\s*'/manager/help/ask'}, 'the bubble no longer stops at the prose answer');
like($companion, qr/thejawn_bubble_chat/, 'the bubble carries an in-place chat');
like($companion, qr/function thejawnBubbleRenderTurns\s*\(/, 'the bubble renders the last two turns from its thread');
like($companion, qr/function thejawnBubbleLastSaid\s*\(/, 'his answer and the person\'s line are kept as a pair');
like($companion, qr/\.thejawn_bubble_send/, 'the bubble has an Ask button of its own');
like($companion, qr/conversation:\s*'thejawn_bubble'/, 'the bubble keeps its own conversation, not the associate thread');
like($companion, qr/function thejawnBubbleResolveStaged\s*\(/, 'a confirmation is resolved by the bubble');
like($companion, qr/thejawnBubbleAffirmative\(said\)/, 'an affirmative promotes the staged proposal');
like($companion, qr/A new line is not answered yet/, 'a new line clears the previous answer before asking');
like($companion, qr/function thejawnBubbleChatReply\s*\(/, 'the answer is written into the bubble');
like($companion, qr/function thejawnCompanionApplyPersona\s*\(/, 'a live character change rewrites the bubble persona');
like($companion, qr/jawnos:character-changed/, 'the face watcher announces the new character');
like($companion, qr/function thejawnBubbleCharacterStale\s*\(/, 'an old character\'s agenda line is judged stale');
like($companion, qr/attr\('placeholder', ask \+ ' ' \+ name/, 'the composer asks the character now on the glass');
unlike($companion, qr/assistantAsk\(panel\)/, 'the bubble no longer opens the associate to send');
like($companion, qr/function thejawnBubbleGrowInput\s*\(/, 'the bubble composer grows as the words wrap');
like($companion, qr/\$\(document\)\.on\('input', '\.thejawn_bubble_input'/, 'typing regrows the bubble composer');
like($companion, qr/\(e\.key === 'Enter' \|\| e\.which === 13\) && !e\.shiftKey/, 'Shift+Enter inserts a line instead of sending');
like($companion, qr/var draft = input\.length \? \$\.trim\(input\.val\(\) \|\| ''\) : '';/, 'expanding keeps the half-written line');
like($companion, qr/question\.val\(draft\);/, 'the full Guide receives the bubble draft');
like($companion, qr/if \(moved && input\.length\)/, 'the bubble keeps a draft that had nowhere to go');
like($companion, qr/^function thejawnCompanionClampPos\s*\(/m, 'the clamp helper is top-level');
like($companion, qr/^function thejawnCompanionMoved\s*\(/m, 'the drag-threshold helper is top-level');
like($companion, qr/^function thejawnCompanionSet\s*\(/m, 'the live show/hide entry point exists');
like($companion, qr/pointerdown/, 'the drag starts on pointerdown');
like($companion, qr/pointermove/, 'the drag follows pointermove');
like($companion, qr/pointerup pointercancel/, 'the drag ends on pointerup/cancel');
like($companion, qr/setPointerCapture/, 'the drag captures the pointer');
like($companion, qr/jawnosPanelSpotSet\('thejawn_companion'/, 'the drop spot is remembered with the panels');
like($companion, qr/jawnosPanelSpotGet\('thejawn_companion'\)/, 'the remembered spot is restored');
like($companion, qr/#thejawn_companion/, 'the click is bound to the companion element');
like($companion, qr/thejawnCompanionMovedPx\s*>\s*thejawnCompanionDragPixels/, 'a finished drag is not a click');
like($companion, qr/thejawnCompanionSuppressClickUntil/, 'a drag suppresses the click a phone synthesises after it');
like($companion, qr/thejawnCompanionSuppressClickUntil = 0;/, 'a fresh press clears the drag suppression');
unlike($companion, qr/setTimeout\(function \(\) \{ thejawnCompanionMovedPx = 0; \}, 0\)/,
	'a drag no longer clears its distance before the click');
like($companion, qr/areas: thejawnCompanionAreas/, 'the usual spots ride the panels store');
like($companion, qr/function thejawnCompanionListen/, 'a double-click starts the listener');
my ($companion_click) = $companion =~ /(\$\(document\)\.on\('click', '#thejawn_companion'.*?\n\}\);)/s;
ok(defined $companion_click, 'the companion click handler is readable');
like($companion_click, qr/thejawnCompanionListen\(\)/, 'the second tap toggles listening');
my ($companion_listen) = $companion =~ /(function thejawnCompanionListen\(.*?\n\})/s;
ok(defined $companion_listen, 'the listen helper is readable');
like($companion_listen, qr/thejawnVoiceStop\(\)/, 'a double tap while listening stops it');
like($companion_listen, qr/thejawnVoiceStart\(\)/, 'a double tap while idle starts it');
like($companion, qr/thejawnBubbleStop\(true\)/, 'starting the listener keeps any open bubble but stops the initiative poll');
my ($voice_show) = $companion =~ /(function thejawnVoiceShow\(\).*?\n\})/s;
ok(defined $voice_show, 'the voice show helper is readable');
unlike($voice_show, qr/thejawnBubbleShowLocal/, 'showing the listener opens no speech bubble');
my ($voice_state) = $companion =~ /(function thejawnVoiceState\(data\).*?\n\})/s;
ok(defined $voice_state, 'the voice state handler is readable');
unlike($voice_state, qr/Listening for/, 'a listening frame opens no status bubble');
unlike($voice_state, qr/Listening…/, 'a wake frame opens no listening bubble');
unlike($voice_state, qr/thejawn_bubble_close/, 'the reply frame leaves the cross as a plain dismiss');
my @bubble_close = $companion =~ /\$\(document\)\.on\('click', '\.thejawn_bubble_close'/g;
is(scalar @bubble_close, 1, 'the bubble cross has one handler');
unlike($companion_click, qr/thejawnCompanionConverse\(\)/, 'the second tap no longer opens the Guide');
like($companion, qr/function thejawnBubbleToggle/, 'a single click toggles the bubble');
like($companion, qr/thejawnCompanionClickAt/, 'a second tap inside the beat starts listening');
like($companion, qr/thejawnCompanionDoubleMs/, 'the tap beat is ours, not the browser double-click');
unlike($companion, qr/\.on\('dblclick'/, 'native dblclick no longer decides the chat');
like($companion, qr/thejawnCompanionClickTimer/, 'a single click waits out the double-click beat');
like($companion, qr/appWindowOpener\('help'/, 'without an associate it falls back to the Help window');
like($companion, qr/thejawnFaceMount\(/, 'the face rig is mounted when he shows');
like($companion, qr/shuffle:\s*faceChoice === 'shuffle'/, 'a shuffle companion keeps watching for the slot to turn');
like($companion, qr/data-face-choice/, 'the mounted face choice is separate from the house setting');
like($companion, qr/thejawnFaceWatchShuffle\(watchSvg\)/, 'and the avoidance tick checks the slot so reduced-motion faces swap too');
like($companion, qr/daily:\s*true/, 'and his coat re-picks at day rollover instead of freezing at mount');
unlike($companion, qr/thejawnCompanionAnnoyBegin|thejawnCompanionRunUntil|thejawnCompanionRunAway/,
	'a hover no longer starts a timed annoyance or a run');
like($companion, qr/^function thejawnCompanionAvoidSpot\s*\(/m, 'the window-avoidance picker is top-level');
like($companion, qr/^function thejawnCompanionGaze\s*\(/m, 'the pointer gaze helper is top-level');
like($companion, qr/^function thejawnCompanionChaseMoodFor\s*\(/m, 'the tickle mood ladder is a pure helper');
like($companion, qr/^function thejawnCompanionDragReaction\s*\(/m, 'the drag reaction is a pure helper');
like($companion, qr/^function thejawnCompanionChaseIdleTick\s*\(/m, 'a stopped pointer cools the chase meter');
like($companion, qr/^function thejawnCompanionChaseMoodApply\s*\(/m, 'the tickle mood is applied to the face');
like($companion, qr/^function thejawnCompanionChaseStep\s*\(/m, 'the chase meter is a pure helper');
like($companion, qr/^function thejawnCompanionPeekCorner\s*\(/m, 'the next peek corner never repeats the one just left');
like($companion, qr/^function thejawnCompanionCornerSpot\s*\(/m, 'a corner spot hides or peeks him at the edge');
like($companion, qr/^function thejawnCompanionHideNow\s*\(/m, 'a full chase meter hides him off the glass');
like($companion, qr/^function thejawnCompanionPeek\s*\(/m, 'and he peeks back out from a corner');
like($companion, qr/^function thejawnCompanionReturnHomeSlow\s*\(/m, 'an ignored peek walks him home slowly');
like($companion, qr/^function thejawnCompanionPeekWait\s*\(/m, 'the peek waits for a real pointer move');
like($companion, qr/^function thejawnCompanionPeekArm\s*\(/m, 'a pointer move arms the peek return');
my ($peek_fn) = $companion =~ /(function thejawnCompanionPeek\b.*?\n\})/s;
my ($peek_arm_fn) = $companion =~ /(function thejawnCompanionPeekArm\b.*?\n\})/s;
ok(defined $peek_fn && defined $peek_arm_fn, 'the peek and its arm are readable');
like($peek_fn // '', qr/thejawnCompanionPeekMoved = false/, 'a fresh peek starts with no pointer move');
unlike($peek_fn // '', qr/setTimeout/, 'the peek starts no return before the pointer moves');
like($peek_arm_fn // '', qr/thejawnCompanionPeekWait\(/, 'arming reads the movement gate');
like($companion, qr/THEJAWN_PEEK_FRACTION/, 'only a corner of him peeks back');
like($companion, qr/^function thejawnCompanionHinted\s*\(/m, 'a tickled-off spot is shunned as "not here"');
like($companion, qr/THEJAWN_HINT_MS/, 'the hint has a lifetime so a spot is not shunned forever');
like($companion, qr/thejawnCompanionHint = \{ left: Math\.round\(hereLeft\)/, 'the tickle records the spot he was tickled off');
like($companion, qr/\[role="checkbox"\]/, 'checkbox roles are clickable surfaces');
like($companion, qr/\[role="switch"\]/, 'switch and other ARIA controls are clickable');
like($companion, qr/\[role="combobox"\]/, 'a combobox is a clickable surface');
like($companion, qr/summary, select,/, 'native summary and select controls are clickable');
like($companion, qr/\[role="slider"\]/, 'sliders and spin buttons are clickable surfaces');
like($companion, qr/\[role="treeitem"\]/, 'tree items are clickable too');
like($companion, qr/thejawnCompanionChaseSample\(e\)/, 'pointer movement feeds the chase meter');
like($companion, qr/thejawnCompanionHideState === 'peek'/, 'a hover on the peek sends him back into hiding');
like($companion, qr/thejawn_companion_returning/, 'the way home wears its own slow transition');
like($companion, qr/^function thejawnCompanionRelocate\s*\(/m, 'automatic moves go through one relocation helper');
like($companion, qr/data-relocate-transition/, 'the companion reads the relocation transition switch');
like($companion, qr/thejawnFaceRelocate/, 'the relocation helper plays the chosen transition');
like($companion, qr/^function thejawnCompanionGlideTo\s*\(/m, 'the glide remains the default motion');
like($companion, qr/if \(thejawnCompanionHideState\) \{ return false; \}/,
	'the avoidance poll leaves a hidden companion off the glass');
like($companion, qr/^function thejawnCompanionSetFaceAct\s*\(/m, 'the companion can force an act');
like($companion, qr/^function thejawnCompanionTrackPointer\s*\(/m, 'the pointer tracker is top-level');
like($companion, qr/^function thejawnCompanionAvoid\s*\(/m, 'the avoidance step is top-level');
like($companion, qr/thejawnCompanionAvoidStart\(\)/, 'the avoidance poll starts with him');
# A companion that never moves must not ask anything three times a second: the
# avoidance step and the hand-over watches are on a walking beat.
like($companion, qr/setInterval\(thejawnCompanionAvoidTick, 1000\)/,
	'the avoidance tick runs once a second, not three times');
like($companion, qr/thejawnVoiceNativeWatch\(\);[\s\S]{0,90}?\}, 10000\);/,
	'the native-widget watch asks on a slow beat');
like($companion_widget, qr/elif self\.status == "calm":\s*\n\s+every, pause = 6, 3\.0/,
	'a calm GTK companion asks the wake reading every three seconds');
# The layout report's own clock (`at`) is not a fact about the desk: in the
# key it made every pass a change and POSTed the same layout on every beat.
like($companion, qr/field !== 'at'/, 'the layout key ignores the report clock');
like($companion, qr/var changed = signature !== thejawnVoiceLayoutLast;/,
	'so an unchanged desk posts on the heartbeat, not on every pass');
like($companion, qr/data-relocate-transition.*data-voice-overlay/s, 'a transition setting change broadcasts a layout report');
like($companion, qr/var THEJAWN_VOICE_LAYOUT_BEAT_MS = 30000;/, 'the unchanged layout heartbeat is slow');
like($companion, qr/function thejawnVoiceLayoutQuiet\(/, 'the layout observer drops the clock and sync dot churn');
like($companion, qr/thejawnVoiceLayoutQuietSelector = '#taskbar_clock, #yellow_dot/, 'the quiet list names the clock and the sync dot');
for my $music_quiet_id (qw(video_time_display elapsed_progress total_progress cursor progress_bar video_position)) {
	like($companion, qr/var thejawnVoiceLayoutQuietSelector = '[^']*#$music_quiet_id\b/,
		"the quiet list names the Music readout #$music_quiet_id");
}
like($companion, qr/var thejawnVoiceLayoutQuietSelector = '[^']*\.music_seek\b/,
	'the quiet list names the Music seek bar class');
unlike($companion, qr/var thejawnVoiceLayoutQuietSelector = '[^']*\.wind\b/,
	'the quiet list does not swallow window moves');
unlike($companion, qr/var thejawnVoiceLayoutQuietSelector = '[^']*#thejawn_companion\b/,
	'the quiet list does not swallow companion status changes');
like($companion, qr/if \(thejawnVoiceLayoutRelevant\(records\)\)/, 'an irrelevant mutation does not broadcast a report');
like($companion, qr/'data-status', 'data-size'/, 'status and size changes are watched directly');
like($companion, qr/querySelectorAll\('\.wind, \.assistant_view'\)/, 'the avoidance reads the shell windows and the Guide');
like($companion, qr/function thejawnCompanionLog\s*\(/, 'every companion move can be logged');
like($companion, qr/thejawnCompanionLog\('move ' \+ moveReason/, 'an avoidance move is logged with its reason');
like($companion, qr/thejawnCompanionLog\('move escape/, 'an escape move is logged');
like($companion, qr/thejawnCompanionLog\('layout changed \[/, 'a layout change logs which fields moved');
like($companion, qr/window\.thejawnCompanionLogLines/, 'the page keeps a bounded move log for live debugging');
like($companion, qr/adaptive hide page face/, 'adaptive hand-off to the native overlay is logged');
like($companion, qr/adaptive show page face/, 'adaptive hand-back to the page is logged');
like($companion_widget, qr/def _log_move/, 'the native widget has one move logger');
like($companion_widget, qr/def _relocate_transition_on\s*\(/, 'the native widget reads the relocation transition switch');
like($companion_widget, qr/def _relocate_with_transition\s*\(/, 'and has one relocation transition helper');
like($companion_widget, qr/def _relocate_transition_step\s*\(/, 'the transition fades out, jumps at mid-swap and fades in');
like($companion_widget, qr/RELOCATE_TRANSITION_MS/, 'the native fade is paced per effect like the JS durations');
like($companion, qr/relocate_transition: el\.length/, 'the layout report carries the relocation switch to the widget');
like($companion, qr/character_transition: el\.length/, 'and the chosen character transition');
like($companion_widget, qr/placement\.movement_line/, 'the native widget logs moves through the shared movement line');
like($companion_widget, qr/thejawn layout %s/, 'layout changes that wake the avoidance pass are logged');
like($companion_widget, qr/home_is_pin/, 'the widget return-home pass recognises a pin home');
unlike($companion_widget, qr/if self\.displaced_from:\s*\n\s+spots = self\._layout_spots/, 'widget return-home is not gated on remembered displacement');
like($companion_widget, qr/A soft step off text is a displacement/, 'a widget soft-text step records where he stood');
like($companion, qr/^function thejawnCompanionAreasStored\s*\(/m, 'the stored usual spots are parsed');
like($companion, qr/^function thejawnCompanionRememberArea\s*\(/m, 'a drop joins the three usual spots');
like($companion, qr/^function thejawnCompanionAreaHome\s*\(/m, 'a clear usual spot is the way back');
like($companion, qr/^function thejawnCompanionControls\s*\(/m, 'the hard obstacle reader is top-level');
like($companion, qr/^function thejawnCompanionObstacles\s*\(/m, 'the three-tier obstacle reader is top-level');
like($companion, qr/thejawnCompanionClickSelector/, 'clickables are the hard tier');
like($companion, qr/thejawnCompanionSoftSelector/, 'text and pictures are the soft tier');
like($companion, qr/thejawnCompanionInputSelector/, 'text fields are read apart from clickables');
like($companion, qr/input && !thejawnCompanionFocused\(n\)/, 'an idle text field is not an obstacle');
like($companion, qr/thejawnCompanionFocused\(n\)/, 'a focused text field becomes hard');
like($companion, qr/soft: obstacles\.soft/, 'the avoidance carries the soft tier');
unlike($companion, qr/thejawnCompanionActivityAt|thejawnCompanionActivityBump|thejawnCompanionActivityDecay/, 'the avoid spot no longer reads the pointer-activity grid');
like($companion, qr/thejawnCompanionObstaclesCache = \{ at: 0, controls: \[\], soft: \[\] \}/, 'a focus change clears the obstacle cache');
like($companion, qr/^function thejawnCompanionObstacleRoots\s*\(/m, 'the obstacle scan collects non-window roots');
like($companion, qr/kid\.querySelector\('\.wind, \.assistant_view'\)/, 'window subtrees are skipped before the selector query');
like($companion, qr/var roots = thejawnCompanionObstacleRoots\(\);/, 'the obstacle reader queries those roots');
like($companion, qr/now - thejawnCompanionObstaclesCache\.at < 1500/, 'the obstacle cache spans more than one avoidance tick');
like($companion, qr/if \(typeof document !== 'undefined' && document\.hidden\) \{ return; \}/, 'a hidden page skips the avoidance tick');
like($companion, qr/thejawnCompanionWeekMs/, 'the ranking counts the drops in the last week');
like($companion, qr/var target = plan\.spot;/, 'the chooser supplies the target');
like($companion, qr/^function thejawnCompanionHomeTarget\s*\(/m, 'the manual-versus-ranking chooser is top-level');
like($companion, qr/thejawnCompanionManualSpot/, 'a clear manual drop is remembered');
like($companion, qr/var plan = thejawnCompanionHomeTarget\(thejawnCompanionManualSpot, thejawnCompanionAreas, geometry\)/, 'the avoidance prefers the manual spot');
unlike($companion, qr/target && target\.soft && !softCovered\) \{ target = null; \}/, 'a soft-covered home is no longer suppressed, stranding him on an escape cell');
like($companion, qr/softCovered && !atTarget/, 'the soft step-off does not fire when he is already home');
unlike($companion, qr/else if \(thejawnCompanionManualSpot\) \{\s*thejawnCompanionManualSpot = null;/, 'a covered pin is not deleted by the unblocked pass');
like($companion, qr/^function thejawnCompanionPinFirst\s*\(/m, 'the menu can pin a number 1 position');
like($companion, qr/for \(var d = 0; d < thejawnCompanionDropsMax; d\+\+\)/, 'a pin outranks a few hand drops');
like($companion, qr/Set as number 1 position/, 'the status menu carries the pin row');
like($companion, qr/closest\('#thejawn_companion, \.thejawn_bubble, \.thejawn_companion_menu, \.wind, \.assistant_view'\)/, 'his own status menu is not an obstacle, so the pin is not dodged');
like($companion, qr/left = box\.right \+ 8;/, 'the status menu opens beside him, not over him');
like($companion, qr/if \(left \+ w > vw - 8\) \{ left = box\.left - w - 8; \}/, 'and flips to his left near the edge');
like($companion, qr/data-menu-id/, 'the shared menu marks each row with its id');
like($companion, qr/position:pin/, 'the pin row is in the shared menu spec');
like($companion, qr/thejawnCompanionManualSpot = spot;/, 'a pinned spot becomes the manual spot the chooser prefers');
like($companion, qr/list\.unshift\(\{ left: spot\.left/, 'and leads the usual spots ranking too');
like($companion, qr/^function thejawnCompanionPinActive\s*\(/m, 'the menu can show whether this spot is the pinned one');
my ($record_area) = $companion =~ /(function thejawnCompanionRecordArea\b.*?\n\})/s;
ok(defined $record_area, 'the drop recorder is readable');
like($record_area, qr/thejawnCompanionFreeSpot\(/, 'a drop is checked for clear space');
like($record_area, qr/if \(clear\) \{[\s\S]*thejawnCompanionRememberArea/, 'a drop clear of windows and clickables joins the usual spots');
like($record_area, qr/thejawnCompanionClampedSpot/, 'a drop over a window or control is still kept as the manual spot');
like($companion, qr/function thejawnCompanionHeld/, 'a press in flight is recognised from pointerdown, not only past the drag threshold');
like($companion, qr/function thejawnCompanionCircleAdd/, 'the drag trail feeds the circle tracker');
like($companion, qr/THEJAWN_CIRCLE_START_DEG = 90/, 'drawing starts at 90 degrees of sweep');
like($companion, qr/thejawnCompanionCircleLook\(el, circle\)/, 'a completed circle looks instead of dropping');
like($companion, qr{/manager/sound/wake/look}, 'the circled area is sent to the look route');
like($companion, qr/THEJAWN_CIRCLE_MIN_SPAN = 100/, 'a circle must be at least 100px across to be read');
like($companion, qr/THEJAWN_CIRCLE_CLOSE_DEG = 270/, 'closing the loop completes a coarse circle');
like($companion, qr/#35d461/, 'a completed circle turns green');
like($companion, qr/background:transparent/, 'the drawing overlay never paints over the background');
like($companion, qr/THEJAWN_CIRCLE_CANCEL_DEG = 45/, 'backtracking 45 degrees against the peak cancels a completed circle');
like($companion, qr/function thejawnCompanionShapeClassify/, 'the drawn shape is classified (circle, ellipse, square or rectangle)');
like($companion, qr/data\.poly = poly\.join\(';\'\)/, 'the look sends the drawn outline so the server can mask outside it');
like($companion, qr/shape: state\.shape/, 'the look names the drawn shape to the server');
like($companion, qr/backgroundPrinterRefresh/, 'the look repaints the wallpaper it may have lost while searching');
like($companion, qr/pin survives as the manual spot/, 'a covering window or control no longer evicts a manual drop: the pin waits out the cover');
unlike($companion, qr/A window or a control covering a manual spot does not evict him/, 'the avoid pass no longer holds a covered manual spot');
like($companion, qr/var manualHold = !!plan\.manual;/, 'a person\'s drop holds over the soft preference');
like($companion, qr/^function thejawnCompanionStepSpot\s*\(/m, 'the one-step landing helper is top-level');
like($companion, qr/var home = thejawnCompanionAreaHome\(thejawnCompanionAreas, geometry\);/, 'the dodge looks at the usual spots before it moves');
like($companion, qr/var spot = thejawnCompanionStepSpot\(home, avoid\);/, 'and lands on a clear usual spot in one step');
like($companion, qr/var me = \(isFinite\(left\) && isFinite\(top\)\)/, 'the step reads the settling position, not the mid-flight rect');
like($companion, qr/state\.opts\.gaze/, 'the pointer aim reaches the face rig');
like($companion, qr/if \(ratio >= 0\.5\) \{ return 'annoyed'; \}/, 'the tickle ladder reaches annoyed at half');
like($companion, qr/thejawnCompanionSetFaceMood\(el, 'annoyed'\)/, 'and the face wears it while the tickle holds');
unlike($companion, qr/el\.addClass\('thejawn_companion_angry'\)/, 'but he no longer shudders away from the pointer');
unlike($companion, qr/thejawnBubbleShowLocal\(line\)/, 'and the pointer no longer opens a bubble');
like($companion, qr/limit:\s*Math\.max\(view\.top, edge\.top\)/, 'his glass keeps the taskbar strip out at a top edge');
like($companion, qr/bar:\s*Math\.max\(0, edge\.bottom\)/, 'and at a bottom edge');
like($companion, qr/^function thejawnCompanionTaskbarEdge\s*\(/m, 'the taskbar edge is measured once');
like($companion, qr/\.taskbar_widget, #taskbar_clock, \.window_toggle, \.taskbar_pin/, 'taskbar widgets, clock and window buttons are clickable, so he never stands on them');
like($companion, qr/n\.id === 'background' \|\| n\.id === 'desk'/, 'the wallpaper and desk canvases are the wall, not soft content');
like($companion, qr/hasClass\('thejawn_companion_dragging'\)\) \{ return; \}/, 'a drag stops the pointer reaction');
unlike($manager_ep, qr/thejawn_companion_angry|thejawn_companion_shake/, 'the shake animation is gone from the shell');
like($companion, qr/visualViewport/, 'the glass is the visual viewport, keyboard included');
like($companion, qr/^function thejawnCompanionKeepVisible\s*\(/m, 'he steps clear of a soft keyboard');
like($companion, qr/^function thejawnCompanionGazeIdle\s*\(/m, 'a still pointer returns his gaze to centre');
like($companion, qr/thejawnCompanionSetFaceAct\('rage', true/, 'the rage act loops at the top of the tickle ladder');
like($companion, qr/^function thejawnCompanionRefreshAttentive\s*\(/m, 'hover or an open bubble suspends the idle repertoire');
like($companion, qr/state\.opts\.attentive/, 'the idle repertoire listens to attentiveness');
like($companion, qr/^function thejawnCompanionNoteActivity\s*\(/m, 'screen input re-anchors the idle clock');
like($companion, qr/state\.opts\.idleBase/, 'the face waits for an idle screen before acting');
like($companion, qr/keydown pointerdown wheel touchstart input/, 'keys, wheel and touch count as screen activity');
like($companion, qr/^function thejawnCompanionSetWindowActive\s*\(/m, 'a background window pauses the idle acts');
like($companion, qr/state\.opts\.idlePaused/, 'the face knows when the window is not in front');
like($companion, qr/\$\(window\)\.on\('blur'/, 'window blur pauses him');
like($companion, qr/visibilitychange/, 'a hidden tab pauses him');
like($companion, qr/thejawnBubbleSettle\(/, 'a focused bubble settles above the keyboard');
like($companion, qr/#search_entanglement/, 'the lifted search row is a hard control');
like($companion, qr/\.manager_search_result/, 'search result rows are hard controls too');
like($companion, qr/^function thejawnCompanionSearchOpen\s*\(/m, 'the open search row is noticed');
like($companion, qr/thejawnCompanionObstacles\(thejawnCompanionSearchOpen\(\)\)/, 'the companion reads fresh obstacles while the search row is open');
my ($bubble_settle) = $companion =~ /(function thejawnBubbleSettle\b.*?\n})/s;
ok(defined $bubble_settle, 'the bubble settle is readable');
like($bubble_settle, qr/thejawnCompanionObstaclesCache = { at: 0, controls: \[\], soft: \[\] }/, 'the bubble reads fresh obstacles after the keyboard settles');
my ($windows_fn) = $companion =~ /(function thejawnCompanionWindows\b.*?\n\})/s;
ok(defined $windows_fn, 'the window reader is readable');
like($windows_fn, qr/#start_menu/, 'the start menu sheet counts as a window he steps off');
like($windows_fn, qr/\.assistant_view/, 'the Guide associate counts as a window he steps off');
like($companion, qr/vh:\s*view\.h \+ view\.top/, 'the glass runs from the visual viewport top, so a scrolled pane leaves no gap below him');
like($companion, qr/dockTop - elH - 8/, 'the keyboard dodge parks just above the keys, not a fifth down');
like($companion, qr/^function thejawnCompanionDodgeKeyboard\s*\(/m, 'a phone text field moves him clear of the keyboard');
like($companion, qr/function thejawnCompanionDockTop/, 'the in-app soft keyboard dock has a top edge he keeps clear of');
like($companion, qr/!dockTop && thejawnCompanionCanHover/, 'a visible dock dodges even on a hover-capable device (the cat off the keyboard)');
like($companion, qr/MutationObserver.*jawn_soft_keyboard|jawn_soft_keyboard.*MutationObserver/s, 'the dock is watched so he dodges when it opens and returns when it closes');
like($companion, qr/^function thejawnCompanionTextInputFocused\s*\(/m, 'the dodge excludes the bubble input');
like($companion, qr/thejawnCompanionUndodgeKeyboard/, 'he returns after the keyboard closes');
my ($undodge) = $companion =~ /(function thejawnCompanionUndodgeKeyboard\b.*?\n\})/s;
ok(defined $undodge, 'the keyboard-undodge function is readable');
like($undodge, qr/thejawnCompanionAreaHome\(thejawnCompanionAreas, geometry\) \|\| from/, 'the keyboard dodge returns to the highest clear usual spot');
like($companion, qr/focusin focusout/, 'input focus schedules the dodge');
like($companion, qr/THEJAWN_COMPANION_SIZES_COMPACT/, 'a phone has a smaller size map');
unlike($companion, qr/\bimport\s*\(|^\s*import\b/m, 'the companion has no module dependency');
like($companion, qr/jawnos:search-capsule-open\.jawnosCompanion/,
	'the companion subscribes to the shell\'s search-capsule-open event');
like($companion, qr/^function thejawnCompanionStackLayers\s*\(/m,
	'the companion provides the associate layer the phone cascade asks for');
like($companion, qr/jawnosWindowStackAddLayer\(window\.thejawnCompanionStackLayerProvider\)/,
	'and registers it once with the shell');

# --- the status menu and its three motion modes ----------------------------
like($companion, qr/var THEJAWN_COMPANION_STATUSES = \['active', 'calm', 'idle'\]/,
	'the three statuses are a closed set');
like($companion, qr/^function thejawnCompanionStatusName\s*\(/m, 'the status name is normalised');
like($companion, qr/^function thejawnCompanionSetStatus\s*\(/m, 'the status is applied live');
like($companion, qr/motion:\s*status/, 'the face is mounted with the chosen status');
like($companion, qr{url:\s*'/manager/setting_setter'|'/manager/setting_setter'}, 'the status is saved through the shell setter');
like($companion, qr/jawnosContextMenuOn\('#thejawn_companion'\)/, 'a long press opens the menu through the shell helper');
like($companion, qr/'contextmenu', '#thejawn_companion'/, 'a right-click opens the menu');
like($companion, qr/menuitemradio/, 'the status rows are radio items');
like($companion, qr/thejawnCompanionStatus\(\) === 'idle'\) \{ return; \}/,
	'only idle holds completely still');
my ($track_pointer) = $companion =~ /(function thejawnCompanionTrackPointer\b.*?\n\})/s;
my ($chase_sample) = $companion =~ /(function thejawnCompanionChaseSample\b.*?\n\})/s;
ok(defined $track_pointer && defined $chase_sample, 'the pointer and chase helpers are readable');
unlike($track_pointer // '', qr/!== 'active'/, 'calm is not treated like idle for the gaze');
unlike($chase_sample // '', qr/!== 'active'/, 'calm is still tickled; only idle holds still');
like($companion, qr/state\.wake\(\)/, 'the pointer wakes a calm face so the gaze glides');
like($manager_ep, qr/setting\s*=>\s*'thejawn_companion_status'\s*\}/, 'the shell reads the status for this machine');
like($manager_ep, qr/data-status=/, 'the shell carries the status to the script');
like($manager_ep, qr/\.thejawn_companion_menu/, 'the shell styles the status menu');
like($defaults, qr/\[ 'health', 'thejawn_companion_status' \]/, 'the status is a per-machine setting');
like($misc, qr/\$setting \/\/ ''\) eq 'thejawn_companion_status'/, 'the generic setter knows the status key');
like($misc, qr/\$value eq 'active' \|\| \$value eq 'calm' \|\| \$value eq 'idle'/, 'and refuses a value outside the set');
like($misc, qr/thejawn_companion_size.*\n.*humungous/s, 'the generic setter closed-set guards the companion size too');
like($help, qr/Right-click him, or long-press him on a phone, for an Activity submenu/, 'the Health topic explains the activity submenu');
like($help, qr/and a Size submenu \(Small, Medium, Large, Extra large, Gigantic, Humungous/, 'the topic names the Size submenu sizes from the Guide pill');
like($help, qr/Calm stops the constant motion/, 'the topic explains Calm');
like($help, qr/Calm stops the constant motion.*eyes following the pointer/s,
	'the topic says calm still follows the pointer');
like($help, qr/Calm stops the constant motion.*tickling still taking him from perturbed/s,
	'and still reacts to a tickle');
like($help, qr/Idle holds him completely still/, 'and Idle');

# --- the pure helpers, driven in node like the face rig ---------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var file = process.argv[2];
var sandbox = {
	document: {},
	$: function () { return { on: function () { return this; }, attr: function () { return ''; }, length: 0 }; }
};
sandbox.window = sandbox;
vm.createContext(sandbox);
try {
	vm.runInContext(fs.readFileSync(file, 'utf8'), sandbox, { filename: file });
} catch (e) {
	console.log('the module did not evaluate: ' + e.message);
	process.exit(1);
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
function eq(got, want, msg) { check(JSON.stringify(got) === JSON.stringify(want), msg + ': got ' + JSON.stringify(got) + ' want ' + JSON.stringify(want)); }

/* the status is a closed set; anything hand-made is Active */
check(sandbox.thejawnCompanionStatusName('ACTIVE') === 'active', 'an unknown status reads as active');
check(sandbox.thejawnCompanionStatusName('calm') === 'calm', 'calm is a status');
check(sandbox.thejawnCompanionStatusName('idle') === 'idle', 'idle is a status');
check(sandbox.thejawnCompanionStatusName('dance') === 'active', 'a non-status value falls back to active');

/* the size is the Guide pill's closed set; anything else is Medium */
check(sandbox.thejawnCompanionSizeName('XL') === 'xl', 'a size name reads case-insensitively');
check(sandbox.thejawnCompanionSizeName('humungous') === 'humungous', 'humungous is a size');
check(sandbox.thejawnCompanionSizeName('dance') === 'medium', 'a non-size value falls back to medium');
check(sandbox.thejawnCompanionSizeLabel('xl') === 'Extra large', 'the xl label is the Guide pill words');

/* clamped inside the glass, above the taskbar bar */
eq(sandbox.thejawnCompanionClampPos({ left: -50, top: 9999 }, 72, 86, 800, 600, 0, 40),
	{ left: 0, top: 474 }, 'an off-glass spot clamps to the near edges');
/* never above the ceiling the panels obey */
eq(sandbox.thejawnCompanionClampPos({ left: 10, top: 5 }, 72, 86, 800, 600, 80, 40),
	{ left: 10, top: 80 }, 'a spot under the ceiling clamps down to it');
/* a missing spot defaults to the far corner, not to 0,0 */
eq(sandbox.thejawnCompanionClampPos({}, 72, 86, 800, 600, 0, 40),
	{ left: 728, top: 474 }, 'a missing spot defaults inside the glass');
/* first sit: bottom-right, clear of the taskbar */
eq(sandbox.thejawnCompanionDefaultPos(72, 86, 800, 600, 0, 40),
	{ left: 712, top: 458 }, 'the default spot is bottom-right above the taskbar');
/* a box bigger than the glass pins, never negative */
var big = sandbox.thejawnCompanionClampPos({ left: 100, top: 100 }, 900, 700, 800, 600, 0, 40);
check(big.left === 0 && big.top === 0, 'an oversized box pins to the origin: ' + JSON.stringify(big));
/* garbage in, finite out */
var junk = sandbox.thejawnCompanionClampPos({ left: 'x', top: null }, 'y', undefined, NaN, null, 'z', {});
check(isFinite(junk.left) && isFinite(junk.top), 'non-numeric input still clamps to finite numbers');

/* the viewport origin: a real pointer event tells the truth even when the
   outer-window chrome estimate is wrong (an embedded WebView shell) */
sandbox.screenX = 50; sandbox.screenY = 60;
sandbox.outerWidth = 840; sandbox.innerWidth = 800;
sandbox.outerHeight = 640; sandbox.innerHeight = 560;
eq(sandbox.thejawnCompanionViewportOrigin(), { x: 70, y: 140 }, 'the fallback adds half the chrome');
eq(sandbox.thejawnCompanionNoteOrigin({ screenX: 160, screenY: 190, clientX: 100, clientY: 50 }),
	{ x: 60, y: 140 }, 'a pointer event gives the exact viewport origin');
eq(sandbox.thejawnCompanionViewportOrigin(), { x: 60, y: 140 }, 'the measured origin beats the chrome estimate');
sandbox.screenX = 80;
eq(sandbox.thejawnCompanionViewportOrigin(), { x: 90, y: 140 }, 'moving the window shifts the measured origin');
eq(sandbox.thejawnCompanionViewportSpot({ left: 390, top: 440 }, sandbox.thejawnCompanionViewportOrigin()),
	{ left: 300, top: 300 }, 'screen pixels convert back to the page viewport');

/* the visible-frame overshoot: the box may cross the glass edge by the rig's
   transparent padding, so the painted figure can touch the edge (and the
   listening ring hangs off-screen); no overshoot keeps the old box clamp */
var over = { left: 16, top: 10, right: 20, bottom: 12 };
eq(sandbox.thejawnCompanionClampPos({ left: -999, top: -999 }, 72, 86, 800, 600, 0, 40, over),
	{ left: -16, top: -10 }, 'overshoot lets the box cross the near edges by the padding');
eq(sandbox.thejawnCompanionClampPos({ left: 9999, top: 9999 }, 72, 86, 800, 600, 0, 40, over),
	{ left: 748, top: 486 }, 'overshoot lets the box cross the far edges by the padding');
eq(sandbox.thejawnCompanionClampPos({ left: -5, top: 5 }, 72, 86, 800, 600, 0, 40, over),
	{ left: -5, top: 5 }, 'inside the overshoot a spot stands where it was put');
eq(sandbox.thejawnCompanionFrameOver('0.25,0.1,0.2,0.05', 72, 86),
	{ left: 18, top: 9, right: 14, bottom: 4 }, 'frame fractions scale by the box');
eq(sandbox.thejawnCompanionFrameOver('junk', 72, 86),
	{ left: 0, top: 0, right: 0, bottom: 0 }, 'a malformed frame inset is no padding');
eq(sandbox.thejawnCompanionFrameOver('', 72, 86),
	{ left: 0, top: 0, right: 0, bottom: 0 }, 'a missing frame inset is no padding');

/* the drag threshold decides tap vs drag */
check(sandbox.thejawnCompanionMoved({ x: 0, y: 0 }, { x: 7, y: 0 }) === false, 'seven pixels is still a tap');
check(sandbox.thejawnCompanionMoved({ x: 0, y: 0 }, { x: 9, y: 0 }) === true, 'nine pixels is a drag');
check(sandbox.thejawnCompanionMoved({ x: 0, y: 0 }, { x: 6, y: 6 }) === true, 'a diagonal past the threshold is a drag');
check(sandbox.thejawnCompanionMoved({ x: 5, y: 5 }, { x: 5, y: 5 }) === false, 'no travel is a tap');
check(sandbox.thejawnCompanionMoved(null, null) === false, 'missing points do not throw');
/* a throw is judged by its duration, not one fast sample */
check(sandbox.thejawnCompanionIsFling(100, 249) === true, 'a real throw inside 250 ms flings');
check(sandbox.thejawnCompanionIsFling(100, 250) === false, 'a 250 ms drag is a drag');
check(sandbox.thejawnCompanionIsFling(100, 5000) === false, 'a long, fast drag is still a drag');
check(sandbox.thejawnCompanionIsFling(80, 100) === false, 'a short nudge never flings');

/* the usual spots: nearby drops refine one, distant drops add one of three */
var areas = [];
areas = sandbox.thejawnCompanionRememberArea(areas, { left: 100, top: 100 }, 1000);
check(areas.length === 1 && areas[0].count === 1, 'a first drop is one usual spot');
areas = sandbox.thejawnCompanionRememberArea(areas, { left: 110, top: 104 }, 2000);
check(areas.length === 1 && areas[0].count === 2 && areas[0].left === 110, 'a nearby drop refines the same spot');
areas = sandbox.thejawnCompanionRememberArea(areas, { left: 700, top: 400 }, 3000);
areas = sandbox.thejawnCompanionRememberArea(areas, { left: 50, top: 50 }, 4000);
check(areas.length === 3, 'three usual spots are kept');
areas = sandbox.thejawnCompanionRememberArea(areas, { left: 520, top: 220 }, 5000);
check(areas.length === 3, 'a fourth spot still keeps only three');
check(!areas.some(function (a) { return a.left === 700; }), 'the least-used, then oldest, spot falls off');
var legacy = sandbox.thejawnCompanionAreasStored('{"left":12,"top":34}', 1000);
check(legacy.areas.length === 1 && legacy.spot.left === 12, 'the old single spot reads as one usual spot');
var many = sandbox.thejawnCompanionAreasStored(JSON.stringify({ areas: [
	{ left: 3, top: 4, count: 1, last: 9 }, { left: 1, top: 2, count: 2, last: 5 }
] }), 10000);
check(many.areas.length === 2 && many.areas[0].left === 1, 'the stored spots are kept most-used first');
check(sandbox.thejawnCompanionAreasStored('not json').areas.length === 0, 'a broken value has no spots');
/* only the last week counts */
var week = 7 * 24 * 60 * 60 * 1000;
var recent = [];
recent = sandbox.thejawnCompanionRememberArea(recent, { left: 100, top: 100 }, 1000, 72, 3, week);
recent = sandbox.thejawnCompanionRememberArea(recent, { left: 100, top: 100 }, 2000, 72, 3, week);
check(recent[0].count === 2, 'two drops in the week count twice');
recent = sandbox.thejawnCompanionRememberArea(recent, { left: 100, top: 100 }, 2000 + week + 1, 72, 3, week);
check(recent[0].count === 1, 'a drop more than a week old no longer counts');
var old = sandbox.thejawnCompanionAreasStored(JSON.stringify({ areas: [
	{ left: 10, top: 10, drops: [1000, 2000] }, { left: 300, top: 300, drops: [9000] }
] }), 9000 + week - 1, week);
check(old.areas.length === 2, 'an expired area is still remembered as a fallback');
check(old.areas[0].left === 300 && old.areas[0].count === 1, 'the area with a recent drop ranks first');
/* a spot is a place on a screen: the viewport it was saved at decides whether
   its coordinates still mean the same place */
check(sandbox.thejawnCompanionViewportNear(1280, 900, 1270, 890) === true, 'a small resize keeps the viewport class');
check(sandbox.thejawnCompanionViewportNear(1280, 900, 412, 892) === false, 'a desktop to a phone is a new class');
var widePayload = JSON.stringify({ left: 1136, top: 686, vw: 1280, vh: 900,
	manual: { left: 1136, top: 686 },
	areas: [ { left: 1136, top: 686, vw: 1280, vh: 900, drops: [5000], count: 1, last: 5000 } ] });
var onPhone = sandbox.thejawnCompanionAreasStored(widePayload, 6000, week, 412, 892);
check(onPhone.areas.length === 0 && onPhone.spot === null && onPhone.manual === null,
	'a desktop spot is not carried onto a phone');
var onDesk = sandbox.thejawnCompanionAreasStored(widePayload, 6000, week, 1280, 900);
check(onDesk.areas.length === 1 && onDesk.spot && onDesk.spot.left === 1136, 'the same viewport keeps its spots');
var rotated = sandbox.thejawnCompanionAreasStored(JSON.stringify({ vw: 412, vh: 892,
	areas: [ { left: 300, top: 300, vw: 412, vh: 892, drops: [5000], count: 1, last: 5000 } ] }), 6000, week, 892, 412);
check(rotated.areas.length === 0, 'a rotation is a new viewport');
var legacyWide = sandbox.thejawnCompanionAreasStored('{"left":1136,"top":686}', 6000, week, 412, 892);
check(legacyWide.areas.length === 0 && legacyWide.spot === null, 'a legacy spot off this glass is dropped');
var legacyNear = sandbox.thejawnCompanionAreasStored('{"left":300,"top":300}', 6000, week, 412, 892);
check(legacyNear.areas.length === 1 && legacyNear.spot.left === 300, 'a legacy spot that fits is kept');
var stamped = sandbox.thejawnCompanionRememberArea([], { left: 300, top: 300 }, 1000, 72, 3, week, 412, 892);
check(stamped.length === 1 && stamped[0].vw === 412 && stamped[0].vh === 892, 'a learned spot remembers its viewport');
var controlBox = { left: 100, top: 100, right: 180, bottom: 180 };
check(sandbox.thejawnCompanionFreeSpot({ left: 110, top: 110 }, { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40, controls: [controlBox] }) === null,
	'a control under the point makes it taken');
var clear = sandbox.thejawnCompanionFreeSpot({ left: 300, top: 300 }, { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40, controls: [controlBox] });
check(clear && clear.left === 300 && clear.top === 300, 'a clear point is returned clamped');
var homeAreas = [ { left: 100, top: 100, count: 3, last: 3 }, { left: 300, top: 300, count: 2, last: 2 }, { left: 500, top: 500, count: 1, last: 1 } ];
var homeGeo = { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40 };
check(sandbox.thejawnCompanionAreaHome(homeAreas, homeGeo).left === 100, 'the most-used clear spot wins the return');
var firstBox = { left: 80, top: 80, right: 200, bottom: 200 };
var secondBox = { left: 280, top: 280, right: 400, bottom: 400 };
check(sandbox.thejawnCompanionAreaHome(homeAreas, { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40, windows: [ firstBox ] }).left === 300,
	'the second spot is used while the first is covered');
check(sandbox.thejawnCompanionAreaHome(homeAreas, { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40, windows: [ firstBox, secondBox ] }).left === 500,
	'the third spot is used while the first two are covered');
check(sandbox.thejawnCompanionAreaHome(homeAreas, { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40, windows: [ { left: 0, top: 0, right: 800, bottom: 600 } ] }) === null,
	'no clear usual spot means no return');
var manualSpot = { left: 300, top: 300 };
var plan = sandbox.thejawnCompanionHomeTarget(manualSpot, homeAreas, homeGeo);
check(plan && plan.spot.left === 300 && plan.manual && plan.manual.left === 300,
	'a clear manual drop holds over a more-used clear spot');
var coveredManual = { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40,
	windows: [ { left: 280, top: 280, right: 400, bottom: 400 } ] };
plan = sandbox.thejawnCompanionHomeTarget(manualSpot, homeAreas, coveredManual);
check(plan && plan.spot.left === 100 && plan.manual === null,
	'a covered manual drop gives way to the ranking');
plan = sandbox.thejawnCompanionHomeTarget(null, homeAreas, homeGeo);
check(plan && plan.spot.left === 100 && plan.manual === null, 'no manual drop uses the ranking');

/* the room reader: free spots, the quiet fallback, the pointer aim */
check(sandbox.thejawnCompanionOverlaps({left:0,top:0,right:10,bottom:10},{left:5,top:5,right:20,bottom:20},0) === true, 'overlapping boxes overlap');
check(sandbox.thejawnCompanionOverlaps({left:0,top:0,right:10,bottom:10},{left:20,top:0,right:30,bottom:10},0) === false, 'separate boxes do not');
check(sandbox.thejawnCompanionGap({left:0,top:0,right:10,bottom:10},{left:14,top:0,right:20,bottom:10}) === 4, 'the gap is the space between boxes');
var spot = sandbox.thejawnCompanionAvoidSpot({ pos:{left:700,top:400}, w:72,h:86,vw:800,vh:600,limit:0,bar:40, windows:[{left:680,top:380,right:790,bottom:500}] });
check(spot && spot.free === true, 'a free spot is found when a window covers him');
check(!(spot.left < 790 && spot.left + 72 > 680 && spot.top < 500 && spot.top + 86 > 380), 'the free spot clears the window');
check(spot.distance < 200, 'the free spot is near where he stood');
/* a full desktop keeps him near where he is; the pointer's activity used to
   make him chase the quietest cell as the mouse moved */
var fullWin = { left: 0, top: 0, right: 800, bottom: 600 };
var stay = sandbox.thejawnCompanionAvoidSpot({ pos:{left:300,top:300}, w:72,h:86,vw:800,vh:600,limit:0,bar:0, windows:[fullWin] });
check(stay && stay.free === false, 'a full desktop still finds a window spot');
check(Math.abs(stay.left - 300) <= 24 && Math.abs(stay.top - 300) <= 24, 'and it stays by him instead of wandering: ' + JSON.stringify(stay));
var atEdge = sandbox.thejawnCompanionAvoidSpot({ pos:{left:0,top:0}, w:72,h:86,vw:800,vh:600,limit:0,bar:0, windows:[fullWin] });
check(atEdge && atEdge.left === 0 && atEdge.top === 0, 'a full desktop at the corner keeps the corner: ' + JSON.stringify(atEdge));
var controlSpot = sandbox.thejawnCompanionAvoidSpot({ pos:{left:100,top:100}, w:72,h:86,vw:800,vh:600,limit:0,bar:40, windows:[], controls:[{left:80,top:80,right:220,bottom:220}] });
check(controlSpot && controlSpot.free === true, 'a control is avoided like a window');
check(!(controlSpot.left < 220 && controlSpot.left + 72 > 80 && controlSpot.top < 220 && controlSpot.top + 86 > 80), 'the free spot clears the control');
var partial = sandbox.thejawnCompanionAvoidSpot({ pos:{left:10,top:10}, w:72,h:86,vw:800,vh:600,limit:0,bar:40, windows:[], controls:[{left:0,top:0,right:800,bottom:600}] });
check(partial && partial.free === false && partial.control === true, 'a spot that only exists on clickables is never reported free');
/* text and pictures are soft: stepped off when clear, allowed when not */
var textBox = { left: 80, top: 80, right: 220, bottom: 220 };
var softSpot = sandbox.thejawnCompanionAvoidSpot({ pos:{left:100,top:100}, w:72,h:86,vw:800,vh:600,limit:0,bar:40, soft:[textBox] });
check(softSpot && softSpot.free === true, 'text is stepped off when a clear spot exists');
check(!(softSpot.left < 220 && softSpot.left + 72 > 80 && softSpot.top < 220 && softSpot.top + 86 > 80), 'the free spot clears the text');
var softOnly = sandbox.thejawnCompanionAvoidSpot({ pos:{left:100,top:100}, w:72,h:86,vw:800,vh:600,limit:0,bar:40, soft:[{left:0,top:0,right:800,bottom:600}] });
check(softOnly && softOnly.free === false && softOnly.soft === true && !softOnly.control, 'with text everywhere, he may stand on it');
var clickUnderSoft = sandbox.thejawnCompanionAvoidSpot({ pos:{left:100,top:100}, w:72,h:86,vw:800,vh:600,limit:0,bar:40, soft:[{left:0,top:0,right:800,bottom:600}], controls:[{left:0,top:0,right:40,bottom:40}] });
check(clickUnderSoft && clickUnderSoft.control !== true, 'a clickable is preferred over text but never stood on when any other cell exists');
/* look before he moves: a fully clear usual spot is the landing, a clear cell
   anywhere next, then a usual soft spot, then the nearest fallback */
var usualClear = { left: 300, top: 300, free: true, soft: false };
var nearerCell = { left: 10, top: 10, free: true, soft: false };
check(sandbox.thejawnCompanionStepSpot(usualClear, nearerCell) === usualClear,
	'the clear usual spot is the landing, not a nearer clear cell');
var usualSoft = { left: 300, top: 300, free: false, soft: true };
check(sandbox.thejawnCompanionStepSpot(usualSoft, nearerCell) === nearerCell,
	'a fully clear cell beats a usual spot that covers text');
var fallbackSpot = { left: 40, top: 40, free: false, soft: true };
check(sandbox.thejawnCompanionStepSpot(null, fallbackSpot) === fallbackSpot,
	'with no usual spot the nearest fallback is used');
check(sandbox.thejawnCompanionStepSpot(usualSoft, fallbackSpot) === usualSoft,
	'a usual soft spot beats an arbitrary soft one');
check(sandbox.thejawnCompanionStepSpot(null, null) === null, 'nothing to stand on is null');
/* the taskbar edge reserves nothing when there is no bar (the node sandbox has
   no document): the phone fix must degrade safely */
var edge = sandbox.thejawnCompanionTaskbarEdge();
check(edge && edge.top === 0 && edge.bottom === 0, 'no taskbar reserves no strip');
/* the start toggle is never the landing spot the picker chooses while any
   other cell exists: framed by four boxes, the toggle's own cell is the
   nearest and the only single-control cell, yet the penalty sends him to a
   framing cell instead of onto the button that opened the menu */
var toggleBox = { left: 300, top: 300, right: 372, bottom: 386, toggle: true };
var frameBoxes = [
	{ left: 0, top: 0, right: 800, bottom: 300 },
	{ left: 0, top: 386, right: 800, bottom: 600 },
	{ left: 0, top: 300, right: 300, bottom: 386 },
	{ left: 372, top: 300, right: 800, bottom: 386 }
];
var toggleSpot = sandbox.thejawnCompanionAvoidSpot({ pos:{left:300,top:300}, w:72,h:86,vw:800,vh:600,limit:0,bar:0, controls:[toggleBox].concat(frameBoxes) });
check(toggleSpot && toggleSpot.control === true, 'a full desk still finds a clickable-only spot');
check(!(toggleSpot.left < toggleBox.right && toggleSpot.left + 72 > toggleBox.left && toggleSpot.top < toggleBox.bottom && toggleSpot.top + 86 > toggleBox.top), 'but never on the start toggle: ' + JSON.stringify(toggleSpot));
/* a bow-tip graze at a sheet's foot is not coverage: flush in the bottom
   corner of a phone glass she may stand there while the menu sheet is up,
   but sunk deep into the sheet she still has to move */
var sheetBox = { left: 8, top: 122, right: 382, bottom: 780 };
var flushBox = { left: 334, top: 777, right: 390, bottom: 844 };
var deepBox = { left: 334, top: 700, right: 390, bottom: 767 };
check(sandbox.thejawnCompanionBlocking(flushBox, sheetBox, 8) === false, 'a bow over the sheet foot does not block her');
check(sandbox.thejawnCompanionBlocking(deepBox, sheetBox, 8) === true, 'sunk deep into the sheet does block her');
var flushSpot = sandbox.thejawnCompanionFreeSpot({ left: 334, top: 777 }, { w: 56, h: 67, vw: 390, vh: 844, limit: 0, bar: 0, windows: [sheetBox], margin: 8 });
check(flushSpot && flushSpot.left === 334 && flushSpot.top === 777, 'her usual bottom-corner spot holds under the sheet graze: ' + JSON.stringify(flushSpot));
check(sandbox.thejawnCompanionFreeSpot({ left: 334, top: 700 }, { w: 56, h: 67, vw: 390, vh: 844, limit: 0, bar: 0, windows: [sheetBox], margin: 8 }) === null, 'deep in the sheet the spot is taken');
var textUnderPoint = sandbox.thejawnCompanionFreeSpot({ left: 110, top: 110 }, { w:72,h:86,vw:800,vh:600,limit:0,bar:40, windows:[], soft:[textBox] });
check(textUnderPoint && textUnderPoint.soft === true, 'a text-covered spot is soft, not taken');
var clearPoint = sandbox.thejawnCompanionFreeSpot({ left: 110, top: 110 }, { w:72,h:86,vw:800,vh:600,limit:0,bar:40, windows:[] });
check(clearPoint && clearPoint.soft === false, 'a spot with no obstacle is clear');
/* controls are strict even where windows keep the bow graze: covering a
   button by 10px still takes the spot, the same graze over a window does not */
var grazeBox = { left: 300, top: 376, right: 372, bottom: 390 };
check(sandbox.thejawnCompanionFreeSpot({ left: 300, top: 300 }, { w:72,h:86,vw:800,vh:600,limit:0,bar:40, controls:[grazeBox] }) === null,
	'a control grazed by ten pixels still takes the spot');
var grazeWin = sandbox.thejawnCompanionFreeSpot({ left: 300, top: 300 }, { w:72,h:86,vw:800,vh:600,limit:0,bar:40, windows:[grazeBox], margin: 8 });
check(grazeWin && grazeWin.left === 300, 'the same graze over a window is still tolerated');
/* The lifted search row is a control: the bubble picks a side clear of it. */
var rowBox = { left: 8, top: 500, right: 792, bottom: 560 };
var placed = sandbox.thejawnBubblePlacement({ left: 300, top: 180, w: 72, h: 86 }, 800, 600, 230, 110, [rowBox], []);
var bubbleBox = { left: 300 + placed.left, top: 180 + placed.top, right: 300 + placed.left + 230, bottom: 180 + placed.top + 110 };
check(!(bubbleBox.left < rowBox.right && bubbleBox.right > rowBox.left && bubbleBox.top < rowBox.bottom && bubbleBox.bottom > rowBox.top), 'the bubble does not hang over the search row: ' + JSON.stringify(placed));
/* Shuffle turning makes an agenda line written by the last character stale. */
check(sandbox.thejawnBubbleCharacterStale({ kind: 'agenda', character: 'jawn' }, 'sun') === true,
	'an agenda line from another character is stale');
check(sandbox.thejawnBubbleCharacterStale({ kind: 'agenda', character: 'sun' }, 'sun') === false,
	'the same character keeps the line');
check(sandbox.thejawnBubbleCharacterStale({ kind: 'notice', character: 'jawn' }, 'sun') === false,
	'a notice is not a persona line');
check(sandbox.thejawnBubbleCharacterStale({ kind: 'agenda' }, 'sun') === false,
	'a row without a stamp is still shown');
var softAreas = [ { left: 100, top: 100, count: 9, last: 9 }, { left: 500, top: 500, count: 1, last: 1 } ];
var pickSoft = sandbox.thejawnCompanionAreaHome(softAreas, { w:72,h:86,vw:800,vh:600,limit:0,bar:40, soft:[textBox] });
check(pickSoft && pickSoft.left === 500 && pickSoft.soft === false, 'a clear area beats a more-used soft one');
var onlySoft = sandbox.thejawnCompanionAreaHome(softAreas, { w:72,h:86,vw:800,vh:600,limit:0,bar:40, soft:[{left:0,top:0,right:800,bottom:600}] });
check(onlySoft && onlySoft.left === 100 && onlySoft.soft === true, 'the most-used soft area is used when nothing is clear');
/* the circled-area gesture: heading sweep over the drag trail */
function circleTrail(cx, cy, r, deg, n) {
	var pts = [];
	for (var i = 0; i < n; i++) {
		var a = deg * Math.PI / 180 * i / (n - 1);
		pts.push({ x: cx + r * Math.cos(a), y: cy + r * Math.sin(a) });
	}
	return pts;
}
var circ = sandbox.thejawnCompanionCircleNew();
var arc90 = circleTrail(400, 300, 150, 110, 44);
for (var ci = 0; ci < arc90.length; ci++) { sandbox.thejawnCompanionCircleAdd(circ, arc90[ci].x, arc90[ci].y); }
check(circ.started === true && circ.complete === false, 'a past-quarter trail starts drawing at 90 degrees: sweep ' + circ.sweep.toFixed(1));
var circFull = sandbox.thejawnCompanionCircleNew();
var arc360 = circleTrail(400, 300, 150, 360, 140);
for (var cj = 0; cj < arc360.length; cj++) { sandbox.thejawnCompanionCircleAdd(circFull, arc360[cj].x, arc360[cj].y); }
check(circFull.complete === true, 'a full-circle trail completes: sweep ' + circFull.sweep.toFixed(1));
var circFit = sandbox.thejawnCompanionCircleFit(circFull.points);
check(circFit && Math.abs(circFit.cx - 400) < 5 && Math.abs(circFit.cy - 300) < 5 && Math.abs(circFit.r - 150) < 5,
	'the fitted circle matches the drawn circle: ' + JSON.stringify(circFit));
var circLine = sandbox.thejawnCompanionCircleNew();
for (var ck = 0; ck < 100; ck++) { sandbox.thejawnCompanionCircleAdd(circLine, 100 + ck * 5, 300); }
check(circLine.started === false && circLine.complete === false, 'a straight drag never starts a circle');
var circBox = sandbox.thejawnCompanionCircleBox(circFull);
check(circBox && circBox.w > 280 && circBox.h > 280, 'the circle box spans the drawn area: ' + JSON.stringify(circBox));
check(sandbox.thejawnCompanionShapeClassify(circFull.points) === 'circle',
	'a full-circle trail classifies as a circle: ' + sandbox.thejawnCompanionShapeClassify(circFull.points));
function rectTrail(x0, y0, x1, y1, n) {
	var pts = [], per = 2 * ((x1 - x0) + (y1 - y0));
	for (var i = 0; i < n; i++) {
		var d = per * i / (n - 1);
		if (d < (x1 - x0)) { pts.push({ x: x0 + d, y: y0 }); }
		else if (d < (x1 - x0) + (y1 - y0)) { pts.push({ x: x1, y: y0 + (d - (x1 - x0)) }); }
		else if (d < 2 * (x1 - x0) + (y1 - y0)) { pts.push({ x: x1 - (d - (x1 - x0) - (y1 - y0)), y: y1 }); }
		else { pts.push({ x: x0, y: y1 - (d - 2 * (x1 - x0) - (y1 - y0)) }); }
	}
	return pts;
}
var rectPts = rectTrail(200, 150, 600, 450, 160);
check(sandbox.thejawnCompanionShapeClassify(rectPts) === 'rectangle',
	'a wide closed perimeter trail classifies as a rectangle: ' + sandbox.thejawnCompanionShapeClassify(rectPts));
var squarePts = rectTrail(250, 150, 550, 450, 140);
check(sandbox.thejawnCompanionShapeClassify(squarePts) === 'square',
	'a square closed perimeter trail classifies as a square: ' + sandbox.thejawnCompanionShapeClassify(squarePts));
var ellipseTrail = [];
for (var ei = 0; ei < 140; ei++) {
	var ea = 360 * Math.PI / 180 * ei / 139;
	ellipseTrail.push({ x: 400 + 200 * Math.cos(ea), y: 300 + 120 * Math.sin(ea) });
}
check(sandbox.thejawnCompanionShapeClassify(ellipseTrail) === 'ellipse',
	'a wide flat closed trail classifies as an ellipse: ' + sandbox.thejawnCompanionShapeClassify(ellipseTrail));
var rectGesture = sandbox.thejawnCompanionCircleNew();
for (var rg = 0; rg < rectPts.length; rg++) { sandbox.thejawnCompanionCircleAdd(rectGesture, rectPts[rg].x, rectPts[rg].y); }
check(rectGesture.complete === true && rectGesture.shape === 'rectangle',
	'a drawn rectangle completes the gesture as a rectangle: shape=' + rectGesture.shape + ' sweep=' + rectGesture.sweep.toFixed(1));
var squareGesture = sandbox.thejawnCompanionCircleNew();
for (var sg = 0; sg < squarePts.length; sg++) { sandbox.thejawnCompanionCircleAdd(squareGesture, squarePts[sg].x, squarePts[sg].y); }
check(squareGesture.complete === true && squareGesture.shape === 'square',
	'a drawn square completes the gesture as a square: shape=' + squareGesture.shape + ' sweep=' + squareGesture.sweep.toFixed(1));
/* A hand-drawn rectangle wobbles and rounds its corners: it must still read
   as a rectangle (and draw as one, not as the fitted circle). */
var wobblyRect = rectPts.map(function (p, i) {
	var s = 1 + 0.06 * Math.sin(i * 1.3);
	return { x: 400 + (p.x - 400) * s, y: 300 + (p.y - 300) * s };
});
check(sandbox.thejawnCompanionShapeClassify(wobblyRect) === 'rectangle',
	'a wobbly hand-drawn rectangle still classifies as a rectangle: ' + sandbox.thejawnCompanionShapeClassify(wobblyRect));
var wobblySquare = squarePts.map(function (p, i) {
	var s = 1 + 0.06 * Math.sin(i * 1.7 + 2);
	return { x: 400 + (p.x - 400) * s, y: 300 + (p.y - 300) * s };
});
check(sandbox.thejawnCompanionShapeClassify(wobblySquare) === 'square',
	'a wobbly hand-drawn square still classifies as a square: ' + sandbox.thejawnCompanionShapeClassify(wobblySquare));
var roundedRect = [];
for (var rri = 0; rri < 160; rri++) {
	var rra = 2 * Math.PI * rri / 159;
	roundedRect.push({ x: 400 + 200 * Math.sign(Math.cos(rra)) * Math.pow(Math.abs(Math.cos(rra)), 0.4),
		y: 300 + 150 * Math.sign(Math.sin(rra)) * Math.pow(Math.abs(Math.sin(rra)), 0.4) });
}
check(sandbox.thejawnCompanionShapeClassify(roundedRect) === 'rectangle',
	'a rounded-corner rectangle classifies as a rectangle, not a circle: ' + sandbox.thejawnCompanionShapeClassify(roundedRect));
var circSmall = sandbox.thejawnCompanionCircleNew();
var arcSmall = circleTrail(200, 200, 30, 360, 60);
for (var cl = 0; cl < arcSmall.length; cl++) { sandbox.thejawnCompanionCircleAdd(circSmall, arcSmall[cl].x, arcSmall[cl].y); }
check(circSmall.started === false && circSmall.complete === false, 'a 60px circle is too small to read, so it never starts or completes');
var circFlat = sandbox.thejawnCompanionCircleNew();
for (var cm = 0; cm < 140; cm++) {
	var fa = 360 * Math.PI / 180 * cm / 139;
	sandbox.thejawnCompanionCircleAdd(circFlat, 400 + 200 * Math.cos(fa), 300 + 30 * Math.sin(fa));
}
check(circFlat.started === true && circFlat.complete === false, 'a wide but flat ellipse starts drawing but cannot complete at under 100px tall');
var circCoarse = sandbox.thejawnCompanionCircleNew();
var arcCoarse = circleTrail(400, 300, 150, 360, 12);
for (var cn = 0; cn < arcCoarse.length; cn++) { sandbox.thejawnCompanionCircleAdd(circCoarse, arcCoarse[cn].x, arcCoarse[cn].y); }
check(circCoarse.complete === true, 'a coarse trail that closes back on its start completes even under the 330-degree sweep: ' + circCoarse.sweep.toFixed(1));
// Backtracking along the drawn circle, opposite to how it was drawn.
var circBack = sandbox.thejawnCompanionCircleNew();
for (var cb = 0; cb < arc360.length; cb++) { sandbox.thejawnCompanionCircleAdd(circBack, arc360[cb].x, arc360[cb].y); }
check(circBack.complete === true, 'the backtrack fixture circle completes first');
for (var cc = 1; cc <= 30; cc++) {
	var ba = (360 - cc * 3) * Math.PI / 180;
	sandbox.thejawnCompanionCircleAdd(circBack, 400 + 150 * Math.cos(ba), 300 + 150 * Math.sin(ba));
}
check(circBack.cancelled === true && circBack.complete === false, 'retracing the circle backwards cancels the completed search');
for (var cd = 1; cd <= 120; cd++) {
	var fa2 = (270 + cd * 3) * Math.PI / 180;
	sandbox.thejawnCompanionCircleAdd(circBack, 400 + 150 * Math.cos(fa2), 300 + 150 * Math.sin(fa2));
}
check(circBack.cancelled === true && circBack.complete === false, 'a cancelled circle does not complete again on the same drag');
var circSmallBack = sandbox.thejawnCompanionCircleNew();
for (var ce = 0; ce < arc360.length; ce++) { sandbox.thejawnCompanionCircleAdd(circSmallBack, arc360[ce].x, arc360[ce].y); }
for (var cf = 1; cf <= 6; cf++) {
	var sa = (360 - cf * 3) * Math.PI / 180;
	sandbox.thejawnCompanionCircleAdd(circSmallBack, 400 + 150 * Math.cos(sa), 300 + 150 * Math.sin(sa));
}
check(circSmallBack.complete === true && circSmallBack.cancelled === false, 'a short backward wiggle of 18 degrees does not cancel a completed circle');
var softManual = sandbox.thejawnCompanionHomeTarget({left:100,top:100}, softAreas, { w:72,h:86,vw:800,vh:600,limit:0,bar:40, soft:[textBox] });
check(softManual && softManual.spot.left === 100 && softManual.manual && softManual.manual.left === 100, 'a manual drop on text holds and counts');
var gaze = sandbox.thejawnCompanionGaze({left:300,top:200,width:72,height:86}, 800, 600, 800, 600);
check(gaze.x === 1 && gaze.y === 1, 'a pointer at the corner looks all the way');
var below = sandbox.thejawnCompanionGaze({left:300,top:200,width:72,height:86}, 336, 273, 800, 600);
check(below.y > 0.3, 'a pointer below him makes him look down: ' + JSON.stringify(below));
var above = sandbox.thejawnCompanionGaze({left:300,top:200,width:72,height:86}, 336, 213, 800, 600);
check(above.y < -0.3, 'a pointer above him makes him look up: ' + JSON.stringify(above));
check(sandbox.thejawnCompanionChaseMoodFor(0, 1500) === '', 'an untouched companion is calm');
check(sandbox.thejawnCompanionChaseMoodFor(299, 1500) === '', 'a trace of movement is not annoyance');
check(sandbox.thejawnCompanionChaseMoodFor(300, 1500) === 'perturbed', 'a fifth of the meter is perturbed');
check(sandbox.thejawnCompanionChaseMoodFor(749, 1500) === 'perturbed', 'just under half is still perturbed');
check(sandbox.thejawnCompanionChaseMoodFor(750, 1500) === 'annoyed', 'half the meter is annoyed');
check(sandbox.thejawnCompanionChaseMoodFor(1199, 1500) === 'annoyed', 'just under four-fifths is still annoyed');
check(sandbox.thejawnCompanionChaseMoodFor(1200, 1500) === 'raging', 'four-fifths is raging');
check(sandbox.thejawnCompanionChaseMoodFor(1500, 1500) === 'raging', 'a full meter is still raging just before he bolts');
/* the chase: only rapid movement over him fills the meter, and leaving him
   alone lets it cool before he is driven off the glass */
var chase = { heat: 0, at: 1000 };
chase = sandbox.thejawnCompanionChaseStep(chase, { now: 1100, speed: 0.8, over: true }, { rapid: 0.5, full: 200, cool: 0.5 });
check(chase.heat === 100 && chase.hide === false, 'rapid movement over him heats the chase meter');
chase = sandbox.thejawnCompanionChaseStep(chase, { now: 1200, speed: 0.8, over: true }, { rapid: 0.5, full: 200, cool: 0.5 });
check(chase.heat === 200 && chase.hide === true, 'a full meter tells him to hide');
chase = sandbox.thejawnCompanionChaseStep({ heat: 150, at: 1000 }, { now: 1100, speed: 0.1, over: true }, { rapid: 0.5, full: 200, cool: 0.5 });
check(chase.heat === 100 && chase.hide === false, 'a slow pointer over him cools the meter');
chase = sandbox.thejawnCompanionChaseStep({ heat: 150, at: 1000 }, { now: 1100, speed: 0.8, over: false }, { rapid: 0.5, full: 200, cool: 0.5 });
check(chase.heat === 100, 'fast movement away from him does not heat it');
chase = sandbox.thejawnCompanionChaseStep({ heat: 190, at: 1000 }, { now: 1100, speed: 0, over: false }, { rapid: 0.5, full: 200, cool: 5 });
check(chase.heat === 0, 'the meter never drops below zero');
var chaseFirst = sandbox.thejawnCompanionChaseStep({ heat: 0, at: 0 }, { now: 999999, speed: 1, over: true }, { rapid: 0.5, full: 200 });
check(chaseFirst.heat === 0, 'the first sample starts the clock instead of filling the meter');
check(sandbox.thejawnCompanionChaseStep({ heat: 999, at: 1000 }, { now: 1100, speed: 1, over: true }, { full: 200 }).heat === 200,
	'the meter is capped at full');
/* a tickle says "not here": the spot is shunned until the hint expires */
var hintNow = { left: 100, top: 100, until: 5000 };
check(sandbox.thejawnCompanionHinted({ left: 110, top: 95 }, hintNow, 4000) === true, 'a spot near the tickle is shunned');
check(sandbox.thejawnCompanionHinted({ left: 300, top: 100 }, hintNow, 4000) === false, 'a distant spot is still allowed');
check(sandbox.thejawnCompanionHinted({ left: 100, top: 100 }, hintNow, 5000) === false, 'the hint expires');
check(sandbox.thejawnCompanionHinted({ left: 100, top: 100 }, null, 4000) === false, 'no hint shuns nothing');
var hintAreas = [ { left: 100, top: 100, count: 5, last: 5 }, { left: 300, top: 300, count: 1, last: 1 } ];
var hintGeo = { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40, hint: hintNow, now: 4000 };
var hintHome = sandbox.thejawnCompanionAreaHome(hintAreas, hintGeo);
check(hintHome && hintHome.left === 300, 'home skips the tickled-off spot while the hint holds');
var hintExpired = sandbox.thejawnCompanionAreaHome(hintAreas, { w: 72, h: 86, vw: 800, vh: 600, limit: 0, bar: 40, hint: hintNow, now: 6000 });
check(hintExpired && hintExpired.left === 100, 'and allows it again after the hint expires');
var hintManual = sandbox.thejawnCompanionHomeTarget({ left: 100, top: 100 }, hintAreas, hintGeo);
check(hintManual && hintManual.manual === null && hintManual.spot.left === 300, 'a tickled-off pin falls back to the next clear spot');
/* a peek waits for the pointer to actually move before its return starts */
var peekWait = sandbox.thejawnCompanionPeekWait({ moved: false }, false, 5000);
check(peekWait.moved === false && peekWait.wait === 0, 'a still pointer holds the peek open');
peekWait = sandbox.thejawnCompanionPeekWait({ moved: false }, true, 5000);
check(peekWait.moved === true && peekWait.wait === 5000, 'the first real move arms the return patience');
peekWait = sandbox.thejawnCompanionPeekWait({ moved: true }, true, 5000);
check(peekWait.moved === true && peekWait.wait === 0, 'later movement does not restart the patience');
peekWait = sandbox.thejawnCompanionPeekWait(null, true, 1234);
check(peekWait.moved === true && peekWait.wait === 1234, 'the first move from no state arms it');
peekWait = sandbox.thejawnCompanionPeekWait({ moved: true }, false, 5000);
check(peekWait.moved === true && peekWait.wait === 0, 'once armed, a still pointer does not re-arm it');
/* a corner is never reused for the next peek */
for (var pc = 0; pc < 40; pc++) {
	var pickedCorner = sandbox.thejawnCompanionPeekCorner(2, 4, pc / 40);
	check(pickedCorner !== 2, 'the next peek avoids the corner just used');
	check(pickedCorner >= 0 && pickedCorner < 4, 'the next peek is one of the four corners');
}
check(sandbox.thejawnCompanionPeekCorner(0, 4, 0) === 1, 'the first allowed corner is picked at roll zero');
check(sandbox.thejawnCompanionPeekCorner(0, 1, 0.5) === 0, 'a single-corner glass still returns a corner');
/* hidden and peeking spots at each edge, above the taskbar */
var hideTL = sandbox.thejawnCompanionCornerSpot(0, 72, 86, 800, 600, 0, 40, 0, 0);
check(hideTL.left === -72 && hideTL.top === -86, 'top-left hide is fully past both edges: ' + JSON.stringify(hideTL));
var hideBR = sandbox.thejawnCompanionCornerSpot(3, 72, 86, 800, 600, 0, 40, 0, 0);
check(hideBR.left === 800 && hideBR.top === 600, 'bottom-right hide is fully past both edges, below the bar: ' + JSON.stringify(hideBR));
var hideTP = sandbox.thejawnCompanionCornerSpot(1, 72, 86, 800, 600, 40, 0, 0, 0);
check(hideTP.left === 800 && hideTP.top === -86, 'a top-bar hide is still fully above the screen: ' + JSON.stringify(hideTP));
var peekTL = sandbox.thejawnCompanionCornerSpot(0, 72, 86, 800, 600, 20, 40, 16, 20);
check(peekTL.left === -56 && peekTL.top === -46, 'top-left peek leaves a corner under the ceiling: ' + JSON.stringify(peekTL));
var peekBR = sandbox.thejawnCompanionCornerSpot(3, 72, 86, 800, 600, 0, 40, 16, 20);
check(peekBR.left === 784 && peekBR.top === 540, 'bottom-right peek leaves a corner above the bar: ' + JSON.stringify(peekBR));
check(sandbox.thejawnCompanionCornerSpot(7, 72, 86, 800, 600, 0, 0, 0, 0).left === 800,
	'corners wrap instead of going off the list');
check(sandbox.thejawnCompanionDragReaction(0.1, 0) === 'happy', 'a slow drag is happy');
check(sandbox.thejawnCompanionDragReaction(0.3, 0) === 'dizzy', 'a medium drag is dizzy');
check(sandbox.thejawnCompanionDragReaction(0.9, 0) === 'puke', 'a fast drag is sick');
check(sandbox.thejawnCompanionDragReaction(0.1, 10000) === 'rage', 'a ten-second drag is raging');
/* once the pointer has been still, he looks back at the person */
check(sandbox.thejawnCompanionGazeIdle(10000, 7000, 2500) === true, 'a still pointer makes him look back');
check(sandbox.thejawnCompanionGazeIdle(10000, 9000, 2500) === false, 'a recent pointer keeps his eyes on it');
check(sandbox.thejawnCompanionGazeIdle(0, 0, 2500) === false, 'no samples yet does not settle the gaze');

/* a fling toggles: close the visible Guide, or open when none is up */
var toggledClosed = 0, toggledOpen = 0;
var visiblePanel = {
	length: 1,
	is: function (sel) { return sel === ':visible'; },
	attr: function () { return 'assistant'; },
	find: function () {
		return { first: function () {
			return { length: 1, trigger: function (ev) { if (ev === 'click') { toggledClosed++; } } };
		} };
	}
};
sandbox.jawnos_assistant_last = visiblePanel;
sandbox.$ = function (sel) {
	if (sel === '.assistant_view') {
		return { filter: function () { return { first: function () { return visiblePanel; } }; }, length: 1 };
	}
	return { on: function () { return this; }, attr: function () { return ''; }, length: 0 };
};
sandbox.thejawnCompanionToggle();
check(toggledClosed === 1 && toggledOpen === 0, 'a fling closes the visible Guide');
sandbox.jawnos_assistant_last = null;
sandbox.$ = function (sel) {
	if (sel === '.assistant_view') {
		return { filter: function () { return { first: function () { return { length: 0 }; } }; }, length: 0 };
	}
	return { on: function () { return this; }, attr: function () { return ''; }, length: 0 };
};
sandbox.assistantOpen = function () { toggledOpen++; return { length: 1 }; };
sandbox.thejawnCompanionToggle();
check(toggledClosed === 1 && toggledOpen === 1, 'a fling with no Guide opens it');

/* the layout observer ignores clock/sync/Music churn but a moving window reports */
function quietMatch(el, sel) {
	var parts = String(sel || '').split(',');
	for (var i = 0; i < parts.length; i++) {
		var token = parts[i].trim();
		if (!token) { continue; }
		if (token.charAt(0) === '#' && el.id === token.slice(1)) { return token; }
		if (token.charAt(0) === '.' && (' ' + (el.className || '') + ' ').indexOf(' ' + token.slice(1) + ' ') >= 0) { return token; }
	}
	return null;
}
function quietNode(id, className) {
	return {
		nodeType: 1, id: id || '', className: className || '',
		closest: function (sel) { return quietMatch(this, sel); }
	};
}
var quietEl = quietNode('taskbar_clock');
var movingEl = quietNode('', 'wind');
var companionEl = quietNode('thejawn_companion');
var musicClocks = [
	quietNode('video_time_display'), quietNode('elapsed_progress'), quietNode('total_progress'),
	quietNode('cursor'), quietNode('progress_bar'), quietNode('video_position'), quietNode('', 'music_seek')
];
check(sandbox.thejawnVoiceLayoutQuiet(quietEl) === true, 'the clock and sync dot are quiet');
check(sandbox.thejawnVoiceLayoutQuiet(movingEl) === false, 'a moving window is not quiet');
check(sandbox.thejawnVoiceLayoutQuiet(companionEl) === false, 'a companion status change is not quiet');
for (var mq = 0; mq < musicClocks.length; mq++) {
	check(sandbox.thejawnVoiceLayoutQuiet(musicClocks[mq]) === true, 'the Music readout is quiet');
	check(sandbox.thejawnVoiceLayoutRelevant([ { target: musicClocks[mq] } ]) === false, 'a Music readout does not broadcast');
}
check(sandbox.thejawnVoiceLayoutQuiet({ nodeType: 3, parentElement: quietNode('elapsed_progress') }) === true,
	'a text node in a Music readout is quiet');
check(sandbox.thejawnVoiceLayoutRelevant([ { target: quietEl } ]) === false, 'a quiet record does not broadcast');
check(sandbox.thejawnVoiceLayoutRelevant([ { target: quietEl }, { target: movingEl } ]) === true, 'one real move broadcasts');
check(sandbox.thejawnVoiceLayoutRelevant([ { target: musicClocks[0] }, { target: companionEl } ]) === true,
	'a Music readout beside a companion change still broadcasts');
check(sandbox.thejawnVoiceLayoutRelevant([]) === false, 'no records do nothing');

/* movement log: a changed layout names its fields and a log line is kept */
check(sandbox.thejawnVoiceLayoutChangedFields(null, { a: 1 })[0] === 'initial',
	'the first layout report is flagged initial');
check(JSON.stringify(sandbox.thejawnVoiceLayoutChangedFields({ a: 1, b: [1] }, { b: [2], a: 1 })) === '["b"]',
	'layout log names only the fields that changed');
sandbox.thejawnCompanionLog('hello');
check(sandbox.thejawnCompanionLogLines.length === 1
	&& sandbox.thejawnCompanionLogLines[0] === '[thejawn] hello',
	'a move log line is prefixed and kept on the window ring');

/* obstacle roots: windows, the start menu and his face are skipped before the
   selector query, so the Claims board's window is never scanned node by node */
function fakeEl(id, cls, kids) {
	var e = { id: id || '', className: cls || '', children: kids || [] };
	e.matches = function (sel) {
		return sel.split(',').some(function (part) {
			part = part.replace(/^\s+|\s+$/g, '');
			if (part.charAt(0) === '#') { return e.id === part.slice(1); }
			if (part.charAt(0) === '.') { return (' ' + e.className + ' ').indexOf(' ' + part.slice(1) + ' ') >= 0; }
			return false;
		});
	};
	e.querySelector = function (sel) {
		if (e.matches(sel)) { return e; }
		for (var i = 0; i < e.children.length; i++) {
			if (e.children[i].querySelector && e.children[i].querySelector(sel)) { return e.children[i]; }
		}
		return null;
	};
	return e;
}
var taskbarBtn = fakeEl('', 'taskbar_widget');
var taskbar = fakeEl('taskbar', '', [taskbarBtn]);
var inWindow = fakeEl('', 'claim_button');
var wind = fakeEl('', 'wind', [inWindow]);
var browser = fakeEl('browser', '', [wind]);
var everything = fakeEl('everything', '', [taskbar, browser]);
var startBtn = fakeEl('', 'start_menu_item');
var startMenu = fakeEl('start_menu', '', [startBtn]);
var companionEl = fakeEl('thejawn_companion', '', [fakeEl('', 'thejawn_bubble')]);
sandbox.document.body = { children: [everything, startMenu, companionEl] };
var obstacleRoots = sandbox.thejawnCompanionObstacleRoots();
check(obstacleRoots.indexOf(taskbar) >= 0, 'the taskbar is an obstacle root');
check(obstacleRoots.indexOf(taskbarBtn) < 0, 'a control is reached through its root, not repeated as a root');
check(obstacleRoots.indexOf(wind) < 0, 'a window is never an obstacle root');
check(obstacleRoots.indexOf(inWindow) < 0, 'a control inside a window is not read as a desktop obstacle');
check(obstacleRoots.indexOf(startMenu) < 0, 'the start menu sheet is skipped as a whole');
check(obstacleRoots.indexOf(companionEl) < 0, 'his own face is skipped');

if (bad.length) {
	console.log(bad.join('\n'));
	process.exit(1);
}
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	my ($cf, $compfile) = tempfile(SUFFIX => '.js', UNLINK => 1); print $cf read_file("$root/public/js/manager/companion_placement_core.js"), $companion; close $cf;
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$compfile" 2>&1`;
	is($? >> 8, 0, 'the pure helpers clamp, default and judge drags correctly')
		or diag($out);
	my $syn_out = `$node --check "$companion_js_path" 2>&1`;
	is($? >> 8, 0, 'node --check parses the companion script') or diag($syn_out);
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($companion, qr/function thejawnCompanionClampPos\s*\(/, 'the module declares the clamp helper');
}

# ------------------------------------------------------------ the shell page
like($manager_ep, qr/id="thejawn_companion"/, 'the manager shell ships the companion element');
my $layout_ep = read_file("$root/templates/layouts/manager.html.ep");
like($layout_ep, qr/interactive-widget=resizes-content/,
	'the shell viewport resizes for the soft keyboard, so the visual viewport the companion keeps clear of actually shrinks');
like($manager_ep, qr/include \$companion_part/, 'the companion wears the chosen character rig');
like($manager_ep, qr/guide_character_partial/, 'the shell resolves the chosen character');
like($manager_ep, qr/setting\s*=>\s*'thejawn_companion'/, 'the shell reads the companion setting');
like($manager_ep, qr/setting\s*=>\s*'thejawn_companion'\s*\}\)/, 'the shell reads the switch for this machine');
like($manager_ep, qr/setting\s*=>\s*'thejawn_companion_size'\s*\}\)/, 'the shell reads the size for this machine');
like($companion, qr/n\.closest\('#start_menu'\)/, 'the start menu is one window: its own rows are not separate obstacles below it');
like($manager_ep, qr/app\s*=>\s*'health'/, 'the companion setting lives under the health app');
like($manager_ep, qr/data-on=/, 'the shell carries the on/off state for the script');
like($manager_ep, qr/data-compact=/, 'the shell marks a phone for the smaller size map');
like($manager_ep, qr/small => \[44, 53\], medium => \[56, 67\]/, 'the shell compact map matches the phone size map');
unlike($manager_ep, qr/hint="[^"]*Drag Jawn/, 'the companion carries no hover hint');
	like($manager_ep, qr/role="button"/, 'the companion is a button to assistive tech');
	like($manager_ep, qr/thejawn_bubble_chat/, 'the shell ships the in-place chat');
	like($manager_ep, qr/thejawn_bubble_send/, 'the bubble markup carries the Ask button');
	like($manager_ep, qr/thejawn_bubble_you/, 'the chat keeps the person line');
	like($manager_ep, qr/thejawn_bubble_reply/, 'and the reply line');
	like($manager_ep, qr/<textarea[^>]*class="thejawn_bubble_input"/, 'the bubble composer is a textarea that can grow');
	like($manager_ep, qr/class="thejawn_bubble_input"[^>]*rows="1"/, 'the composer starts one line tall');
	unlike($manager_ep, qr/<input[^>]*class="thejawn_bubble_input"/, 'the composer is no longer a single-line input');
like($manager_ep, qr/the_jawn_mood_name/, 'the shell seeds his mood from the house mood');

# ---------------------------------------------------------------- the bundle
my @bundle_mentions = $core =~ m{/js/manager/thejawn_companion\.js}g;
is(scalar(@bundle_mentions), 1, 'the companion is in the bundle list once');
my ($bundle_block) = $core =~ /our \@manager_bundle_files = qw\((.*?)\)\s*;/s;
like($bundle_block // '', qr{/js/manager/thejawn_companion\.js}, 'the companion loads with the core bundle');
like($bundle_block // '', qr{/js/manager/persona_face\.js\s+(?:/js/manager/companion_placement_core\.js\s+)?/js/manager/thejawn_companion\.js},
	'the face module loads before the companion');
like($bundle_block // '', qr{/js/manager/companion_placement_core\.js\s+/js/manager/thejawn_companion\.js},
	'the shared placement core loads before the companion');
unlike($core, qr/\]\s*,\s*\n\s*\w+\s*=>\s*\[qw\([^)]*thejawn_companion/m,
	'the companion is not deferred to a lazy app chunk');

# ------------------------------------------------------------- Health's pill
like($health_ep, qr/id="health_thejawn_companion"/, 'the Guide pill carries the switch');
like($health_ep, qr/Show Jawn on the desktop/, 'the switch is labelled for the person');
like($health_ep, qr/value="gigantic"/, 'the size select offers Gigantic');
like($health_ep, qr/value="humungous"/, 'the size select offers Humungous');
like($controller, qr/'gigantic'/, 'the size reader accepts gigantic');
like($controller, qr/'humungous'/, 'the size reader accepts humungous');
like($health_ep, qr/thejawn_companion/, 'the switch reads its stash value');
like($controller, qr/^sub _health_thejawn_companion_on\b/m, 'the controller reads the switch');
like($controller, qr/setting\s*=>\s*'thejawn_companion'\s*\}\)/, 'the switch is read for this machine');
like($controller, qr/setting\s*=>\s*'thejawn_companion',\s*device\s*=>\s*'all'/,
	'a legacy house-wide switch row is still read');
unlike($controller, qr/\$op eq 'thejawn_companion'[^}]*device\s*=>\s*'all'/s,
	'the switch writes this machine');
like($controller, qr/setting\s*=>\s*'thejawn_companion_size'\s*\}\)/, 'the size is read for this machine');
like($controller, qr/setting\s*=>\s*'thejawn_companion_size',\s*device\s*=>\s*'all'/,
	'a legacy house-wide size row is still read');
unlike($controller, qr/\$op eq 'thejawn_companion_size'[^}]*device\s*=>\s*'all'/s,
	'the size writes this machine');
like($intel_controller, qr/thejawn_companion\s*=>\s*_health_thejawn_companion_on\(\)/,
	'the page hands the switch state to the template');
like($intel_controller, qr/\$op eq 'thejawn_companion'/, 'the Guide write route handles the switch');
like($health_js, qr/#health_thejawn_companion/, 'the switch is wired in guide.js');
like($health_js, qr/op:\s*'thejawn_companion'/, 'the switch posts its op');
like($health_js, qr/thejawnCompanionSet\(on\)/, 'the switch moves him in this tab at once');
like($help, qr/'Show Jawn on the desktop'/, 'the Health help topic claims the switch');
like($help, qr/Drag him anywhere on the screen, right to either edge/s, 'the topic explains the full drag range and the click');
like($help, qr/Tickle him by moving the pointer quickly over him/, 'the topic explains the tickle trigger');
like($help, qr/he grows perturbed, then annoyed, then raging/, 'and the tickle mood ladder');
like($help, qr/eventually slips off the edge of the screen/, 'and the hide at the top of it');
like($help, qr/hovering over him or his speech bubble only holds his attention/, 'a still hover is attention, not annoyance');
like($help, qr/Drag him slowly and he is pleased/, 'the topic explains the drag reactions');

# ------------------------------------- audit fix: a second voice example ------
require "$root/lib/JawnOS/Domain/TheJawn.pm";
require "$root/lib/JawnOS/Domain/TheJawnMood.pm";
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return undef; };
	my $persona = {
		name => 'Jawn',
		examples => [
			{ yes => 'FIRSTVOICE stays.', no => 'first avoided.' },
			{ yes => 'SECONDVOICE lands.', no => 'second avoided.' },
			{ yes => 'THIRDVOICE never ships.', no => 'third avoided.' },
		],
	};
	my $block = subs::the_jawn_block('guide', { persona => $persona, relation => 'principal' });
	like($block, qr/FIRSTVOICE stays/, 'the first example pair reaches the block');
	like($block, qr/SECONDVOICE lands/, 'the second example pair now reaches the block too');
	unlike($block, qr/THIRDVOICE/, 'a third pair stays out of the block (the two-pair bound)');
	cmp_ok(length($block), '<=', 1400, 'two pairs still fit the cap');

	# Long pairs truncate from the end: the second goes, the first stays.
	# The first pair is short enough to fit beside the default charter; the
	# second is long enough on its own to push the core over the cap.
	my $long = {
		name => 'Jawn',
		examples => [
			{ yes => ('a' x 60), no => ('b' x 60) },
			{ yes => ('c' x 300), no => ('d' x 300) },
		],
	};
	my $trimmed = subs::the_jawn_block('guide', { persona => $long, relation => 'principal' });
	cmp_ok(length($trimmed), '<=', 1400, 'long pairs still cap at 1400');
	like($trimmed, qr/In this voice: "a+/, 'the first pair survives truncation');
	unlike($trimmed, qr/In this voice: "c+/, 'the second pair is the one truncated away');
}

# The widget's startup size and the page's stuck-overlay heal (2026-12-22):
# the layout file watch is the path that fires, so it applies the size the
# page reports; a missed overlay-off injection must not hide the page face
# for good once the surface is webui.
like($companion_widget, qr/GLib\.idle_add\(self\._apply_size, str\(layout\.get\("size"\)\)\)/,
	'the layout file watch applies the reported size, not only the menu refresh');
like($companion, qr/function thejawnVoiceSurfaceResync\s*\(/, 'a focus return can resync a stuck native overlay');
like($companion, qr/surface resync webui; clearing stuck native overlay/, 'the resync logs the webui heal');
like($companion, qr/String\(w\.surface \|\| ''\) !== 'webui'\).*return;/s, 'the resync leaves a desktop or adaptive overlay alone');

done_testing();
