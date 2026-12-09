# tests-for: lib/JawnOS/Domain/CapabilityLang.pm scripts/capability_compile.pl lib/JawnOS/Domain/Loader.pm perl/gb/macros.jawncode
# covers:    The capability language: the reader, macro expansion (including a
#            macro declared after its use), effect inference, the fingerprint
#            mark for new computation, validation against the surface/primitive
#            partition, canonical hashing, file/data sources, per-surface
#            projection, and the compiler CLI.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use File::Temp qw(tempfile);
use JSON::PP ();

require JawnOS::Domain::Loader;

my $src = <<'LANG';
(defmacro (nudge-volume by)
  `(app "sound" "set_target" (target "self") (delta ,by)))

(define-capability (volume-down)
  (words "turn the volume down" "quieter")
  (effect :write)
  (group :system)
  (confirm "I can lower the volume.")
  (surfaces :voice :guide)
  (does (nudge-volume -10)))

(define-capability (mute-room)
  (words "mute the room")
  (surfaces :guide)
  (does (nudge-volume -100) (say "Muted.")))

(define-capability (run-demo)
  (words "run the demo script")
  (surfaces :guide)
  (does (run-command "echo demo")))

; declared after the capability that uses it
(define-capability (late-say)
  (words "say it late")
  (surfaces :voice)
  (does (shout "hello")))

(defmacro (shout text)
  `(say ,text))

(define-capability (log-note)
  (words "log a note")
  (group :records)
  (surfaces :voice)
  (does (app "notes" "add" (text "hi"))))
LANG

my $compiled = subs::capability_lang_compile($src, action_kind => sub { 'write' });
ok($compiled->{ok}, 'the source compiles') or diag explain $compiled->{errors};
is(scalar @{ $compiled->{capabilities} }, 5, 'five capabilities compiled');

my %by = map { $_->{name} => $_ } @{ $compiled->{capabilities} };

# ---- macro expansion and effect inference ----------------------------------
my $vd = $by{'volume_down'};
is($vd->{effect}, 'write', 'an expanded app action infers write');
is(scalar @{ $vd->{body} }, 1, 'the macro expanded to one term');
is($vd->{body}[0]{prim}, 'app', 'the term is the app primitive');
is($vd->{body}[0]{app}, 'sound', 'app name substituted');
is($vd->{body}[0]{do}, 'set_target', 'action substituted');
is($vd->{body}[0]{params}{target}, 'self', 'keyword/value param carried');
is($vd->{body}[0]{params}{delta}, -10, 'the macro argument is substituted');
ok(!$vd->{fingerprint}, 'an ordinary write needs no fingerprint');

my $mr = $by{'mute_room'};
is($mr->{effect}, 'write', 'read plus write is write');
is(scalar @{ $mr->{body} }, 2, 'both terms survive');

my $late = $by{'late_say'};
is($late->{effect}, 'read', 'a macro declared later still expands');
is($late->{body}[0]{text}, 'hello', 'the late macro substituted its argument');

# ---- fingerprint rule ------------------------------------------------------
my $rd = $by{'run_demo'};
is($rd->{effect}, 'compute', 'run-command is compute');
ok($rd->{fingerprint}, 'new computation is marked for the fingerprint');

my $ro = subs::capability_lang_compile(
	'(define-capability (say-hi) (words "say hi") (surfaces :voice) (does (say "hi")))');
ok($ro->{ok}, 'a read-only capability compiles');
is($ro->{capabilities}[0]{effect}, 'read', 'say is read');

my $declared_read = subs::capability_lang_compile(
	'(define-capability (declared-read) (words "read it") (effect :read) (surfaces :voice) (does (say "x")))');
ok($declared_read->{ok}, 'an explicit :read effect is accepted');
is($declared_read->{capabilities}[0]{effect}, 'read', 'the read effect survives (rank 0 is not false)');

my $slot = subs::capability_lang_compile(
	'(define-capability (set-plan) (words "set the plan") (slots (plan enum required)) (surfaces :guide) (does (app "power" "plan" (plan $plan))))',
	action_kind => sub { 'write' });
ok($slot->{ok}, 'a slot reference compiles');
is_deeply($slot->{capabilities}[0]{body}[0]{params}{plan}, { slot => 'plan' },
	'the slot reference is preserved in the term');

my $bad_slot = subs::capability_lang_compile(
	'(define-capability (uses-unknown) (words "x") (surfaces :guide) (does (app "power" "plan" (plan $nope))))',
	action_kind => sub { 'write' });
ok(!$bad_slot->{ok}, 'an undeclared slot is refused');
my $bad_slot_named = grep { /^unknown_slot:/ } @{ $bad_slot->{errors} };
ok($bad_slot_named, 'the refusal names the slot');

my $tool = subs::capability_lang_compile(
	'(define-capability (measure-now) (words "measure now") (slots (measure string)) (surfaces :voice) (does (tool "measure" (measure $measure))))',
	tool_kind => sub { 'read' });
ok($tool->{ok}, 'a tool term compiles');
is($tool->{capabilities}[0]{effect}, 'read', 'the tool-kind callback sets the effect');

ok($tool->{ok}, 'a tool term compiles');
is($tool->{capabilities}[0]{effect}, 'read', 'the tool-kind callback sets the effect');

# ---- atomic route/function capabilities and the speech marker ---------------
my $atomic = subs::capability_lang_compile(
	'(define-capability (remote-send) (words "send it") (source "remote_control")'
	. ' (function "remote_command_send") (route "/manager/remote_command/send")'
	. ' (method "post") (effect :write) (scope :peer) (cost :fast) (confirm "1")'
	. ' (slots (machine string)) (speech builtin))');
ok($atomic->{ok}, 'an atomic route/function capability compiles without a body')
	or diag explain $atomic->{errors};
my $atom = $atomic->{capabilities}[0];
is($atom->{source}, 'remote_control', 'the source clause overrides the provenance');
is($atom->{function}, 'remote_command_send', 'the function is carried');
is($atom->{route}, '/manager/remote_command/send', 'the route is carried');
is($atom->{effect}, 'write', 'the declared effect survives an empty body');
is($atom->{speech}, 'builtin', 'the speech marker is carried');
is($atom->{confirm}, '1', 'a boolean confirm is carried as presence');

my $bodyless = subs::capability_lang_compile(
	'(define-capability (nothing) (words "nothing") (surfaces :guide))');
ok(!$bodyless->{ok}, 'a capability with no body, route or function is refused');
ok(grep { /^no_body$/ } @{ $bodyless->{errors} }, 'the refusal names the missing body');

my $batch = subs::capability_lang_compile(
	'(define-capability (measure-fn) (words "measure") (function "web_measure_extract") (effect :read) (cost :batch))');
ok($batch->{ok}, 'the batch cost is accepted') or diag explain $batch->{errors};
is($batch->{capabilities}[0]{cost}, 'batch', 'the batch cost is carried');

# ---- applies: the machine kinds a capability can run on --------------------
my $applies = subs::capability_lang_compile(
	'(define-capability (loud-here) (words "set the volume") (surfaces :guide)'
	. ' (applies :computer :server :mobile) (does (say "x")))');
ok($applies->{ok}, 'a valid applies clause compiles') or diag explain $applies->{errors};
is_deeply($applies->{capabilities}[0]{applies}, [qw(computer server mobile)],
	'the declared machine kinds are carried, in order');

my $no_applies = subs::capability_lang_compile(
	'(define-capability (anywhere) (words "say it") (surfaces :guide) (does (say "x")))');
ok($no_applies->{ok}, 'a capability without applies compiles');
is_deeply($no_applies->{capabilities}[0]{applies}, [],
	'an absent applies clause is an empty list, not a restriction');

my $bad_applies = subs::capability_lang_compile(
	'(define-capability (bad-board) (words "x") (surfaces :guide)'
	. ' (applies :micrcontroller) (does (say "x")))');
ok(!$bad_applies->{ok}, 'an unknown device type is refused');
ok(scalar(grep { /^bad_device_type:micrcontroller$/ } @{ $bad_applies->{errors} }),
	'the refusal names the bad device type');
my ($applies_diag) = grep { ($_->{code} // '') =~ /^bad_device_type:/ }
	@{ $bad_applies->{diagnostics} || [] };
ok($applies_diag, 'the bad device type carries a diagnostic');
is($applies_diag->{suggest}, 'microcontroller',
	'the diagnostic suggests the nearest device type');

my $unknown_applies = subs::capability_lang_compile(
	'(define-capability (near-clause) (words "x") (surfaces :guide) (applis :computer) (does (say "x")))');
ok(!$unknown_applies->{ok}, 'an unknown clause is refused');
my ($unknown_applies_diag) = grep { ($_->{code} // '') =~ /^unknown_clause:/ }
	@{ $unknown_applies->{diagnostics} || [] };
ok($unknown_applies_diag, 'the unknown clause carries a diagnostic');
is($unknown_applies_diag->{suggest}, 'applies',
	'the clause suggestion list includes applies');

# ---- stacked programs ------------------------------------------------------
my $program_src = <<'LANG';
(define-capability (house-light)
  (words "light on")
  (group :house)
  (slots (where string required))
  (surfaces :voice :guide)
  (does (app "house" "set_light" (where $where))))

(define-capability (start-appointment)
  (words "start it")
  (slots (name string required))
  (surfaces :voice :guide)
  (does (app "appointments" "start" (name $name))))

(define-capability (play-music-now)
  (words "play it")
  (slots (query string required))
  (surfaces :voice :guide)
  (does (play-music "x")))

(define-capability (remind-me)
  (words "remind me")
  (slots (text string required) (when string required))
  (surfaces :voice :guide)
  (does (app "clock" "timer" (text $text))))

(program evening
  (call "house-light" (where "outside"))
  (call "start-appointment" (name "living room"))
  (call "play-music-now" (query "star trek voyager"))
  (call "remind-me" (text "chips") (when "5 minutes")))
LANG

my $prog = subs::capability_lang_compile($program_src, action_kind => sub { 'write' });
ok($prog->{ok}, 'a stacked program compiles') or diag explain $prog->{errors};
is(scalar @{ $prog->{programs} }, 1, 'one program');
my $p = $prog->{programs}[0];
is(scalar @{ $p->{steps} }, 4, 'four steps');
is_deeply(
	[ map { $_->{capability} } @{ $p->{steps} } ],
	[qw(house_light start_appointment play_music_now remind_me)],
	'the steps keep their order and contexts',
);
is($p->{steps}[0]{args}{where}, 'outside', 'the first context binds its slot');
is($p->{steps}[3]{args}{text}, 'chips', 'the reminder context binds its slot');
is($p->{effect}, 'write', 'the program is a write');
ok(!$p->{fingerprint}, 'an ordinary program needs no fingerprint');

my $bad_prog = subs::capability_lang_compile(
	'(define-capability (needs) (words "needs") (slots (x string required)) (surfaces :voice) (does (say "x")))'
	. ' (program pp (call "needs"))');
ok(!$bad_prog->{ok}, 'a missing required argument is refused');
my $missing = grep { /^missing_arg:/ } @{ $bad_prog->{errors} };
ok($missing, 'the refusal names the missing argument');

my $unknown = subs::capability_lang_compile(
	'(program qq (call "nope"))');
ok(!$unknown->{ok}, 'an unknown capability is refused');
my $unknown_named = grep { /^unknown_capability:/ } @{ $unknown->{errors} };
ok($unknown_named, 'the refusal names the capability');

# ---- validation ------------------------------------------------------------
my $bad = subs::capability_lang_compile(
	'(define-capability (bad) (words "bad") (surfaces :peer) (does (run-command "x")))');
ok(!$bad->{ok}, 'compute on a peer is refused');
my $surface_named = grep { /^primitive_not_on_surface/ } @{ $bad->{errors} };
ok($surface_named, 'the refusal names the surface');

my $nobody = subs::capability_lang_compile(
	'(define-capability (empty) (words "empty") (surfaces :guide) (does))');
ok(!$nobody->{ok}, 'an empty body is refused');
my $no_body = grep { /^no_body$/ } @{ $nobody->{errors} };
ok($no_body, 'the refusal names the body');

my $dupe = subs::capability_lang_compile(
	'(define-capability (a) (words "a") (does (say "a")))'
	. '(define-capability (a) (words "a") (does (say "a")))');
ok(!$dupe->{ok}, 'a duplicate name is refused');

# ---- hashing ---------------------------------------------------------------
my $h1 = subs::capability_lang_hash($vd);
my $h2 = subs::capability_lang_hash({ %{$vd} });
is($h1, $h2, 'the hash is stable across a shallow copy');
like($h1, qr/^[0-9a-f]{64}$/, 'the hash is a sha256 hex string');
is(subs::capability_lang_effect($vd), 'write', 'the effect accessor reads the record');

# ---- per-surface projection ------------------------------------------------
my $caps = $compiled->{capabilities};
is_deeply(
	subs::capability_lang_offer($caps, 'guide', { level => 'full', revealed => 0 }),
	[qw(volume_down mute_room)],
	'the guide hides compute until the unlock',
);
is_deeply(
	subs::capability_lang_offer($caps, 'guide', { level => 'full', revealed => 1 }),
	[qw(volume_down mute_room run_demo)],
	'the unlock includes compute',
);
is_deeply(
	subs::capability_lang_offer($caps, 'voice', { level => 'answers', types => { system => 1 } }),
	[qw(late_say)],
	'answers offers reads only, and a write is refused',
);
is_deeply(
	subs::capability_lang_offer($caps, 'voice', { level => 'act', types => { system => 1 } }),
	[qw(late_say log_note)],
	'act offers a plain write but not a system write',
);

# A device class narrows the offer: an action declared for another machine is
# not offered there. `applies` names the machine that runs the action.
{
	my $irs = [
		{ name => 'desk', surfaces => ['guide'], effect => 'read', group => 'records', applies => ['computer'] },
		{ name => 'deck', surfaces => ['guide'], effect => 'read', group => 'records', applies => ['microcontroller'] },
		{ name => 'any',  surfaces => ['guide'], effect => 'read', group => 'records' },
	];
	is_deeply(
		subs::capability_lang_offer($irs, 'guide', { level => 'full', device => 'microcontroller' }),
		[qw(deck any)],
		'a device class drops an action declared for another machine',
	);
	is_deeply(
		subs::capability_lang_offer($irs, 'guide', { level => 'full', device => 'computers' }),
		[qw(desk any)],
		'a plural device class is read as its singular',
	);
}

# ---- sources ---------------------------------------------------------------
my $from_data = subs::capability_lang_source(
	data => '(define-capability (x) (words "x") (does (say "x")))');
ok($from_data->{ok} && $from_data->{via} eq 'data', 'a data source is accepted');

my ($fh, $path) = tempfile();
print $fh '(define-capability (y) (words "y") (does (say "y")))';
close $fh;
my $from_file = subs::capability_lang_source(file => $path);
ok($from_file->{ok} && $from_file->{via} eq 'file', 'a file source is accepted');
unlink $path;

my $ambiguous = subs::capability_lang_source(data => 'x', file => 'y');
is($ambiguous->{error}, 'source_ambiguous', 'two sources are refused');

my $run = subs::capability_lang_run(
	data => '(define-capability (zz) (words "zz") (does (say "zz")))');
ok($run->{ok} && $run->{via} eq 'data', 'run compiles a source and reports the route');

# ---- the CLI ---------------------------------------------------------------
my $cli = "$FindBin::Bin/../scripts/capability_compile.pl";
my $out = qx{"$^X" "$cli" --data '(define-capability (cc) (words "cc") (does (say "cc")))' --json};
is($? >> 8, 0, 'the CLI exits 0 on a good source');
my $decoded = eval { JSON::PP->new->decode($out) };
ok($decoded && $decoded->{ok}, 'the CLI prints the compiled IR as JSON');

my $bad_out = qx{"$^X" "$cli" --data '(define-capability () (words))' 2>&1};
isnt($? >> 8, 0, 'the CLI exits non-zero on a bad source');

# ---- the read-only page primitive (a learned reading) ----------------------
my $reading = subs::capability_lang_compile(
	'(define-capability (read-pace) (words "read the pace") (surfaces :guide)'
	. ' (does (page "read" (target "time.pace.week") (app "appointment"))))');
ok($reading->{ok}, 'a page read compiles') or diag explain $reading->{errors};
my $rp = $reading->{capabilities}[0];
is($rp->{effect}, 'read', 'a page read is a read');
is_deeply($rp->{body}[0],
	{ prim => 'page', do => 'read', target => 'time.pace.week', app => 'appointment' },
	'the page term carries its read, target and app');

my $page_press = subs::capability_lang_compile(
	'(define-capability (p) (words "x") (surfaces :guide) (does (page "press" (target "x"))))');
ok(!$page_press->{ok}, 'a page press is refused: a learned reading is read-only');

my $page_none = subs::capability_lang_compile(
	'(define-capability (p) (words "x") (surfaces :guide) (does (page "read")))');
ok(!$page_none->{ok}, 'a page read with no target is refused');

# ---- the house macro library ----------------------------------------------
my $macro_source = subs::capability_lang_macro_source();
ok(length $macro_source, 'the checked-in house macro library is present');
my $house_macros = subs::capability_lang_macros($macro_source);
my %macro_by = map { ($_->{'name'} // '') => $_ }
	@{ ref $house_macros eq 'ARRAY' ? $house_macros : [] };
ok($macro_by{'nudge-volume'}, 'the library lists nudge-volume');
is_deeply($macro_by{'nudge-volume'}{'params'}, ['by'], 'with its parameter names');
like($macro_by{'nudge-volume'}{'desc'}, qr/volume/i, 'and its one-line description');

my $uses_library = '(define-capability (quiet_room)'
	. ' (words "make it quiet") (surfaces :guide)'
	. ' (does (nudge-volume -20)))';
my $inst = subs::capability_lang_compile($uses_library,
	action_kind => sub { 'write' }, tool_kind => sub { 'read' },
	macro_source => $macro_source);
ok($inst->{ok}, 'a capability instantiates a library macro') or diag explain $inst->{errors};
is($inst->{capabilities}[0]{body}[0]{params}{delta}, -20,
	'the library macro substituted the caller argument');

my $no_lib = subs::capability_lang_compile($uses_library,
	action_kind => sub { 'write' }, tool_kind => sub { 'read' });
ok(!$no_lib->{ok}, 'without the library a macro call is an unknown primitive');
ok(scalar(grep { $_ eq 'unknown_primitive:nudge-volume' } @{ $no_lib->{errors} || [] }),
	'the refusal names the missing macro');

my $shadows = '(defmacro (nudge-volume x) `(say ,x))'
	. '(define-capability (shadowy) (words "shadowy") (surfaces :guide) (does (nudge-volume "x")))';
my $dup = subs::capability_lang_compile($shadows,
	action_kind => sub { 'read' }, tool_kind => sub { 'read' },
	macro_source => $macro_source);
ok(!$dup->{ok}, 'a source may not redefine a library macro');
ok(scalar(grep { $_ eq 'duplicate_macro:nudge-volume' } @{ $dup->{errors} || [] }),
	'the refusal names the duplicate');

my $doc = subs::capability_lang_macros('(defmacro (hello name) "say hi" `(say ,name))');
is($doc->[0]{'desc'}, 'say hi', 'the leading string is the macro description');
my $doc_src = '(defmacro (hello name) "say hello" `(say ,name))'
	. '(define-capability (greet) (words "greet") (surfaces :guide) (does (hello "hi")))';
my $doc_compiled = subs::capability_lang_compile($doc_src,
	action_kind => sub { 'read' }, tool_kind => sub { 'read' });
ok($doc_compiled->{ok}, 'a docstring beside the template compiles')
	or diag explain $doc_compiled->{errors};
is($doc_compiled->{capabilities}[0]{body}[0]{text}, 'hi',
	'and the docstring is not part of the expansion');

done_testing();
