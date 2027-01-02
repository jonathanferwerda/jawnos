#!/usr/bin/perl
# agent_jobs.pl - persistent agent job/issues whiteboard on the claim board.
#
# Jobs are the backlog layer beside ephemeral worktree claims. A claim answers
# "who is editing this checkout right now"; a job answers "what needs doing,
# what label does it carry, and is it open, in progress or done". Jobs persist in
# <git-common-dir>/agent-claims/jobs/ and are never removed by claim release or
# TTL pruning. Agents post bugs, risks, gaps, caveats and future work, take a
# job when they start it, link it to the active claim, and mark it completed
# after the work lands.
#
#   perl scripts/agent_jobs.pl post --title "camera shutter leaves the lens open" \
#        --body "The timeout path does not stop the preview." \
#        --label bug,critical --paths public/js/manager/camera.js --estimate 2d
#   perl scripts/agent_jobs.pl eta [--id N] [--json]
#   perl scripts/agent_jobs.pl repair-encoding [--json]
#   perl scripts/agent_jobs.pl list
#   perl scripts/agent_jobs.pl jobs --status open --label bug
#   perl scripts/agent_jobs.pl take --id 1
#   perl scripts/agent_jobs.pl complete --id 1
#
# Exit: 0 ok - 1 not found, refused or already done - 2 usage or not in git.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Digest::SHA qw(sha1_hex);
use Encode qw(decode encode FB_CROAK);
use Fcntl qw(:flock);
use File::Basename qw(basename);
use File::Path qw(make_path);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Storable qw(nstore retrieve);
use Symbol qw(gensym);
use Sys::Hostname qw(hostname);

my $DIR_NAME      = 'agent-claims';
my $JOBS_DIR_NAME = 'jobs';
my $LOCK_NAME     = '.lock';
my $CACHE_DIR     = '.cache';
my $CACHE_EXT     = '.sto';
# The cache stores records after this script's normalization, so it is keyed to
# the script's own source: any edit to this file or a normalizer it calls
# invalidates every cache with no constant to remember to bump.
my $CACHE_VERSION_CACHE;
sub cache_version {
	return $CACHE_VERSION_CACHE if defined $CACHE_VERSION_CACHE;
	my $sha = eval {
		open(my $fh, '<', __FILE__) or die;
		binmode $fh;
		local $/;
		my $src = <$fh>;
		close $fh;
		sha1_hex(defined $src ? $src : '');
	};
	$CACHE_VERSION_CACHE = defined $sha && length $sha ? $sha : 'v1';
	return $CACHE_VERSION_CACHE;
}

my $JSON     = JSON::PP->new->utf8->canonical->pretty;
my $JSON_ONE = JSON::PP->new->utf8->canonical;

# Job titles, bodies and paths are arbitrary text (em dashes, CJK, emoji).
# Give both output streams a UTF-8 layer so a character string is encoded on
# the way out instead of warning "Wide character in print". JSON written to
# files stays $JSON/$JSON_ONE (UTF-8 bytes); JSON printed to stdout uses
# $JSON_OUT, which returns characters for the layer to encode.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
my $JSON_OUT = JSON::PP->new->canonical;

my $cmd = 'list';
if (@ARGV && $ARGV[0] !~ /^-/) {
	$cmd = shift @ARGV;
}

my %opt = (
	agent  => undef,
	title  => undef,
	body   => undef,
	note   => undef,
	label  => [],
	paths  => [],
	status => undef,
	vote   => undef,
	id     => undef,
	claim  => undef,
	parent => undef,
	task   => undef,
	auto_close => 0,
	all    => 0,
	json   => 0,
	help   => 0,
	acceptance => undef,
	verify => [],
	source_ref => undef,
	order => undef,
	depends_on => [],
	generated_by => undef,
	source_hash => undef,
	prompt => undef,
	thread => undef,
	host => undef,
	roots => 0,
	depth => undef,
	exclude => undef,
	limit => undef,
	min => undef,
	file => undef,
	docs => 0,
	no_similar => 0,
	force => 0,
	estimate => undef,
	goal => undef,
	job => undef,
	worktree => undef,
);
GetOptions(
	'agent=s'       => \$opt{'agent'},
	'title=s'       => \$opt{'title'},
	'body=s'        => \$opt{'body'},
	'note=s'        => \$opt{'note'},
	'label=s@'      => \$opt{'label'},
	'paths|path=s@' => \$opt{'paths'},
	'narrow-to-claim' => \$opt{'narrow_to_claim'},
	'areas=s@'      => \$opt{'areas'},
	'status=s'      => \$opt{'status'},
	'vote=s'        => \$opt{'vote'},
	'id=s'          => \$opt{'id'},
	'claim=s'       => \$opt{'claim'},
	'parent=s'      => \$opt{'parent'},
	'task=s'        => \$opt{'task'},
	'allow-duplicate!' => \$opt{'allow_duplicate'},
	'auto-close!'   => \$opt{'auto_close'},
	'acceptance=s'  => \$opt{'acceptance'},
	'verify=s@'     => \$opt{'verify'},
	'source-ref=s'  => \$opt{'source_ref'},
	'order=i'       => \$opt{'order'},
	'depends-on=s@' => \$opt{'depends_on'},
	'generated-by=s' => \$opt{'generated_by'},
	'source-hash=s' => \$opt{'source_hash'},
	'prompt=s'      => \$opt{'prompt'},
	'thread=s'      => \$opt{'thread'},
	'host=s'        => \$opt{'host'},
	'roots'         => \$opt{'roots'},
	'depth=i'       => \$opt{'depth'},
	'exclude=s'     => \$opt{'exclude'},
	'limit=i'       => \$opt{'limit'},
	'min=i'         => \$opt{'min'},
	'file=s'        => \$opt{'file'},
	'docs'          => \$opt{'docs'},
	'no-similar'    => sub { $opt{'no_similar'} = 1 },
	'force'         => \$opt{'force'},
	'shared'        => \$opt{'shared'},
	'estimate=s'    => \$opt{'estimate'},
	'goal=s'        => \$opt{'goal'},
	'job=s'         => \$opt{'job'},
	'worktree=s'    => \$opt{'worktree'},
	'all'           => \$opt{'all'},
	'json'          => \$opt{'json'},
	'help|h'        => \$opt{'help'},
) or usage(2);

usage(0) if $opt{'help'};

# Command-line text arrives as UTF-8 bytes. Decode it to Perl characters
# before the utf8 JSON encoder sees it, or a title like "jawnql — sealed"
# is stored double-encoded as "jawnql â€” sealed" (the bytes read as
# Latin-1 characters, then encoded again). Strings already carrying the
# utf8 flag (an in-process caller) and non-UTF-8 bytes pass through.
for my $k (keys %opt) {
	my $v = $opt{$k};
	if (ref $v eq 'ARRAY') { $opt{$k} = [ map { board_text($_) } @$v ]; }
	elsif (defined $v && !ref $v) { $opt{$k} = board_text($v); }
}

my ($root, $common) = repo();
# Test seam: redirect the board root to an isolated temp board (used by the
# team feedback promotion tests through agent_teams.pl).
if (defined $ENV{'AGENT_JOBS_COMMON'} && length $ENV{'AGENT_JOBS_COMMON'} && -d $ENV{'AGENT_JOBS_COMMON'}) {
	$common = abs_path($ENV{'AGENT_JOBS_COMMON'});
}
if    ($cmd eq 'post')               { cmd_post($root, $common) }
elsif ($cmd eq 'list' || $cmd eq 'jobs') { cmd_list($root, $common) }
elsif ($cmd eq 'take')               { cmd_take($root, $common) }
elsif ($cmd eq 'status')             { cmd_status($root, $common) }
elsif ($cmd eq 'vote')               { cmd_vote($root, $common) }
elsif ($cmd eq 'delete' || $cmd eq 'remove') { cmd_delete($root, $common) }
elsif ($cmd eq 'complete' || $cmd eq 'done') { cmd_complete($root, $common) }
elsif ($cmd eq 'children')            { cmd_children($root, $common) }
elsif ($cmd eq 'tree')                { cmd_tree($root, $common) }
elsif ($cmd eq 'gate')                { cmd_gate($root, $common) }
elsif ($cmd eq 'ready')               { cmd_ready($root, $common) }
elsif ($cmd eq 'update')              { cmd_update($root, $common) }
elsif ($cmd eq 'link')                { cmd_link($root, $common) }
elsif ($cmd eq 'similar' || $cmd eq 'find') { cmd_similar($root, $common) }
elsif ($cmd eq 'overlaps' || $cmd eq 'overlap') { cmd_overlaps($root, $common) }
elsif ($cmd eq 'guard')               { cmd_guard($root, $common) }
elsif ($cmd eq 'eta')                 { cmd_eta($root, $common) }
elsif ($cmd eq 'repair-encoding')     { cmd_repair_encoding($root, $common) }
else { fail(2, "unknown command '$cmd' (want post, list, jobs, take, status, vote, delete, complete, children, tree, gate, ready, update, link, similar, overlaps, guard, eta or repair-encoding)") }

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print {$fh} <<'USAGE';
agent_jobs.pl - persistent jobs/issues on the shared claim board

  perl scripts/agent_jobs.pl post --title "TEXT" [--body "TEXT"] [--note "TEXT"]
                                    [--label bug,critical] [--label gap]
                                    [--paths a,b,c] [--task slug] [--agent ID]
                                    [--parent JOB_ID] [--auto-close] [--json]
                                    [--acceptance "DONE WHEN"] [--verify "COMMAND"]
                                    [--source-ref "DOC#SECTION"] [--order N] [--estimate 2d|1w2d|5-7d]
                                    [--depends-on JOB_ID[,JOB_ID]] [--generated-by NAME]
                                    [--source-hash HASH] [--prompt "TEXT"]
  perl scripts/agent_jobs.pl list [--status active|open|claimed|planning|building|testing|done|all]
                                    [--label NAME] [--id N] [--parent JOB_ID] [--roots]
                                    [--all] [--json]
  perl scripts/agent_jobs.pl jobs [same filters as list]
  perl scripts/agent_jobs.pl children --id N [--json]
  perl scripts/agent_jobs.pl tree --id N [--depth D] [--json]
  perl scripts/agent_jobs.pl gate --id N [--json]
  perl scripts/agent_jobs.pl ready --parent JOB_ID [--json]
  perl scripts/agent_jobs.pl update --id N [--title TEXT] [--task SLUG] [--body TEXT]
                                    [--parent JOB_ID|--parent none] [--paths a,b|--narrow-to-claim]
                                    [--acceptance TEXT] [--verify COMMAND]
                                    [--source-ref REF] [--order N] [--depends-on IDS]
                                    [--generated-by NAME] [--source-hash HASH]
                                    [--prompt TEXT] [--estimate DURATION|--estimate ""] [--json]
  perl scripts/agent_jobs.pl link --id N --thread NAME [--host HOST] [--json]
  perl scripts/agent_jobs.pl take --id N [--claim CLAIM_ID] [--status planning|building|testing]
                                     [--agent ID] [--thread NAME] [--force] [--json]
  perl scripts/agent_jobs.pl complete --id N [--agent ID] [--json]
  perl scripts/agent_jobs.pl status --id N --status open|claimed|planning|building|testing
                                     [--agent ID] [--json]
  perl scripts/agent_jobs.pl vote --id N --vote up|down|none [--agent ID] [--json]
  perl scripts/agent_jobs.pl delete --id N [--json]
  perl scripts/agent_jobs.pl similar --title "TEXT" [--body "TEXT"] [--paths a,b]
                                    [--label NAME] [--task slug] [--exclude JOB_ID]
                                    [--status active|all|...] [--all] [--limit N] [--min N] [--json]
  perl scripts/agent_jobs.pl overlaps [--status active|all|...] [--all] [--file FILE]
                                    [--docs] [--limit N] [--json]
  perl scripts/agent_jobs.pl eta [--id N] [--json]
  perl scripts/agent_jobs.pl repair-encoding [--json]
  perl scripts/agent_jobs.pl guard [--job JOB_ID | --goal "TEXT" | --title "TEXT"]
                                    [--paths a,b] [--task slug] [--agent ID]
                                    [--worktree PATH] [--claim CLAIM_ID] [--thread NAME] [--force] [--json]

similar ranks existing jobs against a probe (the same title, body, paths, labels
and task slug a post would carry) by shared paths, title words, task slug and
labels; the same check runs on every post and prints near-duplicates as a
warning so an agent can link, take or outweigh an existing job instead of
posting a second one. --no-similar skips that warning. A post with no
--parent that strongly matches an active job (score >= 80 with shared
code paths and a substantive title overlap (a same/contained long
title, or 4+ shared title words; the same task slug, generic title
words and short contained titles alone do not count) is refused instead, naming
that job: repost with --parent to nest the new work under it (or under its
parent), take the existing job, or pass --allow-duplicate for a genuinely
new top-level job. A title or body that names its owning job -- "(parent
job 00000723)", "(job 00000703)", "(702)" -- sets that parent automatically
when no --parent is given.

update --parent JOB_ID reparents a job (refused for itself or a descendant);
--parent none clears the parent, so a slice orphaned as a top-level job can
be nested under its roadmap or slice afterwards.

overlaps lists every pair of jobs that collide: shared code paths (doc-only
matches are hidden unless --docs), a direct depends_on between them, or the
same task slug. Ancestor/descendant pairs are skipped. --file narrows the
report to jobs touching one file; --status/--all choose the pool (active is
every job not done).

guard checks a slice before work starts: a matching job that is done or is
claimed by another agent/worktree/claim refuses (exit 1, names the job and
holder) unless --force; a job whose code paths are already covered by another
live claim or another agent's in-progress job also refuses (kind covered).
a matching open or own job is returned to use; when
nothing matches the answer is post (no slice exists yet). agent_claim.pl claim
calls guard, links or creates the slice, and agent_write.pl refuses a write
until the worktree claim carries a live slice.

take refuses (exit 1) a job whose code paths another live claim or another
agent's in-progress job already covers (hot, prose and test paths are ignored, a
stale claim with a gone worktree or expired pulse lease does not block), so an
agent learns before starting work instead of after. --force takes it anyway,
names the displaced holders (one message each), and prints them.

Jobs are stored in <git-common-dir>/agent-claims/jobs/, beside the ephemeral
claim files. Claims still answer who is editing which paths; jobs answer what
needs doing, what it is labelled, and whether it is open, in progress (claimed,
planning, building or testing) or done.
Labels are free-form. Common labels: bug, critical, risk, gap, caveat, job,
roadmap, follow-up. list defaults to active jobs (open and the in-progress phases); --all or
--status all includes completed jobs. take links a job to this worktree's
active claim, or to --claim ID; complete marks it done without releasing the
claim, so the normal landing/release flow still owns claim cleanup. --parent links a caveat/risk/gap/sub-job to its owning job; --auto-close marks an explicit child to close with that parent. Completion reports unresolved linked and path-overlapping caveats; only auto-close children are closed automatically.

--estimate DURATION (2h, 1w2d, 5-7d; a range takes its midpoint) stores the
planned effort as estimate_s. Completing a job records actual_s (claimed to
completed). eta reports the learned calibration: the median actual/estimate
ratio over done jobs with both values, overall and per label, and each
estimated job's suggested ETA. A roadmap's eta remaining sums its open
leaf slices' suggested ETAs. repair-encoding rewrites job files stored with
mojibake text (UTF-8 read as Latin-1 and re-encoded).
USAGE
	exit $code;
}

sub fail {
	my ($code, $msg) = @_;
	$msg =~ s/\n$//;
	print STDERR "agent_jobs: $msg\n";
	exit $code;
}

sub git_run {
	my @args = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, 'git', @args) };
	return (127, '') unless $pid;
	close $in;
	local $/;
	my $text = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	my $code = $? >> 8;
	$text =~ s/\s+$//;
	return ($code, $text, $e);
}

sub repo {
	my ($rc, $root) = git_run('rev-parse', '--show-toplevel');
	fail(2, 'not inside a git worktree') if $rc != 0 || !length $root;
	my ($crc, $common) = git_run('rev-parse', '--path-format=absolute', '--git-common-dir');
	if ($crc != 0 || $common !~ m{^/}) {
		($crc, $common) = git_run('rev-parse', '--git-common-dir');
		$common = abs_path($common) if $crc == 0 && defined $common && length $common && $common !~ m{^/};
	}
	fail(2, 'cannot find the git common dir') if $crc != 0 || !defined $common || !length $common;
	return (abs_path($root), abs_path($common));
}

sub board_dir {
	my ($common) = @_;
	my $dir = "$common/$DIR_NAME";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub jobs_dir {
	my ($board) = @_;
	my $dir = "$board/$JOBS_DIR_NAME";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub with_lock {
	my ($dir, $code) = @_;
	open(my $fh, '>>', "$dir/$LOCK_NAME")
		or fail(2, "cannot open $dir/$LOCK_NAME: $!");
	flock($fh, LOCK_EX) or fail(2, "cannot lock $dir/$LOCK_NAME: $!");
	my @result = $code->();
	close $fh;
	return @result;
}


# UTF-8 bytes from argv/env -> Perl characters (see the note at GetOptions).
sub board_text {
	my ($s) = @_;
	return $s unless defined $s && !ref $s;
	return $s if utf8::is_utf8($s);
	my $copy = "$s";
	my $d = eval { decode('UTF-8', $copy, FB_CROAK) };
	return defined $d ? $d : $s;
}

# Repair text that was UTF-8 bytes read as Latin-1/cp1252 characters and
# then encoded again (mojibake: an em dash shown as three Latin-1 chars).
# The repair only fires when the whole string round-trips: every character
# encodes back through cp1252 to bytes that are strict UTF-8 decoding to
# something different. Correctly stored text does not round-trip and is
# left alone. Up to three passes undo repeated damage.
sub board_fix_mojibake {
	my ($s) = @_;
	return $s unless defined $s && !ref $s;
	for (1 .. 3) {
		last unless $s =~ /[^\x00-\x7F]/;
		my $src = $s;
		my $bytes = eval { encode('cp1252', $src, FB_CROAK) };
		if (!defined $bytes) { my $src2 = $s; $bytes = eval { encode('iso-8859-1', $src2, FB_CROAK) }; }
		last unless defined $bytes;
		my $raw = $bytes;
		my $fixed = eval { decode('UTF-8', $raw, FB_CROAK) };
		last unless defined $fixed && $fixed ne $s;
		$s = $fixed;
	}
	return $s;
}

# Fix every string value in a decoded record; returns how many changed.
sub board_fix_deep {
	my ($v) = @_;
	my $n = 0;
	if (ref $v eq 'HASH') {
		for my $k (keys %{$v}) {
			if (ref $v->{$k}) { $n += board_fix_deep($v->{$k}); }
			elsif (defined $v->{$k}) {
				my $f = board_fix_mojibake("$v->{$k}");
				if ($f ne "$v->{$k}") { $v->{$k} = $f; $n++; }
			}
		}
	}
	elsif (ref $v eq 'ARRAY') {
		for my $e (@{$v}) {
			if (ref $e) { $n += board_fix_deep($e); }
			elsif (defined $e) {
				my $f = board_fix_mojibake("$e");
				if ($f ne "$e") { $e = $f; $n++; }
			}
		}
	}
	return $n;
}

# Every command reads the whole board, and JSON::PP needs seconds to decode
# the thousands of pretty-printed job files, so each file's decoded record is
# kept by content hash in <board>/.cache/jobs.sto. An unchanged board is read,
# hashed and served from the cache (tens of milliseconds); a file whose bytes
# changed or appeared is decoded again, and a removed file leaves the cache.
# The cache is plain Storable data and never trusted blind: a foreign version,
# unreadable file or object-carrying record is ignored and rebuilt. Living in
# the board's .cache/ rather than inside the jobs dir keeps it out of the
# <id>.json listing and leaves the directory listing and mtime the board
# watchers use untouched.
# A tampered cache file in a shared writable board dir must not revive objects
# or fire Storable thaw hooks: accept only plain data (hashes, arrays, scalars
# and JSON::PP booleans) after retrieve, otherwise ignore and rebuild.
sub cache_plain_data {
	my ($v, $depth) = @_;
	$depth = 0 unless defined $depth;
	return 0 if $depth > 32;
	return 1 if !defined $v || !ref $v;
	my $r = ref $v;
	return 1 if $r eq 'JSON::PP::Boolean';
	return 0 unless $r eq 'HASH' || $r eq 'ARRAY';
	if ($r eq 'HASH') {
		for my $k (keys %$v) {
			return 0 if ref $k;
			return 0 unless cache_plain_data($v->{$k}, $depth + 1);
		}
		return 1;
	}
	for my $e (@$v) { return 0 unless cache_plain_data($e, $depth + 1); }
	return 1;
}

sub read_dir_records {
	my ($dir, $final) = @_;
	opendir(my $dh, $dir) or return ();
	my (@names, %id_of);
	for my $name (sort readdir($dh)) {
		next unless $name =~ /^(\d+)\.json$/;
		$id_of{$name} = $1;
		push @names, $name;
	}
	closedir $dh;
	my $slug = $dir;
	$slug =~ s{/+$}{};
	my $parent = $slug;
	$parent =~ s{/[^/]+$}{};
	my ($base) = $slug =~ m{([^/]+)$};
	my $cdir = length $parent && $parent ne $slug ? "$parent/$CACHE_DIR" : "$dir/$CACHE_DIR";
	my $cache_path = "$cdir/" . (defined $base && length $base ? $base : 'records') . $CACHE_EXT;
	my $cache;
	if (-f $cache_path) {
		my $loaded = eval { retrieve($cache_path) };
		$cache = $loaded if ref $loaded eq 'HASH'
			&& ($loaded->{'version'} // '') eq cache_version()
			&& ref $loaded->{'records'} eq 'HASH'
			&& cache_plain_data($loaded);
	}
	my $old = $cache ? $cache->{'records'} : {};
	my (%records, @out);
	my $dirty = !$cache;
	for my $name (@names) {
		open(my $fh, '<', "$dir/$name") or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		next unless defined $text;
		my $sha = sha1_hex($text);
		my $hit = $old->{$name};
		my $record;
		if (ref $hit eq 'HASH' && ($hit->{'sha'} // '') eq $sha && ref $hit->{'record'} eq 'HASH') {
			$record = $hit->{'record'};
		}
		else {
			my $j = eval { $JSON_ONE->decode($text) };
			next unless ref $j eq 'HASH';
			board_fix_deep($j);
			$j->{'id'} = $id_of{$name} unless defined $j->{'id'} && length $j->{'id'};
			$final->($j) if ref $final eq 'CODE';
			$record = $j;
			$dirty = 1;
		}
		$records{$name} = { sha => $sha, record => $record };
		push @out, $record;
	}
	for my $name (keys %$old) {
		next if exists $records{$name};
		$dirty = 1;
		last;
	}
	if ($dirty && (-d $cdir || eval { make_path($cdir); 1 })) {
		my $tmp = "$cache_path.$$.tmp";
		if (eval { nstore({ version => cache_version(), records => \%records }, $tmp); 1 }) {
			rename($tmp, $cache_path) or unlink $tmp;
		}
		else {
			unlink $tmp;
		}
	}
	return @out;
}

sub read_jobs {
	my ($dir) = @_;
	return read_dir_records($dir, sub {
		my ($j) = @_;
		$j->{'labels'} = [] unless ref $j->{'labels'} eq 'ARRAY';
		$j->{'paths'} = [] unless ref $j->{'paths'} eq 'ARRAY';
	});
}

sub write_job {
	my ($dir, $j) = @_;
	my $path = "$dir/$j->{'id'}.json";
	my $tmp  = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or fail(2, "cannot write $tmp: $!");
	print $fh $JSON->encode($j);
	close($fh) or do { unlink $tmp; fail(2, "cannot close $tmp: $!") };
	unless (rename($tmp, $path)) {
		unlink $tmp;
		fail(2, "cannot rename $tmp: $!");
	}
	seq_bump($dir, $j->{'id'});
	return $path;
}

sub find_worktree_claim {
	my ($board, $root) = @_;
	opendir(my $dh, $board) or return undef;
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		open(my $fh, '<', "$board/$name") or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		my $c = eval { $JSON_ONE->decode($text // '') };
		next unless ref $c eq 'HASH';
		board_fix_deep($c);
		return $c if norm_path($c->{'worktree'} // '') eq norm_path($root);
	}
	return undef;
}

sub read_claims {
	my ($board) = @_;
	opendir(my $dh, $board) or return ();
	my @claims;
	for my $name (sort readdir($dh)) {
		next unless $name =~ /^\d+\.json$/;
		open(my $fh, '<', "$board/$name") or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		my $c = eval { $JSON_ONE->decode($text // '') };
		next unless ref $c eq 'HASH';
		board_fix_deep($c);
		$c->{'paths'} = [] unless ref $c->{'paths'} eq 'ARRAY';
		$c->{'id'} = pad_id($1) if !defined $c->{'id'} && $name =~ /^(\d+)\.json$/;
		push @claims, $c;
	}
	closedir $dh;
	return @claims;
}

sub take_path_shared {
	my ($p) = @_;
	$p = norm_path($p);
	return 1 if $p =~ /\.md$/;
	# Kept inside the sub: file-level assignments after the command dispatch
	# have not run yet when a command handler is entered.
	my @hot_exact = (
		'lib/JawnOS/Manager/Index.pm',
		'lib/JawnOS/Manager/Declarations.pm',
		'lib/JawnOS/Domain/Loader.pm',
		'perl/language.pl',
	);
	my @hot_prefix = (
		'lib/JawnOS/Routes/',
		'perl/help/topics_',
	);
	# Every test path is shared: a test-file claim does not cover a slice.
	my @hot_test = (
		qr{^t(?:/|$)},
	);
	my @prose_prefix = ('docs/', '.agents/', '.shots/');
	my @prose_exact  = ('docs', '.agents', '.shots', 'LICENSE');
	for my $e (@hot_exact) { return 1 if $p eq $e }
	for my $pre (@hot_prefix) { return 1 if index($p, $pre) == 0 }
	for my $re (@hot_test) { return 1 if $p =~ $re }
	for my $e (@prose_exact) { return 1 if $p eq $e }
	for my $pre (@prose_prefix) { return 1 if index($p, $pre) == 0 }
	return 0;
}

sub take_claim_stale {
	my ($c) = @_;
	my $wt = $c->{'worktree'};
	return 1 if defined $wt && length $wt && !-d $wt;
	my $now = time;
	my $updated = $c->{'updated'} // $c->{'started'} // 0;
	my $ttl = defined $ENV{'JAWNOS_CLAIM_TTL'} && $ENV{'JAWNOS_CLAIM_TTL'} =~ /^\d+$/
		? int($ENV{'JAWNOS_CLAIM_TTL'}) : 12 * 3600;
	return 1 if $now - $updated >= $ttl;
	if (exists $c->{'pulse'} || exists $c->{'lease_ttl'}) {
		my $lease = $c->{'lease_ttl'};
		$lease = (defined $lease && $lease =~ /^\d+$/ && $lease > 0) ? int($lease) : 3600;
		my $at = defined $c->{'pulse'} && $c->{'pulse'} =~ /^\d+$/ ? int($c->{'pulse'}) : int($updated);
		return 1 if $now - $at >= $lease;
	}
	return 0;
}

# A job still in an in-progress phase whose linked claim is gone or stale (and
# whose work has not landed, so status is not done) goes back to open, clearing
# the holder fields for the next agent. The linked Coding `thread` is cleared
# with them: the run that held the claim ended or failed, and an open job
# carrying a stale `thread` makes job_gate treat it as an active worker and
# block every slice sharing its paths. An open job left with a `thread` and no
# live claim backing it is unlinked the same way. A job carrying completion
# stamps is finished work whose status never flipped: mark it done, never
# reopen it (a leader handing out reopened completed jobs was the incident
# behind goodbye-before-return). Caller holds the board lock.
sub reconcile_stale_jobs_unlocked {
	my ($board, $jdir, $jobs, $now) = @_;
	$now = time unless defined $now;
	my (%live, %live_job);
	for my $c (read_claims($board)) {
		next if take_claim_stale($c);
		my $cid = pad_id($c->{'id'} // '');
		next unless length $cid;
		$live{$cid} = $c;
		my $jid = pad_id($c->{'job_id'} // '');
		$live_job{$jid} = 1 if length $jid;
	}
	my @reopened;
	for my $job (@{$jobs || []}) {
		next unless ref $job eq 'HASH';
		my $st = lc($job->{'status'} // 'open');
		if ($st =~ /^(?:claimed|planning|building|testing)$/) {
			my $cid = pad_id($job->{'claim_id'} // '');
			next unless length $cid;
			next if $live{$cid};
			my $completed = length($job->{'completed_at'} // '') || length($job->{'completed_by'} // '')
				|| length($job->{'completed_claim_id'} // '');
			if (!$completed) {
				$job->{'status'} = 'open';
				delete @{$job}{qw(claimed_by claimed_at claim_id worktree branch completed_by completed_at completed_claim_id auto_closed_by_job thread host thread_started_at)};
				$job->{'reopened_at'} = $now;
				$job->{'reopened_from_claim'} = $cid;
			}
			else {
				$job->{'status'} = 'done';
			}
			$job->{'updated_at'} = $now;
			write_job($jdir, $job);
			push @reopened, $job unless $completed;
			next;
		}
		# An open job whose Coding thread link is not backed by a live claim is
		# orphaned: its run ended or failed. Unlink it so job_gate stops treating
		# the dead thread as an active worker on its paths.
		if ($st eq 'open' && length($job->{'thread'} // '')) {
			my $jid = pad_id($job->{'id'} // '');
			my $cid = pad_id($job->{'claim_id'} // '');
			next if length $cid && $live{$cid};
			next if length $jid && $live_job{$jid};
			delete @{$job}{qw(thread host thread_started_at)};
			$job->{'thread_unlinked_at'} = $now;
			$job->{'updated_at'} = $now;
			write_job($jdir, $job);
			push @reopened, $job;
		}
	}
	return @reopened;
}

sub reconcile_stale_jobs {
	my ($board, $jdir) = @_;
	my @reopened;
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		@reopened = reconcile_stale_jobs_unlocked($board, $jdir, \@jobs, time);
	});
	return @reopened;
}

# The job board as a command sees it: stale jobs reconciled under the board lock
# and the reconciled records returned, so the caller does not decode the board a
# second time for the same command.
sub reconcile_and_read_jobs {
	my ($board, $jdir) = @_;
	my @jobs;
	with_lock($board, sub {
		@jobs = read_jobs($jdir);
		reconcile_stale_jobs_unlocked($board, $jdir, \@jobs, time);
	});
	return @jobs;
}

# What already covers this job's paths before it is taken: another live claim
# working on a shared code path, or another agent's in-progress job with a
# shared code path. Hot, prose and test paths are ignored, the caller's own claim
# and worktree are ignored, and a stale claim (gone worktree, expired pulse
# lease, or over ttl) does not block. A claim that opted in to shared
# co-editing does not cover either when the caller's own claim is shared, the
# same rule the claim board applies, and a job whose recorded holder claim is
# no longer live (released, expired, or gone) is an orphan and does not cover.
# Returns blocker records for take.
# Per-file claim areas (agent_claim.pl --areas path#symbol|path#start-end),
# mirrored here in miniature: areas only stop a cover/block when BOTH sides
# declare areas for the exact same concrete file and every pair is provably
# disjoint (different symbols, or non-overlapping line ranges). Anything else
# - a missing area, a symbol against a range, a glob path - covers as before.
sub job_area_parts {
	my ($spec) = @_;
	return () unless defined $spec && !ref $spec && "$spec" =~ /^([^#\s,]+)#([^#\s,]+)$/;
	my ($p, $a) = (norm_path($1), $2);
	return () if $p =~ /[*?]/;
	if ($a =~ /^[0-9-]+$/) {
		return () unless $a =~ /^(\d+)(?:-(\d+))?$/ && $1 >= 1 && (!defined $2 || $2 >= $1);
	}
	return ($p, $a);
}

sub job_split_areas {
	my (@raw) = @_;
	my @out;
	for my $r (@raw) {
		next unless defined $r;
		for my $s (split /,/, $r) {
			$s =~ s/^\s+|\s+$//g;
			next unless length $s;
			my ($p, $a) = job_area_parts($s);
			fail(2, "areas must be path#symbol or path#start-end for one file (got '$s')") unless defined $p;
			push @out, "$p#$a";
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @out;
}

sub job_claim_areas {
	my ($c) = @_;
	return (ref $c eq 'HASH' && ref $c->{'areas'} eq 'ARRAY') ? @{ $c->{'areas'} } : ();
}

sub job_areas_disjoint {
	my ($aa, $bb, $path) = @_;
	my @alist = ref $aa eq 'ARRAY' ? @$aa : ();
	my @blist = ref $bb eq 'ARRAY' ? @$bb : ();
	my $want = norm_path($path);
	my @as = map { my ($p, $a) = job_area_parts($_); (defined $p && $p eq $want) ? $a : () } @alist;
	my @bs = map { my ($p, $a) = job_area_parts($_); (defined $p && $p eq $want) ? $a : () } @blist;
	return 0 unless @as && @bs;
	for my $x (@as) {
		for my $y (@bs) {
			my $rx = ($x =~ /^(\d+)(?:-(\d+))?$/) ? [ $1, defined $2 ? $2 : $1 ] : undef;
			my $ry = ($y =~ /^(\d+)(?:-(\d+))?$/) ? [ $1, defined $2 ? $2 : $1 ] : undef;
			if ($rx && $ry) { return 0 unless $rx->[1] < $ry->[0] || $ry->[1] < $rx->[0] }
			elsif ($rx || $ry) { return 0 }
			else { return 0 if $x eq $y }
		}
	}
	return 1;
}

sub take_other_cover {
	my ($board, $job, $siblings, $agent, $worktree, $claim_id, $thread, $probe_areas, $probe_shared) = @_;
	my @jpaths = grep { defined && length } @{ $job->{'paths'} || [] };
	return () unless @jpaths;
	my $mywt = norm_path($worktree // '');
	my @claims = read_claims($board);
	my ($mine) = grep {
		defined $claim_id && length $claim_id && pad_id($_->{'id'} // '') eq pad_id($claim_id)
	} @claims;
	# A new claim has no on-disk record yet: agent_claim.pl passes the incoming
	# --shared opt-in as $probe_shared so a co-edit claim is recognised on create
	# (the stored flag still wins for an existing claim).
	my $my_shared = ($probe_shared || ($mine && $mine->{'shared'})) ? 1 : 0;
	# Declared areas win over the stored claim's: agent_claim.pl guard passes
	# the areas being claimed now, before the refreshed claim reaches disk.
	my @my_areas = (ref $probe_areas eq 'ARRAY' && @$probe_areas)
		? @$probe_areas : ($mine ? job_claim_areas($mine) : ());
	my %live_claim;
	for my $c (@claims) {
		next if take_claim_stale($c);
		my $cid = pad_id($c->{'id'} // '');
		$live_claim{$cid} = $c if length $cid;
	}
	my (@out, %seen, %seen_holder);
	for my $c (@claims) {
		my $cid = $c->{'id'} // '';
		next if defined $claim_id && length $claim_id && pad_id($cid) eq pad_id($claim_id);
		next if length $mywt && norm_path($c->{'worktree'} // '') eq $mywt;
		next if take_claim_stale($c);
		next if $my_shared && $c->{'shared'};
		my @hit;
		for my $a (@jpaths) {
			for my $b (@{ $c->{'paths'} || [] }) {
				next unless job_path_matches($a, $b);
				next if take_path_shared($a) && take_path_shared($b);
				next if norm_path($a) eq norm_path($b) && job_areas_disjoint(\@my_areas, [ job_claim_areas($c) ], $a);
				push @hit, $a unless grep { $_ eq $a } @hit;
			}
		}
		next unless @hit;
		next if $seen{"claim:$cid"}++;
		my $who = $c->{'agent'} // '';
		$seen_holder{$who . "\0" . norm_path($c->{'worktree'} // '')}++ if length $who;
		push @out, {
			kind => 'claim',
			id => $cid,
			agent => $who,
			task => ($c->{'task'} // ''),
			goal => ($c->{'goal'} // ''),
			worktree => ($c->{'worktree'} // ''),
			claim_id => $cid,
			paths => \@hit,
			reason => 'claim ' . $cid . ' (' . (length $who ? $who : 'another agent')
				. ') is already working on ' . join(', ', @hit),
		};
	}
	for my $other (@{ $siblings || [] }) {
		next unless ref $other eq 'HASH';
		my $oid = $other->{'id'} // '';
		next unless length $oid && $oid ne ($job->{'id'} // '');
		my $ost = lc($other->{'status'} // 'open');
		next if $ost eq 'done' || $ost eq 'open';
		next unless job_owner_differs($other, $agent, $worktree, $claim_id, $thread);
		my $ocid = pad_id($other->{'claim_id'} // '');
		my $holder_claim;
		if (length $ocid) {
			next unless $live_claim{$ocid};
			$holder_claim = $live_claim{$ocid};
			next if $my_shared && $live_claim{$ocid}{'shared'};
		}
		# A job with a live holder claim covers only the paths that claim
		# actually holds, not the job board's broader declared globs: a
		# wholesale exec/ or scripts/ job whose holder works one narrow file
		# must not refuse another slice on that board path.
		my @job_paths_o = @{ $other->{'paths'} || [] };
		my @other_paths = @job_paths_o;
		if ($holder_claim) {
			my @scoped = job_claim_scoped_paths(\@job_paths_o, $holder_claim->{'paths'});
			@other_paths = @scoped if @scoped;
		}
		my @hit;
		for my $a (@jpaths) {
			for my $b (@other_paths) {
				next unless job_path_matches($a, $b);
				next if take_path_shared($a) && take_path_shared($b);
				next if $holder_claim && norm_path($a) eq norm_path($b)
					&& job_areas_disjoint(\@my_areas, [ job_claim_areas($holder_claim) ], $a);
				push @hit, $a unless grep { $_ eq $a } @hit;
			}
		}
		next unless @hit;
		next if $seen{"job:$oid"}++;
		my $who = $other->{'claimed_by'} // '';
		next if $seen_holder{$who . "\0" . norm_path($other->{'worktree'} // '')};
		my $reason = "job $oid is already $ost by " . (length $who ? $who : 'another agent');
		my $narrow = $holder_claim ? job_narrow_to_claim_hint($other, $holder_claim) : '';
		$reason .= "; $narrow" if length $narrow;
		push @out, {
			kind => 'job',
			id => $oid,
			agent => $who,
			task => ($other->{'task'} // ''),
			goal => ($other->{'title'} // ''),
			worktree => ($other->{'worktree'} // ''),
			claim_id => ($other->{'claim_id'} // ''),
			paths => \@hit,
			reason => $reason,
			status => $ost,
			(length $narrow ? (narrow_hint => $narrow) : ()),
		};
	}
	return @out;
}

sub pad_id {
	my ($id) = @_;
	$id = '' unless defined $id;
	return sprintf('%08d', $id) if $id =~ /^\d+$/;
	return $id;
}

sub next_job_id {
	my ($jobs, $dir) = @_;
	my $max = 0;
	for my $j (@$jobs) {
		my $n = $j->{'id'};
		$max = $n if defined $n && $n =~ /^\d+$/ && $n > $max;
	}
	if (defined $dir && open(my $fh, '<', "$dir/.seq")) {
		my $s = <$fh>;
		close $fh;
		if (defined $s) { $s =~ s/\s+$//; $max = $s if $s =~ /^\d+$/ && $s > $max; }
	}
	return sprintf('%08d', $max + 1);
}

# Remember the highest id ever written or removed, so a deleted job's id is not
# handed to the next posted job (a parent link or history could still name it).
sub seq_bump {
	my ($dir, $id) = @_;
	return unless defined $id && $id =~ /^\d+$/;
	my $cur = 0;
	if (open(my $in, '<', "$dir/.seq")) {
		my $s = <$in>;
		close $in;
		if (defined $s) { $s =~ s/\s+$//; $cur = $s if $s =~ /^\d+$/; }
	}
	return if $cur >= $id;
	open(my $fh, '>', "$dir/.seq") or return;
	print $fh $id;
	close $fh;
}

sub default_agent {
	my $env = $ENV{'JAWNOS_AGENT'};
	return $env if defined $env && length $env;
	my $user = $ENV{'USER'} || $ENV{'LOGNAME'} || 'agent';
	my $host = eval { hostname() } || 'host';
	return "$user\@$host";
}

sub current_branch {
	my ($rc, $branch) = git_run('rev-parse', '--abbrev-ref', 'HEAD');
	return '' if $rc != 0 || !defined $branch || $branch eq 'HEAD';
	return $branch;
}

sub default_task {
	my ($root, $branch) = @_;
	my $t = defined $branch ? $branch : '';
	$t =~ s{^agent/}{};
	$t =~ s{[^A-Za-z0-9_.-]+}{-}g;
	$t =~ s{^-+|-+$}{}g;
	return $t if length $t && $t ne 'working' && $t ne 'main' && $t ne 'testing';
	my $b = basename($root);
	$b =~ s{[^A-Za-z0-9_.-]+}{-}g;
	return length $b ? $b : 'task';
}

sub norm_path {
	my ($p) = @_;
	$p = '' unless defined $p;
	$p =~ s/^\s+|\s+$//g;
	$p =~ s{^\./}{};
	$p =~ s{/+$}{};
	$p =~ s{/+}{/}g;
	return $p;
}

sub split_labels {
	my (@raw) = @_;
	my (@out, %seen);
	for my $r (@raw) {
		next unless defined $r;
		for my $x (split /,/, $r) {
			$x =~ s/^\s+|\s+$//g;
			next unless length $x;
			my $key = lc $x;
			next if $seen{$key}++;
			push @out, $x;
		}
	}
	return @out;
}

sub split_paths {
	my (@raw) = @_;
	my @out;
	for my $r (@raw) {
		next unless defined $r;
		for my $p (split /,/, $r) {
			$p = norm_path($p);
			push @out, $p if length $p;
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @out;
}

sub trim_text {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub split_verify {
	my (@raw) = @_;
	my @out;
	for my $r (@raw) {
		next unless defined $r;
		for my $line (split /\r?\n/, $r) {
			$line = trim_text($line);
			push @out, $line if length $line;
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @out;
}

sub split_job_ids {
	my (@raw) = @_;
	my @out;
	for my $r (@raw) {
		next unless defined $r;
		for my $x (split /[\s,]+/, $r) {
			$x = trim_text($x);
			next unless length $x;
			push @out, pad_id($x);
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @out;
}

sub thread_name_ok {
	my ($name) = @_;
	return defined $name && $name =~ /^[A-Za-z0-9_-]{1,80}$/ ? 1 : 0;
}

sub slice_sort {
	my $oa = (defined $a->{'order'} && $a->{'order'} =~ /^-?\d+$/) ? $a->{'order'} + 0 : 1e9;
	my $ob = (defined $b->{'order'} && $b->{'order'} =~ /^-?\d+$/) ? $b->{'order'} + 0 : 1e9;
	return $oa <=> $ob || ($a->{'id'} // '') cmp ($b->{'id'} // '');
}

sub child_jobs {
	my ($jobs, $id) = @_;
	return sort slice_sort grep { ($_->{'parent_id'} // '') eq $id } @{ $jobs || [] };
}

sub build_tree {
	my ($jobs, $id, $depth, $seen) = @_;
	$seen ||= {};
	return undef if $seen->{$id}++;
	my ($job) = grep { ($_->{'id'} // '') eq $id } @$jobs;
	return undef unless $job;
	my %copy = %{$job};
	$copy{'children'} = [];
	if ($depth > 0) {
		for my $child (child_jobs($jobs, $id)) {
			my $node = build_tree($jobs, $child->{'id'}, $depth - 1, $seen);
			push @{$copy{'children'}}, $node if $node;
		}
	}
	return \%copy;
}

my %GLOB_RE_CACHE;

sub glob_to_re {
	my ($g) = @_;
	return $GLOB_RE_CACHE{$g} if exists $GLOB_RE_CACHE{$g};
	my $re = join '', map {
		$_ eq '*' ? '.*' : $_ eq '?' ? '.' : quotemeta($_)
	} split //, $g;
	return $GLOB_RE_CACHE{$g} = qr/^$re$/;
}

# Two already-normalized paths match when equal, one is a directory prefix of
# the other, or either glob pattern covers the other.
sub job_paths_match_normed {
	my ($a, $b) = @_;
	return 0 unless length $a && length $b;
	return 1 if $a eq $b;
	my $re_a = $a =~ /[*?]/ ? glob_to_re($a) : undef;
	my $re_b = $b =~ /[*?]/ ? glob_to_re($b) : undef;
	return 1 if $re_a && $b =~ $re_a;
	return 1 if $re_b && $a =~ $re_b;
	if (!defined $re_a && !defined $re_b) {
		return 1 if index($b, $a . '/') == 0;
		return 1 if index($a, $b . '/') == 0;
	}
	return 0;
}

sub job_path_matches {
	my ($a, $b) = @_;
	return job_paths_match_normed(norm_path($a), norm_path($b));
}

# The paths of a live claim that are scoped within a job's declared paths: the
# files the holder actually works and the job itself declares. An unrelated
# worktree claim (or a path the job does not declare) contributes nothing, so
# the job's declared coverage is not hidden by a mismatched claim.
sub job_claim_scoped_paths {
	my ($declared, $claim_paths) = @_;
	my @d = grep { defined && length } @{ (ref $declared eq 'ARRAY') ? $declared : [] };
	my @c = grep { defined && length } @{ (ref $claim_paths eq 'ARRAY') ? $claim_paths : [] };
	return () unless @d && @c;
	my @scoped;
	for my $cp (@c) {
		next unless grep { job_path_matches($cp, $_) } @d;
		push @scoped, $cp unless grep { $_ eq $cp } @scoped;
	}
	return @scoped;
}

# A holder job whose declared paths are broader than its live claim paths can
# be narrowed to the claim with `update --narrow-to-claim`; return that hint
# naming the exact command when the job declares something the claim does not.
sub job_narrow_to_claim_hint {
	my ($job, $claim) = @_;
	return '' unless ref $job eq 'HASH' && ref $claim eq 'HASH';
	my @decl = grep { defined && length } @{ $job->{'paths'} || [] };
	my @scoped = job_claim_scoped_paths(\@decl, $claim->{'paths'});
	return '' unless @decl && @scoped;
	my %d = map { norm_path($_) => 1 } @decl;
	my %s = map { norm_path($_) => 1 } @scoped;
	return '' unless scalar(keys %d) != scalar(keys %s) || grep { !$s{norm_path($_)} } @decl;
	my $jid = $job->{'id'} // '?';
	my $cid = $claim->{'id'} // '?';
	return "holder job $jid declares " . join(',', @decl)
		. " but its live claim $cid holds " . join(',', @scoped)
		. "; narrow it: perl scripts/agent_jobs.pl update --id $jid --narrow-to-claim";
}

sub jobs_path_overlap {
	my ($x, $y) = @_;
	my @px = @{ $x->{'paths'} || [] };
	my @py = @{ $y->{'paths'} || [] };
	for my $a (@px) {
		for my $b (@py) {
			return 1 if job_path_matches($a, $b);
		}
	}
	return 0;
}

my %SIM_STOP = map { $_ => 1 } qw(the and for with from this that into onto of to in on at is are was were be been or by as it its an a job add fix make use new all not no via per row set get put);

sub job_tokens {
	my ($text) = @_;
	$text = defined $text ? lc "$text" : '';
	$text =~ s/[^a-z0-9_]+/ /g;
	my %seen;
	return grep { length($_) >= 3 && !$SIM_STOP{$_} && !$seen{$_}++ } split / /, $text;
}

sub norm_title {
	my ($t) = @_;
	$t = defined $t ? lc "$t" : '';
	$t =~ s/\s+/ /g;
	$t =~ s/^\s+|\s+$//g;
	return $t;
}

# How much an existing job looks like the probe (a post about to happen, or a
# search): shared paths weigh most, then title words, task slug and labels.
# Doc-only path matches (a roadmap doc every slice shares) weigh little.
sub job_similar {
	my ($jobs, $probe, $opts) = @_;
	$probe = {} unless ref $probe eq 'HASH';
	$opts  = {} unless ref $opts eq 'HASH';
	my $exclude = lc($opts->{'exclude'} // '');
	my $min     = defined $opts->{'min'} ? $opts->{'min'} : 15;
	my $limit   = (defined $opts->{'limit'} && $opts->{'limit'} =~ /^\d+$/) ? int($opts->{'limit'}) : 8;
	my @probe_paths = @{ (ref $probe->{'paths'} eq 'ARRAY') ? $probe->{'paths'} : [] };
	my %probe_labels = map { lc($_) => 1 } @{ (ref $probe->{'labels'} eq 'ARRAY') ? $probe->{'labels'} : [] };
	my $probe_task = lc($probe->{'task'} // '');
	my $probe_title = norm_title($probe->{'title'} // '');
	my %pt = map { $_ => 1 } (job_tokens($probe->{'title'}), job_tokens($probe->{'body'}));
	my @out;
	for my $j (@{$jobs || []}) {
		next unless ref $j eq 'HASH';
		my $id = $j->{'id'} // '';
		next unless length $id;
		next if length $exclude && lc($id) eq $exclude;
		my $score = 0;
		my @why;
		my @shared_paths;
		for my $a (@probe_paths) {
			for my $b (@{ $j->{'paths'} || [] }) {
				next unless job_path_matches($a, $b);
				push @shared_paths, $a unless grep { $_ eq $a } @shared_paths;
			}
		}
		if (@shared_paths) {
			my @code = grep { !/^docs\/.*\.md$/ } @shared_paths;
			my $p = @code ? (40 + 30 * (scalar(@code) - 1)) : 8;
			$p = 100 if $p > 100;
			$score += $p;
			push @why, 'paths ' . join(',', @shared_paths);
		}
		my $jt = norm_title($j->{'title'} // '');
		if (length $probe_title && length $jt) {
			if ($probe_title eq $jt) { $score += 120; push @why, 'same title'; }
			elsif (index($jt, $probe_title) >= 0 || index($probe_title, $jt) >= 0) { $score += 40; push @why, 'title contains'; }
		}
		my @jtok = job_tokens($j->{'title'});
		if (@jtok && %pt) {
			my %it = map { $_ => 1 } @jtok;
			my $shared = scalar grep { $pt{$_} } @jtok;
			my $union  = scalar(keys %pt) + scalar(keys %it) - $shared;
			my $jac = $union > 0 ? $shared / $union : 0;
			if ($shared >= 2) {
				$score += int(60 * $jac + 0.5);
				push @why, "$shared title words";
			}
		}
		if (length $probe_task && lc($j->{'task'} // '') eq $probe_task) { $score += 80; push @why, 'same task'; }
		my $lab = 0;
		for my $l (map { lc } @{ $j->{'labels'} || [] }) { $lab++ if $probe_labels{$l}; }
		if ($lab) { $score += ($lab > 3 ? 3 : $lab) * 4; push @why, 'labels'; }
		next if $score < $min;
		push @out, {
			id => $id, title => ($j->{'title'} // ''), status => ($j->{'status'} // 'open'),
			parent_id => ($j->{'parent_id'} // ''), labels => $j->{'labels'} || [],
			paths => \@shared_paths, task => ($j->{'task'} // ''), score => $score, why => \@why,
		};
	}
	@out = sort { $b->{'score'} <=> $a->{'score'} || $a->{'id'} cmp $b->{'id'} } @out;
	@out = @out[0 .. $limit - 1] if $limit > 0 && @out > $limit;
	return @out;
}

sub similar_line {
	my ($r) = @_;
	return sprintf("  %s  %-8s  (%s)  %s", $r->{'id'}, $r->{'status'}, join('; ', @{ $r->{'why'} || [] }), $r->{'title'});
}

sub job_doc_path {
	my ($p) = @_;
	$p = norm_path($p);
	return ($p =~ m{^docs/.*\.md$}) ? 1 : 0;
}

# post fills task from the branch (default_task) when --task is not passed, so two
# jobs posted from the same branch share that default. Only an explicitly
# different task slug counts as a task overlap.
sub job_task_explicit {
	my ($j) = @_;
	my $task = $j->{'task'} // '';
	return 0 unless length $task;
	my $branch = $j->{'branch'} // '';
	my $b = $branch;
	$b =~ s{^agent/}{};
	$b =~ s{[^A-Za-z0-9_.-]+}{-}g;
	$b =~ s{^-+|-+$}{}g;
	return 1 if length $b && $b ne 'working' && $b ne 'main' && $b ne 'testing' && $task ne $b;
	my $wt = norm_path($j->{'worktree'} // '');
	my $base = $wt =~ m{([^/]+)$} ? $1 : '';
	$base =~ s{[^A-Za-z0-9_.-]+}{-}g;
	return 0 if length $base && $base eq $task;
	return 1;
}

# Walk the parent chain to see whether $anc is an ancestor of $desc. Callers
# looping over pairs pass a prebuilt id => job map so the lookup is not
# rebuilt for every comparison (overlaps over the whole board is O(n^2)).
sub job_is_ancestor {
	my ($jobs, $anc, $desc) = @_;
	my $by = ref $jobs eq 'HASH' ? $jobs
		: { map { ($_->{'id'} // '') => $_ } grep { ref $_ eq 'HASH' } @{$jobs || []} };
	my $cur = $desc->{'parent_id'} // '';
	my %seen;
	while (length $cur && !$seen{$cur}++) {
		return 1 if $cur eq ($anc->{'id'} // '');
		my $p = $by->{$cur};
		last unless $p;
		$cur = $p->{'parent_id'} // '';
	}
	return 0;
}

# Every pair of jobs on the board that collides: shared code paths, a direct
# depends_on between them, or the same task slug. Ancestor/descendant pairs and
# doc-only path matches (a roadmap doc every slice shares) are skipped unless
# asked for. Used by `overlaps` and by `complete` to name path-entangled work.
sub job_overlaps {
	my ($jobs, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $include_docs = $opts->{'docs'} ? 1 : 0;
	my $status = lc($opts->{'status'} // 'active');
	my $limit = (defined $opts->{'limit'} && $opts->{'limit'} =~ /^\d+$/) ? int($opts->{'limit'}) : 50;
	my $want_path = defined $opts->{'path'} && length $opts->{'path'} ? norm_path($opts->{'path'}) : '';
	my @pool = grep { job_matches($_, $status, [], undef) } grep { ref $_ eq 'HASH' } @{$jobs || []};
	@pool = grep { !length($want_path) || grep { job_path_matches($_, $want_path) } @{ $_->{'paths'} || [] } } @pool;
	@pool = sort { ($a->{'id'} // '') cmp ($b->{'id'} // '') } @pool;
	my %by_id = map { ($_->{'id'} // '') => $_ } @pool;

	# Two jobs can only overlap through a shared path (same, nested directory
	# or a glob), a depends_on edge or the same explicit task slug, so those
	# pairs are indexed instead of comparing every pair on the board with full
	# path glob matching: that O(n^2) pass cost seconds of CPU once the board
	# held a few hundred active jobs. Paths are normalized once, and each
	# matched path is recorded on the pair, so the report never rescans path
	# lists (a roadmap doc shared by 160 jobs makes tens of thousands of pairs).
	my (@raw_paths, @norm_paths, @doc_flags, %cand, %pmatch, %index_of, %by_path, %task_group, %path_alias, @globs);
	my $add_pair = sub {
		my ($i, $k) = @_;
		return if $i == $k;
		($i, $k) = ($k, $i) if $k < $i;
		$cand{ sprintf('%09d:%09d', $i, $k) } = 1;
	};
	my $add_norm_pair = sub {
		my ($a, $na, $b, $nb) = @_;
		return if $a == $b;
		my ($u, $nu, $v, $nv) = $a < $b ? ($a, $na, $b, $nb) : ($b, $nb, $a, $na);
		my $key = sprintf('%09d:%09d', $u, $v);
		for my $al (@{ $path_alias{$u}{$nu} || [] }) { $pmatch{$key}{$al->[0]} = $al->[1]; }
		$cand{$key} = 1;
	};
	for my $i (0 .. $#pool) {
		my $j = $pool[$i];
		my $id = $j->{'id'} // '';
		$index_of{$id} = $i if length $id;
		my (@raw, @nrm, @doc);
		for my $r (@{ $j->{'paths'} || [] }) {
			my $n = norm_path($r);
			next unless length $n;
			my $ord = scalar @raw;
			push @raw, $r;
			push @nrm, $n;
			push @doc, (job_doc_path($r) ? 1 : 0);
			if ($path_alias{$i}{$n}) {
				push @{$path_alias{$i}{$n}}, [ $r, $ord ] unless grep { $_->[0] eq $r } @{$path_alias{$i}{$n}};
				next;
			}
			$path_alias{$i}{$n} = [ [ $r, $ord ] ];
			if ($n =~ /[*?]/) { push @globs, [ $i, $n ]; }
			else { push @{$by_path{$n}}, $i; }
		}
		$raw_paths[$i] = \@raw;
		$norm_paths[$i] = \@nrm;
		$doc_flags[$i] = \@doc;
		my $task = $j->{'task'} // '';
		if (length $task && job_task_explicit($j)) { push @{$task_group{$task}}, $i; }
	}
	for my $n (keys %by_path) {
		my $list = $by_path{$n};
		next unless @{$list} > 1;
		for my $x (0 .. $#{$list}) {
			for my $y ($x + 1 .. $#{$list}) {
				$add_norm_pair->($list->[$x], $n, $list->[$y], $n);
			}
		}
	}
	for my $i (0 .. $#pool) {
		for my $n (@{ $norm_paths[$i] || [] }) {
			next if $n =~ /[*?]/;
			my @parts = split m{/}, $n;
			next unless @parts > 1;
			my $pre = '';
			for my $d (0 .. $#parts - 1) {
				$pre = length $pre ? "$pre/$parts[$d]" : $parts[$d];
				next unless exists $by_path{$pre};
				$add_norm_pair->($i, $n, $_, $pre) for @{$by_path{$pre}};
			}
		}
	}
	for my $g (@globs) {
		my ($i, $p) = @$g;
		for my $n (keys %by_path) {
			next unless job_paths_match_normed($p, $n);
			$add_norm_pair->($i, $p, $_, $n) for @{$by_path{$n}};
		}
		for my $h (@globs) {
			next if $h->[0] == $i;
			$add_norm_pair->($i, $p, $h->[0], $h->[1]) if job_paths_match_normed($p, $h->[1]);
		}
	}
	for my $list (values %task_group) {
		next unless @{$list} > 1;
		for my $x (0 .. $#{$list}) {
			for my $y ($x + 1 .. $#{$list}) { $add_pair->($list->[$x], $list->[$y]); }
		}
	}
	for my $i (0 .. $#pool) {
		for my $d (@{ $pool[$i]->{'depends_on'} || [] }) {
			next unless defined $d && exists $index_of{$d};
			$add_pair->($i, $index_of{$d});
		}
	}

	my @out;
	for my $key (sort keys %cand) {
		my ($i, $k) = split /:/, $key;
		my ($x, $y) = ($pool[$i], $pool[$k]);
		next if job_is_ancestor(\%by_id, $x, $y) || job_is_ancestor(\%by_id, $y, $x);
		my (@shared, @shared_docs);
		my $mi = $pmatch{$key};
		if ($mi) {
			for my $a (sort { $mi->{$a} <=> $mi->{$b} } keys %$mi) {
				if (job_doc_path($a) && !$include_docs) {
					push @shared_docs, $a unless grep { $_ eq $a } @shared_docs;
				}
				else {
					push @shared, $a unless grep { $_ eq $a } @shared;
				}
			}
		}
		my $dep = 0;
		for my $d (@{ $x->{'depends_on'} || [] }) { $dep = 1 if $d eq ($y->{'id'} // ''); }
		for my $d (@{ $y->{'depends_on'} || [] }) { $dep = 1 if $d eq ($x->{'id'} // ''); }
		my $same_task = (job_task_explicit($x) && job_task_explicit($y) && (length($x->{'task'} // '') && ($x->{'task'} // '') eq ($y->{'task'} // ''))) ? 1 : 0;
		next unless @shared || $dep || $same_task;
		my @kinds;
		push @kinds, 'path' if @shared;
		push @kinds, 'dependency' if $dep;
		push @kinds, 'task' if $same_task;
		push @out, {
			a => ($x->{'id'} // ''), b => ($y->{'id'} // ''),
			a_title => ($x->{'title'} // ''), b_title => ($y->{'title'} // ''),
			a_status => ($x->{'status'} // 'open'), b_status => ($y->{'status'} // 'open'),
			a_parent => ($x->{'parent_id'} // ''), b_parent => ($y->{'parent_id'} // ''),
			kinds => \@kinds, paths => \@shared, shared_docs => \@shared_docs,
		};
	}
	@out = sort {
		(scalar(@{ $b->{'paths'} }) <=> scalar(@{ $a->{'paths'} }))
			|| (scalar(@{ $b->{'kinds'} }) <=> scalar(@{ $a->{'kinds'} }))
			|| ($a->{'a'} cmp $b->{'a'}) || ($a->{'b'} cmp $b->{'b'})
	} @out;
	@out = @out[0 .. $limit - 1] if $limit > 0 && @out > $limit;
	return @out;
}

sub overlap_line {
	my ($r) = @_;
	my $why = join(', ', map { $_ eq 'path' ? 'paths ' . join(',', @{ $r->{'paths'} || [] }) : $_ } @{ $r->{'kinds'} || [] });
	return sprintf("  %s %s ~ %s %s  (%s)\n      %s / %s", $r->{'a'}, $r->{'a_status'}, $r->{'b'}, $r->{'b_status'}, $why, $r->{'a_title'}, $r->{'b_title'});
}

sub cmd_overlaps {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my @jobs  = reconcile_and_read_jobs($board, $jdir);
	my $status = defined $opt{'status'} && length $opt{'status'} ? lc $opt{'status'} : ($opt{'all'} ? 'all' : 'active');
	my %allowed = map { $_ => 1 } qw(active all open claimed planning building testing done completed);
	fail(2, "unknown status '$status' (want active, open, claimed, planning, building, testing, done or all)")
		unless $allowed{$status};
	my $limit = (defined $opt{'limit'} && $opt{'limit'} =~ /^\d+$/) ? int($opt{'limit'}) : 50;
	my $path = defined $opt{'file'} && length $opt{'file'} ? norm_path($opt{'file'}) : '';
	my @found = job_overlaps(\@jobs, {
		status => $status, limit => $limit, docs => ($opt{'docs'} ? 1 : 0), path => $path,
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, dir => $jdir, status => $status,
			count => scalar(@found), overlaps => \@found }), "\n";
		return;
	}
	print "job overlaps  $jdir  (status: $status)" . (length $path ? "  path: $path" : '') . "\n";
	if (!@found) { print "  no overlapping jobs\n"; return; }
	print overlap_line($_) . "\n" for @found;
}

# Whether a job may start now: every dependency is done and no other active job
# shares a path. Ancestors are ignored so a parent roadmap container never
# blocks its own slice. Used by gate and ready, and by the thread route.
sub job_gate {
	my ($jobs, $job) = @_;
	my %by_id = map { ($_->{'id'} // '') => $_ } grep { ref $_ eq 'HASH' } @{$jobs || []};
	my @blockers;
	for my $dep (@{ (ref $job->{'depends_on'} eq 'ARRAY') ? $job->{'depends_on'} : [] }) {
		next unless defined $dep && length $dep;
		my $d = $by_id{$dep};
		if (!$d) {
			push @blockers, { kind => 'dependency', id => $dep, title => '', status => 'missing' };
			next;
		}
		my $st = lc($d->{'status'} // 'open');
		next if $st eq 'done';
		push @blockers, { kind => 'dependency', id => $dep, title => ($d->{'title'} // ''), status => $st };
	}
	my %skip = (($job->{'id'} // '') => 1);
	my $cur = $job->{'parent_id'} // '';
	my %seen;
	while (length $cur && !$seen{$cur}++) {
		$skip{$cur} = 1;
		my $p = $by_id{$cur};
		last unless $p;
		$cur = $p->{'parent_id'} // '';
	}
	for my $other (@{$jobs || []}) {
		next unless ref $other eq 'HASH';
		my $oid = $other->{'id'} // '';
		next unless length $oid;
		next if $skip{$oid};
		my $st = lc($other->{'status'} // 'open');
		next if $st eq 'done';
		my $active = $st =~ /^(?:claimed|planning|building|testing)$/
			|| length($other->{'thread'} // '') || length($other->{'claimed_by'} // '');
		next unless $active;
		my @shared;
		for my $a (@{ $job->{'paths'} || [] }) {
			for my $b (@{ $other->{'paths'} || [] }) {
				next unless job_path_matches($a, $b);
				# Shared bookkeeping paths (roadmap docs, tests, hot name maps)
				# never reserve a slice's window: the same rule take applies, so a
				# shared docs/roadmap.md does not block parallel slices.
				next if take_path_shared($a) && take_path_shared($b);
				push @shared, $a unless grep { $_ eq $a } @shared;
			}
		}
		next unless @shared;
		push @blockers, { kind => 'path', id => $oid, title => ($other->{'title'} // ''), status => $st, paths => \@shared };
	}
	return { ready => (@blockers ? 0 : 1), blockers => \@blockers };
}

# --- Estimates and learned calibration -------------------------------------
# A job may carry estimate_s (planned effort, set with --estimate "2d" /
# "1w2d" / "5-7d"; a range takes its midpoint). On completion actual_s is
# completed_at - claimed_at. Done jobs that have both give a calibration:
# the median actual/estimate ratio, overall and per label. An open job's
# suggested ETA is its estimate times the factor from its best-covered
# cohort (a label with at least 3 samples, else the overall pool when it
# has at least 3, else 1). A roadmap's remaining ETA sums the suggested
# ETAs of its open leaf slices. `eta` prints the calibration so the next
# estimate starts from what this board has actually taken.

sub parse_estimate {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	my %mult = (s => 1, m => 60, h => 3600, d => 86400, w => 7 * 86400);
	my $s = lc "$text";
	$s =~ s/person-weeks?/w/g;
	$s =~ s/\bweeks?\b/w/g;
	$s =~ s/\bdays?\b/d/g;
	$s =~ s/\bhours?\b/h/g;
	$s =~ s/\bminutes?\b/m/g;
	$s =~ s/seconds?/s/g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+//g;
	if ($s =~ /^(\d+(?:\.\d+)?)(?:-|\x{2013}|\x{2014}|to)(\d+(?:\.\d+)?)([smhdw])$/) {
		my $avg = ($1 + $2) / 2;
		my $sec = int($avg * $mult{$3} + 0.5);
		return $sec > 0 ? $sec : undef;
	}
	my $rest = $s;
	my $total = 0;
	my $seen = 0;
	while ($rest =~ s/^(\d+(?:\.\d+)?)([smhdw])//) { $total += $1 * $mult{$2}; $seen++; }
	if (!$seen && $rest =~ /^\d+$/) { $total = $rest; $rest = ''; $seen = 1; }
	return undef unless $seen && !$rest;
	my $sec = int($total + 0.5);
	return $sec > 0 ? $sec : undef;
}

sub duration_text {
	my ($s) = @_;
	$s = int($s || 0);
	return '0s' if $s <= 0;
	my $out = '';
	for my $pair ([604800, 'w'], [86400, 'd'], [3600, 'h'], [60, 'm'], [1, 's']) {
		my ($v, $u) = @$pair;
		if ($s >= $v) { $out .= int($s / $v) . $u; $s %= $v; }
	}
	return $out;
}

sub job_actual_s {
	my ($j) = @_;
	my $done = int($j->{'completed_at'} || 0);
	my $start = int($j->{'first_claimed_at'} || 0) || int($j->{'claimed_at'} || 0);
	return $done - $start if $done > $start && $start > 0;
	return int($j->{'actual_s'}) if defined $j->{'actual_s'} && !ref $j->{'actual_s'} && $j->{'actual_s'} =~ /^\d+$/ && $j->{'actual_s'} > 0;
	return undef;
}

sub _eta_median {
	my ($vals) = @_;
	return undef unless @$vals;
	my @v = sort { $a <=> $b } @$vals;
	my $mid = int(@v / 2);
	return @v % 2 ? $v[$mid] : ($v[$mid - 1] + $v[$mid]) / 2;
}

sub _eta_factor {
	my ($f) = @_;
	return undef unless defined $f;
	return 0 + sprintf('%.3f', $f);
}

sub eta_calibration {
	my ($jobs) = @_;
	my @ratios;
	my %by_label;
	my %label_seen;
	for my $j (@{ $jobs || [] }) {
		next unless ref $j eq 'HASH' && ($j->{'status'} // '') eq 'done';
		my $est = $j->{'estimate_s'};
		next unless defined $est && !ref $est && $est =~ /^\d+$/ && $est > 0;
		my $act = job_actual_s($j);
		next unless defined $act && $act > 0;
		my $r = $act / $est;
		# A claim taken moments before landing (adopted at the end of the
		# work) makes claimed->completed near zero; that ratio is not a
		# measurement of the estimate, and a few of them would drag the
		# learned factor to nothing. Implausibly tiny ratios are skipped.
		next if $r < 0.01;
		push @ratios, $r;
		my %seen_label;
		for my $l (@{ (ref $j->{'labels'} eq 'ARRAY') ? $j->{'labels'} : [] }) {
			next unless defined $l && !ref $l && length $l;
			my $key = lc "$l";
			next if $seen_label{$key}++;
			push @{ $by_label{$key} }, $r;
		}
	}
	my %labels;
	for my $k (sort keys %by_label) {
		$labels{$k} = { samples => scalar(@{ $by_label{$k} }), factor => _eta_factor(_eta_median($by_label{$k})) };
	}
	return {
		samples => scalar(@ratios),
		factor => _eta_factor(_eta_median(\@ratios)),
		by_label => \%labels,
	};
}

# Annotate jobs in memory (never persisted) with eta_factor /
# eta_suggested_s from the calibration, and eta_remaining_s: the sum of
# suggested ETAs over open leaf descendants (a roadmap's remaining work).
sub eta_annotate_jobs {
	my ($jobs) = @_;
	my $cal = eta_calibration($jobs);
	for my $j (@{ $jobs || [] }) {
		next unless ref $j eq 'HASH';
		my $act = job_actual_s($j);
		$j->{'actual_s'} = $act if defined $act && ($j->{'status'} // '') eq 'done';
	}
	for my $j (@{ $jobs || [] }) {
		next unless ref $j eq 'HASH';
		my $est = $j->{'estimate_s'};
		next unless defined $est && !ref $est && $est =~ /^\d+$/ && $est > 0;
		my ($factor, $samples, $source) = (undef, 0, 'none');
		my ($best_label, $best_n);
		for my $l (@{ (ref $j->{'labels'} eq 'ARRAY') ? $j->{'labels'} : [] }) {
			next unless defined $l && !ref $l && length $l;
			my $row = $cal->{'by_label'}{ lc "$l" };
			next unless $row && $row->{'samples'} >= 3;
			if (!defined $best_n || $row->{'samples'} > $best_n
				|| ($row->{'samples'} == $best_n && lc("$l") lt $best_label)) {
				$best_label = lc "$l"; $best_n = $row->{'samples'};
			}
		}
		if (defined $best_label) {
			my $row = $cal->{'by_label'}{$best_label};
			($factor, $samples, $source) = ($row->{'factor'}, $row->{'samples'}, "label:$best_label");
		} elsif ($cal->{'samples'} >= 3 && defined $cal->{'factor'}) {
			($factor, $samples, $source) = ($cal->{'factor'}, $cal->{'samples'}, 'all');
		} else {
			($factor, $samples, $source) = (1, $cal->{'samples'}, 'none');
		}
		$j->{'eta_factor'} = _eta_factor($factor);
		$j->{'eta_factor_samples'} = $samples;
		$j->{'eta_factor_source'} = $source;
		$j->{'eta_suggested_s'} = int($est * $factor + 0.5);
	}
	my %kids;
	for my $j (@{ $jobs || [] }) {
		next unless ref $j eq 'HASH' && defined $j->{'parent_id'} && length $j->{'parent_id'};
		push @{ $kids{ $j->{'parent_id'} } }, $j;
	}
	my %memo;
	my $remaining;
	$remaining = sub {
		my ($j, $seen) = @_;
		my $id = $j->{'id'} // '';
		return $memo{$id} if length $id && exists $memo{$id};
		return 0 if length $id && $seen->{$id};
		$seen->{$id} = 1 if length $id;
		my @mine = length $id ? @{ $kids{$id} || [] } : ();
		my $sum = 0;
		if (@mine) {
			$sum += $remaining->($_, $seen) for @mine;
		} elsif (($j->{'status'} // 'open') ne 'done') {
			$sum = int($j->{'eta_suggested_s'} || 0);
		}
		delete $seen->{$id} if length $id;
		$memo{$id} = $sum if length $id;
		return $sum;
	};
	for my $j (@{ $jobs || [] }) {
		next unless ref $j eq 'HASH';
		my $rem = $remaining->($j, {});
		$j->{'eta_remaining_s'} = $rem if $rem > 0;
	}
	return $cal;
}

sub eta_mini {
	my ($j) = @_;
	my $row = {
		id => $j->{'id'}, title => $j->{'title'}, status => ($j->{'status'} // 'open'),
		labels => (ref $j->{'labels'} eq 'ARRAY' ? $j->{'labels'} : []),
	};
	$row->{'estimate_s'} = int($j->{'estimate_s'}) if defined $j->{'estimate_s'} && $j->{'estimate_s'} =~ /^\d+$/;
	my $act = job_actual_s($j);
	$row->{'actual_s'} = $act if defined $act;
	$row->{'eta_factor'} = $j->{'eta_factor'} if defined $j->{'eta_factor'};
	$row->{'eta_factor_samples'} = $j->{'eta_factor_samples'} if defined $j->{'eta_factor_samples'};
	$row->{'eta_factor_source'} = $j->{'eta_factor_source'} if defined $j->{'eta_factor_source'};
	$row->{'eta_suggested_s'} = $j->{'eta_suggested_s'} if defined $j->{'eta_suggested_s'};
	$row->{'eta_remaining_s'} = $j->{'eta_remaining_s'} if defined $j->{'eta_remaining_s'};
	return $row;
}

sub age_text {
	my ($s) = @_;
	$s = int($s || 0);
	return "${s}s" if $s < 60;
	my $m = int($s / 60);
	return "${m}m" if $m < 60;
	my $h = int($m / 60);
	return "${h}h" if $h < 48;
	return int($h / 24) . 'd';
}

sub job_matches {
	my ($j, $status, $labels, $id) = @_;
	my $s = lc($j->{'status'} // 'open');
	if ($status eq 'active') {
		return 0 if $s eq 'done';
	} elsif ($status eq 'all') {
		# every status
	} elsif ($status eq 'completed') {
		return 0 unless $s eq 'done';
	} else {
		return 0 unless $s eq $status;
	}
	if (defined $id && length $id) {
		return 0 unless ($j->{'id'} // '') eq $id;
	}
	if (@$labels) {
		my %have;
		@have{ map { lc($_) } @{ $j->{'labels'} || [] } } = ();
		for my $l (@$labels) {
			return 0 unless exists $have{ lc $l };
		}
	}
	return 1;
}

sub job_sort {
	my %rank = (open => 0, planning => 1, claimed => 1, building => 1, testing => 1, done => 2);
	my $ra = $rank{ lc($a->{'status'} // 'open') } // 3;
	my $rb = $rank{ lc($b->{'status'} // 'open') } // 3;
	return $ra <=> $rb || ($a->{'id'} // '') cmp ($b->{'id'} // '');
}

sub print_job {
	my ($j) = @_;
	my $id     = $j->{'id'} // '?';
	my $status = $j->{'status'} // 'open';
	my $title  = $j->{'title'} // '';
	my $labels = join(', ', @{ $j->{'labels'} || [] });
	printf "  %s  %-8s  %s  %s\n", $id, $status, (length $labels ? "[$labels]" : '-'), $title;
	if (length(my $body = $j->{'body'} // '')) {
		for my $line (split /\n/, $body) {
			print "    $line\n";
		}
	}
	if (@{ $j->{'paths'} || [] }) {
		print '    paths: ', join(', ', @{ $j->{'paths'} }), "\n";
	}
	if (length(my $acc = $j->{'acceptance'} // '')) { print "    acceptance: $acc\n"; }
	if (ref $j->{'verify'} eq 'ARRAY' && @{ $j->{'verify'} }) {
		print '    verify: ', join(' ; ', @{ $j->{'verify'} }), "\n";
	}
	if (defined $j->{'order'}) { print "    order: $j->{'order'}\n"; }
	if (defined $j->{'estimate_s'} && $j->{'estimate_s'} =~ /^\d+$/) {
		my $line = '    estimate: ' . duration_text($j->{'estimate_s'});
		if (defined $j->{'eta_suggested_s'} && $j->{'eta_suggested_s'} != $j->{'estimate_s'}) {
			$line .= ' (suggested ' . duration_text($j->{'eta_suggested_s'})
				. ', x' . ($j->{'eta_factor'} // 1) . ' from ' . ($j->{'eta_factor_samples'} // 0) . ' done job(s))';
		}
		print "$line\n";
	}
	if (defined $j->{'eta_remaining_s'} && $j->{'eta_remaining_s'} > 0) {
		print '    eta remaining: ' . duration_text($j->{'eta_remaining_s'}) . "\n";
	}
	my $actual = job_actual_s($j);
	if (($j->{'status'} // '') eq 'done' && defined $actual) {
		print '    actual: ' . duration_text($actual) . "\n";
	}
	if (ref $j->{'depends_on'} eq 'ARRAY' && @{ $j->{'depends_on'} }) {
		print '    depends on: ', join(', ', @{ $j->{'depends_on'} }), "\n";
	}
	if (length($j->{'source_ref'} // '')) { print "    source: $j->{'source_ref'}\n"; }
	if (length($j->{'thread'} // '')) {
		print "    thread: $j->{'thread'}", (length($j->{'host'} // '') ? " on $j->{'host'}" : ''), "\n";
	}
	if (defined $j->{'vote'} && length $j->{'vote'}) { print "    vote: $j->{'vote'}\n"; }
	if (defined $j->{'parent_id'} && length $j->{'parent_id'}) {
		print '    parent: ' . $j->{'parent_id'};
		print ' (auto-close with parent)' if $j->{'auto_close_with_parent'};
		print "\n";
	}
	if ($status eq 'claimed' || $status eq 'planning' || $status eq 'building' || $status eq 'testing') {
		my $who = $j->{'claimed_by'} // $j->{'created_by'} // '?';
		my $cid = $j->{'claim_id'};
		my $when = $j->{'claimed_at'} // $j->{'updated_at'} // time;
		print '    claim: ', (defined $cid && length $cid ? "$cid " : ''), "by $who ", age_text(time - $when), " ago\n";
	} elsif ($status eq 'done') {
		my $who = $j->{'completed_by'} // $j->{'created_by'} // '?';
		my $when = $j->{'completed_at'} // $j->{'updated_at'} // time;
		print "    done: by $who ", age_text(time - $when), " ago\n";
		if (defined $j->{'auto_closed_by_job'} && length $j->{'auto_closed_by_job'}) {
			print "    auto-closed with parent job $j->{'auto_closed_by_job'}\n";
		}
	}
}

# Whether an in-progress job belongs to someone other than this agent,
# worktree or claim.
sub job_owner_differs {
	my ($job, $agent, $worktree, $claim_id, $thread) = @_;
	my $st = lc($job->{'status'} // 'open');
	return 0 if $st eq 'open' || $st eq 'done';
	my $by = $job->{'claimed_by'} // '';
	return 0 if length $by && defined $agent && length $agent && $by eq $agent;
	return 0 if defined $thread && length $thread && (($job->{'thread'} // '') eq $thread);
	my $wt = norm_path($job->{'worktree'} // '');
	my $mywt = norm_path($worktree // '');
	return 0 if length $wt && length $mywt && $wt eq $mywt;
	my $jc = $job->{'claim_id'} // '';
	return 0 if defined $claim_id && length $claim_id && length $jc && pad_id($jc) eq pad_id($claim_id);
	return 1 if $st =~ /^(?:claimed|planning|building|testing)$/
		|| length($job->{'thread'} // '') || length $by;
	return 0;
}

# One refusal record for a job that cannot be worked now (done, or held by
# another agent/worktree/claim), or undef when it is open or ours.
sub job_guard_blocker {
	my ($job, $agent, $worktree, $claim_id, $thread) = @_;
	my $st = lc($job->{'status'} // 'open');
	my $id = $job->{'id'} // '';
	my $title = $job->{'title'} // '';
	if ($st eq 'done') {
		return { kind => 'done', id => $id, title => $title, status => $st,
			claimed_by => ($job->{'claimed_by'} // ''),
			completed_by => ($job->{'completed_by'} // ''),
			worktree => ($job->{'worktree'} // ''),
			claim_id => ($job->{'claim_id'} // ''),
			reason => "slice $id is already done" };
	}
	if (job_owner_differs($job, $agent, $worktree, $claim_id, $thread)) {
		return { kind => 'claimed', id => $id, title => $title, status => $st,
			claimed_by => ($job->{'claimed_by'} // ''),
			worktree => ($job->{'worktree'} // ''),
			claim_id => ($job->{'claim_id'} // ''),
			thread => ($job->{'thread'} // ''),
			reason => "slice $id is already $st by "
				. (length($job->{'claimed_by'} // '') ? $job->{'claimed_by'} : 'another agent') };
	}
	return undef;
}

# The live claim linked to a job (its claim_id), or undef.
sub job_live_holder_claim {
	my ($board, $job) = @_;
	return undef unless defined $board && length $board && ref $job eq 'HASH';
	my $cid = pad_id($job->{'claim_id'} // '');
	return undef unless length $cid;
	for my $c (read_claims($board)) {
		next if take_claim_stale($c);
		return $c if pad_id($c->{'id'} // '') eq $cid;
	}
	return undef;
}

# Append the narrow-to-claim hint to a claimed-job blocker when the holder job
# declares broader paths than its live claim.
sub guard_blocker_with_narrow {
	my ($board, $job, $b) = @_;
	return $b unless ref $b eq 'HASH' && ($b->{'kind'} // '') eq 'claimed' && ref $job eq 'HASH';
	my $claim = job_live_holder_claim($board, $job);
	return $b unless $claim;
	my $hint = job_narrow_to_claim_hint($job, $claim);
	return $b unless length $hint;
	$b->{'reason'} = ($b->{'reason'} // '') . "; $hint";
	$b->{'narrow_hint'} = $hint;
	return $b;
}

# A title/task match: the same explicit task slug, the same title, one title
# containing the other, or at least two shared title words.
sub guard_title_match {
	my ($j, $probe) = @_;
	my $task = lc($probe->{'task'} // '');
	return 1 if length $task && lc($j->{'task'} // '') eq $task && job_task_explicit($j);
	my $pt = norm_title($probe->{'title'} // '');
	my $jt = norm_title($j->{'title'} // '');
	if (length $pt && length $jt) {
		return 1 if $pt eq $jt;
		my $short = length($pt) <= length($jt) ? $pt : $jt;
		my $long  = length($pt) <= length($jt) ? $jt : $pt;
		return 1 if length($short) >= 8 && index($long, $short) >= 0;
	}
	my %ptok = map { $_ => 1 } job_tokens($probe->{'title'});
	my @jtok = job_tokens($j->{'title'});
	if (%ptok && @jtok) {
		my %it = map { $_ => 1 } @jtok;
		my $shared = scalar grep { $ptok{$_} } @jtok;
		my $union  = scalar(keys %ptok) + scalar(keys %it) - $shared;
		my $jac    = $union > 0 ? $shared / $union : 0;
		return 1 if $shared >= 2 && $jac >= 0.35;
	}
	return 0;
}

# Jobs that look like the proposed slice: task/title matches, plus a shared
# non-doc path only while the other job is active (a done job that once
# touched the same file is not the same slice). Roadmap containers are plans,
# not slices, so they are excluded.
sub guard_matching_jobs {
	my ($jobs, $probe, $board) = @_;
	my @probe_paths = @{ (ref $probe->{'paths'} eq 'ARRAY') ? $probe->{'paths'} : [] };
	my @probe_areas = @{ (ref $probe->{'areas'} eq 'ARRAY') ? $probe->{'areas'} : [] };
	my %live_claim;
	if (defined $board && length $board) {
		for my $c (read_claims($board)) {
			next if take_claim_stale($c);
			my $cid = pad_id($c->{'id'} // '');
			$live_claim{$cid} = $c if length $cid;
		}
	}
	my %cand;
	for my $j (@{$jobs || []}) {
		next unless ref $j eq 'HASH';
		my $id = $j->{'id'} // '';
		next unless length $id;
		next if grep { lc($_) eq 'roadmap' } @{ $j->{'labels'} || [] };
		my $hit = guard_title_match($j, $probe) ? 1 : 0;
		my $by_title = $hit;
		my $st = lc($j->{'status'} // 'open');
		my $is_active = ($st eq 'done') ? 0
			: (($st =~ /^(?:claimed|planning|building|testing)$/
				|| ($st eq 'open' && (length($j->{'thread'} // '') || length($j->{'claimed_by'} // '')))) ? 1 : 0);
		my $ocid = pad_id($j->{'claim_id'} // '');
		my $holder_claim = length $ocid ? $live_claim{$ocid} : undef;
		# An active job with a live holder claim covers only the claim paths
		# the job itself declares, not the board's broader path globs: a
		# wholesale exec/ or scripts/ job whose holder works one narrow file
		# must not block a new slice on that board path.
		my @eff_paths = @{ $j->{'paths'} || [] };
		if ($is_active && $holder_claim) {
			my @scoped = job_claim_scoped_paths(\@eff_paths, $holder_claim->{'paths'});
			@eff_paths = @scoped if @scoped;
		}
		# An active job sharing a code path blocks; a done job needs a title/task
		# match, and an open job of a different title is not the same slice.
		if (!$hit && $is_active) {
			for my $a (@probe_paths) {
				for my $b (@eff_paths) {
					next unless job_path_matches($a, $b);
					next if job_doc_path($a) && job_doc_path($b);
					$hit = 1;
				}
			}
		}
		# A by-path-only match whose holder's live claim works a disjoint
		# declared area of the same file is not this slice: the two agents are
		# on different areas, so the match must not block the second claim.
		# A title/task match stays matched - that really is the same slice.
		if ($hit && !$by_title && $is_active && @probe_areas) {
			my $holder_areas = $holder_claim ? [ job_claim_areas($holder_claim) ] : undef;
			if ($holder_areas && @$holder_areas) {
				my ($saw_pair, $all_disjoint) = (0, 1);
				for my $a (@probe_paths) {
					for my $b (@eff_paths) {
						next unless job_path_matches($a, $b);
						next if job_doc_path($a) && job_doc_path($b);
						$saw_pair++;
						$all_disjoint = 0
							unless norm_path($a) eq norm_path($b) && job_areas_disjoint(\@probe_areas, $holder_areas, $a);
					}
				}
				$hit = 0 if $saw_pair && $all_disjoint;
			}
		}
		$cand{$id} = 1 if $hit;
	}
	my %by = map { ($_->{'id'} // '') => $_ } grep { ref $_ eq 'HASH' } @{$jobs || []};
	return map { $by{$_} } grep { $by{$_} } sort keys %cand;
}

sub guard_emit {
	my ($out, $code) = @_;
	if ($opt{'json'}) {
		print $JSON_OUT->encode($out), "\n";
		exit $code;
	}
	print "refused: $out->{'reason'}\n";
	exit $code;
}

# guard: match a proposed slice against the job board before work begins.
sub cmd_guard {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $thread = defined $opt{'thread'} && length $opt{'thread'} ? "$opt{'thread'}" : '';
	my $wt    = defined $opt{'worktree'} && length $opt{'worktree'} ? $opt{'worktree'} : $root;
	my $claim_id = defined $opt{'claim'} && length $opt{'claim'} ? pad_id($opt{'claim'}) : undef;
	my @paths = split_paths(@{ $opt{'paths'} || [] });
	my @areas = job_split_areas(@{ $opt{'areas'} || [] });
	my @labels = split_labels(@{ $opt{'label'} || [] });
	my $title = defined $opt{'title'} && length trim_text($opt{'title'}) ? trim_text($opt{'title'})
		: (defined $opt{'goal'} ? trim_text($opt{'goal'}) : '');
	my $task = defined $opt{'task'} && length $opt{'task'} ? $opt{'task'} : default_task($root, current_branch());
	$task =~ s{[^A-Za-z0-9_.-]+}{-}g;
	my $explicit = defined $opt{'job'} && length $opt{'job'} ? pad_id($opt{'job'})
		: (defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef);
	my @jobs = reconcile_and_read_jobs($board, $jdir);
	my ($job, $action, @blockers, @similar);
	if (defined $explicit) {
		($job) = grep { ($_->{'id'} // '') eq $explicit } @jobs;
		if (!$job) {
			guard_emit({ ok => JSON::PP::false, action => 'refuse', job => undef,
				blockers => [ { kind => 'missing', id => $explicit, reason => "no job $explicit" } ],
				reason => "no job $explicit" }, 1);
			return;
		}
		my $b = job_guard_blocker($job, $agent, $wt, $claim_id, $thread);
		$b = guard_blocker_with_narrow($board, $job, $b) if $b;
		# A shared co-edit caller links the shared holder's slice instead of
		# being refused (feedback 00000012): a claimed blocker clears when
		# --shared is passed and the live holder claim is shared.
		if ($b && ($b->{'kind'} // '') eq 'claimed' && $opt{'shared'}) {
			my $holder = job_live_holder_claim($board, $job);
			$b = undef if $holder && $holder->{'shared'};
		}
		push @blockers, $b if $b;
		if (!$b || $b->{'kind'} ne 'done') {
			my @cover = take_other_cover($board, $job, \@jobs, $agent, $wt, $claim_id, $thread, \@areas, $opt{'shared'});
			for my $c (@cover) {
				push @blockers, {
					kind => 'covered', id => ($c->{'id'} // ''), title => ($c->{'goal'} // ''),
					status => ($c->{'status'} // ''), claimed_by => ($c->{'agent'} // ''),
					worktree => ($c->{'worktree'} // ''), claim_id => ($c->{'claim_id'} // ''),
					paths => ($c->{'paths'} || []), covered_kind => ($c->{'kind'} // ''),
					reason => ($c->{'reason'} // 'already covered'),
					(exists $c->{'narrow_hint'} ? (narrow_hint => $c->{'narrow_hint'}) : ()),
				};
			}
		}
		$action = @blockers ? ($opt{'force'} ? 'force' : 'refuse') : 'use';
	}
	else {
		my $probe = { title => $title, body => (defined $opt{'body'} ? trim_text($opt{'body'}) : ''),
			paths => \@paths, labels => \@labels, task => $task, areas => \@areas };
		my @matches = guard_matching_jobs(\@jobs, $probe, $board);
		my (@usable_mine, @usable_open);
		for my $m (@matches) {
			my $b = job_guard_blocker($m, $agent, $wt, $claim_id, $thread);
			$b = guard_blocker_with_narrow($board, $m, $b) if $b;
			if ($b && ($b->{'kind'} // '') eq 'claimed' && $opt{'shared'}) {
				my $holder = job_live_holder_claim($board, $m);
				$b = undef if $holder && $holder->{'shared'};
			}
			if ($b) { push @blockers, $b; next; }
			my $st = lc($m->{'status'} // 'open');
			if ($st eq 'open') { push @usable_open, $m; }
			else { push @usable_mine, $m; }
		}
		@similar = map { { id => ($_->{'id'} // ''), title => ($_->{'title'} // ''),
			status => ($_->{'status'} // 'open'), score => $_->{'score'}, why => $_->{'why'} } }
			job_similar(\@jobs, $probe, { min => 25, limit => 5 });
		my $pick = $usable_mine[0] || $usable_open[0];
		if (@blockers && !$opt{'force'}) {
			$action = 'refuse';
			$job = undef;
		}
		elsif (@blockers && $opt{'force'}) {
			$action = 'force';
			$job = $pick;
		}
		elsif ($pick) {
			$action = 'use';
			$job = $pick;
		}
		else {
			$action = 'post';
			$job = undef;
		}
	}
	my %out = (
		ok => ($action eq 'refuse' ? JSON::PP::false : JSON::PP::true),
		action => $action,
		job => ($job ? { id => ($job->{'id'} // ''), title => ($job->{'title'} // ''),
			status => ($job->{'status'} // 'open'), claimed_by => ($job->{'claimed_by'} // ''),
			worktree => ($job->{'worktree'} // ''), claim_id => ($job->{'claim_id'} // '') } : undef),
		blockers => \@blockers,
		similar => \@similar,
		probe => { title => $title, task => $task, paths => \@paths, areas => \@areas },
	);
	$out{'reason'} = join('; ', map { $_->{'reason'} } @blockers) if @blockers;
	if ($opt{'json'}) {
		print $JSON_OUT->encode(\%out), "\n";
		exit($action eq 'refuse' ? 1 : 0);
	}
	if ($action eq 'refuse') {
		print "refused: this slice already exists on the job board\n";
		print "  $_->{'reason'}  ", ($_->{'title'} // ''), "\n" for @blockers;
		print "  Take the existing slice, message its holder, or pass --force to claim anyway.\n";
		exit 1;
	}
	if ($action eq 'use') {
		print "use job $job->{'id'}  [$job->{'status'}]  $job->{'title'}\n";
	}
	elsif ($action eq 'post') {
		print "no existing slice matches; post one first (agent_jobs.pl post --title \"$title\" --paths ...)\n";
	}
	else {
		print 'forced over ', scalar(@blockers), " existing slice(s)\n";
		print "  $_->{'reason'}\n" for @blockers;
	}
	return;
}

sub cmd_post {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $title = defined $opt{'title'} ? $opt{'title'} : '';
	$title =~ s/^\s+|\s+$//g;
	fail(2, 'post wants --title "short summary"') unless length $title;
	my $body = defined $opt{'body'} && length $opt{'body'} ? $opt{'body'}
		: (defined $opt{'note'} ? $opt{'note'} : '');
	$body =~ s/^\s+|\s+$//g;
	my @labels = split_labels(@{ $opt{'label'} || [] });
	my @paths  = split_paths(@{ $opt{'paths'} || [] });
	my $branch = current_branch();
	my $task   = defined $opt{'task'} && length $opt{'task'} ? $opt{'task'}
		: default_task($root, $branch);
	$task =~ s{[^A-Za-z0-9_.-]+}{-}g;
	my $parent = defined $opt{'parent'} && length $opt{'parent'} ? pad_id($opt{'parent'}) : undef;
	my $auto_close = $opt{'auto_close'} ? 1 : 0;
	fail(2, '--auto-close requires --parent JOB_ID') if $auto_close && !defined $parent;
	my $acceptance = defined $opt{'acceptance'} ? trim_text($opt{'acceptance'}) : '';
	my @verify = split_verify(@{ $opt{'verify'} || [] });
	my $source_ref = defined $opt{'source_ref'} ? trim_text($opt{'source_ref'}) : '';
	my $order = defined $opt{'order'} ? int($opt{'order'}) : undef;
	fail(2, '--order must be zero or more') if defined $order && $order < 0;
	my $estimate_s;
	if (defined $opt{'estimate'} && length $opt{'estimate'}) {
		$estimate_s = parse_estimate($opt{'estimate'});
		fail(2, "--estimate '$opt{'estimate'}' is not a duration like 2h, 1w2d or 5-7d") unless defined $estimate_s;
	}
	my @depends = split_job_ids(@{ $opt{'depends_on'} || [] });
	for my $dep (@depends) { fail(2, "depends-on '$dep' is not a job id") unless $dep =~ /^\d+$/; }
	my $generated_by = defined $opt{'generated_by'} ? trim_text($opt{'generated_by'}) : '';
	my $source_hash = defined $opt{'source_hash'} ? trim_text($opt{'source_hash'}) : '';
	my $prompt = defined $opt{'prompt'} ? trim_text($opt{'prompt'}) : '';
	my $thread = defined $opt{'thread'} ? trim_text($opt{'thread'}) : '';
	fail(2, "thread name '$thread' must use letters, digits, _ or -") unless !length($thread) || thread_name_ok($thread);
	my $host = defined $opt{'host'} ? trim_text($opt{'host'}) : '';

	my ($job, $similar, $inferred_parent);
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		if (!defined $parent) {
			# Agents routinely write the owning slice into the title --
			# "jawnql slice 13 ... (parent job 00000723)", "slice 3 (job
			# 00000703): ...", "slice 2 (702) WAL child" -- and then post
			# top-level anyway. Honour an explicit reference that resolves
			# to an existing job instead of orphaning the new slice.
			my %by_id = map { ($_->{'id'} // '') => $_ } grep { ref $_ eq 'HASH' } @jobs;
			for my $text ($title, $body) {
				my $cand;
				if ($text =~ /parent\s+job\s*#?0*(\d{1,12})/i) { $cand = $1; }
				elsif ($text =~ /\(\s*job\s*#?0*(\d{1,12})\s*\)/i) { $cand = $1; }
				elsif ($text =~ /\bjob\s*#?0*(\d{5,12})\b/i) { $cand = $1; }
				elsif ($text =~ /\(\s*0*(\d{3,5})\s*\)/) { $cand = $1; }
				next unless defined $cand && length $cand;
				my $pid = pad_id($cand);
				if ($by_id{$pid}) { $parent = $pid; $inferred_parent = $pid; last; }
			}
		}
		if (defined $parent) {
			my ($parent_job) = grep { ($_->{'id'} // '') eq $parent } @jobs;
			fail(1, "no parent job $parent") unless $parent_job;
		}
		if (!$opt{'allow_duplicate'}) {
			my $norm = lc $title;
			$norm =~ s/\s+/ /g;
			$norm =~ s/^\s+|\s+$//g;
			for my $existing (@jobs) {
				my $existing_parent = $existing->{'parent_id'};
				my $same_parent = (!defined $parent && !defined $existing_parent)
					|| (defined $parent && defined $existing_parent && $existing_parent eq $parent);
				next unless $same_parent;
				my $existing_title = lc($existing->{'title'} // '');
				$existing_title =~ s/\s+/ /g;
				$existing_title =~ s/^\s+|\s+$//g;
				if ($existing_title eq $norm) {
					fail(1, "duplicate job $existing->{'id'} ('$existing->{'title'}') already exists; pass --allow-duplicate to post another");
				}
				if (defined $opt{'task'} && length $opt{'task'} && ($existing->{'task'} // '') eq $task) {
					fail(1, "duplicate task '$task' already exists on job $existing->{'id'}; pass --allow-duplicate to post another");
				}
			}
		}
		my $my_id = next_job_id(\@jobs, $jdir);
		for my $dep (@depends) {
			fail(1, "no job $dep for depends-on") unless grep { ($_->{'id'} // '') eq $dep } @jobs;
			fail(2, "job $my_id cannot depend on itself") if $dep eq $my_id;
		}
		if (!$opt{'no_similar'}) {
			my @near = job_similar(\@jobs, {
				title => $title, body => $body, paths => \@paths, labels => \@labels, task => $task,
			}, { exclude => $my_id, min => 25, limit => 5 });
			$similar = \@near if @near;
			if (!defined $parent && !$opt{'allow_duplicate'}) {
				# Same task alone (+80) is not enough: a branch posts many
				# sibling jobs under one task slug, generic title words
				# (team/feedback, jawnql/slice) inflate the rest, and a
				# short title contained in another ("hot path work" in
				# "hot path worker") is not a duplicate. A sub-slice
				# reposted top-level shares code paths with its parent
				# AND its title substantively, or repeats the title.
				my ($strong) = grep {
					my $why = join('; ', @{ $_->{'why'} || [] });
					my ($words) = $why =~ /(\d+) title words/; $words ||= 0;
					my $shorter = length($title) < length($_->{'title'} // '') ? length($title) : length($_->{'title'} // '');
					my $title_signal = ($why =~ /same title/ && $shorter >= 20)
						|| ($why =~ /title contains/ && $shorter >= 20)
						|| $words >= 4;
					($_->{'score'} // 0) >= 80 && ($_->{'status'} // 'open') ne 'done'
						&& (($why =~ /paths/ && $title_signal) || ($why =~ /same title/ && $shorter >= 20))
				} @near;
				if ($strong) {
					my $nest = length($strong->{'parent_id'} // '') ? $strong->{'parent_id'} : $strong->{'id'};
					fail(1, "job $strong->{'id'} ('$strong->{'title'}') already covers this work (similar score $strong->{'score'}: "
						. join('; ', @{ $strong->{'why'} || [] })
						. "); repost with --parent $nest to nest it there, take that job instead, or pass --allow-duplicate for a genuinely new top-level job");
				}
			}
		}
		my $now  = time;
		$job = {
			id          => $my_id,
			title       => $title,
			body        => $body,
			labels      => \@labels,
			paths       => \@paths,
			status      => 'open',
			parent_id   => $parent,
			auto_close_with_parent => $auto_close,
			task        => $task,
			created_by  => $agent,
			created_at  => $now,
			updated_at  => $now,
			worktree    => $root,
			branch      => $branch,
			claim_id    => undef,
			claimed_by  => undef,
			claimed_at  => undef,
			completed_by => undef,
			completed_at => undef,
			completed_claim_id => undef,
			( length $acceptance ? ( acceptance => $acceptance ) : () ),
			( @verify ? ( verify => \@verify ) : () ),
			( length $source_ref ? ( source_ref => $source_ref ) : () ),
			( defined $order ? ( order => $order ) : () ),
			( defined $estimate_s ? ( estimate_s => $estimate_s ) : () ),
			( @depends ? ( depends_on => \@depends ) : () ),
			( length $generated_by ? ( generated_by => $generated_by ) : () ),
			( length $source_hash ? ( source_hash => $source_hash ) : () ),
			( length $prompt ? ( prompt => $prompt ) : () ),
			( length $thread ? ( thread => $thread ) : () ),
			( length $host ? ( host => $host ) : () ),
		};
		write_job($jdir, $job);
	});

	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, job => $job, similar => ($similar || []) }), "\n";
		return;
	}
	print "posted job $job->{'id'}" . (defined $inferred_parent ? " under parent $inferred_parent (named in the title)" : '') . "\n";
	print_job($job);
	if ($similar && @{$similar}) {
		print "similar jobs already on the board (take or link one instead, or pass --allow-duplicate if this is new):\n";
		print similar_line($_) . "\n" for @{$similar};
	}
}

sub cmd_similar {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my @jobs  = reconcile_and_read_jobs($board, $jdir);
	my $probe = {
		title  => defined $opt{'title'} ? trim_text($opt{'title'}) : '',
		body   => defined $opt{'body'} ? trim_text($opt{'body'}) : (defined $opt{'note'} ? trim_text($opt{'note'}) : ''),
		paths  => [ split_paths(@{ $opt{'paths'} || [] }) ],
		labels => [ split_labels(@{ $opt{'label'} || [] }) ],
		task   => defined $opt{'task'} ? trim_text($opt{'task'}) : '',
	};
	fail(2, 'similar wants --title, --body, --paths, --label or --task')
		unless length $probe->{'title'} || length $probe->{'body'} || @{ $probe->{'paths'} } || @{ $probe->{'labels'} } || length $probe->{'task'};
	my $status = defined $opt{'status'} && length $opt{'status'} ? lc $opt{'status'} : ($opt{'all'} ? 'all' : 'active');
	my %allowed = map { $_ => 1 } qw(active all open claimed planning building testing done completed);
	fail(2, "unknown status '$status' (want active, open, claimed, planning, building, testing, done or all)")
		unless $allowed{$status};
	my @pool = grep { job_matches($_, $status, [], undef) } @jobs;
	my $limit = (defined $opt{'limit'} && $opt{'limit'} =~ /^\d+$/) ? int($opt{'limit'}) : 8;
	my $min = (defined $opt{'min'} && $opt{'min'} =~ /^\d+$/) ? int($opt{'min'}) : 15;
	$min = 4 if length $probe->{'task'} && !$probe->{'title'} && !$probe->{'body'} && !@{ $probe->{'paths'} } && !@{ $probe->{'labels'} };
	$min = 4 if @{ $probe->{'labels'} } && !$probe->{'title'} && !$probe->{'body'} && !@{ $probe->{'paths'} } && !length $probe->{'task'};
	my $exclude = defined $opt{'exclude'} && length $opt{'exclude'} ? pad_id(trim_text($opt{'exclude'})) : '';
	my @found = job_similar(\@pool, $probe, { exclude => $exclude, limit => $limit, min => $min });
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, dir => $jdir, count => scalar(@found),
			probe => $probe, similar => \@found }), "\n";
		return;
	}
	print "similar jobs  $jdir  (status: $status)\n";
	if (!@found) { print "  no similar job found\n"; return; }
	print similar_line($_) . "\n" for @found;
}

sub cmd_list {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	# Read the job files once: the reconcile pass and the listing share the
	# decoded records (950 files took twice the JSON decode when read twice).
	my @jobs;
	with_lock($board, sub {
		@jobs = read_jobs($jdir);
		reconcile_stale_jobs_unlocked($board, $jdir, \@jobs, time);
	});
	my $eta_calibration = eta_annotate_jobs(\@jobs);
	my $status = defined $opt{'status'} && length $opt{'status'} ? lc $opt{'status'}
		: ($opt{'all'} ? 'all' : 'active');
	my %allowed = map { $_ => 1 } qw(active all open claimed planning building testing done completed);
	fail(2, "unknown status '$status' (want active, open, claimed, planning, building, testing, done or all)")
		unless $allowed{$status};
	my @labels = split_labels(@{ $opt{'label'} || [] });
	my $id     = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	my $parent = defined $opt{'parent'} && length $opt{'parent'} ? pad_id($opt{'parent'}) : undef;
	my $roots = $opt{'roots'} ? 1 : 0;
	my @selected = grep {
		job_matches($_, $status, \@labels, $id)
			&& (!defined $parent || ($_->{'parent_id'} // '') eq $parent)
			&& (!$roots || !length($_->{'parent_id'} // ''))
	} @jobs;
	@selected = sort job_sort @selected;

	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			dir   => $jdir,
			now   => time,
			count => scalar(@selected),
			calibration => $eta_calibration,
			jobs  => \@selected,
		}), "\n";
		return;
	}

	print "job board  $jdir\n";
	print "status: $status" . (@labels ? '  labels: ' . join(', ', @labels) : '') . "\n";
	if (!@selected) {
		print "  no jobs\n";
		return;
	}
	print "\n";
	print_job($_) for @selected;
}

sub cmd_take {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'take wants --id JOB_ID') unless defined $id;
	my $phase = 'claimed';
	if (defined $opt{'status'} && length $opt{'status'}) {
		$phase = lc $opt{'status'};
		my %in_progress = map { $_ => 1 } qw(claimed planning building testing);
		fail(2, "take --status must be claimed, planning, building or testing (got '$phase')")
			unless $in_progress{$phase};
	}
	my $explicit_claim = defined $opt{'claim'} && length $opt{'claim'} ? pad_id($opt{'claim'}) : undef;
	my $thread = defined $opt{'thread'} && length $opt{'thread'} ? "$opt{'thread'}" : '';
	my $branch = current_branch();
	my $more_help = (defined $ENV{'JAWNOS_CLAIM_TTL'} && $ENV{'JAWNOS_CLAIM_TTL'} =~ /^\d+$/)
		? int($ENV{'JAWNOS_CLAIM_TTL'}) : 12 * 3600;

	my ($job, $claim_id, $found_claim, @displaced);
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		reconcile_stale_jobs_unlocked($board, $jdir, \@jobs, time);
		($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
		fail(1, "no job $id") unless $job;
		if (($job->{'status'} // 'open') eq 'done') {
			fail(1, "job $id is already completed; post a follow-up or reopen it before taking it");
		}
		my $st = lc($job->{'status'} // 'open');
		# A shared co-edit (both the taker and the live holder claim opted into --shared)
		# links the holder's slice instead of taking it over (feedback 00000012).
		my $taker_claim;
		if (defined $explicit_claim && length $explicit_claim) {
			($taker_claim) = grep { pad_id($_->{'id'} // '') eq $explicit_claim } read_claims($board);
		}
		else {
			$taker_claim = find_worktree_claim($board, $root);
		}
		my $my_shared = (($taker_claim && $taker_claim->{'shared'}) || $opt{'shared'}) ? 1 : 0;
		my $shared_coedit = 0;
		if ($st =~ /^(?:claimed|planning|building|testing)$/ && !$opt{'force'}) {
			my $by = $job->{'claimed_by'} // '';
			my $wt = norm_path($job->{'worktree'} // '');
			my $mywt = norm_path($root);
			my $jc = $job->{'claim_id'} // '';
			my $same = (length $by && $by eq $agent)
				|| (length $wt && length $mywt && $wt eq $mywt)
				|| (defined $explicit_claim && length $explicit_claim && length $jc && pad_id($jc) eq $explicit_claim)
				|| (length $thread && (($job->{'thread'} // '') eq $thread));
			if (!$same) {
				if ($my_shared && length $jc) {
					my ($hc) = grep { pad_id($_->{'id'} // '') eq pad_id($jc) } read_claims($board);
					$shared_coedit = 1 if $hc && $hc->{'shared'} && !take_claim_stale($hc);
				}
				if (!$shared_coedit) {
					# A holder whose worktree is gone or whose pulse lease ran out is
					# not still doing the work: say so, so the agent knows --force is
					# the supported path for stale work.
					my $holder_stale = 1;
					my $hw = $job->{'worktree'} // '';
					if (length $hw && -d $hw) {
						my ($hc) = defined $jc && length $jc ? (grep { pad_id($_->{'id'} // '') eq pad_id($jc) } read_claims($board)) : ();
						$holder_stale = 0 if $hc && !take_claim_stale($hc);
						$holder_stale = 0 if !$hc && $job->{'claimed_at'} && time - $job->{'claimed_at'} < $more_help;
					}
					my $hint = $holder_stale
						? " (its holder looks stale: worktree gone or pulse expired; run agent_claim.pl adopt --id $id --job $id or pass --force)"
						: '';
					fail(1, "job $id is already $st by " . (length $by ? $by : 'another agent')
						. (length $wt ? " in worktree $wt" : '') . "; pass --force to take it over$hint");
				}
			}
		}
		$claim_id = $explicit_claim;
		if (!defined $claim_id) {
			$found_claim = find_worktree_claim($board, $root);
			$claim_id = $found_claim->{'id'} if $found_claim;
		}
		# Before any work starts: another live claim working on a shared code
		# path, or another agent's in-progress job with a shared code path,
		# means this job is already covered. Refuse unless --force so the agent
		# finds out now instead of after doing the job.
		my @cover = take_other_cover($board, $job, \@jobs, $agent, $root, $claim_id, $thread, undef, ($opt{'shared'} || $my_shared));
		if (@cover) {
			my $why = join('; ', map { $_->{'reason'} . ($_->{'worktree'} ? " in worktree $_->{'worktree'}" : '') } @cover);
			if (!$opt{'force'}) {
				if ($opt{'json'}) {
					print $JSON_OUT->encode({ ok => JSON::PP::false, action => 'refuse',
						blockers => \@cover, reason => "job $id is already covered: $why" }), "\n";
					exit 1;
				}
				print STDERR "agent_jobs: refused: job $id is already covered\n";
				for my $b (@cover) {
					print STDERR "  $b->{'reason'}", ($b->{'worktree'} ? " in worktree $b->{'worktree'}" : ''), "\n";
					print STDERR "    paths: " . join(', ', @{ $b->{'paths'} || [] }) . "\n" if @{ $b->{'paths'} || [] };
					print STDERR "    coordinate: agent_claim.pl message --to $b->{'id'} --text \"...\"\n" if ($b->{'kind'} // '') eq 'claim';
				}
				print STDERR "  Take the existing slice/job, message its holder, or pass --force to take it anyway.\n";
				exit 1;
			}
			@displaced = @cover;
		}
		my $now = time;
		if ($shared_coedit) {
			# A shared co-edit links the holder's slice without taking it over:
			# keep the holder's ownership fields.
			$job->{'updated_at'} = $now;
			write_job($jdir, $job);
		}
		else {
			$job->{'status'}     = $phase;
			$job->{'claimed_by'} = $agent;
			$job->{'claimed_at'} = $job->{'claimed_at'} || $now;
			$job->{'first_claimed_at'} = $job->{'first_claimed_at'} || $job->{'claimed_at'};
			$job->{'updated_at'} = $now;
			$job->{'worktree'}   = $root;
			$job->{'branch'}     = $branch if length $branch;
			$job->{'claim_id'}   = $claim_id if defined $claim_id;
			write_job($jdir, $job);
		}
	});

	if (@displaced) {
		notify_displaced_take($root, $agent, $job, \@displaced);
	}

	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, job => $job, claim_id => $claim_id,
			displaced => (@displaced ? \@displaced : undef) }), "\n";
		return;
	}
	print "took job $id  ", ($job->{'title'} // ''), "\n";
	if (defined $claim_id && length $claim_id) {
		print "  linked claim $claim_id\n";
	} else {
		print "  no active claim linked; run agent_claim.pl claim --goal \"$job->{'title'}\" --paths ... before editing\n";
	}
	if (@displaced) {
		print "  forced over ", scalar(@displaced), " existing cover(s); notified their holders:\n";
		print "    $_->{'reason'}", ($_->{'worktree'} ? " in worktree $_->{'worktree'}" : ''), "\n" for @displaced;
	}
}

# Tell the holders a --force take displaced that another agent is now on the
# job. Best effort: the claim script's message path resolves claim targets and
# pushes the realtime note; a fixture checkout without it skips quietly.
sub notify_displaced_take {
	my ($root, $agent, $job, $displaced) = @_;
	my $self_dir = $0;
	$self_dir =~ s{/[^/]+$}{};
	my $script = "$root/scripts/agent_claim.pl";
	$script = "$self_dir/agent_claim.pl" unless -f $script;
	return unless -f $script;
	my $text = "took job " . ($job->{'id'} // '?') . " ('" . substr(($job->{'title'} // ''), 0, 80)
		. "') over claim/job cover; I am working on it now. Reply if you already have work in progress.";
	for my $b (@$displaced) {
		next unless ($b->{'kind'} // '') eq 'claim' && length($b->{'id'} // '');
		my $err = gensym;
		my ($in, $out);
		my $pid = eval { open3($in, $out, $err, $^X, $script,
			'message', '--to', $b->{'id'}, '--text', $text, '--agent', $agent, '--json') };
		next unless $pid;
		close $in;
		local $/;
		my $o = <$out> // '';
		my $e = <$err> // '';
		waitpid($pid, 0);
	}
}

sub cmd_status {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	my $target = defined $opt{'status'} && length $opt{'status'} ? lc $opt{'status'} : '';
	fail(2, 'status wants --id JOB_ID and --status') unless defined $id && length $target;
	fail(2, "status cannot set '$target' (use complete --id $id to finish a job)")
		if $target eq 'done' || $target eq 'completed';
	my %allowed = map { $_ => 1 } qw(open claimed planning building testing);
	fail(2, "unknown status '$target' (want open, claimed, planning, building or testing)")
		unless $allowed{$target};
	my $branch = current_branch();

	my ($job, $claim_id);
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
		fail(1, "no job $id") unless $job;
		my $cur = lc($job->{'status'} // 'open');
		my $now = time;
		if ($cur eq 'done' && $target ne 'open') {
			fail(1, "job $id is done; reopen it with --status open first");
		}
		if ($target eq 'open') {
			$job->{'status'} = 'open';
			delete @{$job}{qw(claimed_by claimed_at claim_id worktree branch completed_by completed_at completed_claim_id auto_closed_by_job)};
			$job->{'updated_at'} = $now;
		} else {
			$job->{'status'} = $target;
			if (!defined $job->{'claimed_by'} || !length $job->{'claimed_by'}) {
				$job->{'claimed_by'} = $agent;
				$job->{'claimed_at'} = $job->{'claimed_at'} || $now;
				$job->{'first_claimed_at'} = $job->{'first_claimed_at'} || $job->{'claimed_at'};
				$job->{'worktree'}   = $root;
				$job->{'branch'}     = $branch if length $branch;
				my $found = find_worktree_claim($board, $root);
				$claim_id = $found->{'id'} if $found;
				$job->{'claim_id'}   = $claim_id if defined $claim_id;
			}
			$job->{'updated_at'} = $now;
		}
		write_job($jdir, $job);
	});

	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, job => $job, claim_id => $claim_id }), "\n";
		return;
	}
	print "job $id  status -> $job->{'status'}  ", ($job->{'title'} // ''), "\n";
}

sub cmd_complete {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'complete wants --id JOB_ID') unless defined $id;

	my ($job, $already, @auto_closed, @open_children, @related_open);
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
		fail(1, "no job $id") unless $job;
		$already = ($job->{'status'} // '') eq 'done';
		return if $already;
		my $now = time;
		$job->{'status'}             = 'done';
		$job->{'completed_by'}       = $agent;
		$job->{'completed_at'}       = $now;
		$job->{'completed_claim_id'} = $job->{'claim_id'} if defined $job->{'claim_id'};
		$job->{'updated_at'}         = $now;
		my $act_s = job_actual_s($job);
		$job->{'actual_s'} = $act_s if defined $act_s;
		write_job($jdir, $job);

		my @open = grep { ($_->{'status'} // 'open') ne 'done' && ($_->{'id'} // '') ne $id } @jobs;
		my @children = grep { ($_->{'parent_id'} // '') eq $id } @open;
		for my $child (@children) {
			push @open_children, $child unless $child->{'auto_close_with_parent'};
		}
		my %closed = ($id => 1);
		my $auto_close_kids;
		$auto_close_kids = sub {
			my ($parent_id) = @_;
			return if scalar(keys %closed) > 500;
			for my $child (sort { ($a->{'id'} // '') cmp ($b->{'id'} // '') } grep {
				($_->{'parent_id'} // '') eq $parent_id
					&& ($_->{'status'} // 'open') ne 'done'
					&& $_->{'auto_close_with_parent'}
					&& !$closed{$_->{'id'} // ''}
			} @open) {
				$closed{$child->{'id'}} = 1;
				$child->{'status'} = 'done';
				$child->{'completed_by'} = $agent;
				$child->{'completed_at'} = $now;
				$child->{'completed_claim_id'} = defined $child->{'claim_id'} ? $child->{'claim_id'} : $job->{'claim_id'};
				$child->{'auto_closed_by_job'} = $parent_id;
				$child->{'updated_at'} = $now;
				write_job($jdir, $child);
				push @auto_closed, $child;
				$auto_close_kids->($child->{'id'});
			}
		};
		$auto_close_kids->($id);
		my %child_id;
		$child_id{$_->{'id'} // ''} = 1 for @children;
		my @caveat_labels = qw(caveat risk gap bug critical follow-up);
		for my $other (@open) {
			my $oid = $other->{'id'} // '';
			next if $oid eq '' || $child_id{$oid};
			next unless jobs_path_overlap($job, $other);
			my %labels;
			$labels{lc($_)} = 1 for @{ $other->{'labels'} || [] };
			next unless grep { $labels{lc($_)} } @caveat_labels;
			push @related_open, $other;
		}
	});

	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, job => $job, already_done => $already ? JSON::PP::true : JSON::PP::false,
			auto_closed => \@auto_closed,
			open_children => \@open_children,
			related_open => \@related_open,
		}), "\n";
		return;
	}
	print(($already ? 'already completed job ' : 'completed job '), $id, '  ', ($job->{'title'} // ''), "\n");
	if (!$already) {
		if (@auto_closed) { print "  auto-closed linked job(s): " . join(', ', map { $_->{'id'} } @auto_closed) . "\n"; }
		for my $c (@open_children) { print '  open linked caveat/job ' . $c->{'id'} . ': ' . $c->{'title'} . "\n"; }
		for my $r (@related_open) { print '  path-entangled open caveat ' . $r->{'id'} . ': ' . $r->{'title'} . ' (not auto-closed)' . "\n"; }
	}
	if (!$already && defined $job->{'claim_id'} && length $job->{'claim_id'}) {
		print "  claim $job->{'claim_id'} can be released after the work lands\n";
	}
}

sub cmd_children {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'children wants --id JOB_ID') unless defined $id;
	my @jobs = read_jobs($jdir);
	my ($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
	fail(1, "no job $id") unless $job;
	my @kids = child_jobs(\@jobs, $id);
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, parent => $id, count => scalar(@kids), jobs => \@kids }), "\n";
		return;
	}
	print "children of $id  ", ($job->{'title'} // ''), "\n";
	if (!@kids) { print "  no child jobs\n"; return; }
	print_job($_) for @kids;
}

sub cmd_tree {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'tree wants --id JOB_ID') unless defined $id;
	my $depth = defined $opt{'depth'} ? int($opt{'depth'}) : 4;
	$depth = 0 if $depth < 0;
	$depth = 8 if $depth > 8;
	my @jobs = read_jobs($jdir);
	eta_annotate_jobs(\@jobs);
	my $node = build_tree(\@jobs, $id, $depth, {});
	fail(1, "no job $id") unless $node;
	my %by_id = map { ($_->{'id'} // '') => $_ } @jobs;
	my (@ancestors, %anc_seen);
	my $cur = $node->{'parent_id'};
	while (defined $cur && length $cur && !$anc_seen{$cur}++) {
		my $p = $by_id{$cur};
		last unless $p;
		unshift @ancestors, {
			id => ($p->{'id'} // ''),
			title => ($p->{'title'} // ''),
			status => ($p->{'status'} // 'open'),
			parent_id => ($p->{'parent_id'} // ''),
		};
		$cur = $p->{'parent_id'};
	}
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, id => $id, depth => $depth,
			ancestors => \@ancestors, job => $node }), "\n";
		return;
	}
	my $print_tree;
	$print_tree = sub {
		my ($n, $indent) = @_;
		my $pad = '  ' x $indent;
		my $labels = join(', ', @{ $n->{'labels'} || [] });
		print $pad, $n->{'id'}, '  ', ($n->{'status'} // 'open'), '  ',
			(length $labels ? "[$labels]  " : ''), ($n->{'title'} // ''), "\n";
		if (defined $n->{'estimate_s'}) {
			print $pad, '  estimate: ', duration_text($n->{'estimate_s'});
			print ' (suggested ', duration_text($n->{'eta_suggested_s'}), ')' if defined $n->{'eta_suggested_s'} && $n->{'eta_suggested_s'} != $n->{'estimate_s'};
			print "\n";
		}
		print $pad, '  eta remaining: ', duration_text($n->{'eta_remaining_s'}), "\n" if defined $n->{'eta_remaining_s'} && $n->{'eta_remaining_s'} > 0;
		$print_tree->($_, $indent + 1) for @{ $n->{'children'} || [] };
	};
	$print_tree->($node, 0);
}

# eta [--id JOB_ID]: the learned calibration (median actual/estimate over
# done jobs with both, overall and per label) and each estimated job's
# suggested ETA. With --id, that job plus its roadmap remaining ETA.
sub cmd_eta {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my @jobs  = read_jobs($jdir);
	my $cal   = eta_annotate_jobs(\@jobs);
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	my @estimated = grep { defined $_->{'estimate_s'} } @jobs;
	if (defined $id) {
		my ($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
		fail(1, "no job $id") unless $job;
		if ($opt{'json'}) {
			print $JSON_OUT->encode({ ok => JSON::PP::true, job => eta_mini($job), calibration => $cal }), "\n";
			return;
		}
		print_job($job);
		return;
	}
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, calibration => $cal,
			jobs => [ map { eta_mini($_) } sort { ($a->{'id'} // '') cmp ($b->{'id'} // '') } @estimated ] }), "\n";
		return;
	}
	if (defined $cal->{'factor'}) {
		print "calibration: x$cal->{'factor'} median actual/estimate over $cal->{'samples'} done job(s)\n";
	} else {
		print "calibration: no done job has both an estimate and an actual yet ($cal->{'samples'} samples)\n";
	}
	for my $k (sort keys %{ $cal->{'by_label'} }) {
		my $row = $cal->{'by_label'}{$k};
		print "  label $k: x$row->{'factor'} over $row->{'samples'} done job(s)\n";
	}
	if (!@estimated) { print "no estimated jobs on the board yet (post/update with --estimate 2d)\n"; return; }
	print "\n";
	print_job($_) for sort { ($a->{'id'} // '') cmp ($b->{'id'} // '') } @estimated;
}

# repair-encoding: rewrite job files whose text was stored mojibake
# (UTF-8 bytes read as Latin-1 and encoded again). Reads already repair
# in memory and the next write persists the fix; this rewrites the files
# now so stored text is clean for every other reader.
sub cmd_repair_encoding {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my ($files, $strings);
	with_lock($board, sub {
		$files = 0; $strings = 0;
		opendir(my $dh, $jdir) or fail(2, "cannot open $jdir: $!");
		my @names = sort grep { /^\d+\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			open(my $fh, '<', "$jdir/$name") or next;
			local $/;
			my $text = <$fh>;
			close $fh;
			my $j = eval { $JSON_ONE->decode($text // '') };
			next unless ref $j eq 'HASH';
			my $n = board_fix_deep($j);
			next unless $n;
			$j->{'id'} = $1 if $name =~ /^(\d+)\.json$/ && !length($j->{'id'} // '');
			write_job($jdir, $j);
			$files++; $strings += $n;
		}
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, files => $files + 0, strings => $strings + 0 }), "\n";
		return;
	}
	print "repaired encoding in $files job file(s), $strings string(s)\n";
}

sub cmd_update {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'update wants --id JOB_ID') unless defined $id;
	if ($opt{'narrow_to_claim'} && @{ $opt{'paths'} || [] }) {
		fail(2, 'update takes --paths or --narrow-to-claim, not both');
	}
	if (defined $opt{'thread'} && length trim_text($opt{'thread'})) {
		my $t = trim_text($opt{'thread'});
		fail(2, "thread name '$t' must use letters, digits, _ or -") unless thread_name_ok($t);
	}
	if (defined $opt{'order'} && int($opt{'order'}) < 0) {
		fail(2, '--order must be zero or more');
	}
	my $job;
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
		fail(1, "no job $id") unless $job;
		my $now = time;
		my $changed = 0;
		if ($opt{'narrow_to_claim'}) {
			my $claim = job_live_holder_claim($board, $job);
			fail(1, "job $id has no live holder claim to narrow to") unless $claim;
			my @declared = @{ $job->{'paths'} || [] };
			my @scoped = job_claim_scoped_paths(\@declared, $claim->{'paths'});
			fail(1, 'claim ' . ($claim->{'id'} // '?') . " has no paths scoped within job $id; nothing to narrow")
				unless @scoped;
			my %d = map { norm_path($_) => 1 } @declared;
			my %s = map { norm_path($_) => 1 } @scoped;
			fail(1, "job $id is already as narrow as its live claim " . ($claim->{'id'} // '?')
				. ' (' . join(',', @scoped) . ')')
				unless scalar(keys %d) != scalar(keys %s) || grep { !$s{norm_path($_)} } @declared;
			$job->{'paths'} = \@scoped;
			$changed = 1;
		}
		if (defined $opt{'title'}) {
			my $title = trim_text($opt{'title'});
			fail(2, 'update cannot clear --title') unless length $title;
			$job->{'title'} = $title;
			$changed = 1;
		}
		if (defined $opt{'task'}) {
			my $task = trim_text($opt{'task'});
			fail(2, 'update cannot clear --task') unless length $task;
			$task =~ s{[^A-Za-z0-9_.-]+}{-}g;
			for my $existing (@jobs) {
				next if ($existing->{'id'} // '') eq $id;
				if (($existing->{'task'} // '') eq $task) {
					fail(1, "duplicate task '$task' already exists on job $existing->{'id'}");
				}
			}
			$job->{'task'} = $task;
			$changed = 1;
		}
		if (defined $opt{'parent'}) {
			my $p = trim_text($opt{'parent'});
			if ($p eq 'none' || $p eq '-' || $p eq '0') {
				delete $job->{'parent_id'};
				delete $job->{'auto_close_with_parent'};
				$changed = 1;
			}
			else {
				my $pid = pad_id($p);
				fail(2, "update --parent wants a job id or 'none'") unless $pid =~ /^\d+$/;
				fail(2, 'a job cannot be its own parent') if $pid eq $id;
				fail(1, "no parent job $pid") unless grep { ($_->{'id'} // '') eq $pid } @jobs;
				fail(1, "job $pid is a descendant of $id; refusing the cycle")
					if job_is_ancestor(\@jobs, $job, (grep { ($_->{'id'} // '') eq $pid } @jobs)[0]);
				$job->{'parent_id'} = $pid;
				$changed = 1;
			}
		}
		if (defined $opt{'body'}) {
			my $body = trim_text($opt{'body'});
			if (length $body) { $job->{'body'} = $body; } else { delete $job->{'body'}; }
			$changed = 1;
		}
		for my $key (qw(acceptance source_ref generated_by source_hash prompt thread host)) {
			next unless defined $opt{$key};
			my $v = trim_text($opt{$key});
			if (length $v) { $job->{$key} = $v; } else { delete $job->{$key}; }
			$changed = 1;
		}
		if (defined $opt{'order'}) {
			$job->{'order'} = int($opt{'order'});
			$changed = 1;
		}
		if (defined $opt{'estimate'}) {
			my $v = trim_text($opt{'estimate'});
			if (!length $v) { delete $job->{'estimate_s'}; }
			else {
				my $est = parse_estimate($v);
				fail(2, "--estimate '$v' is not a duration like 2h, 1w2d or 5-7d") unless defined $est;
				$job->{'estimate_s'} = $est;
			}
			$changed = 1;
		}
		if (@{ $opt{'paths'} || [] }) {
			my @p = split_paths(@{ $opt{'paths'} });
			if (@p) { $job->{'paths'} = \@p; } else { delete $job->{'paths'}; }
			$changed = 1;
		}
		if (@{ $opt{'verify'} || [] }) {
			my @v = split_verify(@{ $opt{'verify'} });
			if (@v) { $job->{'verify'} = \@v; } else { delete $job->{'verify'}; }
			$changed = 1;
		}
		if (@{ $opt{'depends_on'} || [] }) {
			my @d = split_job_ids(@{ $opt{'depends_on'} });
			for my $dep (@d) {
				fail(2, "depends-on '$dep' is not a job id") unless $dep =~ /^\d+$/;
				fail(1, "no job $dep for depends-on") unless grep { ($_->{'id'} // '') eq $dep } @jobs;
				fail(2, "job $id cannot depend on itself") if $dep eq $id;
			}
			if (@d) { $job->{'depends_on'} = \@d; } else { delete $job->{'depends_on'}; }
			$changed = 1;
		}
		if ($changed) {
			$job->{'updated_at'} = $now;
			write_job($jdir, $job);
		}
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, job => $job }), "\n";
		return;
	}
	print "updated job $id  ", ($job->{'title'} // ''), "\n";
	print_job($job);
}

sub cmd_link {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	my $thread = defined $opt{'thread'} ? trim_text($opt{'thread'}) : '';
	fail(2, 'link wants --id JOB_ID and --thread NAME') unless defined $id && length $thread;
	fail(2, "thread name '$thread' must use letters, digits, _ or -") unless thread_name_ok($thread);
	my $host = defined $opt{'host'} ? trim_text($opt{'host'}) : '';
	my $job;
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
		fail(1, "no job $id") unless $job;
		my $now = time;
		$job->{'thread'} = $thread;
		$job->{'host'} = length $host ? $host : ($job->{'host'} // 'local');
		$job->{'thread_started_at'} = $now;
		$job->{'updated_at'} = $now;
		write_job($jdir, $job);
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, job => $job }), "\n";
		return;
	}
	print "linked job $id to thread $thread", (length($job->{'host'} // '') ? " on $job->{'host'}" : ''), "\n";
}

sub cmd_gate {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'gate wants --id JOB_ID') unless defined $id;
	my @jobs = reconcile_and_read_jobs($board, $jdir);
	my ($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
	fail(1, "no job $id") unless $job;
	my $g = job_gate(\@jobs, $job);
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, id => $id,
			ready => ($g->{'ready'} ? JSON::PP::true : JSON::PP::false),
			blockers => $g->{'blockers'} }), "\n";
		return;
	}
	if ($g->{'ready'}) { print "ready  $id  ", ($job->{'title'} // ''), "\n"; return; }
	print "blocked  $id  ", ($job->{'title'} // ''), "\n";
	for my $b (@{ $g->{'blockers'} }) {
		my $what = ($b->{'kind'} // '') eq 'path' ? 'path overlap with' : 'waiting on';
		my $paths = (ref $b->{'paths'} eq 'ARRAY' && @{ $b->{'paths'} }) ? ' (' . join(', ', @{ $b->{'paths'} }) . ')' : '';
		print "  $what $b->{'id'} [$b->{'status'}] ", ($b->{'title'} // ''), "$paths\n";
	}
}

sub cmd_ready {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $parent = defined $opt{'parent'} && length $opt{'parent'} ? pad_id($opt{'parent'}) : undef;
	fail(2, 'ready wants --parent JOB_ID') unless defined $parent;
	my @jobs = reconcile_and_read_jobs($board, $jdir);
	my ($p) = grep { ($_->{'id'} // '') eq $parent } @jobs;
	fail(1, "no parent job $parent") unless $p;
	my @out;
	for my $k (child_jobs(\@jobs, $parent)) {
		my $st = lc($k->{'status'} // 'open');
		my @blockers;
		if ($st ne 'open') {
			@blockers = ({ kind => 'status', id => ($k->{'id'} // ''), title => ($k->{'title'} // ''), status => $st });
		}
		elsif (length($k->{'thread'} // '')) {
			@blockers = ({ kind => 'status', id => ($k->{'id'} // ''), title => ($k->{'title'} // ''), status => $st });
		}
		else {
			my $g = job_gate(\@jobs, $k);
			@blockers = @{ $g->{'blockers'} };
		}
		push @out, {
			id => ($k->{'id'} // ''), title => ($k->{'title'} // ''), status => $st,
			order => $k->{'order'}, task => $k->{'task'},
			paths => $k->{'paths'} || [], depends_on => $k->{'depends_on'} || [],
			acceptance => $k->{'acceptance'} // '', verify => $k->{'verify'} || [],
			body => $k->{'body'} // '', source_ref => $k->{'source_ref'} // '',
			thread => $k->{'thread'} // '', host => $k->{'host'} // '',
			ready => (@blockers ? 0 : 1), blockers => \@blockers,
		};
	}
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, parent => $parent, jobs => \@out }), "\n";
		return;
	}
	print "ready slices for $parent  ", ($p->{'title'} // ''), "\n";
	for my $o (@out) {
		print '  ', ($o->{'ready'} ? 'ready   ' : 'blocked '), $o->{'id'}, '  ', $o->{'title'};
		if (!$o->{'ready'}) {
			print '  (', join('; ', map { ($_->{'kind'} // '') . ' ' . ($_->{'id'} // '') . ' ' . ($_->{'status'} // '') } @{ $o->{'blockers'} }), ')';
		}
		print "\n";
	}
}

sub cmd_vote {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'vote wants --id JOB_ID') unless defined $id;
	fail(2, 'vote wants --vote up, down or none') unless defined $opt{'vote'} && length $opt{'vote'};
	my $vote = lc $opt{'vote'};
	$vote = 'none' if $vote eq 'clear';
	fail(2, "vote must be up, down or none (got '$vote')")
		unless $vote eq 'up' || $vote eq 'down' || $vote eq 'none';

	my $job;
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		($job) = grep { ($_->{'id'} // '') eq $id } @jobs;
		fail(1, "no job $id") unless $job;
		my $now = time;
		if ($vote eq 'none') {
			delete @{$job}{qw(vote voted_by voted_at)};
		} else {
			$job->{'vote'}     = $vote;
			$job->{'voted_by'} = $agent;
			$job->{'voted_at'} = $now;
		}
		$job->{'updated_at'} = $now;
		write_job($jdir, $job);
	});

	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, job => $job, vote => ($job->{'vote'} // 'none') }), "\n";
		return;
	}
	print "job $id  vote -> ", ($job->{'vote'} // 'none'), '  ', ($job->{'title'} // ''), "\n";
}

sub cmd_delete {
	my ($root, $common) = @_;
	my $board = board_dir($common);
	my $jdir  = jobs_dir($board);
	my $id    = defined $opt{'id'} && length $opt{'id'} ? pad_id($opt{'id'}) : undef;
	fail(2, 'delete wants --id JOB_ID') unless defined $id;

	my ($job, @removed);
	with_lock($board, sub {
		my @jobs = read_jobs($jdir);
		my %by = map { ($_->{'id'} // '') => $_ } @jobs;
		$job = $by{$id};
		fail(1, "no job $id") unless $job;
		# Removing a roadmap or a slice group also removes its slices: an
		# orphaned child would otherwise come back as a root card on the next board read.
		my @ids = ($id);
		my %seen = ($id => 1);
		for (my $i = 0; $i < @ids; $i++) {
			my $cur = $ids[$i];
			for my $j (@jobs) {
				next unless ($j->{'parent_id'} // '') eq $cur;
				my $jid = $j->{'id'} // '';
				next unless length $jid && $by{$jid} && !$seen{$jid}++;
				push @ids, $jid;
			}
		}
		my $tomb_dir = "$jdir/.tombstones";
		make_path($tomb_dir) unless -d $tomb_dir;
		my $now = time;
		my $by_agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
		for my $jid (@ids) {
			my $j = $by{$jid} or next;
			seq_bump($jdir, $jid);
			my $path = "$jdir/$jid.json";
			unlink($path) or fail(2, "cannot remove $path: $!");
			my %tomb = %{$j};
			$tomb{'deleted_at'} = $now;
			$tomb{'deleted_by'} = $by_agent;
			$tomb{'deleted_root'} = $id;
			open(my $tf, '>', "$tomb_dir/$jid.json") or fail(2, "cannot write tombstone $jid: $!");
			print $tf $JSON->encode(\%tomb);
			close($tf) or fail(2, "cannot close tombstone $jid: $!");
			push @removed, $jid;
		}
	});
	@removed = ($id) unless @removed;

	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, deleted => $id, title => ($job->{'title'} // ''),
			deleted_ids => \@removed, count => scalar(@removed), tombstones => scalar(@removed) }), "\n";
		return;
	}
	print "deleted job $id  ", ($job->{'title'} // ''), (@removed > 1 ? '  (+' . (@removed - 1) . ' slices)' : ''), "\n";
}
