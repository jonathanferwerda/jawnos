# tests-for: scripts/where.pl lib/JawnOS/Routes/ perl/help/
# covers:    a fixture for const declarations and pruning, the misses and the
#            leads they print, the name map and its drift, the tool shelf,
#            --outline, and the body's character budget

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Cwd qw(getcwd);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/where.pl";

# The locator records every lookup in the live database. A test that runs it must
# not write into the house ledger; the one test that checks the row turns this off
# for itself and points JAWNOS_WHERE_DB at a fixture.
local $ENV{'JAWNOS_WHERE_LOG_OFF'} = 1;

sub where {
	my @args = @_;
	my $err  = gensym;
	my $pid  = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# --- a fixture: JS const declarations and generated-tree pruning -----------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/public/js", "$tmp/jt", "$tmp/jw/.pio/build",
		"$tmp/android/app/src/main/java/x", "$tmp/android/app/build/generated");
	write_file("$tmp/android/app/src/main/java/x/Probe.java",
		"public class ProbeJava {\n\tpublic static void probeJavaMethod() {\n\t}\n}\n");
	write_file("$tmp/android/app/build/generated/Probe.java",
		"public class ProbeJavaGenerated {\n}\n");
	write_file("$tmp/public/js/app.js", <<'JS');
function plainOne() {
}
const probeConst = function (x) {
	return x;
};
JS
	write_file("$tmp/jw/sketch.ino", "void probe_fn() {\n}\n");
	write_file("$tmp/jw/.pio/build/dup.cpp", "void probe_fn() {\n}\n");
	write_file("$tmp/jw/big_model.h", "#define probe_big 1\n" . ('x' x 140000) . "\n");
	write_file("$tmp/public/js/jquery.js", "function probe_vendored() {\n}\n");
	# The deck is scanned before the watch, and the mention scan is capped:
	# a flag the deck mentions often used to hide the watch's declaration.
	write_file("$tmp/jt/deck.ino", "static bool probe_flag = false;\n"
		. join('', map { "probe_flag = $_;\n" } 1 .. 10));
	write_file("$tmp/jw/watch.ino", "static bool probe_flag = false;\n");

	my (undef, $out) = where('--root', $tmp, 'probeConst');
	like($out, qr{^probeConst\tpublic/js/app\.js:3$}m, 'a const-function is a declaration');

	(undef, $out) = where('--root', $tmp, 'probe_fn');
	like($out, qr{^probe_fn\tjw/sketch\.ino:1$}m, 'the sketch that defines it');
	unlike($out, qr{\.pio|dup\.cpp}, 'the build copy is pruned');

	(undef, $out) = where('--root', $tmp, 'probe_flag');
	like($out, qr{^probe_flag\tjw/watch\.ino:1$}m,
		'a firmware bool is a declaration, even when an earlier tree mentions it more');
	like($out, qr{^probe_flag\tjt/deck\.ino:1$}m, 'and every tree that declares it is named');

	my ($code) = where('--root', $tmp, 'probe_big');
	is($code, 1, 'a generated header over the size cap is skipped');

	($code) = where('--root', $tmp, 'probe_vendored');
	is($code, 1, 'a vendored library is skipped');

	(undef, $out) = where('--root', $tmp, 'probeJavaMethod');
	like($out, qr{^probeJavaMethod\tandroid/app/src/main/java/x/Probe\.java:2$}m,
		'a Java method in android/ is a declaration');
	my ($jgen) = where('--root', $tmp, 'ProbeJavaGenerated');
	is($jgen, 1, 'android build output is pruned');
}

# --- a named job row outranks the prose that spells it apart ----------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/perl", "$tmp/lib/JawnOS/Domain");
	write_file("$tmp/perl/jobs.pl", <<'PL');
my @slow_loops = (
	{ name => 'probe phrase sync', first => 5, every => 60 },
);
PL
	write_file("$tmp/lib/JawnOS/Domain/Noise.pm",
		join('', map { "# probe phrase comment $_\n" } 1 .. 20));

	my ($code, $out) = where('--root', $tmp, 'probe_phrase');
	is($code, 0, 'a guessed phrase resolves');
	like($out, qr{^  perl/jobs\.pl:2:.*name => .probe phrase sync}m,
		'a named job row survives a run of prose mentions');
	my $job_at   = index($out, 'perl/jobs.pl:2:');
	my $prose_at = index($out, 'Noise.pm:1:');
	ok($job_at >= 0 && ($prose_at < 0 || $job_at < $prose_at),
		'and prints before the comments that merely spell it');
}

# --- a name nobody has -----------------------------------------------------
{
	my ($code, $out, $err) = where('xyzzy_plugh');
	is($code, 1, 'an unknown name exits 1');
	is($out, '', 'and prints no hit when no name is near');
	like($err, qr/no xyzzy_plugh/, 'and says which name');
}

# --- a miss that is a typo names the sub that was meant --------------------
{
	my ($code, $out) = where('guide_find_targt');
	is($code, 1, 'a one-edit typo is still a miss');
	like($out, qr{^  near\tguide_find_target\tlib/JawnOS/Manager/Part29\.pm:\d+$}m,
		'and the near line is the sub that was meant');
	is(scalar(grep { /^\s+near\t/ } split /\n/, $out), 1,
		'a conclusive typo is not padded with guesses');
}

# --- a miss that is a guessed name answers with the words it shares --------
{
	my ($code, $out) = where('advert_crew');
	is($code, 1, 'a name that is not in the tree is a miss');
	like($out, qr{^  near\tadvert_get\tperl/crew\.pl:\d+$}m,
		'the real names that share its word come first');
	cmp_ok(scalar(grep { /^\s+near\t/ } split /\n/, $out), '<=', 3,
		'at most three leads');
}

# --- the printed file agrees with Index.pm ---------------------------------
{
	my $index = read_file("$root/lib/JawnOS/Manager/Index.pm");
	my ($name, $part) = $index =~ /'([A-Za-z_]\w*)'\s*=>\s*'(JawnOS\/Manager\/Part\d+\.pm)'/;
	ok($name && $part, 'Index.pm has an entry to check');

	my ($code, $out) = where('--terse', $name);
	is($code, 0, "$name resolves");
	like($out, qr{\Qlib/$part\E:\d+}, 'to the part the map names');
	unlike($out, qr/map drift/, 'with no drift reported for a healthy map');
}

# --- a map that has drifted is reported, not believed ----------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib/JawnOS/Manager");
	write_file("$tmp/lib/JawnOS/Manager/Index.pm", <<'PM');
package JawnOS::Manager::Index;
our %SUB = (
	'mapped_elsewhere' => 'JawnOS/Manager/Part01.pm',
);
1;
PM
	write_file("$tmp/lib/JawnOS/Manager/Part01.pm", "package Manager;\n\nsub other_thing {\n}\n\n1;\n");
	write_file("$tmp/lib/JawnOS/Manager/Part02.pm", "package Manager;\n\nsub mapped_elsewhere {\n}\n\n1;\n");

	my ($code, $out) = where('--root', $tmp, 'mapped_elsewhere');
	is($code, 0, 'a drifted name still resolves');
	like($out, qr{Part02\.pm:3}, 'where the sub really is');
	like($out, qr/map drift: lib\/JawnOS\/Manager\/Part01\.pm/,
		'and the map is named as drifted');

	my (undef, $out2) = where('--root', $tmp, 'other_thing');
	like($out2, qr{Part01\.pm:3}, 'a sub missing from the map is still found');
}

# --- a function in perl/ or scripts/ is in scope ---------------------------
{
	my ($code, $out) = where('coding_prompt');
	is($code, 0, 'a function in perl/ resolves');
	like($out, qr{^coding_prompt\tperl/help/code_02_runtime\.pl:\d+$}m, 'to the file that defines it');
}

# --- every lib/ subdirectory is in scope, not a list of remembered ones ---
{
	# This sub lives in Sco/, which a hand-kept list of globs had left out: the
	# scan walks lib/ whole, so a module added next year is already home.
	my ($code, $out) = where('music_root');
	is($code, 0, 'a sub in lib/JawnOS/Sco/ resolves');
	like($out, qr{^music_root\tlib/JawnOS/Sco/Hold\.pm:(\d+)$}m,
		'to its module, outside the Manager and Domain maps');

	my ($line) = $out =~ /^music_root\tlib\/JawnOS\/Sco\/Hold\.pm:(\d+)$/m;
	my @src = split /\n/, read_file("$root/lib/JawnOS/Sco/Hold.pm");
	like($src[$line - 1], qr/^\s*sub\s+music_root\b/, 'the line is the sub');
}

# --- the shareable tool shelf ----------------------------------------------
{
	my ($code, $out) = where('cpuspy');
	is($code, 0, 'a probe resolves by its bare name');
	like($out, qr{^cpuspy\tscripts/tools/cpuspy\.py:1$}m, 'to its script');
	like($out, qr{^  answers: .*burning a core}m, 'with what the catalog says it answers');
	like($out, qr{^  example: \./scripts/tools/cpuspy\.py 3 15$}m,
		'and how to run it');

	(undef, $out) = where('pid-io.py');
	like($out, qr{^pid-io\tscripts/tools/pid-io\.py:1$}m, 'an extension is optional');

	(undef, $out) = where('scripts/tools/wav-stat.pl');
	like($out, qr{^wav-stat\tscripts/tools/wav-stat\.pl:1$}m,
		'a path resolves to the same row');

	(undef, $out) = where('--terse', 'cpuspy');
	is($out, "scripts/tools/cpuspy.py:1\n", '--terse keeps only file:line');

	my ($list_code, $list) = where('--tools');
	is($list_code, 0, '--tools lists the shelf');
	like($list, qr{^tool::cpuspy\tscripts/tools/cpuspy\.py:1\t.*core}m,
		'one line per probe, with its answer');
	like($list, qr{^tool::wav-stat\t}m, 'including a Perl probe');
	like($list, qr{^tool::audio-watch\t}m, 'including a shell probe');
	like($list, qr{^tool::mixer-test\t}m, 'including the handset probe');

	(undef, $list) = where('--tools', 'audio');
	like($list, qr{^tool::audio-watch\t}m, 'a pattern narrows the shelf');
	unlike($list, qr{^tool::cpuspy\t}m, 'and leaves the rest out');

	my ($empty_code, $empty_out, $empty_err) = where('--tools', 'no_such_tool_anywhere');
	is($empty_code, 1, 'a tool pattern that matches nothing exits 1');
	is($empty_out, '', 'and prints nothing');
	like($empty_err, qr/no tool matches no_such_tool_anywhere/, 'and says what did not match');
}

# --- --outline lists a file's declarations ---------------------------------
{
	my ($code, $out) = where('--outline', 'lib/JawnOS/Domain/Format.pm');
	is($code, 0, 'an outline resolves');
	like($out, qr{^\d+\tsub path_name$}m, 'with the line and kind of a declaration');

	my ($js_code, $js_out) = where('--outline', 'public/js/manager/websocket/02_heartbeat_and_reload.js');
	is($js_code, 0, 'a JavaScript outline resolves too');
	like($js_out, qr{^\d+\tfunction jawnosRevisionArrived$}m, 'and names the functions');

	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/templates");
	write_file("$tmp/templates/probe.html.ep", <<'EP');
<div id="probe_root">
	<button type="button" id="probe_go" hint="Go">Go</button>
	<%= include 'probe_partial', n => 1 %>
	<div id="<%= $dynamic_id %>"></div>
	<script>
		var html = '<div id="script_only"></div>';
	</script>
</div>
EP

	my ($ep_code, $ep_out) = where('--root', $tmp, '--outline', 'templates/probe.html.ep');
	is($ep_code, 0, 'a Mojo template outline resolves');
	like($ep_out, qr{^1\tid probe_root$}m, 'an element id is an anchor');
	like($ep_out, qr{^2\tid probe_go$}m, 'and a control id on a shared line');
	like($ep_out, qr{^2\thint Go$}m, 'with the control label');
	like($ep_out, qr{^3\tpartial probe_partial$}m, 'and an include');
	unlike($ep_out, qr/dynamic_id/, 'a template expression is not a stable anchor');
	unlike($ep_out, qr/script_only/, 'and neither is an id inside a script block');

	my (undef, $page_out) = where('--outline', 'templates/apps/gallery.html.ep');
	like($page_out, qr{^\d+\tid gallery$}m, 'a real page names its root id');

	my ($name_code, $name_out, $name_err) = where('--outline', 'guide_find_target');
	is($name_code, 1, '--outline on a name is refused');
	is($name_out, '', 'with no outline printed');
	like($name_err, qr/--outline reads a file/,
		'and says the flag wants a file, which is the mistake behind it');
}

# --- the body has a character budget as well as a line budget --------------
{
	my (undef, $out) = where('--body-chars', 300, 'jawnosAgentsPanel');
	cmp_ok(length($out), '<', 400, 'a small character budget bounds the body');
	like($out, qr{^  \.\.\.$}m, 'and marks the cut');
}

# --- the source-list cache is rebuilt when a directory changes -------------
# The locator keeps the walked file lists in <git-common-dir>/jawnos-cache: a
# file added after the first lookup is still found (its directory's mtime
# invalidates the list), a removed file is gone, an ignored build tree is not
# scanned, and a tree without git (the fixture blocks above) walks as before.
{
	my $git = '';
	for my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		if (-x "$dir/git") { $git = "$dir/git"; last }
	}
	SKIP: {
		skip 'git is required', 10 unless length $git;
		my $tmp = tempdir(CLEANUP => 1);
		make_path("$tmp/lib/JawnOS/Manager", "$tmp/lib/JawnOS/Domain", "$tmp/public/js/build");
		write_file("$tmp/.gitignore", "build/\n");
		write_file("$tmp/lib/JawnOS/Manager/Index.pm",
			"our %SUB = (\n\t'probe_helper' => 'JawnOS/Manager/Part01.pm',\n);\n1;\n");
		write_file("$tmp/lib/JawnOS/Domain/Loader.pm", <<'PERL');
our %DOMAIN_MODULE;
$DOMAIN_MODULE{$_} = 'JawnOS::Domain::Probe' for qw(probe_domain_sub);
1;
PERL
		write_file("$tmp/lib/JawnOS/Manager/Part01.pm",
			"package JawnOS::Manager::Part01;\nsub probe_helper {\n\treturn 1;\n}\n1;\n");
		write_file("$tmp/lib/JawnOS/Domain/Probe.pm",
			"package subs;\nsub probe_domain_sub {\n\treturn 1;\n}\n1;\n");
		write_file("$tmp/public/js/build/hidden.js", "function probe_ignored_fn() {\n}\n");
		my $grun = sub {
			my @a = @_;
			local %ENV = %ENV;
			delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
			my $old = getcwd();
			chdir($tmp) or die "chdir $tmp: $!";
			my $rc = system({ $git } $git, @a);
			chdir($old);
			return $rc >> 8;
		};
		is($grun->('init', '-q', '-b', 'working'), 0, 'git fixture initialised');
		$grun->('config', 'user.email', 'test@example.com');
		$grun->('config', 'user.name', 'where git test');
		$grun->('add', '.');
		is($grun->('commit', '-q', '-m', 'base'), 0, 'git fixture committed');
		my ($code, $out) = where('--root', $tmp, 'probe_helper');
		is($code, 0, 'a mapped helper resolves and builds the source-list cache');
		like($out, qr{^Manager::probe_helper\tlib/JawnOS/Manager/Part01\.pm:2$}m,
			'named with its file and line');
		like(join(' ', glob("$tmp/.git/jawnos-cache/where-*.sto")), qr/where-[0-9a-f]+\.sto/,
			'the cache file lives under the git common dir');
		# untracked and not ignored: appears after the first lookup
		write_file("$tmp/lib/JawnOS/Domain/Fresh.pm",
			"package JawnOS::Domain::Fresh;\nsub probe_fresh_sub {\n\treturn 1;\n}\n1;\n");
		($code, $out) = where('--root', $tmp, 'probe_fresh_sub');
		is($code, 0, 'a file added after the first lookup is found');
		like($out, qr{^probe_fresh_sub\tlib/JawnOS/Domain/Fresh\.pm:2$}m,
			'and its declaration resolves');
		unlink "$tmp/lib/JawnOS/Domain/Fresh.pm";
		my ($gone) = where('--root', $tmp, 'probe_fresh_sub');
		is($gone, 1, 'a removed file is gone from the next lookup');
		(undef, $out) = where('--root', $tmp, 'probe_domain_sub');
		like($out, qr{^subs::probe_domain_sub\tlib/JawnOS/Domain/Probe\.pm:2$}m,
			'a mapped domain sub resolves in the cached tree');
		my ($ign) = where('--root', $tmp, 'probe_ignored_fn');
		is($ign, 1, 'an ignored build-tree file is not scanned');
		my ($miss) = where('--root', $tmp, 'probe_not_there_anywhere');
		is($miss, 1, 'a name nothing declares still misses');
	}
}

done_testing();
