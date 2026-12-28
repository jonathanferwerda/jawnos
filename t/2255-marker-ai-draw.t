# tests-for: lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Routes/manager_misc13.pm public/js/manager/marker/06_ai_draw.js
# covers:    Marker's text-model drawing path: the toolkit catalogue and its
#            prompt, the plan validator (clamping, colours, caps, dropping bad
#            ops), the JSON extraction, ai_marker_draw talking to one chat model
#            with an optional vision reference and previous plan, and the JS
#            executor handling every toolkit verb.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Domain/Evaluation.pm";
require "$root/lib/JawnOS/Controller/manager_misc13.pm";

# --- the toolkit catalogue ----------------------------------------------------
my $tk = &subs::marker_ai_toolkit();
is(ref $tk, 'HASH', 'the toolkit is a catalogue');
is($tk->{'version'}, 1, 'with a version');
my @verbs = map { $_->{'op'} } @{ $tk->{'ops'} || [] };
is_deeply(\@verbs, [qw(stroke path fill text layer)], 'the toolkit offers the five drawing verbs');
for my $o ( @{ $tk->{'ops'} } ) {
	ok(defined $o->{'desc'} && length $o->{'desc'}, "$o->{'op'} has a description");
	is(ref $o->{'params'}, 'ARRAY', "$o->{'op'} lists its fields");
	ok(scalar(grep { defined $_->{'name'} && defined $_->{'type'} } @{ $o->{'params'} }),
		"$o->{'op'} fields carry a name and a type");
}
ok($tk->{'limits'}->{'max_ops'} > 0, 'the toolkit caps the operation count');
ok($tk->{'limits'}->{'max_points'} > 0, 'and the point count');

# the JS executor handles every verb the catalogue offers
my $js = read_file("$root/public/js/manager/marker/06_ai_draw.js");
for my $verb (@verbs) {
	like($js, qr/op\.op === '\Q$verb\E'/, "the playback handles the $verb verb the toolkit lists");
}
like($js, qr/markerDrawSegment\(/, 'strokes go through the real Marker brushes');
like($js, qr/markerFloodFill\(/, 'fill goes through the paint bucket');
like($js, qr/kind: 'rect'/, 'each operation snapshots its own pixels for undo');
like($js, qr/markerHistoryWholeLayer\(\)/, 'replacing an earlier plan is undoable in one step');
like($js, qr/markerNewLayer\(/, 'the drawing lands on a layer of its own');
like($js, qr/function markerAgentStop/, 'a Stop function ends the playback');
like($js, qr/cancelAnimationFrame\(pb\.raf\)/, 'and cancels the pending frame');

# --- the prompt rendered from the toolkit -------------------------------------
my $sys = &subs::marker_ai_toolkit_prompt(800, 600);
like($sys, qr/800 by 600/, 'the prompt names the canvas size');
for my $verb (@verbs) {
	like($sys, qr/"op":"\Q$verb\E"/, "the prompt shows the $verb verb");
}
like($sys, qr/JSON object/, 'the prompt asks for one JSON object');
like($sys, qr/At most 120 operations/, 'and gives the limits');
like($sys, qr/#rrggbb/, 'and names the colour form');

# --- the plan validator -------------------------------------------------------
my ($ops, $err) = &subs::marker_ai_plan_validate({
	ops => [
		{ op => 'stroke', points => [[10, 20], [30, 40]], tool => 'brush', colour => 'red', size => 99, opacity => 2, erase => 0 },
		{ op => 'path', d => 'M 10 10 L 20 20', stroke => '#123456', width => 500, fill => 'blue' },
		{ op => 'fill', x => -5, y => 5000, colour => '#abc', tolerance => 999 },
		{ op => 'text', x => 5, y => 6, text => "hi\x01 there", colour => 'grey', size => 1 },
		{ op => 'layer', name => ('x' x 80) },
		{ op => 'bogus', x => 1 },
		{ op => 'stroke', points => [] },
	],
}, 800, 600);
is($err, undef, 'a mixed plan validates');
is(scalar @{$ops}, 5, 'the bad and empty ops are dropped');
my ($stroke, $path, $fill, $text, $layer) = @{$ops};
is($stroke->{'tool'}, 'brush', 'a listed brush is kept');
is($stroke->{'colour'}, '#e53935', 'a named colour becomes its hex');
is($stroke->{'size'}, 40, 'the brush size is clamped to the toolkit range');
is($stroke->{'opacity'}, 1, 'opacity is clamped to 1');
is($stroke->{'erase'}, 0, 'erase is normalised to a flag');
is($path->{'width'}, 100, 'the outline width is clamped');
is($path->{'stroke'}, '#123456', 'a hex stroke is kept');
is($path->{'fill'}, '#1e88e5', 'a named fill becomes its hex');
is($fill->{'x'}, 0, 'a fill point left of the canvas is clamped');
is($fill->{'y'}, 600, 'and below it is clamped');
is($fill->{'colour'}, '#abc', 'a short hex colour is kept');
is($fill->{'tolerance'}, 255, 'the tolerance is clamped');
is($text->{'text'}, 'hi there', 'control characters are stripped from text');
is($text->{'colour'}, '#757575', 'the grey named colour resolves');
is($text->{'size'}, 4, 'the font size is clamped to the toolkit minimum');
is(length $layer->{'name'}, 40, 'the layer name is bounded');

# A stroke keeps at most 400 points; the total is capped too.
my ($many) = &subs::marker_ai_plan_validate({
	ops => [ { op => 'stroke', points => [ map { [ $_, $_ ] } 1 .. 500 ] } ],
}, 800, 600);
is(scalar @{ $many->[0]->{'points'} }, 400, 'a stroke is capped at 400 points');

# The plan itself is capped at max_ops.
my ($capped) = &subs::marker_ai_plan_validate([ map { { op => 'fill', x => 1, y => 1, colour => '#000000' } } 1 .. 130 ], 800, 600);
is(scalar @{$capped}, 120, 'the plan is capped at 120 operations');

# A path with no stroke and a fill is a filled shape, not a stroked one.
my ($filled) = &subs::marker_ai_plan_validate({ ops => [ { op => 'path', d => 'M 0 0 L 10 10 Z', stroke => undef, fill => '#00ff00' } ] });
ok(!exists $filled->[0]->{'stroke'}, 'a null stroke leaves the path unfilled-by-stroke');
is($filled->[0]->{'fill'}, '#00ff00', 'and keeps the fill');

# Refusals
my (undef, $e1) = &subs::marker_ai_plan_validate({});
like($e1, qr/ops/, 'a plan without ops is refused');
my (undef, $e2) = &subs::marker_ai_plan_validate({ ops => [] });
like($e2, qr/no operations/, 'an empty ops list is refused');
my (undef, $e3) = &subs::marker_ai_plan_validate({ ops => [ { op => 'layer', name => 'sky' } ] });
like($e3, qr/no drawable operations/, 'a plan of only layers is refused');
my (undef, $e4) = &subs::marker_ai_plan_validate({ ops => [ { op => 'path', d => 'M 0 0 <script>' } ] });
like($e4, qr/no drawable operations/, 'a path with markup is refused');
my $bad_prop = "not-a-plan";
my (undef, $e5) = &subs::marker_ai_plan_validate($bad_prop);
like($e5, qr/ops/, 'a scalar is refused');

# --- JSON extraction ----------------------------------------------------------
my $ext = &subs::_marker_ai_json_extract("Here you go:\n```json\n{\"ops\":[{\"op\":\"fill\",\"x\":1,\"y\":2}]}\n```\nEnjoy");
is($ext, '{"ops":[{"op":"fill","x":1,"y":2}]}', 'a fenced JSON object is extracted');
my $arr = &subs::_marker_ai_json_extract('Sure! [{"op":"fill","x":1,"y":2}] done');
is($arr, '[{"op":"fill","x":1,"y":2}]', 'a bare array is extracted');
is(&subs::_marker_ai_json_extract('I cannot draw that.'), undef, 'prose has no plan');

# --- ai_marker_draw talks to one model ---------------------------------------
{
	no warnings 'redefine';
	my ($seen_model, $seen_msgs, $seen_thinking, $seen_role);
	local *subs::ai_chat_parts = sub {
		my ($model, $messages, $thinking, $role, $opt) = @_;
		($seen_model, $seen_msgs, $seen_thinking, $seen_role) = ($model, $messages, $thinking, $role);
		return ([ { type => 'text', text => "```json\n{\"ops\":[{\"op\":\"fill\",\"x\":10,\"y\":20,\"colour\":\"#ff0000\"}]}\n```" } ], undef);
	};
	local *subs::ai_model_caps_by_name = sub { return ('chat') };
	local *subs::ai_role_thinking_effective = sub { return '' };
	my ($got, $gerr) = &subs::ai_marker_draw({ prompt => ' draw a red dot ', model => 'opencode:deepseek-flash', width => 400, height => 300 });
	is($gerr, undef, 'a valid plan is returned');
	is(scalar @{$got}, 1, 'with one operation');
	is($got->[0]->{'op'}, 'fill', 'and the operation is drawn');
	is($got->[0]->{'colour'}, '#ff0000', 'with its colour');
	is($seen_model, 'opencode:deepseek-flash', 'the named chat model is asked');
	is($seen_role, 'help_assistant', 'as the Guide role');
	my $system = $seen_msgs->[0]->{'content'};
	like($system, qr/400 by 300/, 'the system prompt carries the canvas size');
	like($system, qr/"op":"stroke"/, 'and the toolkit API');
	is($seen_msgs->[1]->{'content'}, 'draw a red dot', 'the user message is the trimmed prompt');
	ok(!$seen_msgs->[1]->{'images'}, 'a text-only model is sent no picture');
}
{
	no warnings 'redefine';
	my @msgs;
	local *subs::ai_chat_parts = sub {
		my ($model, $messages) = @_;
		@msgs = @$messages;
		return ([ { type => 'text', text => '{"ops":[{"op":"text","x":1,"y":2,"text":"hi"}]}' } ], undef);
	};
	local *subs::ai_model_caps_by_name = sub { return ('chat', 'vision') };
	local *subs::ai_role_thinking_effective = sub { return '' };
	my ($got, $gerr) = &subs::ai_marker_draw({
		prompt => 'give the cat a hat', model => 'opencode:deepseek-flash', width => 400, height => 300,
		image => 'data:image/png;base64,QUJD', mime => 'image/png',
	});
	is($gerr, undef, 'a vision model gets the crop as a reference');
	my $user = $msgs[1];
	ok(ref $user->{'images'} eq 'ARRAY' && scalar @{$user->{'images'}}, 'the crop is attached as an image');
	is($user->{'images'}->[0]->{'data'}, 'QUJD', 'with the base64 payload');
	is($user->{'images'}->[0]->{'mime'}, 'image/png', 'and its mime');
	like($user->{'content'}, qr/attached picture is the current drawing/, 'and the prompt says what the picture is');
}
{
	no warnings 'redefine';
	my @msgs;
	local *subs::ai_chat_parts = sub {
		my ($model, $messages) = @_;
		@msgs = @$messages;
		return ([ { type => 'text', text => '{"ops":[{"op":"fill","x":1,"y":1,"colour":"#000000"}]}' } ], undef);
	};
	local *subs::ai_model_caps_by_name = sub { return ('chat') };
	local *subs::ai_role_thinking_effective = sub { return '' };
	my $prev = encode_json([ { op => 'fill', x => 5, y => 5, colour => '#111111', tolerance => 32 } ]);
	my ($got, $gerr) = &subs::ai_marker_draw({ prompt => 'make it bigger', model => 'guide-model', width => 100, height => 100, previous_ops => $prev });
	is($gerr, undef, 'a revision is answered');
	like($msgs[1]->{'content'}, qr/The current plan on the layer is:/, 'the previous plan travels in the user message');
	like($msgs[1]->{'content'}, qr/complete revised list/, 'and the model is asked for the full revised plan');
	like($msgs[1]->{'content'}, qr/"colour":"#111111"/, 'with the previous operations in it');
}
{
	no warnings 'redefine';
	local *subs::ai_chat_parts = sub { die 'the model must not be called' };
	my (undef, $gerr) = &subs::ai_marker_draw({ prompt => 'draw', model => '' });
	like($gerr, qr/Help guide/, 'no drawing model is refused and points at the Guide setting');
	my (undef, $gerr2) = &subs::ai_marker_draw({ prompt => '  ', model => 'm' });
	is($gerr2, 'no prompt', 'a blank prompt is refused before any call');
}
{
	no warnings 'redefine';
	local *subs::ai_chat_parts = sub { return (undef, 'the model is down') };
	local *subs::ai_model_caps_by_name = sub { return ('chat') };
	local *subs::ai_role_thinking_effective = sub { return '' };
	my (undef, $gerr) = &subs::ai_marker_draw({ prompt => 'draw', model => 'm' });
	is($gerr, 'the model is down', 'a chat error is the answer');
}
{
	no warnings 'redefine';
	local *subs::ai_chat_parts = sub { return ([ { type => 'text', text => 'I can only draw in my head.' } ], undef) };
	local *subs::ai_model_caps_by_name = sub { return ('chat') };
	local *subs::ai_role_thinking_effective = sub { return '' };
	my (undef, $gerr) = &subs::ai_marker_draw({ prompt => 'draw', model => 'm' });
	is($gerr, 'the model did not return a drawing plan', 'prose instead of a plan is reported');
}
{
	no warnings 'redefine';
	local *subs::ai_chat_parts = sub { return ([ { type => 'text', text => '{"ops":[{"op":"nope"}]}' } ], undef) };
	local *subs::ai_model_caps_by_name = sub { return ('chat') };
	local *subs::ai_role_thinking_effective = sub { return '' };
	my (undef, $gerr) = &subs::ai_marker_draw({ prompt => 'draw', model => 'm' });
	is($gerr, 'the drawing plan had no drawable operations', 'a plan with no usable ops is reported');
}

done_testing();
