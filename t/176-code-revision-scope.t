# tests-for: lib/JawnOS/Domain/Generate.pm
# covers:    the code revision hashes only the code this process runs. A file
#            under .worktrees/ (an agent's second copy of the tree), .pio/build
#            or a staged release must not move the fingerprint that a connected
#            tab follows - otherwise every worktree edit re-rendered the live
#            UI and every fresh websocket worker read it all.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path getcwd);
use File::Path qw(make_path);
use File::Temp qw(tempdir);

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/Generate.pm";

# code_revision asks another domain part for the signatorial; this test loads
# one module and nothing else, so give it the one answer it needs.
{
	no warnings 'redefine';
	*subs::signatorial_designer = sub { 'test-signatorial' } unless defined &subs::signatorial_designer;
	*subs::machine_hostname = sub { 'test-host' } unless defined &subs::machine_hostname;
}

sub put {
	my ($path, $text) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print {$fh} $text;
	close $fh;
}

sub revision_in {
	my ($dir) = @_;
	my $was = getcwd();
	chdir $dir or die "chdir $dir: $!";
	$subs::code_revision_cache = undef;
	my $rev = eval { subs::code_revision() };
	my $err = $@;
	chdir $was;
	die $err if $err;
	return $rev;
}

# The same call without forgetting the cache: this is the path a running worker
# takes when the lander's asset marker moves.
sub revision_stay_in {
	my ($dir) = @_;
	my $was = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my $rev = eval { subs::code_revision() };
	my $err = $@;
	chdir $was;
	die $err if $err;
	return $rev;
}

sub version_in {
	my ($dir) = @_;
	my $was = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my $v = subs::jawn_version();
	chdir $was;
	return $v;
}

my $dir = tempdir(CLEANUP => 1);
make_path(
	"$dir/lib",
	"$dir/public/js",
	"$dir/public/js/widgets",
	"$dir/public/js/chunks",
	"$dir/.worktrees/agent-one/public/js",
	"$dir/.pio/build",
	"$dir/releases",
	"$dir/jawnos-test-abc123/public/js",
);
put("$dir/lib/thing.pm", "package thing; 1;\n");
put("$dir/VERSION", "1.2.3\n");
put("$dir/public/js/app.js", "var app = 1;\n");
put("$dir/public/js/widgets/hello.js", "var hello = 1;\n");
put("$dir/public/js/chunks/assistant.js", "jawnosChunkRegister('assistant', { mount: function () {} });\n");
put("$dir/.worktrees/agent-one/public/js/app.js", "var app = 1;\n");
put("$dir/.pio/build/firmware.js", "var fw = 1;\n");
put("$dir/releases/staged.js", "var r = 1;\n");
put("$dir/jawnos-test-abc123/public/js/app.js", "var t = 1;\n");

my $before = revision_in($dir);
is(scalar(keys %{ $before->{'parts'} }), 7, 'the revision still reports its seven parts');
ok($before->{'fingerprint'}, 'and has a fingerprint');

put("$dir/.worktrees/agent-one/public/js/app.js", "var app = 'changed in a worktree';\n");
put("$dir/.pio/build/firmware.js", "var fw = 2;\n");
put("$dir/releases/staged.js", "var r = 2;\n");
put("$dir/jawnos-test-abc123/public/js/app.js", "var t = 2;\n");
my $after_worktree = revision_in($dir);
is($after_worktree->{'fingerprint'}, $before->{'fingerprint'},
	'a worktree, build, release or test-sandbox edit does not move the fingerprint');
is($after_worktree->{'parts'}{'js'}, $before->{'parts'}{'js'},
	'and the js part the tab follows stays put');

put("$dir/public/js/app.js", "var app = 'the running tree changed';\n");
my $after_source = revision_in($dir);
isnt($after_source->{'fingerprint'}, $after_worktree->{'fingerprint'},
	'a real source edit still moves the fingerprint');
isnt($after_source->{'parts'}{'js'}, $after_worktree->{'parts'}{'js'},
	'and the js part moves with it');

put("$dir/public/js/widgets/hello.js", "var hello = 'the widget changed';\n");
my $after_widget = revision_in($dir);
isnt($after_widget->{'parts'}{'widgets'}, $after_source->{'parts'}{'widgets'},
	'a widget edit moves the widgets part');
is($after_widget->{'parts'}{'js'}, $after_source->{'parts'}{'js'},
	'and a widget edit does not move the js part');

# A classic chunk under public/js/chunks/ is its own part too, for the same
# reason: it swaps in place, so an edit must not read as a js change.
put("$dir/public/js/chunks/assistant.js", "jawnosChunkRegister('assistant', { mount: function () { return {}; } });\n");
my $after_chunk = revision_in($dir);
isnt($after_chunk->{'parts'}{'chunks'}, $after_widget->{'parts'}{'chunks'},
	'a classic chunk edit moves the chunks part');
is($after_chunk->{'parts'}{'js'}, $after_widget->{'parts'}{'js'},
	'and a classic chunk edit does not move the js part');

subtest 'an asset-only landing moves only the asset parts' => sub {
	local $ENV{'JAWNOS_ASSET_REVISION_FILE'} = "$dir/asset-marker";
	my $before = revision_in($dir);
	put("$dir/public/js/app.js", "var app = 'asset-only change';\n");
	put("$dir/VERSION", "1.2.4\n");
	put("$dir/asset-marker", "1\n");
	utime time + 2, time + 2, "$dir/asset-marker";

	my $after = revision_stay_in($dir);
	isnt($after->{'parts'}{'js'}, $before->{'parts'}{'js'}, 'the js part moves');
	is($after->{'parts'}{'server'}, $before->{'parts'}{'server'},
		'the server part stays frozen: no restart can have changed it');
	is($after->{'fingerprint'}, $before->{'fingerprint'},
		'and the running fingerprint does not pretend the server moved');
	is($after->{'commit'}, $before->{'commit'}, 'the commit stays frozen too');
	is(version_in($dir), '1.2.4',
		'the version follows the file the lander wrote, without a restart');
	is(revision_stay_in($dir), $after, 'an unchanged marker returns the cached revision');
};

done_testing();
