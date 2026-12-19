# tests-for: scripts/refresh_rate.pl
# covers:    The landing replay classifies fixture commits through the manager's
#            file map. A shell core JS change with no server change is marginal;
#            a lazy chunk, a swappable chunk and a widget are not; CSS and views
#            are not; a build tool under public/ but outside public/js/ is not
#            runtime at all; a server
#            landing is excluded even when it also touches shell JS; a tests-only
#            commit is not a product landing. The split-folder rules (manager/ and
#            keyboard/ are app, windows/ stays shell) and the human and --json
#            report shapes are pinned here, not the live history.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use JSON::PP ();

my $root = abs_path("$FindBin::Bin/..");
require "$root/scripts/refresh_rate.pl";

my $dir = tempdir(CLEANUP => 1);

sub _write {
	my ($rel, $text) = @_;
	my $path = "$dir/$rel";
	(my $parent = $path) =~ s{/[^/]+$}{};
	make_path($parent) unless -d $parent;
	open my $fh, '>', $path or die "$path: $!";
	print $fh $text;
	close $fh;
	return $path;
}

sub _git {
	system('git', '-C', $dir, @_) == 0 or die "git @_ failed";
	return;
}

sub _git_out {
	open my $fh, '-|', 'git', '-C', $dir, @_ or die "git @_: $!";
	local $/;
	my $out = <$fh>;
	close $fh;
	$out =~ s/\s+\z//;
	return $out;
}

sub _capture {
	open my $fh, '-|', @_ or die "@_: $!";
	local $/;
	my $out = <$fh>;
	close $fh;
	return $out;
}

# The map the script reads; it stays untracked so it never appears in the log.
_write('lib/JawnOS/Manager/Core1_tables_hooks.pm', <<'MAP');
package Manager;
our @manager_bundle_files = qw(
	/js/universal.js
	/js/manager/manager.js
	/js/manager/taskbar.js
	/js/manager/keyboard.js
	/js/manager/windows.js
	/js/core_app.js
	/js/lazy_app.js
	/js/layout_app.js
);
our %manager_app_scripts = (
	lazy_app => [qw(/js/lazy_app.js)],
);
our @manager_layout_files = qw(
	/js/layout_app.js
);
1;
MAP

_git('init', '-q');
_git('config', 'user.email', 'refresh-rate@test.invalid');
_git('config', 'user.name', 'Refresh Rate Test');
_git('config', 'commit.gpgsign', 'false');

my @commits;
sub _commit {
	my ($msg, @paths) = @_;
	_git('add', '--', @paths);
	_git('commit', '-q', '-m', $msg);
	push @commits, _git_out('rev-parse', 'HEAD');
	return;
}

# 1. Shell core JS, no server: marginal.
_write('public/js/universal.js', "// core shell\n");
_commit('core shell js', 'public/js/universal.js');
my $marginal_commit = $commits[-1];

# 2. Lazy app chunk, no server: not marginal.
_write('public/js/lazy_app.js', "// lazy chunk\n");
_commit('lazy app js', 'public/js/lazy_app.js');

# 3. Widget, no server: not marginal.
_write('public/js/widgets/foo.js', "// widget\n");
_commit('widget js', 'public/js/widgets/foo.js');

# 4. Swappable classic chunk, no server: product, not marginal.
_write('public/js/chunks/foo.js', "// classic chunk\n");
_commit('classic chunk js', 'public/js/chunks/foo.js');

# 5. CSS and a view, no server: not marginal.
_write('public/css/app.css', "body {}\n");
_write('templates/apps/foo.html.ep', "<div></div>\n");
_commit('style and view', 'public/css/app.css', 'templates/apps/foo.html.ep');

# 6. Server plus shell core JS: a restart, so never marginal.
_write('lib/JawnOS/Domain/Foo.pm', "package JawnOS::Domain::Foo;\n1;\n");
_write('public/js/universal.js', "// core shell\n// server landing\n");
_commit('server and shell js', 'lib/JawnOS/Domain/Foo.pm', 'public/js/universal.js');

# 7. Tests only: not a product landing.
_write('t/foo.t', "use Test::More;\nok(1);\ndone_testing;\n");
_commit('tests only', 't/foo.t');

# 8. A build tool under public/ but outside public/js/: an asset, not runtime.
_write('public/icons/sets/build.js', "// build tool\n");
_commit('icon set build tool', 'public/icons/sets/build.js');

# --- the file map ------------------------------------------------------------

my $maps = refresh_rate_maps($dir);
my $owners = refresh_rate_owners($maps);

is(refresh_rate_bucket('public/js/universal.js', $owners), 'shell_core_js',
	'a shell core file is shell_core_js');
is(refresh_rate_bucket('public/js/manager/manager/01_assistant_conversation.js', $owners), 'app_core_js',
	'a manager/ part is app, not shell');
is(refresh_rate_bucket('public/js/manager/keyboard/02_music_and_handlers.js', $owners), 'app_core_js',
	'a keyboard/ part other than the dock is app');
is(refresh_rate_bucket('public/js/manager/keyboard/01_side_dock.js', $owners), 'shell_core_js',
	'keyboard/01_side_dock.js stays shell');
is(refresh_rate_bucket('public/js/manager/taskbar.js', $owners), 'shell_core_js',
	'the taskbar clock index is shell, so a clock tick change is a floor file');
is(refresh_rate_bucket('public/js/manager/taskbar/01_inputs.js', $owners), 'app_core_js',
	'its split folder stays app, like the other shell index folders');
is(refresh_rate_bucket('public/js/manager/windows/03_stack.js', $owners), 'shell_core_js',
	'a windows/ part stays shell');
is(refresh_rate_bucket('public/js/lazy_app.js', $owners), 'lazy_js', 'a lazy chunk is lazy_js');
is(refresh_rate_bucket('public/js/layout_app.js', $owners), 'layout_js', 'a layout printer is layout_js');
is(refresh_rate_bucket('public/js/core_app.js', $owners), 'app_core_js', 'a plain core entry is app_core_js');
is(refresh_rate_bucket('public/js/widgets/foo.js', $owners), 'widget_js', 'widgets/ is widget_js');
is(refresh_rate_bucket('public/js/chunks/foo.js', $owners), 'chunk_js', 'chunks/ is chunk_js');
is(refresh_rate_bucket('public/icons/sets/build.js', $owners), 'asset_other',
	'a public/ .js outside public/js/ is asset_other');
is(refresh_rate_bucket('public/js/screensaver.js', $owners), 'other_js',
	'an unowned public/js/ .js stays other_js');
is(refresh_rate_bucket('t/fixtures/foo.js', $owners), 'test', 'a t/ .js is test, before js');
is(refresh_rate_bucket('qa/foo.js', $owners), 'test', 'a qa/ .js is test, before js');
is(refresh_rate_bucket('lib/JawnOS/Domain/Foo.pm', $owners), 'server', 'a .pm is server');
is(refresh_rate_bucket('jawn', $owners), 'server', 'the launcher is server');
is(refresh_rate_bucket('public/css/app.css', $owners), 'css', 'a .css is css');
is(refresh_rate_bucket('templates/apps/foo.html.ep', $owners), 'views', 'a view is views');
is(refresh_rate_bucket('templates/layouts/manager.html.ep', $owners), 'shell_tpl', 'the shell layout is shell_tpl');
is(refresh_rate_bucket('docs/x.md', $owners), 'prose', 'a doc is prose');

# --- the human report --------------------------------------------------------

my $human = _capture($^X, "$root/scripts/refresh_rate.pl", '--repo', $dir, '--count', '1000');
like($human, qr/refresh replay - last 1000 non-merge commits/, 'human header names the window');
like($human, qr/product landings\s+6\b/, '6 product landings');
like($human, qr/js\/shell landings\s+4\b/, '4 product landings touch JS or the shell');
like($human, qr/no-server landings\s+5\b/, '5 no-server landings');
like($human, qr/marginal refreshes\s+1\b/, '1 marginal refresh');
like($human, qr/rate \(product\)\s+16\.67%/, 'the product rate is marginal/product');
like($human, qr/rate \(no-server\)\s+20\.00%/, 'the no-server rate is marginal/no-server');
like($human, qr/floor files \(newest first\)/, 'human output lists the floor files');
like($human, qr/public\/js\/universal\.js/, 'the shell file that counted is named');

# --- the machine report ------------------------------------------------------

my @json_args = ($^X, "$root/scripts/refresh_rate.pl", '--repo', $dir, '--count', '1000', '--json');
my $json = _capture(@json_args);
my $r = JSON::PP->new->decode($json);
is($r->{'product'}, 6, 'json product count');
is($r->{'js_shell'}, 4, 'json js/shell count');
is($r->{'no_server'}, 5, 'json no-server count');
is($r->{'marginal'}, 1, 'json marginal count');
is($r->{'rate_product'}, 16.67, 'json product rate');
is($r->{'rate_no_server'}, 20, 'json no-server rate');
is($r->{'window'}{'commits_scanned'}, 8, 'json reports the commits scanned');
is($r->{'window'}{'count'}, 1000, 'json reports the requested window');
ok(!$r->{'window'}{'all'}, 'json marks a --count window, not --all');
is_deeply([ map { $_->{'file'} } @{ $r->{'floor_files'} } ],
	['public/js/universal.js'], 'one floor file, the shell file');
is($r->{'floor_files'}[0]{'landings'}, 1, 'the server landing did not add to the floor count');
is($r->{'marginal_landings'}[0]{'commit'}, $marginal_commit, 'the marginal landing is the shell-only commit');
is_deeply($r->{'marginal_landings'}[0]{'files'}, ['public/js/universal.js'],
	'the marginal landing names the shell file');
ok(!scalar(grep { $_->{'subject'} eq 'classic chunk js' } @{ $r->{'marginal_landings'} }),
	'a swappable chunk is not a marginal refresh');
ok(!scalar(grep { $_->{'subject'} eq 'icon set build tool' } @{ $r->{'marginal_landings'} }),
	'a build tool under public/ is not a marginal refresh');

my $json_again = _capture(@json_args);
is($json_again, $json, '--json output is stable across runs');

done_testing;
