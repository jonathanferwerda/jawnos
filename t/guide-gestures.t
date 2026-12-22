# tests-for: lib/JawnOS/Domain/GuideGestures.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Desk.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/layouts/manager.html.ep t/guide-gestures.t
# covers:    Camera-gesture bindings: the nineteen catalog gestures and their
#            defaults, the synced __president/guide_gestures setting, row
#            normalization (unknown ids dropped, text bounded, compiled JSON kept
#            only for guide), the Guide-model compile seam, the bind flow, and
#            the house-wide health/guide_gestures_watch toggle wired through
#            Desk, the layout, the guide controller and the new gesture route.
#            No model, network or picture is used.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json decode_json);
use JawnOSTest;

my $root = root();

require "$root/lib/JawnOS/Domain/Loader.pm";
subs::preload($_) for qw(text_chars guide_gestures_read guide_gestures_write guide_gesture_compile guide_gesture_bind guide_gesture_train_floor guide_gesture_train_calib _guide_gestures_floor _guide_gestures_calib guide_contract_normalize);

my @GESTURES = qw(Thumb_Up Thumb_Down Wave Middle_Finger A_OK Nod Shake Peace Vulcan Fingers_1 Fingers_3 Fingers_4 Fingers_5 Smile Gasp Point_Head Point_Eyes Point_Mouth Face_Hold);
my %DEFAULTS = (
	Thumb_Up      => 'rate_good',
	Thumb_Down    => 'rate_bad',
	Wave          => 'wake',
	Middle_Finger => 'close_all',
	A_OK          => 'none',
	Nod           => 'yes',
	Shake         => 'no',
	Peace         => 'none',
	Vulcan        => 'none',
	Fingers_1     => 'none',
	Fingers_3     => 'none',
	Fingers_4     => 'none',
	Fingers_5     => 'none',
	Smile         => 'none',
	Gasp          => 'none',
	Point_Head    => 'none',
	Point_Eyes    => 'none',
	Point_Mouth   => 'none',
	Face_Hold     => 'none',
);

sub json_or_undef {
	my ($s) = @_;
	return undef unless defined $s && length $s;
	my $p = eval { decode_json($s) };
	return $@ ? undef : $p;
}

# ----------------------------------------------------------- defaults on read
{
	my @calls;
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		push @calls, $a;
		return undef;
	};
	my $rows = &subs::guide_gestures_read();
	is(ref $rows, 'ARRAY', 'read returns an arrayref');
	is(scalar(@{$rows}), 19, 'exactly nineteen catalog rows');
	is_deeply([ map { $_->{'gesture'} } @{$rows} ], \@GESTURES, 'in catalog order');
	for my $row (@{$rows}) {
		is($row->{'action'}, $DEFAULTS{$row->{'gesture'}}, "$row->{'gesture'} has its default action");
		is($row->{'text'}, '', "$row->{'gesture'} starts with no text");
		is($row->{'compiled'}, '', "$row->{'gesture'} starts with no compiled action");
	}
	is($calls[0]{'app'}, '__president', 'read asks __president');
	is($calls[0]{'setting'}, 'guide_gestures', 'and the guide_gestures setting');
	is($calls[0]{'device'}, 'all', 'on the house-wide row');
}

# ------------------------------------------------------ normalization on read
{
	my $stored = encode_json([
		'not a hash',
		{ gesture => 'Unknown_Gesture', action => 'wake' },
		{ gesture => 'Thumb_Up', action => 'guide', text => "  play\n  music   now  ", compiled => '{"action":"play_music"}', floor => '0.62', ext => '1.02', radius => '9' },
		{ gesture => 'Thumb_Up', action => 'wake', text => 'duplicate ignored' },
		{ gesture => 'Wave', action => 'sing' },
		{ gesture => 'Nod', action => 'yes', text => ('x' x 400) },
		{ gesture => 'Shake', action => 'guide', text => 'bad one', compiled => 'not json' },
		{ gesture => 'Thumb_Down', action => 'rate_good', text => 'kept', compiled => '{"action":"say"}' },
	]);
	local *subs::setting_grabber = sub { return $stored };
	my $rows = &subs::guide_gestures_read();
	is(scalar(@{$rows}), 19, 'still nineteen rows after bad input');
	my %row = map { $_->{'gesture'} => $_ } @{$rows};
	is($row{'Thumb_Up'}{'action'}, 'guide', 'the first valid row for a gesture wins');
	is($row{'Thumb_Up'}{'text'}, 'play music now', 'text is trimmed and whitespace-collapsed');
	is($row{'Thumb_Up'}{'compiled'}, '{"action":"play_music"}', 'guide keeps compiled JSON that is an object');
	is($row{'Thumb_Up'}{'floor'}, '0.62', 'a trained floor in range is kept');
	is($row{'Thumb_Up'}{'ext'}, '1.02', 'a trained extension threshold in range is kept');
	is($row{'Thumb_Up'}{'radius'}, '', 'an out-of-range radius is dropped');
	is($row{'Wave'}{'action'}, 'wake', 'an unknown action drops the row and the default fills it');
	is(length($row{'Nod'}{'text'}), 300, 'oversized text is bounded to 300 characters');
	is($row{'Shake'}{'action'}, 'guide', 'a guide row with bad compiled JSON is kept');
	is($row{'Shake'}{'compiled'}, '', 'but its bad compiled JSON is dropped');
	is($row{'Thumb_Down'}{'action'}, 'rate_good', 'a built-in action is kept even with text beside it');
	is($row{'Thumb_Down'}{'compiled'}, '', 'but compiled JSON is dropped for non-guide actions');
	is($row{'Middle_Finger'}{'action'}, 'close_all', 'missing rows get defaults');
}

# -------------------------------------------------------- write round-trip
{
	my %store;
	my @writes;
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return $store{ $a->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($a) = @_;
		push @writes, $a;
		$store{ $a->{'setting'} } = $a->{'value'};
		return 1;
	};
	my $ok = &subs::guide_gestures_write([
		{ gesture => 'Nod', action => 'guide', text => 'nod for yes', compiled => '{"action":"say","text":"yes"}' },
		{ gesture => 'Wave', action => 'bogus', text => 'dropped' },
	]);
	is($ok, 1, 'write succeeds with valid and invalid rows');
	is(scalar(@writes), 1, 'one setting write');
	is($writes[0]{'app'}, '__president', 'writes __president');
	is($writes[0]{'setting'}, 'guide_gestures', 'writes the guide_gestures setting');
	is($writes[0]{'device'}, 'all', 'to the house-wide row');
	my $written = json_or_undef($writes[0]{'value'});
	is(ref $written, 'ARRAY', 'the value is a JSON array');
	is(scalar(@{$written}), 19, 'with all nineteen rows');
	my %by = map { $_->{'gesture'} => $_ } @{$written};
	is($by{'Nod'}{'action'}, 'guide', 'the guide binding is stored');
	is($by{'Nod'}{'compiled'}, '{"action":"say","text":"yes"}', 'with its compiled action');
	is($by{'Wave'}{'action'}, 'wake', 'the bad action fell back to the default');
	is($by{'Wave'}{'text'}, '', 'and its invalid row was dropped');
	my $read_back = &subs::guide_gestures_read();
	is($read_back->[5]{'gesture'}, 'Nod', 'read returns the catalog order');
	is($read_back->[5]{'compiled'}, '{"action":"say","text":"yes"}', 'and the stored compiled action');
	is(&subs::guide_gestures_write('nope'), 0, 'write refuses a non-array');
}

# -------------------------------------------------------- compile: contract
{
	my @model_calls;
	my @system;
	local *help::guide_contract_prompt = sub {
		my (@args) = @_;
		push @system, \@args;
		return 'BASE CONTRACT PROMPT';
	};
	local *subs::ai_role_thinking_effective = sub { return 'medium' };
	local *subs::evaluation_model_call_role = sub {
		my (@args) = @_;
		push @model_calls, \@args;
		return ('{"verb":"act","app":"music","do":"play_music","params":{"query":"Friends"}}', undef);
	};
	local *subs::json_from_model = sub { return json_or_undef($_[0]) };

	my $res = &subs::guide_gesture_compile('play Friends');
	ok($res->{'ok'}, 'a contract JSON reply compiles');
	is(ref $res->{'action'}, 'HASH', 'the action is a hash');
	ok(length($res->{'action'}{'action'}), 'and carries a normalized action name');
	my $decoded = json_or_undef($res->{'compiled'});
	is_deeply($decoded, $res->{'action'}, 'compiled is the encoded normalized action');
	is($system[0][0], 'guide', 'the system prompt is the guide contract');
	is($system[0][2], 'principal', 'for the principal relation');
	like($model_calls[0][1], qr/camera gesture/i, 'the suffix names the camera-gesture use');
	is($model_calls[0][0], 'help_assistant', 'the model role is help_assistant');
	is($model_calls[0][2], 'play Friends', 'the user message is the instruction');
	is($model_calls[0][3], 'medium', 'the effective thinking level is passed');
	is_deeply($model_calls[0][4], { json => 1 }, 'the call asks for JSON');
	like($model_calls[0][1], qr/^BASE CONTRACT PROMPT.*camera gesture/s, 'the contract prompt is the system message');
}
{
	local *help::guide_contract_prompt = sub { return 'PROMPT' };
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::evaluation_model_call_role = sub { return ('{"action":"say","text":"hello"}', undef) };
	local *subs::json_from_model = sub { return json_or_undef($_[0]) };
	my $res = &subs::guide_gesture_compile('say hello');
	ok($res->{'ok'}, 'a legacy action JSON compiles');
	is($res->{'action'}{'action'}, 'say', 'the legacy action is kept');
	is($res->{'action'}{'text'}, 'hello', 'with its fields');
}

# -------------------------------------------------------- compile: fixed phrases
{
	my $model_calls = 0;
	local *help::guide_contract_prompt = sub { return 'PROMPT' };
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::evaluation_model_call_role = sub { $model_calls++; return ('{"action":"say","text":"model"}', undef) };
	local *subs::json_from_model = sub { return json_or_undef($_[0]) };
	my $close_all = &subs::guide_gesture_compile('close all windows');
	ok($close_all->{'ok'}, 'close all windows compiles');
	is($close_all->{'action'}{'action'}, 'close_windows', 'to the close_windows executor verb');
	ok($close_all->{'action'}{'all'}, 'for every window, not one named all');
	my $mute = &subs::guide_gesture_compile('Mute Toggle!');
	is($mute->{'action'}{'action'}, 'mute_toggle', 'mute toggle compiles to the mute_toggle executor verb');
	my $open_music = &subs::guide_gesture_compile('open music app');
	is($open_music->{'action'}{'action'}, 'open_app', 'open music app compiles to open_app');
	is($open_music->{'action'}{'app'}, 'music', 'for the music app');
	my $close_music = &subs::guide_gesture_compile('close music app');
	is($close_music->{'action'}{'action'}, 'close_windows', 'close music app compiles to close_windows for music');
	is($model_calls, 0, 'fixed phrases never call the model');
}

# -------------------------------------------------------- compile: failures
{
	local *help::guide_contract_prompt = sub { return 'PROMPT' };
	local *subs::ai_role_thinking_effective = sub { return '' };
	my $called = 0;
	local *subs::evaluation_model_call_role = sub { $called++; return ('{"action":"say"}', undef) };
	local *subs::json_from_model = sub { return json_or_undef($_[0]) };

	my $empty = &subs::guide_gesture_compile('   ');
	ok(!$empty->{'ok'}, 'an empty instruction fails');
	like($empty->{'error'}, qr/instruction/i, 'with a readable error');
	is($called, 0, 'the model is not called for an empty instruction');

	local *subs::evaluation_model_call_role = sub { return (undef, 'no model given') };
	my $nomodel = &subs::guide_gesture_compile('do something');
	ok(!$nomodel->{'ok'}, 'a missing model fails');
	like($nomodel->{'error'}, qr/model/i, 'with a readable model error');

	local *subs::evaluation_model_call_role = sub { return ('not json at all', undef) };
	local *subs::json_from_model = sub { return json_or_undef($_[0]) };
	my $unread = &subs::guide_gesture_compile('do something');
	ok(!$unread->{'ok'}, 'an unreadable reply fails');
	like($unread->{'error'}, qr/read/i, 'with a readable reply error');

	local *subs::evaluation_model_call_role = sub { return ('{"text":"no action here"}', undef) };
	my $noaction = &subs::guide_gesture_compile('do something');
	ok(!$noaction->{'ok'}, 'a reply with no action fails');
	like($noaction->{'error'}, qr/action/i, 'and says the action is missing');

	local *subs::evaluation_model_call_role = sub { return ('{"action":"say","text":"' . ('a' x 5000) . '"}', undef) };
	my $huge = &subs::guide_gesture_compile('say a lot');
	ok(!$huge->{'ok'}, 'an oversized compiled action is refused');
	like($huge->{'error'}, qr/long/i, 'with a readable length error');
}

# -------------------------------------------------------- bind built-in and guide
{
	my %store;
	my $model_calls = 0;
	local *subs::setting_grabber = sub { return $store{ $_[0]{'setting'} } };
	local *subs::setting_setter = sub { $store{ $_[0]{'setting'} } = $_[0]{'value'}; 1 };
	local *help::guide_contract_prompt = sub { return 'PROMPT' };
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::evaluation_model_call_role = sub {
		$model_calls++;
		return ('{"action":"say","text":"yes"}', undef);
	};
	local *subs::json_from_model = sub { return json_or_undef($_[0]) };

	my $builtin = &subs::guide_gesture_bind('Wave', 'rate_good', '  say   hi  ');
	ok($builtin->{'ok'}, 'a built-in binding saves');
	is($model_calls, 0, 'without calling the model');
	is($builtin->{'action'}, 'rate_good', 'the action is returned');
	is($builtin->{'compiled'}, '', 'built-in bindings have no compiled JSON');
	is($builtin->{'text'}, 'say hi', 'the text is trimmed and collapsed');
	is(scalar(@{ $builtin->{'rows'} }), 19, 'all nineteen rows come back');
	my ($wave) = grep { $_->{'gesture'} eq 'Wave' } @{ $builtin->{'rows'} };
	is($wave->{'action'}, 'rate_good', 'the returned row carries the new action');

	my $wave2 = $builtin->{'rows'}->[2];
	is($wave2->{'gesture'}, 'Wave', 'the catalog order puts Wave third');
	is($wave2->{'action'}, 'rate_good', 'the returned row carries the new action');

	my $need = &subs::guide_gesture_bind('Nod', 'guide', '   ');
	ok(!$need->{'ok'}, 'the guide action requires text');
	is($model_calls, 0, 'and does not call the model without text');

	my $guided = &subs::guide_gesture_bind('Nod', 'guide', ' nod for yes ');
	is($model_calls, 1, 'the guide action calls the compile helper once');
	ok($guided->{'ok'}, 'the guide binding saves');
	is($guided->{'action'}, 'guide', 'the row action is guide');
	is($guided->{'text'}, 'nod for yes', 'the typed instruction is kept');
	my $compiled = json_or_undef($guided->{'compiled'});
	is($compiled->{'action'}, 'say', 'with the compiled action');
	my ($nod) = grep { $_->{'gesture'} eq 'Nod' } @{ $guided->{'rows'} };
	is($nod->{'compiled'}, $guided->{'compiled'}, 'the row carries the compiled action');

	local *subs::evaluation_model_call_role = sub { return ('nonsense', undef) };
	my $failed = &subs::guide_gesture_bind('Nod', 'guide', 'bad');
	ok(!$failed->{'ok'}, 'a compile error propagates through bind');
	like($failed->{'error'}, qr/read/i, 'with the compile error text');

	ok(!&subs::guide_gesture_bind('Clap', 'wake', '')->{'ok'}, 'an unknown gesture is refused');
	ok(!&subs::guide_gesture_bind('Wave', 'dance', '')->{'ok'}, 'an unknown action is refused');
}

# -------------------------------------------------------- trained floor
{
	my %store;
	local *subs::setting_grabber = sub { return $store{ $_[0]{'setting'} } };
	local *subs::setting_setter = sub { $store{ $_[0]{'setting'} } = $_[0]{'value'}; 1 };
	my $trained = &subs::guide_gesture_train_floor('Thumb_Up', '0.62');
	ok($trained->{'ok'}, 'a trained floor saves');
	is($trained->{'floor'}, '0.62', 'the floor is returned');
	my ($tu) = grep { $_->{'gesture'} eq 'Thumb_Up' } @{ $trained->{'rows'} };
	is($tu->{'action'}, 'rate_good', 'training leaves the row action untouched');
	is(&subs::guide_gestures_read()->[0]{'floor'}, '0.62', 'the trained floor reads back');
	ok(!&subs::guide_gesture_train_floor('Thumb_Up', '0.80')->{'ok'}, 'an out-of-range floor is refused');
	ok(!&subs::guide_gesture_train_floor('Clap', '0.62')->{'ok'}, 'an unknown gesture is refused for training');
	my $cal = &subs::guide_gesture_train_calib('Middle_Finger', { ext => '1.04' });
	ok($cal->{'ok'}, 'a trained extension threshold saves');
	is($cal->{'calib'}{'ext'}, '1.04', 'the trained threshold is returned');
	my ($mf) = grep { $_->{'gesture'} eq 'Middle_Finger' } @{ $cal->{'rows'} };
	is($mf->{'ext'}, '1.04', 'the row carries the trained threshold');
	ok(!&subs::guide_gesture_train_calib('Middle_Finger', { ext => '1.30' })->{'ok'}, 'an out-of-range threshold is refused');
	ok(!&subs::guide_gesture_train_calib('Middle_Finger', {})->{'ok'}, 'empty calibration is refused');
}

# ----------------------------------------------------------- source assertions
my $module = read_file("$root/lib/JawnOS/Domain/GuideGestures.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $desk   = read_file("$root/lib/JawnOS/Domain/Desk.pm");
my $ctrl   = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
my $layout = read_file("$root/templates/layouts/manager.html.ep");

for my $sub (qw(guide_gestures_read guide_gestures_write guide_gesture_compile guide_gesture_bind guide_gesture_train_floor guide_gesture_train_calib
	_guide_gestures_clean _guide_gestures_text _guide_gestures_compiled_ok _guide_gestures_floor _guide_gestures_calib)) {
	like($module, qr/^sub \Q$sub\E\b/m, "$sub is defined in GuideGestures.pm");
	ok(subs::provides($sub), "$sub is mapped in the domain loader");
	like($loader, qr/JawnOS::Domain::GuideGestures' for qw\([^)]*\b\Q$sub\E\b/, "$sub is in the GuideGestures loader row");
}
for my $gesture (@GESTURES) {
	like($module, qr/\b\Q$gesture\E\b/, "the catalog names $gesture");
}
for my $action (qw(none rate_good rate_bad wake close_all yes no guide)) {
	like($module, qr/\b\Q$action\E\b/, "the action list names $action");
}
like($module, qr/'__president'/, 'the setting app is __president');
like($module, qr/'guide_gestures'/, 'the setting is guide_gestures');
like($module, qr/device\s*=>\s*'all'/, 'the write uses the house-wide device row');
like($module, qr/guide_contract_prompt\('guide',\s*'',\s*'principal',\s*'',\s*0,\s*undef\)/,
	'the compile helper uses the Guide contract prompt');
like($module, qr/evaluation_model_call_role\('help_assistant'/, 'and calls the help_assistant role');
like($module, qr/\{ json => 1 \}/, 'asking for a JSON reply');
like($module, qr/guide_contract_normalize/, 'and normalizes the action through the Guide contract');
like($module, qr/mute_toggle/, 'the fixed mute phrase is in the compile table');
unlike($module, qr/picture|frame/i, 'no picture or frame is stored in the gesture module');

like($desk, qr/setting_grabber\(\{ app => 'health', setting => 'guide_gestures_watch' \}\)/,
	'the desk bootstrap reads this machine watch row (no house device)');
like($desk, qr/\$b\{'guide_gestures_watch'\} = .*eq 'on'\) \? 1 : 0;/s,
	'the bootstrap value is 1 only when the watch setting is on');

like($layout, qr/var jawnos_guide_gestures_watch = <%= \$desk->\{'guide_gestures_watch'\} \? 1 : 0 %>;/,
	'the layout stamps the watch global next to the camera-feedback one');

like($ctrl, qr/guide_gestures_watch\s*=> _health_guide_gestures_watch_on\(\)/,
	'the guide pill data carries the watch switch');
like($ctrl, qr/guide_gestures\s*=> &subs::guide_gestures_read\(\)/,
	'and the nineteen gesture rows');
like($ctrl, qr/^sub _health_guide_gestures_watch_on\b/m, 'the watch reader is defined');
like($ctrl, qr/if \(\$op eq 'guide_gestures_watch'\) \{/, 'the guide route knows the watch op');
like($ctrl, qr/setting_setter\(\{ app => 'health', setting => 'guide_gestures_watch', value => \$value \}\)/,
	'the watch op writes this machine row (signatorial via the machine pairs)');
my $gbstate = read_file("$root/perl/gb/01_state_and_defaults.pl");
like($gbstate, qr/\[ 'health', 'guide_gestures_watch' \]/, 'the watch switch is a machine setting keyed by signatorial');
like($gbstate, qr/\[ 'health', 'guide_camera_feedback' \]/, 'the rating switch is a machine setting keyed by signatorial');
like($ctrl, qr/^sub action_92411\b/m, 'the gesture save action is defined');
like($ctrl, qr/guide_gesture_bind\(\$gesture, \$action, \$text\)/, 'and calls the domain bind helper');

like($routes, qr/\[92411,\s*'post',\s*'\/manager\/intelligence\/gesture',\s*'action_92411'\]/,
	'the gesture save route is registered');

done_testing();
