# tests-for: lib/JawnOS/Domain/File.pm
# covers:    The intro/intro_job and window_share cache contexts are shared across
#            devices, so the Minion detector, the HTTP player and a phone all read
#            the same row; every other cache context stays on its device.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use JSON::PP ();
use RepoSource;

my $root = repo_root();
# Define the Sereal wrappers before File.pm is compiled: its cache code
# calls them as barewords, so they must exist at compile time.
package subs;
sub encode_sereal { return JSON::PP->new->encode($_[0]) }
sub decode_sereal { return JSON::PP->new->decode($_[0]) }
package main;
require "$root/lib/JawnOS/Domain/File.pm";

package FakeResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
package main;

$subs::device = 'computer';

my (@queries, @inserts, @updates, @deletes);
local *subs::encode_sereal = sub { return JSON::PP->new->encode($_[0]) };
local *subs::decode_sereal = sub { return JSON::PP->new->decode($_[0]) };
local *subs::unformat_name = sub { return lc($_[0] // '') };
local *subs::rightNow = sub { return 1000 };
local *subs::ago_calc = sub { return 2000 };
local *subs::cache_expire_stale = sub { return 1 };
local *subs::random_string_creator = sub { return 'uuid' };
local *subs::setting_grabber = sub { return '' };
local *subs::database_grabber = sub { return (undef, undef, undef) };
local *subs::db_insert = sub { my ($table, $row) = @_; push @inserts, { %{$row} }; return 1 };
local *subs::db_update = sub { my ($table, $row, $where) = @_; push @updates, { %{$row}, %{$where} }; return 1 };
local *subs::db_delete = sub { my ($table, $params) = @_; push @deletes, { %{$params} }; return 1 };

# --- read -------------------------------------------------------------------
local *subs::db_select_simple = sub {
	my ($table, $fields, $params) = @_;
	push @queries, { params => { %{$params} }, fields => $fields };
	return FakeResult->new([{ uuid => 'row1', data => subs::encode_sereal({ ok => 1 }), warranty => '9', server_time => 10, timestamp => 10 }]);
};
my $intro = subs::cache_get({ app => 'music', context => 'intro', subcontext => 'key' });
is(ref $intro, 'HASH', 'the intro row decodes');
is($intro->{'ok'}, 1, 'and carries its value');
ok(!exists $queries[-1]{'params'}{'device'}, 'the intro read asks every device');
subs::cache_get({ app => 'music', context => 'subtitle_job', subcontext => 'key' });
ok(!exists $queries[-1]{'params'}{'device'}, 'the subtitle job read asks every device');
subs::cache_get({ app => '__president', context => 'window_share', subcontext => 'key' });
ok(!exists $queries[-1]{'params'}{'device'}, 'the shared-window read asks every device');

subs::cache_get({ app => 'music', context => 'file_information', subcontext => 'key' });
is($queries[-1]{'params'}{'device'}, 'computer', 'another context stays on this device');

# --- insert -----------------------------------------------------------------
@queries = ();
local *subs::db_select_simple = sub { push @queries, { params => { %{$_[2]} } }; return FakeResult->new([]) };
subs::cache_set({ app => 'music', context => 'intro', subcontext => 'key', warranty => '-6M' }, { a => 1 });
ok(!exists $inserts[-1]{'device'}, 'a new intro row has no device');
ok(!exists $queries[-1]{'params'}{'device'}, 'and the lookup is not device-scoped');
subs::cache_set({ app => 'music', context => 'subtitle_job', subcontext => 'key', warranty => '-2h' }, { a => 1 });
ok(!exists $inserts[-1]{'device'}, 'a new subtitle job row has no device');
ok(!exists $queries[-1]{'params'}{'device'}, 'and its lookup is not device-scoped');
subs::cache_set({ app => '__president', context => 'window_share', subcontext => 'key', warranty => '-2h' }, { host => 'tab' });
ok(!exists $inserts[-1]{'device'}, 'a new shared-window row has no device');

# --- update -----------------------------------------------------------------
@queries = ();
local *subs::db_select_simple = sub { push @queries, { params => { %{$_[2]} } }; return FakeResult->new([{ uuid => 'row1' }]) };
subs::cache_set({ app => 'music', context => 'intro', subcontext => 'key', warranty => '-6M' }, { b => 2 });
ok(!exists $queries[-1]{'params'}{'device'}, 'the intro update is not device-scoped');
ok(!exists $updates[-1]{'device'}, 'and the updated value stays shared');

# --- delete -----------------------------------------------------------------
subs::cache_delete({ app => 'music', context => 'intro', subcontext => 'key' });
ok(!exists $deletes[-1]{'device'}, 'forget deletes the intro on every device');
subs::cache_delete({ app => 'music', context => 'subtitle_job', subcontext => 'key' });
ok(!exists $deletes[-1]{'device'}, 'a subtitle job delete is shared too');
subs::cache_delete({ app => 'music', context => 'file_information', subcontext => 'key' });
is($deletes[-1]{'device'}, 'computer', 'another context deletes only this device');

# --- the source contract ----------------------------------------------------
my $file = read_file("$root/lib/JawnOS/Domain/File.pm");
like($file, qr/sub cache_context_shared/, 'the shared-context helper exists');
like($file, qr/\^\(\?:intro\(\?:_job\)\?\|subtitle_job\|window_share\|clothesline_predictor\|guide_page_result\)\$/, 'it names the intro, subtitle job, shared-window, clothesline predictor and panel result contexts');
ok(&subs::cache_context_shared('clothesline_predictor'), 'the clothesline predictor cache is shared across the machine');
ok(&subs::cache_context_shared('guide_page_result'), 'the panel page result cache is shared across the machine');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/cache_context_shared/, 'and the helper is in the domain map');


# --- a detached runner is found by its script and folder, and stopped ---------
{
	my $dir = tempdir(CLEANUP => 1);
	my $pid = fork();
	if (!defined $pid) { fail('fork'); }
	elsif ($pid == 0) {
		exec($^X, '-e', 'sleep 60', 'subtitle_generate_runner.pl', '--folder', $dir);
		exit 1;
	}
	sleep 1;
	my $found = subs::job_runner_pid('subtitle_generate_runner.pl', $dir);
	is($found, $pid, 'the runner is found by its script and folder');
	ok(subs::job_runner_stop($pid), 'and can be stopped');
	waitpid($pid, 0);
	require JawnOS::Platform::Process;
	ok(!JawnOS::Platform::Process::running($pid), 'the runner is gone');
}


done_testing();
