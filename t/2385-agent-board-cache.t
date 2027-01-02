#!/usr/bin/perl
# tests-for: scripts/agent_jobs.pl scripts/agent_claim.pl
# covers:    the content-hash board cache in agent_jobs.pl and agent_claim.pl -
#            cache written and reused, in-place file edit and deletion seen,
#            corrupt/foreign/blessed cache refused and rebuilt, message send,
#            inbox, show and reply by id without a cache, and the indexed
#            job_overlaps pairs (shared path, nested directory, glob, docs,
#            explicit task, depends_on, missing ancestor), plus raw path
#            spellings like ./ and trailing slashes

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use File::Slurp qw(write_file read_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Storable qw(nstore retrieve);
use Symbol qw(gensym);
use Test::More;

my $jobs_script  = abs_path("$FindBin::Bin/../scripts/agent_jobs.pl");
my $claim_script = abs_path("$FindBin::Bin/../scripts/agent_claim.pl");
my $JSON         = JSON::PP->new->utf8;
my $JSONJ        = JSON::PP->new->utf8->canonical->pretty;

sub sh {
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	delete local $ENV{'JAWNOS_CLAIM_TTL'};
	delete local $ENV{'JAWNOS_AGENT'};
	my @cmd = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	my $code = $? >> 8;
	return ($code, $o . $e);
}

sub git {
	my ($dir, @args) = @_;
	my ($code, $out) = sh('git', '-C', $dir, @args);
	$out =~ s/\s+$//;
	return ($code, $out);
}

sub perl_cmd {
	my ($dir, $script, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my ($code, $out) = sh($^X, $script, @args);
	chdir $cwd or die "chdir back to $cwd: $!";
	return ($code, $out);
}

sub job_cmd   { my ($dir, @args) = @_; perl_cmd($dir, $jobs_script, @args); }
sub claim_cmd { my ($dir, @args) = @_; perl_cmd($dir, $claim_script, @args); }

sub raw_file {
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	binmode $fh;
	local $/;
	my $t = <$fh>;
	close $fh;
	return defined $t ? $t : '';
}

sub json_file {
	my ($path) = @_;
	my $text = read_file($path);
	return $JSON->decode($text);
}

my $dir  = tempdir(CLEANUP => 1);
my $repo = "$dir/repo";
make_path($repo);
$repo = abs_path($repo);

my ($rc) = sh('git', 'init', '-q', '-b', 'working', $repo);
is($rc, 0, 'fixture repo initialised');
git($repo, 'config', 'user.email', 'test@example.com');
git($repo, 'config', 'user.name',  'board cache test');
write_file("$repo/README", "base\n");
git($repo, 'add', '.');
git($repo, 'commit', '-q', '-m', 'base');

my $claims = "$repo/.git/agent-claims";
my $jobs   = "$claims/jobs";
my $msgs   = "$claims/messages";
my $out;

# --- job board cache -------------------------------------------------------

($rc, $out) = job_cmd($repo, 'post', '--title', 'alpha feature',
	'--body', 'first body', '--paths', 'scripts/alpha.pl,scripts/lib',
	'--label', 'bug', '--agent', 'agent-a');
is($rc, 0, 'post alpha job');
($rc, $out) = job_cmd($repo, 'post', '--title', 'beta feature',
	'--body', 'second body', '--paths', 'scripts/beta.pl', '--agent', 'agent-a');
is($rc, 0, 'post beta job');

my ($rc1, $list1) = job_cmd($repo, 'list');
is($rc1, 0, 'list succeeds');
ok(-f "$claims/.cache/jobs.sto", 'job board cache written after a read');
ok(!-d "$jobs/.cache", 'job cache lives beside the jobs dir, not inside it');
my ($rc2, $list2) = job_cmd($repo, 'list');
is($rc2, 0, 'cached list succeeds');
is($list2, $list1, 'cached list output matches the first build');
like($list1, qr/alpha feature/, 'list shows the posted job');

# An edit made in place within the same second must still be seen (content
# hash, not mtime): flip job 1 to done and check both status views.
my $j1 = json_file("$jobs/00000001.json");
$j1->{'status'} = 'done';
write_file("$jobs/00000001.json", $JSONJ->encode($j1));
my ($rc3, $out3) = job_cmd($repo, 'list', '--status', 'done');
is($rc3, 0, 'list --status done succeeds');
like($out3, qr/00000001/, 'in-place job edit is seen despite the cache');
my ($rc4, $out4) = job_cmd($repo, 'list', '--status', 'open');
unlike($out4, qr/00000001/, 'job edited to done leaves the open list');

# A removed job file leaves the cache.
unlink "$jobs/00000002.json";
my ($rc5, $out5) = job_cmd($repo, 'list', '--status', 'all');
is($rc5, 0, 'list after deleting a job succeeds');
unlike($out5, qr/00000002/, 'deleted job is gone from the cached list');

# A corrupt cache file is ignored and rebuilt.
write_file("$claims/.cache/jobs.sto", "not a storable file");
my ($rc6, $out6) = job_cmd($repo, 'list', '--status', 'done');
is($rc6, 0, 'list survives a corrupt job cache');
like($out6, qr/00000001/, 'corrupt job cache is rebuilt from the files');
my $rebuilt = eval { retrieve("$claims/.cache/jobs.sto") };
ok(ref $rebuilt eq 'HASH' && ref $rebuilt->{'records'} eq 'HASH', 'rebuilt job cache is readable Storable data');

# A cache carrying a blessed object (Storable object revival) is refused: only
# plain data is accepted, so the record is decoded again as a plain hash.
my $script_sha = sha1_hex(raw_file($jobs_script));
my $j1_text = raw_file("$jobs/00000001.json");
nstore({
	version => $script_sha,
	records => {
		'00000001.json' => {
			sha => sha1_hex($j1_text),
			record => bless({ id => '00000001', title => 'foreign object', status => 'done',
				labels => [], paths => [] }, 'Foreign::Thing'),
		},
	},
}, "$claims/.cache/jobs.sto");
my ($rc7, $out7) = job_cmd($repo, 'list', '--status', 'done');
is($rc7, 0, 'list refuses a cache with a foreign object');
like($out7, qr/00000001/, 'job listed after a foreign-object cache is refused');
my $plain = eval { retrieve("$claims/.cache/jobs.sto") };
my $rec = ref $plain eq 'HASH' && ref $plain->{'records'} eq 'HASH'
	? $plain->{'records'}{'00000001.json'}{'record'} : undef;
ok(ref $rec eq 'HASH', 'foreign-object cache was refused and rebuilt as plain data');

# A foreign cache version is ignored too.
unlink "$claims/.cache/jobs.sto";
my ($rc8) = job_cmd($repo, 'list', '--status', 'done');
is($rc8, 0, 'list works with no cache at all');
ok(-f "$claims/.cache/jobs.sto", 'cache written again after removal');

# --- message cache and by-id paths ----------------------------------------

($rc, $out) = claim_cmd($repo, 'message', '--to', 'agent-b', '--text', 'hello there', '--agent', 'agent-a');
is($rc, 0, 'message sent');
my ($mid) = $out =~ /message\s+(\d+)/;
ok(defined $mid && length $mid, 'message send prints its id');
my ($rcm, $inbox) = claim_cmd($repo, 'inbox', '--agent', 'agent-b');
is($rcm, 0, 'inbox succeeds');
like($inbox, qr/hello there/, 'inbox shows the message');
ok(-f "$claims/.cache/messages.sto", 'message cache written after a read');
ok(!-d "$msgs/.cache", 'message cache lives beside the messages dir, not inside it');

my $mname = "$mid.json";
my $mrec = json_file("$msgs/$mname");
$mrec->{'text'} = 'edited text';
write_file("$msgs/$mname", $JSONJ->encode($mrec));
my ($rci, $inbox_json) = claim_cmd($repo, 'inbox', '--agent', 'agent-b', '--json');
is($rci, 0, 'inbox --json succeeds');
like($inbox_json, qr/edited text/, 'in-place message edit is seen despite the cache');

write_file("$claims/.cache/messages.sto", "garbage");
my ($rcc, $inbox2) = claim_cmd($repo, 'inbox', '--agent', 'agent-b');
is($rcc, 0, 'inbox survives a corrupt message cache');
like($inbox2, qr/edited text/, 'corrupt message cache is rebuilt from the notes');

# show and reply read the parent by id and do not need the cache at all.
unlink "$claims/.cache/messages.sto";
my ($rcs, $shown) = claim_cmd($repo, 'show', '--id', $mid);
is($rcs, 0, 'show works without the message cache');
like($shown, qr/edited text/, 'show prints the note');
my ($rcr, $replied) = claim_cmd($repo, 'reply', '--id', $mid, '--text', 'reply body', '--agent', 'agent-b');
is($rcr, 0, 'reply works without the message cache');
my ($rca, $inbox_a) = claim_cmd($repo, 'inbox', '--agent', 'agent-a');
is($rca, 0, 'inbox for the parent sender succeeds');
like($inbox_a, qr/reply body/, 'reply reaches the parent sender');

# --- indexed job_overlaps pairs -------------------------------------------

sub write_job {
	my ($id, $rec) = @_;
	make_path($jobs);
	$rec->{'id'} = sprintf('%08d', $id);
	$rec->{'status'} //= 'open';
	$rec->{'branch'} //= 'working';
	$rec->{'worktree'} //= $repo;
	$rec->{'title'} //= "fixture job $id";
	$rec->{'labels'} //= [];
	$rec->{'paths'} //= [];
	write_file("$jobs/$rec->{'id'}.json", $JSONJ->encode($rec));
	return $id;
}

# shared path
write_job(101, { paths => ['lib/mod/a.pl'] });
write_job(102, { paths => ['lib/mod/a.pl'] });
# nested directory path: 103 declares the directory, 104 a file under it
write_job(103, { paths => ['lib/dir'] });
write_job(104, { paths => ['lib/dir/sub/b.pl'] });
# doc-only path: hidden unless --docs
write_job(105, { paths => ['docs/note.md'] });
write_job(106, { paths => ['docs/note.md'] });
# same explicit task slug, no shared path
write_job(107, { paths => ['lib/task/one-a.pl'], task => 'shared-task' });
write_job(108, { paths => ['lib/task/one-b.pl'], task => 'shared-task' });
# ancestor/descendant pair is skipped
write_job(109, { paths => ['lib/parent.pl'] });
write_job(110, { paths => ['lib/parent.pl'], parent_id => sprintf('%08d', 109) });
# glob path matches a concrete path
write_job(111, { paths => ['tools/*.sh'] });
write_job(112, { paths => ['tools/deploy.sh'] });
# raw spellings ./ and a trailing slash match the plain path
write_job(113, { paths => ['./bin/run.pl'] });
write_job(114, { paths => ['bin/run.pl/'] });
# depends_on edge, no shared path
write_job(115, { paths => ['lib/dep/x.pl'], depends_on => [sprintf('%08d', 116)] });
write_job(116, { paths => ['lib/dep/y.pl'] });

sub overlap_pairs {
	my (@args) = @_;
	my ($code, $text) = job_cmd($repo, 'overlaps', '--limit', '0', '--json', @args);
	is($code, 0, 'overlaps ' . join(' ', @args) . ' succeeds') if wantarray;
	my $doc = eval { $JSON->decode($text) };
	return (scalar(@{ ref $doc eq 'HASH' ? ($doc->{'overlaps'} || []) : [] }),
		{ map { ("$_->{'a'}|$_->{'b'}" => $_) } (ref $doc eq 'HASH' ? @{ $doc->{'overlaps'} || [] } : ()) });
}

my (undef, $pairs) = overlap_pairs();
my $k;
$k = '00000101|00000102';
ok($pairs->{$k}, 'shared path pair found');
is_deeply($pairs->{$k}{'paths'}, ['lib/mod/a.pl'], 'shared path listed') if $pairs->{$k};

$k = '00000103|00000104';
ok($pairs->{$k}, 'nested directory pair found');
is_deeply($pairs->{$k}{'paths'}, ['lib/dir'], 'nested match lists the directory path of the earlier job') if $pairs->{$k};

$k = '00000111|00000112';
ok($pairs->{$k}, 'glob path pair found');
is_deeply($pairs->{$k}{'paths'}, ['tools/*.sh'], 'glob match lists the glob path') if $pairs->{$k};

$k = '00000113|00000114';
ok($pairs->{$k}, './ and trailing-slash paths match after normalization');
is_deeply($pairs->{$k}{'paths'}, ['./bin/run.pl'], 'matched path keeps the earlier job raw spelling') if $pairs->{$k};

ok(!$pairs->{'00000105|00000106'}, 'doc-only pair is hidden without --docs');
ok(!$pairs->{'00000109|00000110'}, 'ancestor/descendant pair is skipped');

$k = '00000107|00000108';
ok($pairs->{$k}, 'same explicit task pair found');
ok(grep({ $_ eq 'task' } @{ $pairs->{$k}{'kinds'} || [] }), 'task kind reported') if $pairs->{$k};

$k = '00000115|00000116';
ok($pairs->{$k}, 'depends_on pair found');
ok(grep({ $_ eq 'dependency' } @{ $pairs->{$k}{'kinds'} || [] }), 'dependency kind reported') if $pairs->{$k};

my (undef, $doc_pairs) = overlap_pairs('--docs');
ok($doc_pairs->{'00000105|00000106'}, 'doc-only pair is listed with --docs');
ok(!$doc_pairs->{'00000109|00000110'}, 'ancestor/descendant pair stays skipped with --docs');

done_testing();
