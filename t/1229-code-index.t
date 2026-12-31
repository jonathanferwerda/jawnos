# tests-for: lib/JawnOS/Domain/CodeIndex.pm scripts/code_index.pl
# covers:    the Coding agent's code index: the symbol chunker, the text hash,
#            the pure cosine, the on/off setting, and the loader mapping. The
#            build and query paths need the embedding service and are exercised
#            by qa/code-index/bench.pl and the live A/B.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use Test::More;

# The query path now writes a lookup ledger row; tests use a fixture or opt out.
local $ENV{'JAWNOS_CODE_INDEX_LOG_OFF'} = 1;

my $root = "$FindBin::Bin/..";
require JawnOS::Domain::Loader;
require JawnOS::Domain::CodeIndex;

my @subs = qw(
	code_index_path code_index_model code_index_enabled code_index_prompt_enabled
	code_index_text_hash _code_index_words _code_index_query_terms _code_index_literal_words
	_code_index_chunk_words _code_index_query_text _code_index_lexical_score _code_index_fts_match code_index_chunk_file
	code_index_chunks code_index_build code_index_query code_index_get_by_name code_index_context code_index_report
	_code_index_git_head _code_index_db _code_index_fts_present _code_index_error_kind _code_index_read_error _code_index_recover_stale_journal _code_index_probe_recover _code_index_cosine code_index_due code_index_tick
	_code_index_jobs_dir _code_index_jobs_sig code_index_job_chunks
	_code_index_messages_dir _code_index_messages_sig code_index_message_chunks
	_code_index_file_indexed _code_index_git_output code_index_source_fingerprint
	_code_index_changed_paths _code_index_chunks_for_paths _code_index_prune_temp_trees
);
is_deeply(
	[ grep { !subs::provides($_) } @subs ],
	[],
	'every code_index_* sub is registered in the domain loader'
);

# --- the chunker ------------------------------------------------------------
my $pm = "package Thing;\n\n# Queue a run.\nsub enqueue {\n\treturn 1;\n}\n\nsub other {\n\treturn 2;\n}\n";
my $chunks = subs::code_index_chunk_file('lib/Thing.pm', $pm);
is(scalar @{$chunks}, 2, 'one chunk per sub');
is($chunks->[0]{'id'}, 'lib/Thing.pm#enqueue', 'the id names the path and symbol');
is($chunks->[0]{'kind'}, 'sub', 'the kind is sub');
like($chunks->[0]{'text'}, qr/Queue a run/, 'the doc comment is in the chunk');
like($chunks->[0]{'text'}, qr/return 1/, 'and the body');
is($chunks->[1]{'id'}, 'lib/Thing.pm#other', 'the second sub is its own chunk');
unlike($chunks->[0]{'text'}, qr{\A[^\n]*:\d+-\d+ },
	'the embedded text names the symbol without line numbers');
{
	my ($head, @rest) = split /\n/, $chunks->[0]{'text'};
	my $legacy = join("\n", 'lib/Thing.pm:4-6 sub enqueue', @rest);
	is($chunks->[0]{'legacy_hash'}, subs::code_index_text_hash($legacy),
		'legacy_hash is the old line-number header, so a pre-fix index reuses it');
}

my $dup = "sub same {\n\t1;\n}\nsub same {\n\t2;\n}\n";
my $dc = subs::code_index_chunk_file('lib/Dup.pm', $dup);
is(scalar @{$dc}, 2, 'two same-named subs are two chunks');
isnt($dc->[0]{'id'}, $dc->[1]{'id'}, 'and their ids differ');

my $js = "/* Pin the spot. */\nfunction pinSpot(el) {\n\treturn el;\n}\n";
my $jc = subs::code_index_chunk_file('public/js/x.js', $js);
is($jc->[0]{'id'}, 'public/js/x.js#pinSpot', 'a JS function is a chunk');
is($jc->[0]{'kind'}, 'function', 'with its kind');

my $rs = "/// Pin the Rust spot.\npub fn rustPinSpot(a: u32) -> u32 {\n\tif a > 0 {\n\t\treturn a;\n\t}\n\t0\n}\n\npub struct RustThing {\n\tvalue: u32,\n}\n";
my $rsc = subs::code_index_chunk_file('engine/src/x.rs', $rs);
is($rsc->[0]{'id'}, 'engine/src/x.rs#rustPinSpot', 'a Rust function is a chunk');
is($rsc->[0]{'kind'}, 'function', 'with its function kind');
like($rsc->[0]{'text'}, qr/Pin the Rust spot/, 'and its doc comment');
is($rsc->[1]{'name'}, 'RustThing', 'a Rust struct is a chunk');
is($rsc->[1]{'kind'}, 'struct', 'with its struct kind');

# Java, Kotlin, C++ and Arduino firmware: the Android app and the three
# firmware trees join the surface, with members of a type as their own chunks.
my $java = "package x;\n\n/** Pin the Java spot. */\npublic class JavaThing {\n\tpublic static int javaPinSpot(int a) {\n\t\treturn a;\n\t}\n}\n";
my $jvc = subs::code_index_chunk_file('android/app/src/main/java/x/JavaThing.java', $java);
is($jvc->[0]{'name'}, 'JavaThing', 'a Java class is a chunk');
is($jvc->[0]{'kind'}, 'class', 'with its class kind');
is($jvc->[0]{'end'}, 8, 'the class range closes on the last brace');
my ($jm) = grep { ($_->{'name'} // '') eq 'javaPinSpot' } @$jvc;
ok($jm && $jm->{'kind'} eq 'method', 'a method inside the class is its own chunk');
is($jm->{'start'}, 5, 'the method starts on its declaration line') if $jm;
is($jm->{'end'}, 7, 'and ends on its closing brace') if $jm;

my $kt = "package x\n\nfun ktPinSpot(a: Int): Int { return a }\n\nfun ktExprSpot(a: Int) = a + 1\n";
my $ktc = subs::code_index_chunk_file('android/app/src/main/kotlin/x/Thing.kt', $kt);
is($ktc->[0]{'name'}, 'ktPinSpot', 'a Kotlin fun is a chunk');
is($ktc->[0]{'kind'}, 'method', 'with its method kind');
is($ktc->[1]{'name'}, 'ktExprSpot', 'an expression-body fun is a chunk');
is($ktc->[1]{'end'}, 5, 'and stays on its one line');

my $cpp = "struct CppThing {\n\tint value;\n};\n\nint cppPinSpot(int a) {\n\treturn a;\n}\n";
my $cppc = subs::code_index_chunk_file('android/app/src/main/cpp/x.cpp', $cpp);
is($cppc->[0]{'name'}, 'CppThing', 'a C++ struct is a chunk');
is($cppc->[0]{'kind'}, 'class', 'with its class kind');
ok((grep { ($_->{'name'} // '') eq 'cppPinSpot' && $_->{'kind'} eq 'function' } @$cppc),
	'a C++ function is a chunk');

my $ino = "#define FW_FLAG 1\n\nvoid fwPinSpot() {\n\t// body\n}\n";
my $inoc = subs::code_index_chunk_file('jw/watch.ino', $ino);
is($inoc->[0]{'name'}, 'FW_FLAG', 'a firmware #define is a chunk');
is($inoc->[0]{'kind'}, 'define', 'with the define kind');
is($inoc->[0]{'end'}, 1, 'and no body');
ok((grep { ($_->{'name'} // '') eq 'fwPinSpot' && $_->{'kind'} eq 'function' } @$inoc),
	'a firmware function is a chunk');

# A forward declaration (`sub name;`) has no body; hundreds of them in the
# Manager name map were one chunk each with no content.
my $fwd = "sub declaredOnly;\nsub realOne {\n\treturn 1;\n}\n";
my $fwdc = subs::code_index_chunk_file('lib/JawnOS/Manager/Declarations.pm', $fwd);
is(scalar @$fwdc, 1, 'a Perl forward declaration is not its own chunk');
is($fwdc->[0]{'name'}, 'realOne', 'the real sub is still a chunk');

# The default surface now includes the engine (Rust) and public/js, with
# vendor/generated trees pruned so a plain-words ask can reach that code.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $js_dir = join('/', 'public', 'js');
	make_path("$tmp/engine/src", "$tmp/$js_dir/manager", "$tmp/$js_dir/vendor",
		"$tmp/engine/crates/jawnql-types/src", "$tmp/engine/crates/jawn-web/src",
		"$tmp/engine/crates/jawn-video/src", "$tmp/engine/crates/jawn-audio-core/src",
		"$tmp/jw", "$tmp/jt", "$tmp/jp/alarmclock",
		"$tmp/android/app/src/main/java/x", "$tmp/android/app/src/test/java/x", "$tmp/android/app/build/generated");
	write_file("$tmp/engine/src/x.rs", "pub fn rustPinSpot() {}\n");
	write_file("$tmp/engine/crates/jawnql-types/src/x.rs", "pub fn jawnqlPinSpot() {}\n");
	write_file("$tmp/engine/crates/jawn-web/src/x.rs", "pub fn webPinSpot() {}\n");
	write_file("$tmp/engine/crates/jawn-video/src/x.rs", "pub fn videoPinSpot() {}\n");
	write_file("$tmp/engine/crates/jawn-audio-core/src/x.rs", "pub fn audioPinSpot() {}\n");
	write_file("$tmp/jw/watch.ino", "void watchPinSpot() {}\n");
	write_file("$tmp/jt/panel.ino", "void panelPinSpot() {}\n");
	write_file("$tmp/jp/alarmclock/clock.ino", "void clockPinSpot() {}\n");
	write_file("$tmp/android/app/src/main/java/x/App.java", "public class AppPinSpot {\n}\n");
	write_file("$tmp/android/app/build/generated/Gen.java", "public class GenPinSpot {\n}\n");
	write_file("$tmp/android/app/src/test/java/x/AppTest.java", "public class AppTestPinSpot {\n}\n");
	write_file("$tmp/jt/lv_conf.h", "#define LV_FONT_DEFAULT 1\n");
	write_file("$tmp/$js_dir/manager/app.js", "function appPinSpot() { return 1; }\n");
	write_file("$tmp/$js_dir/vendor/v.js", "function vendorPinSpot() { return 1; }\n");
	write_file("$tmp/$js_dir/" . 'jquery-ui' . '.js', "function jqueryPinSpot() { return 1; }\n");
	my $found = subs::code_index_chunks($tmp, undef);
	my %names = map { ($_->{'name'} // '') => 1 } @$found;
	ok($names{'rustPinSpot'}, 'the default surface indexes engine Rust');
	ok($names{'jawnqlPinSpot'}, 'the jawnql engine crate is indexed');
	ok($names{'webPinSpot'}, 'the web engine crate is indexed');
	ok($names{'videoPinSpot'}, 'the video engine crate is indexed');
	ok($names{'audioPinSpot'}, 'the audio engine crate is indexed');
	ok($names{'watchPinSpot'}, 'the jw firmware watch is indexed');
	ok($names{'panelPinSpot'}, 'the jt firmware panel is indexed');
	ok($names{'clockPinSpot'}, 'the jp firmware alarm clock is indexed');
	ok($names{'AppPinSpot'}, 'the Android app Java is indexed');
	ok($names{'AppTestPinSpot'}, 'tests stay in the coding index');
	ok(!$names{'GenPinSpot'}, 'android build output stays out');
	ok(!$names{'LV_FONT_DEFAULT'}, 'the LVGL config header macros stay out');
	ok($names{'appPinSpot'}, 'and public/js app code');
	ok(!$names{'vendorPinSpot'}, 'while vendor JS stays out');
	ok(!$names{'jqueryPinSpot'}, 'and jquery stays out');
}

# --- the words line ----------------------------------------------------------
my $wc = subs::code_index_chunk_file('lib/JawnOS/CompanionMenu.pm',
	"# Show the companion menu.\nsub thejawnCompanionMenuShow {\n\treturn 'right-click the menu';\n}\n");
like($wc->[0]{'words'}, qr/\bcompanion\b/, 'the camelCase symbol expands to words');
like($wc->[0]{'words'}, qr/\bmenu\b/, 'the path and doc words are there');
like($wc->[0]{'words'}, qr/\bright\b/, 'a string literal from the body is included');
like($wc->[0]{'text'}, qr/^lib\/JawnOS\/CompanionMenu\.pm sub \S+\nwords: /m,
	'the words line follows the header, which carries no line numbers');
is_deeply([subs::_code_index_words('thejawnCompanionMenuShow')],
	['thejawn', 'companion', 'menu', 'show'], 'camelCase splits into its humps');

# Regional comments: a comment 60 lines away still feeds a long function.
my $reg = "// The menu offers Active Calm Idle modes.\n\nvar filler = 1;\n\nfunction statusMenu() {\n\tvar pad = '" . ('x' x 420) . "';\n\treturn 'Set as number 1 position';\n}\n";
my $rc = subs::code_index_chunk_file('public/js/status.js', $reg);
like($rc->[0]{'words'}, qr/\bcalm\b/, 'a non-contiguous regional comment feeds a long function');
like($rc->[0]{'words'}, qr/\bposition\b/, 'a phrase literal contributes its words');

# A short wrapper does not borrow a distant region's words.
my $short = "// The menu offers Active Calm Idle modes.\n\nvar filler = 1;\n\nfunction tinyMenu() {\n\treturn true;\n}\n";
my $sc = subs::code_index_chunk_file('public/js/status.js', $short);
unlike($sc->[0]{'words'}, qr/\bcalm\b/, 'a short function does not inherit a distant regional comment');
like($sc->[0]{'words'}, qr/\btiny\b/, 'but it still carries its own symbol words');

# A short function with an adjacent doc uses that doc.
my $adj = "# The pinned spot menu.\nfunction smallThing() {\n\treturn 'x';\n}\n";
my $ad = subs::code_index_chunk_file('public/js/adj.js', $adj);
like($ad->[0]{'words'}, qr/\bpinned\b/, 'an adjacent doc is used even for a short function');

# Literal filtering: keep a capitalized word or a phrase, drop DOM/code noise.
my $lit = "function statusMenu() {\n\tel.setAttribute('role', 'menuitemradio');\n\tlabel('Active');\n\tlabel('div');\n}\n";
my $lc2 = subs::code_index_chunk_file('public/js/status.js', $lit);
like($lc2->[0]{'words'}, qr/\bactive\b/, 'a capitalized literal is kept');
unlike($lc2->[0]{'words'}, qr/\bmenuitemradio\b/, 'a noise literal is dropped');
unlike($lc2->[0]{'words'}, qr/\bdiv\b/, 'a lone lowercase class literal is dropped');

my $long = "sub big {\n" . ('x' x 4000) . "\n}\n";
my $lc = subs::code_index_chunk_file('lib/Big.pm', $long);
cmp_ok(length($lc->[0]{'text'}), '<=', 1600, 'a chunk is capped at the embedder window');

# A long body also gets window chunks covering what the primary cut off,
# under suffixed names so exactly one chunk answers to the exact name.
my $tail = "sub big {\n" . (("\tmy \$x = 'padding padding padding';\n") x 80) . "\treturn 'TAILMARKER';\n}\n";
my $lw = subs::code_index_chunk_file('lib/Big.pm', $tail);
ok(scalar @{$lw} >= 3, 'a long function gets window chunks past the primary');
is($lw->[0]{'name'}, 'big', 'the primary chunk keeps the exact symbol name');
like($lw->[-1]{'name'}, qr/^big~\d+$/, 'window chunks carry a suffixed name');
like($lw->[-1]{'text'}, qr/TAILMARKER/, 'the last window carries the tail the primary cut');
is($lw->[-1]{'end'}, 83, 'the last window ends at the function end');
is(scalar(grep { $_->{'name'} eq 'big' } @{$lw}), 1,
	'exactly one chunk answers to the exact name (read-by-symbol stays unambiguous)');
cmp_ok(length($lw->[-1]{'text'}), '<=', 1600, 'a window chunk is capped at the embedder window too');

# --- the hash and the pure cosine -------------------------------------------
is(subs::code_index_text_hash('abc'), subs::code_index_text_hash('abc'), 'the text hash is stable');
isnt(subs::code_index_text_hash('abc'), subs::code_index_text_hash('abd'), 'and changes with the text');
# A JSON-decoded claim-board message is a character string; Digest::SHA needs
# bytes, so a wide string hashes as its UTF-8 bytes instead of dying.
is(subs::code_index_text_hash("\x{2014}"), subs::code_index_text_hash("\xe2\x80\x94"),
	'a wide character hashes as its UTF-8 bytes');
is(subs::_code_index_cosine([1, 0], [1, 0]), 1, 'cosine of identical vectors is 1');
is(subs::_code_index_cosine([1, 0], [0, 1]), 0, 'orthogonal vectors score 0');

# --- the on/off setting -----------------------------------------------------
{
	local *subs::setting_grabber = sub { return $_[0]{'setting'} eq 'coding_semantic' ? 'on' : undef };
	ok(subs::code_index_enabled(), 'on enables the tool');
	local *subs::setting_grabber = sub { return $_[0]{'setting'} eq 'coding_semantic' ? 'off' : undef };
	ok(!subs::code_index_enabled(), 'off disables it');
	local *subs::setting_grabber = sub { return undef };
	ok(!subs::code_index_enabled(), 'an unset value is off');
}

{
	local *subs::setting_grabber = sub { return undef };
	ok(!subs::code_index_prompt_enabled(), 'the prompt block is off when unset');
	local *subs::setting_grabber = sub { return $_[0]{'setting'} eq 'coding_semantic_prompt' ? 'on' : undef };
	ok(subs::code_index_prompt_enabled(), 'coding_semantic_prompt enables the block');
	local *subs::setting_grabber = sub { return $_[0]{'setting'} eq 'coding_semantic' ? 'on' : undef };
	ok(!subs::code_index_prompt_enabled(), 'the tool switch does not enable the block');
}

# --- query shaping and the lexical score ------------------------------------
my $task = "Add a test for the menu. Do not commit. Right-click the companion menu to show the overlay. Make sure it works.";
my $shaped = subs::_code_index_query_text($task);
like($shaped, qr/right-click/i, 'the substantive sentence survives shaping');
unlike($shaped, qr/Add a test/i, 'the meta sentence is dropped');
unlike($shaped, qr/Do not commit/i, 'the commit instruction is dropped');
unlike($shaped, qr/make sure/i, 'and the make-sure instruction');

my @terms = subs::_code_index_query_terms('show companion menu');
ok(subs::_code_index_lexical_score(\@terms, 'companion menu show', 'lib/x.pm', 'x') > 0.9,
	'a chunk whose words match scores high');
is(subs::_code_index_lexical_score(\@terms, 'unrelated words', 'lib/y.pm', 'y'), 0,
	'a chunk with none scores zero');

like(read_file("$root/scripts/code_index.pl"), qr/'build'/, 'the CLI can build the index');

# --- the automatic retrieval block -----------------------------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	write_file("$tmp/lib/Thing.pm", "line one\nline two\nline three\n");
	local *subs::code_index_prompt_enabled = sub { 1 };
	local *subs::code_index_query = sub {
		return { ok => 1, model => 'granite', matches => [
			{ path => 'lib/Thing.pm', start => 2, end => 3, name => 'thing', kind => 'sub', score => 0.9 },
		] };
	};
	my $ctx = subs::code_index_context('where is thing', { repo => $tmp, limit => 1 });
	like($ctx, qr/lib\/Thing\.pm:2-3/, 'the block names the hunk');
	like($ctx, qr/line two/, 'and includes the code');
	like($ctx, qr/as it stands/, 'and does not tell the agent to re-read');
	local *subs::code_index_prompt_enabled = sub { 0 };
	is(subs::code_index_context('where is thing', { repo => $tmp }), '', 'off means no block');
}

# The default block carries the whole function (10,000 chars). A range longer
# than that keeps its head and a tail; an explicit max_chars cuts a smaller one.
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	my $body = join '', map { sprintf("line %03d %s\n", $_, 'y' x 40) } 1 .. 220;
	write_file("$tmp/lib/Long.pm", $body);
	local *subs::code_index_prompt_enabled = sub { 1 };
	local *subs::code_index_query = sub {
		return { ok => 1, model => 'granite', matches => [
			{ path => 'lib/Long.pm', start => 1, end => 30, name => 'big', kind => 'sub', score => 0.9 },
		] };
	};
	my $whole = subs::code_index_context('big thing', { repo => $tmp, limit => 1 });
	unlike($whole, qr/\[trimmed\]/, 'a short range is whole');
	local *subs::code_index_query = sub {
		return { ok => 1, model => 'granite', matches => [
			{ path => 'lib/Long.pm', start => 1, end => 180, name => 'big', kind => 'sub', score => 0.9 },
		] };
	};
	my $big = subs::code_index_context('big thing', { repo => $tmp, limit => 1 });
	unlike($big, qr/\[trimmed\]/, 'a ~9,000-char range is not trimmed by default');
	like($big, qr/line 180/, 'and the whole function is there');
	my $cut = subs::code_index_context('big thing', { repo => $tmp, limit => 1, max_chars => 2000 });
	like($cut, qr/\[trimmed\]/, 'an explicit max_chars cuts a longer range');
	like($cut, qr/line 180/, 'and keeps the last line');
}

# --- build + query ranking with a stubbed embedder --------------------------
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	write_file("$tmp/lib/Menu.pm", "sub companionMenuShow {\n\treturn 'right-click the menu';\n}\n");
	write_file("$tmp/lib/Calendar.pm", "sub calendarWidget {\n\treturn 'draw the month grid';\n}\n");
	write_file("$tmp/lib/Many.pm", join('', map { "sub many_$_ {\n\treturn $_;\n}\n" } 1 .. 6));
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ], indexed_commit => 'abc',
	});
	ok($built->{'ok'}, 'the index builds with a stubbed embedder');
	# Every vector is identical, so only the lexical rerank can order the rows.
	my $found = subs::code_index_query('show the companion menu', { path => $db, limit => 2 });
	ok($found->{'ok'}, 'the query runs');
	is($found->{'matches'}[0]{'name'}, 'companionMenuShow', 'the lexical match ranks first');
	my $only = subs::code_index_query('show the companion menu', { path => $db, limit => 4, paths => ['lib/Calendar.pm'] });
	ok($only->{'ok'}, 'a path-filtered query runs');
	is(scalar @{ $only->{'matches'} || [] }, 1, 'the path filter keeps only chunks in that file');
	is($only->{'matches'}[0]{'name'}, 'calendarWidget', 'the match comes from the filtered file');
	my $none = subs::code_index_query('show the companion menu', { path => $db, limit => 4, paths => ['lib/NoSuch.pm'] });
	ok($none->{'ok'}, 'a path filter with no match still answers ok');
	is(scalar @{ $none->{'matches'} || [] }, 0, 'a path filter with no match returns no chunks');
	my $wt = subs::code_index_query('show the companion menu', { path => $db, limit => 4, paths => ['.worktrees/task/lib/Menu.pm'] });
	ok(scalar(grep { ($_->{'name'} // '') eq 'companionMenuShow' } @{ $wt->{'matches'} || [] }), 'a worktree-prefixed path filter matches the indexed path');
	my $many = subs::code_index_query('many', { path => $db, limit => 6, paths => ['lib/Many.pm'] });
	is(scalar @{ $many->{'matches'} || [] }, 6, 'a path filter lets one file fill the whole limit');
	my $many_all = subs::code_index_query('many', { path => $db, limit => 6 });
	ok(scalar(grep { ($_->{'path'} // '') eq 'lib/Many.pm' } @{ $many_all->{'matches'} || [] }) <= 4, 'an unfiltered query keeps the four-per-file cap');
}

# --- exact-name lookup ---------------------------------------------------------
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	write_file("$tmp/lib/Menu.pm", "sub companionMenuShow {\n\treturn 1;\n}\nsub other {\n\treturn 2;\n}\n");
	write_file("$tmp/lib/Dup.pm", "sub companionMenuShow {\n\treturn 3;\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ], indexed_commit => 'abc',
	});
	ok($built->{'ok'}, 'the index builds for the by-name lookup');

	my $by = subs::code_index_get_by_name({ name => 'companionMenuShow', path => $db });
	ok($by->{'ok'}, 'the by-name lookup runs');
	is(scalar @{ $by->{'matches'} }, 2, 'an exact name finds every definition of it');
	is($by->{'matches'}[0]{'path'}, 'lib/Dup.pm', 'in path order, not ranked');

	my $one = subs::code_index_get_by_name({
		name => 'companionMenuShow', path => $db, filter_path => 'lib/Menu.pm' });
	is(scalar @{ $one->{'matches'} }, 1, 'a path filter narrows to one file');
	is($one->{'matches'}[0]{'start'}, 1, 'and carries the chunk range');
	is($one->{'matches'}[0]{'end'}, 3, 'through the closing line');

	my $none = subs::code_index_get_by_name({ name => 'companion', path => $db });
	is(scalar @{ $none->{'matches'} }, 0, 'a substring is not an exact name');

	my $missing = subs::code_index_get_by_name({ name => 'x', path => "$tmp/absent.db" });
	ok(!$missing->{'ok'}, 'a missing index answers ok=>0, not a death');
}

# --- FTS5 / BM25 hybrid scoring ---------------------------------------------
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	write_file("$tmp/lib/CompanionMenu.pm",
		"sub companionMenuShow {\n\treturn 'open the companion overlay';\n}\n");
	write_file("$tmp/lib/Calendar.pm",
		"sub calendarWidget {\n\treturn 'draw the month grid';\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ], indexed_commit => 'abc',
	});
	ok($built->{'ok'}, 'the index builds with a stubbed embedder');
	# Every vector is identical, so only BM25 and the lexical score can order.
	my $found = subs::code_index_query('companionMenuShow', { path => $db, limit => 2 });
	ok($found->{'ok'}, 'the hybrid query runs');
	is($found->{'matches'}[0]{'name'}, 'companionMenuShow', 'the exact name ranks first');

	SKIP: {
		skip 'this SQLite has no FTS5', 5 unless $built->{'fts'};
		my $rep = subs::code_index_report({ path => $db });
		ok($rep->{'fts_table'}, 'the build creates the chunk_fts table');
		# Drop the mirror: the query falls back to cosine + lexical.
		require DBI;
		my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '',
			{ RaiseError => 0, PrintError => 0 });
		ok($dbh, 'the index opens for the fallback probe');
		$dbh->do('drop table chunk_fts');
		$dbh->disconnect;
		my $fallback = subs::code_index_query('companionMenuShow', { path => $db, limit => 2 });
		ok($fallback->{'ok'}, 'the query still works without the mirror');
		is($fallback->{'matches'}[0]{'name'}, 'companionMenuShow',
			'and still ranks the exact name first');
		# A rows-but-no-mirror index is a schema upgrade: the tick rebuilds it
		# (vectors reused) rather than leaving the query on the fallback.
		local *subs::code_index_model = sub { 'stub' };
		ok(subs::code_index_due({ path => $db, repo => $tmp, commit => 'abc' }),
			'a missing mirror marks the index due to rebuild');
	}
}

# --- a single file can fill four slots -------------------------------------
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	my $src = "sub menuShow {\n\treturn 'companion menu';\n}\n";
	$src .= "sub helper$_ {\n\treturn $_;\n}\n" for 1 .. 4;
	write_file("$tmp/lib/Many.pm", $src);
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ], indexed_commit => 'abc',
	});
	ok($built->{'ok'}, 'the single-file index builds');
	my $found = subs::code_index_query('companion menu show', { path => $db, limit => 4 });
	is(scalar @{ $found->{'matches'} }, 4, 'one path can fill four slots');
	is($found->{'matches'}[0]{'name'}, 'menuShow', 'and the lexical match is still first');
}

# --- the default surface -----------------------------------------------------
# A plain-words first ask lands on a Manager part, a route controller or a
# shared tool, not only on Domain; the default must scan all three. The
# chunker reads code extensions only, so a template page adds nothing.
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib/JawnOS/Manager", "$tmp/lib/JawnOS/Controller",
		"$tmp/perl", "$tmp/scripts", "$tmp/templates/apps");
	write_file("$tmp/lib/JawnOS/Manager/Part99.pm", "sub manager_helper_x {\n\t1;\n}\n");
	write_file("$tmp/lib/JawnOS/Controller/thing.pm", "sub action_9999 {\n\t1;\n}\n");
	write_file("$tmp/perl/service_thing.pl", "sub service_thing {\n\t1;\n}\n");
	write_file("$tmp/scripts/tool_thing.pl", "sub tool_thing {\n\t1;\n}\n");
	write_file("$tmp/templates/apps/thing.html.ep", "sub not_a_chunk {\n\t1;\n}\n");
	my $c = subs::code_index_chunks($tmp);
	my %paths = map { $_->{'path'} => 1 } @$c;
	ok($paths{'lib/JawnOS/Manager/Part99.pm'}, 'the default covers the Manager parts');
	ok($paths{'lib/JawnOS/Controller/thing.pm'}, 'and the route controllers');
	ok($paths{'perl/service_thing.pl'}, 'and the service scripts');
	ok($paths{'scripts/tool_thing.pl'}, 'and the shared tools');
	ok(!$paths{'templates/apps/thing.html.ep'}, 'a template page is not a code chunk');
}

# --- the commit is captured before the tree is read --------------------------
# A full build can run for many minutes and the checkout may fast-forward while
# the vectors embed. The stamp must name the commit the corpus was read at, not
# the head reached by the time the build finished.
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	my $db  = "$tmp/index.db";
	my $head = 'start';
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	local *subs::_code_index_git_head = sub { return $head };
	local *subs::code_index_chunks = sub {
		# The checkout fast-forwards while the build is reading the tree.
		$head = 'end';
		return [ { id => 'x#f', path => 'x', name => 'f', kind => 'sub',
			start => 1, end => 3, words => '', text => "sub f {\n\t1;\n}\n" } ];
	};
	my $built = subs::code_index_build({ repo => $tmp, model => 'stub', path => $db });
	ok($built->{'ok'}, 'the index builds with a moving head');
	my $rep = subs::code_index_report({ path => $db });
	is($rep->{'indexed_commit'}, 'start',
		'the stamp names the commit the corpus was read at, not the head at the end');
}

# --- a chunk's vector survives a line shift ----------------------------------
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	my $file = "$tmp/lib/Shift.pm";
	write_file($file, "package Shift;\n\nsub paint {\n\t1;\n}\n\nsub paint {\n\t2;\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	my $calls = 0;
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		$calls += scalar @$texts;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $first = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => ['lib'], indexed_commit => 'abc' });
	ok($first->{'ok'} && $first->{'embedded'} > 0, 'the first build embeds the source');

	# A blank line above the symbols moves every line number and re-keys the
	# duplicate `paint` id; neither touches a symbol's text.
	write_file($file, "\n" . read_file($file));
	$calls = 0;
	my $shifted = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => ['lib'], indexed_commit => 'abc' });
	is($shifted->{'embedded'}, 0, 'a line inserted above the symbols embeds nothing');
	is($calls, 0, 'and the embedder is not called');

	# A pre-fix index stored the old header's hash. Simulate that and rebuild:
	# every vector must still be reused.
	{
		my $chunks = subs::code_index_chunks($tmp, ['lib']);
		my $dbh = subs::_code_index_db($db, 1);
		my $upd = $dbh->prepare('update chunk set text_hash = ? where id = ?');
		$upd->execute($_->{'legacy_hash'}, $_->{'id'}) for @{$chunks};
		$upd->finish;
		$dbh->disconnect;
	}
	$calls = 0;
	my $migrated = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => ['lib'], indexed_commit => 'abc' });
	is($migrated->{'embedded'}, 0, 'a pre-fix index (line-number hashes) is reused, not re-embedded');
	is($calls, 0, 'with no embedder call');
}

# --- source fingerprint and git-diff delta chunking --------------------------
# A docs-only commit leaves the fingerprint unchanged, so the tick skips; a
# source edit re-chunks only the changed file and keeps the other rows.
{
	no warnings 'once';
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $repo = tempdir(CLEANUP => 1);
	my $git = sub {
		return system('git', '-C', $repo, '-c', 'user.name=index test',
			'-c', 'user.email=email_test', @_);
	};
	$git->('init', '-q', '-b', 'main');
	make_path("$repo/lib", "$repo/docs");
	write_file("$repo/lib/A.pm", "sub aOne {\n\treturn 'one';\n}\n");
	write_file("$repo/lib/B.pm", "sub bTwo {\n\treturn 'two';\n}\n");
	$git->('add', '-A');
	is($git->('commit', '-q', '-m', 'one'), 0, 'the delta fixture commits');
	my $c1 = `git -C "$repo" rev-parse HEAD`; chomp $c1;
	local *subs::rightNow = sub { 'now' };
	local *subs::code_index_model = sub { 'stub' };
	local *subs::_semantic_normalize = sub { };
	my $embedded = 0;
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		$embedded += scalar @$texts;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$repo/index.db";
	my $built = subs::code_index_build({ repo => $repo, model => 'stub', path => $db, indexed_commit => $c1 });
	ok($built->{'ok'}, 'the git fixture builds');
	is($embedded, 2, 'both symbols embed on the first build');
	my $rep = subs::code_index_report({ path => $db });
	ok(length($rep->{'source_fingerprint'} // ''), 'the build records a source fingerprint');
	my $fp1 = $rep->{'source_fingerprint'};

	write_file("$repo/docs/notes.md", "docs only\n");
	$git->('add', '-A');
	$git->('commit', '-q', '-m', 'docs only');
	my $c2 = `git -C "$repo" rev-parse HEAD`; chomp $c2;
	ok(!subs::code_index_due({ repo => $repo, path => $db, commit => $c2 }),
		'a docs-only commit does not make the index due');

	write_file("$repo/lib/A.pm", "sub aOne {\n\treturn 'changed';\n}\n");
	$git->('add', '-A');
	$git->('commit', '-q', '-m', 'change A');
	my $c3 = `git -C "$repo" rev-parse HEAD`; chomp $c3;
	ok(subs::code_index_due({ repo => $repo, path => $db, commit => $c3 }),
		'a source change makes the index due');
	$embedded = 0;
	my $delta = subs::code_index_build({ repo => $repo, model => 'stub', path => $db, indexed_commit => $c3 });
	ok($delta->{'ok'}, 'the delta build succeeds');
	is($delta->{'embedded'}, 1, 'only the changed chunk re-embeds');
	is($delta->{'count'}, 2, 'the unchanged file stays in the index');
	my $by = subs::code_index_get_by_name({ name => 'bTwo', path => $db });
	is(scalar @{ $by->{'matches'} || [] }, 1, 'an unchanged symbol is still found');
	my $rep2 = subs::code_index_report({ path => $db });
	isnt($rep2->{'source_fingerprint'}, $fp1, 'the fingerprint moved with the source');

	# The same commit with a new job file: no code file changed, so only the
	# job chunk embeds and the code rows stay untouched.
	make_path("$repo/.git/agent-claims/jobs");
	write_file("$repo/.git/agent-claims/jobs/00000001.json", '{"id":"00000001","title":"job one","status":"open"}');
	$embedded = 0;
	my $jobonly = subs::code_index_build({ repo => $repo, model => 'stub', path => $db, indexed_commit => $c3 });
	ok($jobonly->{'ok'}, 'a job-only rebuild succeeds');
	is($jobonly->{'embedded'}, 1, 'a job-only rebuild embeds only the new job chunk');
	is($jobonly->{'count'}, 3, 'the unchanged code rows stay beside the job chunk');

	# A chunker bump must force the full walk even on the same commit (otherwise
	# the old chunks would never be re-cut and stale rows would stay).
	my $full_walks = 0;
	{
		require DBI;
		my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
		$dbh->do("update meta set v = '1' where k = 'chunker'");
		$dbh->disconnect;
		local *subs::code_index_chunks = sub {
			$full_walks++;
			return [ { id => 'lib/C.pm#cThree', path => 'lib/C.pm', name => 'cThree', kind => 'sub',
				start => 1, end => 2, words => 'c three', text => "sub cThree {\n\treturn 3;\n}\n" } ];
		};
		my $re = subs::code_index_build({ repo => $repo, model => 'stub', path => $db, indexed_commit => $c3 });
		ok($re->{'ok'}, 'a chunker bump rebuilds');
		is($full_walks, 1, 'a chunker bump takes the full walk on the same commit');
	}
}

# --- a killed build resumes from the batches already saved --------------------
# A landing refresh or a worker restart can kill the build mid-run. Each batch
# commits its vectors as it lands, so the next run embeds only the remainder.
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	my $src = "sub first {\n\treturn 'one';\n}\n"
		. "sub second {\n\treturn 'two';\n}\n"
		. "sub third {\n\treturn 'three';\n}\n";
	write_file("$tmp/lib/Resume.pm", $src);
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	my $calls = 0;
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		$calls++;
		return { ok => 0, error => 'embedder interrupted' } if $calls == 2;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $stopped = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ],
		batch => 1, indexed_commit => 'abc',
	});
	ok(!$stopped->{'ok'}, 'the interrupted build reports the embedding failure');
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 0, PrintError => 0 });
	my ($partial) = $dbh->selectrow_array('select count(*) from chunk');
	$dbh->disconnect;
	is($partial, 1, 'the first batch persisted its vector before the failure');

	$calls = 0;
	my $embedded = 0;
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		$calls++;
		$embedded += scalar @$texts;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $resumed = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ],
		batch => 1, indexed_commit => 'abc',
	});
	ok($resumed->{'ok'}, 'the resumed build succeeds');
	is($resumed->{'embedded'}, 2, 'it embeds only the two chunks the failure left');
	is($embedded, 2, 'and the embedder sees only those texts');
	is($resumed->{'count'}, 3, 'the completed index has all three chunks');
}

# --- semantic queries are recorded with agent vs human attribution ----------
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	write_file("$tmp/lib/Menu.pm", "sub companionMenuShow {\n\treturn 'right-click the menu';\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $index = "$tmp/index.db";
	my $built = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $index, paths => ['lib'], indexed_commit => 'abc',
	});
	ok($built->{'ok'}, 'the ledger fixture index builds');

	my $ldb = "$tmp/ledger.db";
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$ldb", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table code_index_calls (uuid text, machine text, minute text, query text, matches int, model text, context text, ost text, server_time text)');
	$dbh->disconnect;

	local $ENV{'JAWNOS_WHERE_DB'} = $ldb;
	local $ENV{'JAWNOS_CODE_INDEX_LOG_OFF'};
	delete $ENV{'JAWNOS_CODE_INDEX_LOG_OFF'};
	local $ENV{'JAWNOS_ORIGIN'};
	delete $ENV{'JAWNOS_ORIGIN'};
	local $ENV{'JAWNOS_AGENT'} = 'coding-agent';
	subs::code_index_query('show the companion menu', { path => $index, limit => 2 });
	subs::code_index_query('show the companion menu', { path => $index, limit => 2 });

	local $ENV{'JAWNOS_AGENT'};
	delete $ENV{'JAWNOS_AGENT'};
	subs::code_index_query('companion menu', {
		path => $index, limit => 1, origin => 'human', agent => 'pen',
	});

	my $check = DBI->connect("dbi:SQLite:dbname=$ldb", '', '', { RaiseError => 1, PrintError => 0 });
	my $rows = $check->selectall_arrayref('select query, matches, model, context from code_index_calls order by rowid', { Slice => {} });
	$check->disconnect;
	is(scalar @{$rows}, 2, 'each semantic query writes one ledger row');
	my $agent_ctx = JSON::PP->new->decode($rows->[0]{context});
	my $human_ctx = JSON::PP->new->decode($rows->[1]{context});
	is($agent_ctx->{'origin'}, 'agent', 'an agent query is tagged agent');
	is($agent_ctx->{'agent'}, 'coding-agent', 'and names the harness');
	is($human_ctx->{'origin'}, 'human', 'a person\'s query is tagged human');
	is($human_ctx->{'agent'}, 'pen', 'with the caller label when given');
	like($rows->[0]{query}, qr/companion/i, 'the ledger stores the query');
	is($rows->[0]{matches}, 1, 'and its match count');
	is($rows->[0]{model}, 'stub', 'and the index model');
}

# --- the editor's remote shell wrapper is credited to the agent -------------
# Zed over SSH runs commands through `/bin/sh -i -c exec </dev/null ...` under
# sshd-session; the editor is on the client, so the shell command line names it.
{
	local $ENV{'JAWNOS_AGENT'};
	delete $ENV{'JAWNOS_AGENT'};
	local $ENV{'JAWNOS_ORIGIN'};
	delete $ENV{'JAWNOS_ORIGIN'};
	local $ENV{'TERM_PROGRAM'};
	delete $ENV{'TERM_PROGRAM'};
	local $ENV{'TERM'} = 'zed';
	my $code = 'require "JawnOS/Domain/CodeIndex.pm"; my ($o, $a) = subs::_code_index_caller({}); print "$o/$a";';
	my $cmd = 'exec </dev/null; ' . $^X . ' -I' . $root . '/lib -e ' . "'$code'" . ' 2>/dev/null';
	open(my $fh, '-|', '/bin/sh', '-i', '-c', $cmd) or die "cannot spawn shell: $!";
	local $/;
	my $out = <$fh> // '';
	close $fh;
	is($out, 'agent/zed', 'the remote terminal wrapper is credited as agent zed');
}

# --- the chunker covers more declarations and nested braces --------------
{
	my $pm2 = "my \$helper = sub {\n\tif (1) {\n\t\treturn 2;\n\t}\n};\n";
	my $c = subs::code_index_chunk_file('lib/H.pm', $pm2);
	is($c->[0]{'name'}, 'helper', 'a my $x = sub is a chunk');
	is($c->[0]{'end'}, 5, 'the chunk ends at its closing brace, not the nested if');
	my $js2 = "export const paint = (el) => {\n\tif (el) {\n\t\treturn el;\n\t}\n};\n";
	my $jc2 = subs::code_index_chunk_file('public/js/p.js', $js2);
	is($jc2->[0]{'name'}, 'paint', 'an exported arrow function is a chunk');
	is($jc2->[0]{'end'}, 5, 'and its nested braces do not end it early');
	my $cls = "class Widget {\n\trender() {\n\t\treturn 1;\n\t}\n}\n";
	my $cc = subs::code_index_chunk_file('public/js/c.js', $cls);
	is($cc->[0]{'name'}, 'render', 'a class method is a chunk');
}

# --- the claim-board jobs join the corpus as job chunks -------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/.git/agent-claims/jobs");
	write_file("$tmp/.git/agent-claims/jobs/00000001.json", JSON::PP->new->canonical->encode({
		id => '00000001', title => 'camera shutter leaves the lens open',
		body => 'The timeout path does not stop the preview.',
		status => 'open', labels => [ 'bug', 'critical' ], paths => [ 'public/js/camera.js' ],
		parent_id => undef,
	}));
	write_file("$tmp/.git/agent-claims/jobs/00000002.json", JSON::PP->new->canonical->encode({
		id => '00000002', title => 'roadmap next slice', status => 'done',
		labels => [ 'roadmap' ], paths => [ 'docs/roadmap.md' ],
	}));
	my $jc = subs::code_index_job_chunks($tmp);
	is(scalar @$jc, 2, 'one job chunk per claim-board job');
	my ($first) = grep { $_->{'kind'} eq 'job' && $_->{'path'} eq 'job:00000001' } @$jc;
	ok($first, 'a job chunk carries kind job and the virtual job: path');
	is($first->{'id'}, 'job:00000001#00000001', 'the id names the virtual path and the job id');
	like($first->{'name'}, qr/^00000001 /, 'the name carries the job id and its title');
	like($first->{'words'}, qr/\bcamera\b/, 'the title words are indexed');
	like($first->{'words'}, qr/\bcritical\b/, 'the labels are indexed');
	like($first->{'words'}, qr/public js camera js|public/, 'the paths are indexed');
	like($first->{'text'}, qr/status: open/, 'the text carries the status line');
	like($first->{'text'}, qr/timeout path does not stop the preview/i, 'and the body');
	like($first->{'text'}, qr/labels: bug, critical/, 'and the labels line');
	ok(length($first->{'text'}) <= 1600, 'a job chunk respects the embedder window cap');
	my $sig = subs::_code_index_jobs_sig($tmp);
	like($sig, qr/00000001\.json:/, 'the job digest names the file');
	is(subs::code_index_job_chunks(tempdir(CLEANUP => 1))->[0], undef, 'a repo with no job board yields no job chunks');

	# A full build folds the job chunks in beside the code tree.
	no warnings 'once';
	make_path("$tmp/lib");
	write_file("$tmp/lib/Menu.pm", "sub companionMenuShow {\n\treturn 'open the companion overlay';\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({ repo => $tmp, model => 'stub', path => $db, indexed_commit => 'abc' });
	ok($built->{'ok'}, 'the build with the default paths succeeds');
	my $rep = subs::code_index_report({ path => $db });
	is($rep->{'jobs'}, 2, 'the report counts the job chunks');
	like($rep->{'jobs_hash'}, qr/00000001\.json:/, 'and records the job digest');
	my $found = subs::code_index_query('camera shutter lens', { path => $db, limit => 3, paths => [ 'job:00000001' ] });
	ok($found->{'ok'}, 'a job path-filtered query runs');
	is($found->{'matches'}[0]{'kind'}, 'job', 'the match is a job chunk');
	is($found->{'matches'}[0]{'path'}, 'job:00000001', 'and names the job virtual path');
}

# --- the claim-board messages join the corpus as msg chunks ----------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/.git/agent-claims/messages");
	write_file("$tmp/.git/agent-claims/messages/00000001.json", JSON::PP->new->canonical->encode({
		id => '00000001', from => 'mcp:zed/a', to => '00000002', priority => 'high',
		status => 'ack', time => 1700000000, warranty => 1701209600,
		text => 'camera shutter note: the preview does not stop',
	}));
	write_file("$tmp/.git/agent-claims/messages/00000002.json", JSON::PP->new->canonical->encode({
		id => '00000002', from => 'a', to => 'all', priority => 'emergency',
		team_id => 'web', correlation_id => 'corr-1', reply_to => '00000001',
		thread => '00000001', type => 'reply', time => 1700000100,
		text => 'broadcast about the lens',
	}));
	my $mc = subs::code_index_message_chunks($tmp);
	is(scalar @$mc, 2, 'one message chunk per claim-board message');
	my ($first) = grep { $_->{'kind'} eq 'message' && $_->{'path'} eq 'msg:00000001' } @$mc;
	ok($first, 'a message chunk carries kind message and the virtual msg: path');
	is($first->{'id'}, 'msg:00000001#00000001', 'the id names the virtual path and the message id');
	like($first->{'name'}, qr/^00000001 /, 'the name carries the message id and route');
	like($first->{'words'}, qr/\bcamera\b/, 'the text words are indexed');
	like($first->{'text'}, qr/priority: high/, 'the text carries the priority line');
	like($first->{'text'}, qr/from: mcp:zed\/a/, 'and the sender line');
	like($first->{'text'}, qr/the preview does not stop/i, 'and the message text');
	my ($second) = grep { $_->{'kind'} eq 'message' && $_->{'path'} eq 'msg:00000002' } @$mc;
	ok($second, 'the second message is its own chunk');
	like($second->{'text'}, qr/team: web/, 'a team message records its team');
	ok(length($first->{'text'}) <= 1600, 'a message chunk respects the embedder window cap');
	my $sig = subs::_code_index_messages_sig($tmp);
	like($sig, qr/00000001\.json:/, 'the message digest names the file');
	is(subs::code_index_message_chunks(tempdir(CLEANUP => 1))->[0], undef, 'a repo with no message board yields no message chunks');

	no warnings 'once';
	make_path("$tmp/lib");
	write_file("$tmp/lib/Menu.pm", "sub companionMenuShow {\n\treturn 'open the companion overlay';\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({ repo => $tmp, model => 'stub', path => $db, indexed_commit => 'abc' });
	ok($built->{'ok'}, 'the build with message chunks succeeds');
	my $rep = subs::code_index_report({ path => $db });
	is($rep->{'messages'}, 2, 'the report counts the message chunks');
	like($rep->{'messages_hash'}, qr/00000001\.json:/, 'and records the message digest');
	my $found = subs::code_index_query('camera shutter preview', { path => $db, limit => 3, paths => [ 'msg:00000001' ] });
	ok($found->{'ok'}, 'a message path-filtered query runs');
	is($found->{'matches'}[0]{'kind'}, 'message', 'the match is a message chunk');
	is($found->{'matches'}[0]{'path'}, 'msg:00000001', 'and names the message virtual path');
}

# --- a repeated query reuses its embedding; a rebuild only touches the delta
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	my $file = "$tmp/lib/Menu.pm";
	write_file($file, "sub companionMenuShow {\n\treturn 'open the companion overlay';\n}\nsub oldThing {\n\treturn 2;\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	my $calls = 0;
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		$calls++;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ], indexed_commit => 'abc',
	});
	ok($built->{'ok'}, 'the cache fixture builds');
	$calls = 0;
	subs::code_index_query('show the companion menu', { path => $db, limit => 2 });
	subs::code_index_query('show the companion menu', { path => $db, limit => 2 });
	is($calls, 1, 'a repeated query reuses the cached embedding');

	write_file($file, "sub companionMenuShow {\n\treturn 'open the companion overlay';\n}\nsub brandNew {\n\treturn 3;\n}\n");
	$calls = 0;
	my $second = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => [ 'lib' ], indexed_commit => 'def',
	});
	ok($second->{'ok'}, 'the incremental rebuild succeeds');
	is($second->{'embedded'}, 1, 'only the new symbol is embedded');
	my $rep = subs::code_index_report({ path => $db });
	is($rep->{'chunks'}, 2, 'the removed symbol is gone from the index');
	my $gone = subs::code_index_get_by_name({ name => 'oldThing', path => $db });
	is(scalar @{ $gone->{'matches'} || [] }, 0, 'the removed symbol no longer resolves');
	SKIP: {
		skip 'this SQLite has no FTS5', 2 unless $second->{'fts'};
		require DBI;
		my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
		my ($fts_n) = $dbh->selectrow_array('select count(*) from chunk_fts');
		is($fts_n, 2, 'the FTS mirror follows the delta and keeps both current symbols');
		my $idx = $dbh->selectall_arrayref("select name from sqlite_master where type='index' and name='idx_chunk_name'");
		ok(scalar @$idx, 'the name lookup index exists');
		$dbh->disconnect;
	}
}

# --- IDF weighting and reciprocal rank fusion --------------------------------
{
	no warnings 'once';
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib");
	# Query terms: widget is common, zebra is rare. Aaa matches only widget,
	# Zzz matches only zebra. With identical vectors and no FTS mirror, only
	# IDF can put the rare-term chunk first.
	write_file("$tmp/lib/Aaa.pm", "sub aaaWidget {\n\treturn 'widget';\n}\n");
	write_file("$tmp/lib/Mid.pm", "sub midWidget {\n\treturn 'widget';\n}\n");
	write_file("$tmp/lib/Top.pm", "sub topWidget {\n\treturn 'widget';\n}\n");
	write_file("$tmp/lib/Zzz.pm", "sub zzzZebra {\n\treturn 'zebra';\n}\n");
	local *subs::rightNow = sub { 'now' };
	local *subs::_semantic_normalize = sub { };
	local *subs::_semantic_embed = sub {
		my ($texts) = @_;
		return { ok => 1, dim => 2, embeddings => [ map { [1, 0] } @$texts ] };
	};
	my $db = "$tmp/index.db";
	my $built = subs::code_index_build({
		repo => $tmp, model => 'stub', path => $db, paths => ['lib'], indexed_commit => 'abc',
	});
	ok($built->{'ok'}, 'the IDF fixture builds');
	if ($built->{'fts'}) {
		require DBI;
		my $h = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
		$h->do('drop table chunk_fts');
		$h->disconnect;
	}
	my $found = subs::code_index_query('widget zebra', { path => $db, limit => 4 });
	ok($found->{'ok'}, 'the IDF query runs');
	is($found->{'matches'}[0]{'name'}, 'zzzZebra',
		'the rare-term chunk outranks the common-term chunk (IDF weight)');
	my $max = 0;
	foreach my $m ( @{ $found->{'matches'} || [] } ) {
		$max = $m->{'score'} if ($m->{'score'} // 0) > $max;
		cmp_ok($m->{'score'}, '<=', 1.0001, 'a fused score stays in 0..1');
	}
	cmp_ok($max, '>', 0, 'the fused score is positive');
}

# --- a read failure is not an empty index: stale journal / corrupt / locked --
# A killed index build leaves a hot rollback journal that a read-only query
# handle cannot replay. The old code swallowed the DBI error and reported "the
# code index is empty" (and report printed chunks:0 with an uninitialized
# $count). Classify the error, self-heal a stale journal with one read-write
# recovery open, and keep the genuine empty message for a healthy 0-row index.
{
	no warnings 'once';
	local *subs::code_index_model = sub { 'stub' };

	is(subs::_code_index_error_kind('attempt to write a readonly database'), 'recovery',
		'a readonly-recovery error is classified as recovery');
	is(subs::_code_index_error_kind('database is locked'), 'locked',
		'a live writer lock is classified as locked');
	is(subs::_code_index_error_kind('database disk image is malformed'), 'corrupt',
		'malformed storage is classified as corrupt');
	is(subs::_code_index_error_kind('file is not a database'), 'corrupt',
		'a foreign or garbage file is classified as corrupt');
	is(subs::_code_index_error_kind('some other dbi failure'), 'error',
		'an unknown error is still a read error, not empty');
	is(subs::_code_index_error_kind(''), '', 'no error string means no kind');

	my $rec = subs::_code_index_read_error('/tmp/x/code_index.db',
		'attempt to write a readonly database');
	like($rec, qr/journal recovery/i, 'the recovery hint names the journal');
	like($rec, qr{sqlite3 "/tmp/x/code_index\.db"}, 'and gives the read-write recovery command');
	like($rec, qr/readonly database/i, 'and keeps the underlying DBI error');
	unlike($rec, qr/the code index is empty/, 'a recovery error is never called empty');
	like(subs::_code_index_read_error('/tmp/x/code_index.db', 'database is locked', 'locked'),
		qr/locked by another process/i, 'the locked hint says to retry');
	like(subs::_code_index_read_error('/tmp/x/code_index.db', 'file is not a database', 'corrupt'),
		qr/rebuild the index/i, 'corruption points at a rebuild');

	# A garbage file opens lazily but every read fails: query and report must
	# return an actionable error, not the false "empty"/chunks:0.
	my $tmp = tempdir(CLEANUP => 1);
	my $bad_db = "$tmp/bad.db";
	write_file($bad_db, "this is not a sqlite database\n" x 4);
	my $q = subs::code_index_query('show the companion menu', { path => $bad_db, limit => 2 });
	ok(!$q->{'ok'}, 'an unreadable index query is not ok');
	isnt($q->{'error'}, 'the code index is empty', 'a read failure is not reported as empty');
	like($q->{'error'}, qr/not a SQLite database|rebuild the index|could not be read/i,
		'the query returns the actionable read error');
	my $rep = subs::code_index_report({ path => $bad_db });
	ok(!$rep->{'ok'}, 'report on an unreadable index is ok=>0, not a fake chunks:0');
	like($rep->{'error'}, qr/rebuild the index|not a SQLite database|could not be read/i,
		'report carries the actionable error');

	# A genuinely empty but healthy index still says "the code index is empty":
	# the error branch only fires when the read itself failed.
	my $empty_db = "$tmp/empty.db";
	my $w = subs::_code_index_db($empty_db, 1);
	ok($w, 'an empty index schema is created');
	$w->disconnect if $w;
	my $eq = subs::code_index_query('anything at all', { path => $empty_db, limit => 2 });
	ok(!$eq->{'ok'}, 'an unfiltered query on a 0-chunk index is not ok');
	is($eq->{'error'}, 'the code index is empty', 'a healthy empty index keeps the empty message');
	my $erep = subs::code_index_report({ path => $empty_db });
	ok($erep->{'ok'}, 'report on a healthy empty index is ok');
	is($erep->{'chunks'}, 0, 'and reports a real zero chunks');

	# Recovery is a safe no-op on a missing path and a healthy index.
	is(subs::_code_index_recover_stale_journal("$tmp/absent.db"), 0,
		'recovery never creates a missing index');
	is(subs::_code_index_recover_stale_journal($empty_db), 1,
		'recovery open on a healthy index succeeds');
	is(subs::code_index_report({ path => $empty_db })->{'chunks'}, 0,
		'the index is still readable after a recovery open');
}

done_testing();
