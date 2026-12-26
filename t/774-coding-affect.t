# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep public/js/manager/health.js perl/help/topics_apps.pl
# covers:    The coding agent as a fourth affect input. The pure read only
#            counts follow-up turns (never the task text) and only writes a
#            feeling when the person's words carry a tone; the outcome moves the
#            magnitude, never invents a tone. One source=coding feeling per
#            conversation per day, off by default, with its signals on the data.
#            The write seam accepts the coding source and merges the signals.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use Test::More;
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/Feel.pm";

# ---------------------------------------------------------------- the pure read

my $task = 'fix the broken login build';

my $task_only = subs::_coding_feel_derive([ { role => 'user', content => $task } ], { failed => 1, hour => 14 });
is_deeply($task_only, {}, 'a first task is not a reading, even when it says broken');

my $neutral = subs::_coding_feel_derive([
	{ role => 'user', content => $task },
	{ role => 'assistant', content => 'I changed the renderer.' },
	{ role => 'user', content => 'also add a test for the empty case' },
], { ok => 1, hour => 14 });
is_deeply($neutral, {}, 'a neutral follow-up is not a feeling');

my $angry = subs::_coding_feel_derive([
	{ role => 'user', content => $task },
	{ role => 'assistant', content => 'I changed the renderer.' },
	{ role => 'user', content => 'still not working, ugh' },
], { failed => 1, hour => 14 });
is($angry->{'feeling'}, 'frustrated', 'a frustrated follow-up reads as frustrated');
cmp_ok($angry->{'polarity'}, '<', 50, 'the frustration lands below neutral');
cmp_ok($angry->{'intensity'}, '>', 45, 'the frustration is more than the base intensity');
is($angry->{'followups'}, 1, 'one follow-up is counted');
	is($angry->{'frustration'}, 3, 'each frustration phrase is counted');
is($angry->{'failed'}, 1, 'the failed outcome is carried');

my $praise = subs::_coding_feel_derive([
	{ role => 'user', content => $task },
	{ role => 'user', content => 'thanks, perfect' },
], { ok => 1, hour => 14 });
is($praise->{'feeling'}, 'relieved', 'praise reads as relieved');
cmp_ok($praise->{'polarity'}, '>', 50, 'the praise lands above neutral');
	is($praise->{'praise'}, 2, 'each praise phrase is counted');

# The outcome deepens a bad read but cannot create one.
my $angry_ok = subs::_coding_feel_derive([
	{ role => 'user', content => $task },
	{ role => 'user', content => 'still not working, ugh' },
], { ok => 1, hour => 14 });
cmp_ok($angry->{'polarity'}, '<', $angry_ok->{'polarity'}, 'a failed run deepens a negative read');

# A late hour lowers the intensity, never the valence.
my $late = subs::_coding_feel_derive([
	{ role => 'user', content => $task },
	{ role => 'user', content => 'still not working, ugh' },
], { failed => 1, hour => 23 });
cmp_ok($late->{'intensity'}, '<', $angry->{'intensity'}, 'a late hour quiets the intensity');
is($late->{'polarity'}, $angry->{'polarity'}, 'a late hour leaves the valence alone');

# ------------------------------------------------- behaviour-only friction

my $sig = subs::_coding_friction_signature('Fix the broken login build');
is($sig, 'fix broken login build', 'a task signature drops filler and punctuation');
is(subs::_coding_friction_signature('fix the broken login build'), $sig, 'the same task signs the same');

my $f_now = 1_700_000_000_000;
my $single = subs::_coding_friction_derive([], { now => $f_now, sig => $sig, failed => 1 });
is($single->{'count'}, 1, 'one failed run is one signal');
is($single->{'friction'}, 0, 'one signal is not enough');

my $prior_failed = [ { at => $f_now - 600_000, kind => 'failed', sig => $sig } ];
my $pair = subs::_coding_friction_derive($prior_failed, { now => $f_now, sig => $sig, failed => 1 });
is($pair->{'count'}, 2, 'two failed runs in the hour are two signals');
is($pair->{'friction'}, 1, 'two signals pass the threshold');
is($pair->{'failed'}, 2, 'both failures are counted');

my $retry = subs::_coding_friction_derive($prior_failed, { now => $f_now, sig => $sig, ok => 1 });
is($retry->{'retries'}, 1, 'the same task after a failure is a retry');
is($retry->{'friction'}, 1, 'a failure and a retry pass the threshold');

my $benign = subs::_coding_friction_derive(
	[ { at => $f_now - 600_000, kind => 'done', sig => $sig } ],
	{ now => $f_now, sig => $sig, ok => 1 }
);
is($benign->{'retries'}, 0, 'the same task after a success is not a retry');
is($benign->{'friction'}, 0, 'a repeated successful task is not friction');

my $stale = subs::_coding_friction_derive(
	[ { at => $f_now - 3_700_000, kind => 'failed', sig => $sig } ],
	{ now => $f_now, sig => $sig, failed => 1 }
);
is($stale->{'count'}, 1, 'a signal older than the hour is ignored');

# ------------------------------------------------- the model tone read

{
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { return 'ignored' };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::json_from_model = sub { return { tone => 'frustrated', polarity => 35, intensity => 60, confidence => 70 } };
	my $tone = subs::_coding_model_tone([
		{ role => 'user', content => 'fix it' },
		{ role => 'assistant', content => 'ok' },
		{ role => 'user', content => 'still broken' },
	]);
	is($tone->{'tone'}, 'frustrated', 'the model tone is read');
	is($tone->{'confidence'}, 70, 'the confidence is read');
	is($tone->{'polarity'}, 35, 'the model polarity is read');
	is_deeply(subs::_coding_model_tone([ { role => 'user', content => 'only a task' } ]), {},
		'a task alone is not sent to the model');
}

{
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { return 'ignored' };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::json_from_model = sub { return { tone => 'relieved', polarity => 150, intensity => -5, confidence => 50 } };
	my $clamped = subs::_coding_model_tone([ { role => 'user', content => 'a' }, { role => 'user', content => 'thanks' } ]);
	is($clamped->{'polarity'}, 100, 'the model polarity is clamped high');
	is($clamped->{'intensity'}, 0, 'the model intensity is clamped low');
	is($clamped->{'confidence'}, 50, 'the confidence is kept');
}

{
	no warnings 'redefine';
	local *subs::evaluation_model_call_role = sub { return 'ignored' };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::json_from_model = sub { return { tone => 'huh' } };
	is_deeply(subs::_coding_model_tone([ { role => 'user', content => 'a' }, { role => 'user', content => 'b' } ]), {},
		'an unknown tone is no reading');
}

# ---------------------------------------------------------------- the switch + write

my %SETTINGS;
sub setting_key { return join('|', $_[0] // '', $_[1] // ''); }

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return $SETTINGS{ setting_key($a->{'app'}, $a->{'setting'}) };
	};
	local *subs::setting_setter = sub {
		my ($a) = @_;
		$SETTINGS{ setting_key($a->{'app'}, $a->{'setting'}) } = $a->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { 1_700_000_000_000 };
	local *subs::day_key = sub { '2026-12-10' };
	local *subs::health_subject = sub { 'jon' };
	local *subs::controller_builder = sub { undef };

	is(subs::health_coding_feel_on(), 0, 'the coding source is off by default');

	# Off: nothing is read or written.
	my $off = subs::health_coding_feel({
		conversation => 'ide_1',
		messages => [ { role => 'user', content => $task }, { role => 'user', content => 'still not working, ugh' } ],
		failed => 1,
	});
	is($off->{'skipped'}, 'off', 'an off source is skipped');
	is($SETTINGS{ setting_key('health', 'coding_feel_day') }, undef, 'and spends no day');

	$SETTINGS{ setting_key('health', 'coding_feel') } = 'on';
	is(subs::health_coding_feel_on(), 1, 'the switch turns the source on');

	# On but neutral: no write, and the day is not spent.
	my $neutral_write = subs::health_coding_feel({
		conversation => 'ide_1',
		messages => [ { role => 'user', content => $task }, { role => 'user', content => 'also add a test' } ],
		ok => 1,
	});
	is($neutral_write->{'skipped'}, 'neutral', 'a neutral follow-up writes nothing');
	is($SETTINGS{ setting_key('health', 'coding_feel_day') }, undef, 'a neutral run spends no day');

	# On and frustrated: one write, then the day is spent.
	my $captured;
	local *subs::health_feel_write = sub {
		my ($c, $p) = @_;
		$captured = $p;
		return { ok => 1, appointment => { uuid => 'appt1', source => 'coding' } };
	};
	my $wrote = subs::health_coding_feel({
		conversation => 'ide_1',
		messages => [ { role => 'user', content => $task }, { role => 'user', content => 'still not working, ugh' } ],
		failed => 1,
	});
	ok($wrote->{'ok'}, 'a frustrated follow-up writes a feeling');
	is($wrote->{'feeling'}, 'frustrated', 'the written feeling is the read one');
	is(ref $captured, 'HASH', 'the write reaches the feeling writer');
	is($captured->{'source'}, 'coding', 'the write is a coding source');
	is($captured->{'person'}, 'jon', 'the write is attributed to the person');
	is($captured->{'signals'}{'followups'}, 1, 'the signals carry the follow-up count');
	is($captured->{'signals'}{'outcome'}, 'failed', 'the signals carry the outcome');
	ok(length($SETTINGS{ setting_key('health', 'coding_feel_day') }), 'the day is marked');

	my $again = subs::health_coding_feel({
		conversation => 'ide_1',
		messages => [ { role => 'user', content => $task }, { role => 'user', content => 'still not working, ugh' } ],
		failed => 1,
	});
	is($again->{'skipped'}, 'read', 'a second run the same day is not read again');

	# Behaviour-only: a failure, then a retry within the hour, is a mild reading
	# even with no emotional words.
	$captured = undef;
	$SETTINGS{ setting_key('health', 'coding_friction') } = JSON::PP::encode_json({
		ide_3 => [ { at => $f_now - 600_000, kind => 'failed', sig => subs::_coding_friction_signature($task) } ],
	});
	my $behav = subs::health_coding_feel({
		conversation => 'ide_3',
		task => $task,
		messages => [ { role => 'user', content => $task } ],
		ok => 1,
		now => $f_now,
	});
	ok($behav->{'ok'}, 'a rough hour writes a behaviour reading');
	is($behav->{'basis'}, 'behaviour', 'the reading is marked behaviour');
	is($behav->{'feeling'}, 'stuck', 'the behaviour reading is a mild stuck');
	is($captured->{'polarity'}, 42, 'the behaviour reading is mild');
	is($captured->{'signals'}{'basis'}, 'behaviour', 'the signals carry the basis');
	is($captured->{'signals'}{'retries'}, 1, 'the retry is counted');
	is($captured->{'signals'}{'failed'}, 1, 'the past failure is counted');
	my $hist = eval { JSON::PP::decode_json($SETTINGS{ setting_key('health', 'coding_friction') }) } || {};
	is(scalar @{ $hist->{'ide_3'} || [] }, 2, 'the run history grew to two');

	# Explicit words win over behaviour when both are present.
	$captured = undef;
	$SETTINGS{ setting_key('health', 'coding_friction') } = JSON::PP::encode_json({
		ide_4 => [ { at => $f_now - 600_000, kind => 'failed', sig => subs::_coding_friction_signature($task) } ],
	});
	my $words_win = subs::health_coding_feel({
		conversation => 'ide_4',
		task => $task,
		messages => [ { role => 'user', content => $task }, { role => 'user', content => 'still not working, ugh' } ],
		failed => 1,
		now => $f_now,
	});
	is($words_win->{'basis'}, 'words', 'explicit words win over behaviour');
	is($captured->{'signals'}{'basis'}, 'words', 'the signals say words');

	# A neutral transcript with a follow-up is read by the model; the confidence
	# rides the row so a weak read can be judged later.
	$captured = undef;
	my $model_called = 0;
	local *subs::_coding_model_tone = sub { $model_called++; return { tone => 'frustrated', polarity => 30, intensity => 70, confidence => 80 } };
	my $model_read = subs::health_coding_feel({
		conversation => 'ide_5',
		task => $task,
		messages => [ { role => 'user', content => $task }, { role => 'assistant', content => 'I changed it.' }, { role => 'user', content => 'it is a bit off' } ],
		ok => 1,
		model_read => 1,
		now => $f_now,
	});
	ok($model_read->{'ok'}, 'a neutral transcript is read by the model');
	is($model_read->{'basis'}, 'model', 'the reading is marked model');
	is($captured->{'signals'}{'basis'}, 'model', 'the signals say model');
	is($captured->{'signals'}{'confidence'}, 80, 'the confidence is kept');
	is($captured->{'polarity'}, 30, 'the model polarity is used');
	is($model_called, 1, 'the model was asked once');

	# The model read can be turned off; the session then stays neutral.
	$SETTINGS{ setting_key('health', 'coding_model_tone') } = 'off';
	local *subs::_coding_model_tone = sub { die "the model must not be called\n" };
	my $model_off = subs::health_coding_feel({
		conversation => 'ide_6',
		task => $task,
		messages => [ { role => 'user', content => $task }, { role => 'assistant', content => 'I changed it.' }, { role => 'user', content => 'it is a bit off' } ],
		ok => 1,
		model_read => 1,
		now => $f_now,
	});
	is($model_off->{'skipped'}, 'neutral', 'a model-off session is neutral');
	$SETTINGS{ setting_key('health', 'coding_model_tone') } = 'on';

	# Another conversation still has its own day.
	my $other = subs::health_coding_feel({
		conversation => 'ide_2',
		messages => [ { role => 'user', content => $task }, { role => 'user', content => 'thanks, perfect' } ],
		ok => 1,
	});
	ok($other->{'ok'}, 'a second conversation is read on the same day');
	is($other->{'feeling'}, 'relieved', 'the second conversation reads its own tone');

	# The model confidence floor is a house-wide setting, 50 by default.
	is(subs::health_coding_model_confidence(), 50, 'the confidence floor defaults to 50');
	$SETTINGS{ setting_key('health', 'coding_model_confidence') } = '90';
	is(subs::health_coding_model_confidence(), 90, 'a saved floor is read');
	local *subs::_coding_model_tone = sub { return { tone => 'frustrated', polarity => 30, intensity => 70, confidence => 80 } };
	my $below = subs::health_coding_feel({
		conversation => 'ide_conf_below',
		task => $task,
		messages => [ { role => 'user', content => $task }, { role => 'assistant', content => 'I changed it.' }, { role => 'user', content => 'it is a bit off' } ],
		ok => 1,
		model_read => 1,
		now => $f_now,
	});
	is($below->{'skipped'}, 'neutral', 'a model read below the raised floor is not a reading');
	$SETTINGS{ setting_key('health', 'coding_model_confidence') } = '70';
	my $at_floor = subs::health_coding_feel({
		conversation => 'ide_conf_at',
		task => $task,
		messages => [ { role => 'user', content => $task }, { role => 'assistant', content => 'I changed it.' }, { role => 'user', content => 'it is a bit off' } ],
		ok => 1,
		model_read => 1,
		now => $f_now,
	});
	ok($at_floor->{'ok'}, 'a model read at or above the floor writes');
	is($at_floor->{'basis'}, 'model', 'and is marked model');
	$SETTINGS{ setting_key('health', 'coding_model_confidence') } = '999';
	is(subs::health_coding_model_confidence(), 100, 'the floor is clamped to 100');
	$SETTINGS{ setting_key('health', 'coding_model_confidence') } = '-5';
	is(subs::health_coding_model_confidence(), 0, 'the floor is clamped to 0');
	delete $SETTINGS{ setting_key('health', 'coding_model_confidence') };
}

# ------------------------------------------------- the write seam: source + signals

{
	no warnings 'redefine';
	my $captured;
	local *subs::setting_grabber = sub { return undef };
	local *subs::setting_setter = sub { return 1 };
	local *subs::rightNow = sub { 1_700_000_000_000 };
	local *subs::random_string_creator = sub { 'r1' };
	local *subs::health_subject = sub { 'jon' };
	local *Manager::appointment_writer = sub {
		my ($c, $row) = @_;
		$captured = $row;
		return { uuid => 'appt_coding' };
	};
	my $r = subs::health_feel_write(undef, {
		feeling => 'frustrated',
		intensity => 61,
		polarity => 38,
		source => 'coding',
		signals => { followups => 2, frustration => 1, outcome => 'failed', hour => 14 },
	});
	ok($r->{'ok'}, 'the writer accepts a coding feeling');
	is($captured->{'source'}, 'coding', 'the appointment keeps the coding source');
	my $data = JSON::PP::decode_json($captured->{'data'});
	is($data->{'source'}, 'coding', 'the data keeps the coding source');
	is($data->{'signals'}{'followups'}, 2, 'the data carries the signals');
	is($data->{'signals'}{'outcome'}, 'failed', 'and the outcome');
	unlike($captured->{'notes'}, qr/still not working/, 'the raw follow-up text is not stored');
}

# ---------------------------------------------------------------- loader

unless (defined &subs::provides) { require JawnOS::Domain::Loader }
for my $sub (qw(health_coding_feel health_coding_feel_on health_coding_model_on health_coding_model_confidence _coding_feel_derive _coding_feel_day_taken _coding_feel_day_mark _coding_friction_signature _coding_friction_derive _coding_friction_record _coding_model_tone)) {
	ok(subs::provides($sub), "$sub is registered in the domain loader");
}

# ---------------------------------------------------------------- the wiring

use File::Slurp qw(read_file);
my $coding_src = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding_src, qr/health_coding_feel\(\{/, 'the run reads a feeling when it ends');
like($coding_src, qr/cancelled => \(/, 'the run reports whether it was stopped');
like($coding_src, qr/model_read => 1/, 'the run asks for the model tone read');
like($coding_src, qr/task => \$task/, 'the run reports the task for the retry check');

my $controller_src = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
like($controller_src, qr/\$op eq 'coding_feel'/, 'the controller saves the source switch');
like($controller_src, qr/feel_coding =>/, 'the controller builds the coding chart lane');
like($controller_src, qr/sub _health_feel_coding/, 'the controller reads source=coding rows');
like($controller_src, qr/sub _health_coding_model_confidence/, 'the controller has the confidence floor reader');
like($controller_src, qr/\$op eq 'coding_confidence'/, 'and saves the confidence floor');
like($controller_src, qr/coding_confidence =>/, 'and passes it to the page');

my $template_src = read_file("$root/templates/apps/health.html.ep");
like($template_src, qr/id="health_coding_feel"/, 'the Mood panel draws the switch');
like($template_src, qr/id="health_feel_coding"/, 'the page emits the coding series');
like($template_src, qr/health_mood_coding_line/, 'the chart styles the coding line');
like($template_src, qr/id="health_coding_confidence"/, 'the Mood panel draws the confidence slider');

my $js_src = read_file("$root/public/js/manager/health.js");
like($js_src, qr/function healthLoadFeelCoding/, 'the page loads the coding series');
like($js_src, qr/health_mood_coding_line/, 'the chart draws the coding line');
like($js_src, qr/#health_coding_feel/, 'the switch posts its value');
like($js_src, qr/#health_coding_confidence/, 'the script posts the confidence slider');
like($js_src, qr/op: 'coding_confidence'/, 'as the coding_confidence op');

my $help_src = read_file("$root/perl/help/topics_apps.pl");
like($help_src, qr/The coding agent starts unticked/, 'the help topic explains the switch');
like($help_src, qr/Model tone confidence floor/, 'the help topic names the confidence floor');

done_testing();
