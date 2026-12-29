#!/usr/bin/perl

# roadmap_slices.pl - seed child slice jobs from a roadmap document.
#
# Reads one roadmap job from the shared job board (scripts/agent_jobs.pl), finds
# the source document named by its body ("Source: docs/..."), parses its
# "### Slice N — title" sections and creates one child slice job per section
# under the roadmap job. Bullets marked landed/started/staged are summarised as
# landed; the remaining bullets and the Exit line become open work and
# acceptance. Re-running is safe: a child with the same task slug or source_ref
# is skipped, and an unclaimed open child is updated only when its source hash
# changed. A claimed or done child is never replaced.
#
#   perl scripts/roadmap_slices.pl --job JOB_ID [--root DIR] [--doc FILE]
#                                  [--agent ID] [--no-update] [--dry-run] [--json]
#
# Exit: 0 ok - 1 job or doc missing, or a post failed - 2 usage.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Digest::MD5 qw(md5_hex);
use Encode qw(encode_utf8);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

my %opt = (
	root      => undef,
	job       => undef,
	doc       => undef,
	agent     => undef,
	no_update => 0,
	dry_run   => 0,
	json      => 0,
	help      => 0,
);
GetOptions(
	'root=s'    => \$opt{'root'},
	'job=s'     => \$opt{'job'},
	'doc=s'     => \$opt{'doc'},
	'agent=s'   => \$opt{'agent'},
	'no-update' => \$opt{'no_update'},
	'dry-run'   => \$opt{'dry_run'},
	'json'      => \$opt{'json'},
	'help|h'    => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

my $job_id = defined $opt{'job'} && length $opt{'job'} ? pad_id($opt{'job'}) : undef;
fail(2, '--job JOB_ID is required') unless defined $job_id && $job_id =~ /^\d+$/;

my $root = defined $opt{'root'} && length $opt{'root'} ? abs_path($opt{'root'}) : repo_root();
fail(1, 'not in a git checkout (pass --root DIR)')
	unless defined $root && length $root && -d $root;
my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'}
	: (defined $ENV{'JAWNOS_AGENT'} && length $ENV{'JAWNOS_AGENT'} ? $ENV{'JAWNOS_AGENT'} : 'doc-slicer');

my $JSON = JSON::PP->new->utf8;
my $JSON_OUT = JSON::PP->new->canonical;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my ($jrc, $jout, $jerr) = run_jobs($root, 'list', '--status', 'all', '--id', $job_id, '--json');
fail(1, "could not read job $job_id (exit $jrc): " . (length($jout) ? $jout : $jerr)) if $jrc != 0;
my $listed = eval { $JSON->decode($jout) };
fail(1, 'could not parse the job board JSON') unless ref $listed eq 'HASH' && ref $listed->{'jobs'} eq 'ARRAY';
my ($job) = grep { ref $_ eq 'HASH' && ($_->{'id'} // '') eq $job_id } @{ $listed->{'jobs'} };
fail(1, "no job $job_id") unless $job;

my $doc_arg = defined $opt{'doc'} && length $opt{'doc'} ? $opt{'doc'} : '';
if (!length $doc_arg) {
	my $body = $job->{'body'} // '';
	if ($body =~ /^\s*Source:\s*(\S+)\s*$/mi) {
		$doc_arg = $1;
	}
	if (!length $doc_arg) {
		for my $p (@{ (ref $job->{'paths'} eq 'ARRAY') ? $job->{'paths'} : [] }) {
			if (defined $p && $p =~ /\.md$/) { $doc_arg = $p; last; }
		}
	}
}
fail(1, "job $job_id names no source document (pass --doc FILE)") unless length $doc_arg;

my $doc_abs = $doc_arg =~ m{^/} ? abs_path($doc_arg) : abs_path("$root/$doc_arg");
fail(1, "source document not found: $doc_arg") unless defined $doc_abs && -f $doc_abs;
fail(1, "source document is outside the repo: $doc_arg")
	unless index($doc_abs, "$root/") == 0;
my $doc_rel = substr($doc_abs, length($root) + 1);

open(my $fh, '<:encoding(UTF-8)', $doc_abs) or fail(1, "cannot read $doc_rel: $!");
my @lines = <$fh>;
close $fh;
chomp @lines;
s/\r$// for @lines;

my @slices = parse_slices(\@lines);
fail(1, "no '### Slice' sections found in $doc_rel") unless @slices;

my $parent_task = defined $job->{'task'} && length $job->{'task'} ? $job->{'task'} : 'roadmap-' . $job_id;
$parent_task =~ s{[^A-Za-z0-9_.-]+}{-}g;
$parent_task =~ s{^-+|-+$}{}g;
$parent_task = 'roadmap-' . $job_id unless length $parent_task;

my ($crc, $cout, $cerr) = run_jobs($root, 'children', '--id', $job_id, '--json');
my $kids = $crc == 0 ? eval { $JSON->decode($cout) } : undef;
my @existing = (ref $kids eq 'HASH' && ref $kids->{'jobs'} eq 'ARRAY') ? @{ $kids->{'jobs'} } : ();
my (%by_task, %by_ref);
for my $k (@existing) {
	next unless ref $k eq 'HASH';
	$by_task{ $k->{'task'} // '' } = $k if length($k->{'task'} // '');
	$by_ref{ $k->{'source_ref'} // '' } = $k if length($k->{'source_ref'} // '');
}

my (@posted, @updated, @skipped, @failed);
for my $s (@slices) {
	my $title = $s->{'title'};
	my $key = $s->{'key'};
	my $task = "$parent_task-$key";
	my $source_ref = "$doc_rel#$key";
	my $ex = $by_task{$task} || $by_ref{$source_ref};
	if ($ex) {
		my $eid = $ex->{'id'} // '';
		my $status = lc($ex->{'status'} // 'open');
		my $claimed = $status =~ /^(?:claimed|planning|building|testing|done)$/
			|| length($ex->{'claimed_by'} // '') || length($ex->{'claim_id'} // '');
		my $same = (($ex->{'source_hash'} // '') eq $s->{'source_hash'})
			&& (($ex->{'title'} // '') eq $title);
		if ($same) {
			push @skipped, { id => $eid, title => $title, task => $task, reason => 'present' };
			next;
		}
		if ($opt{'no_update'}) {
			push @skipped, { id => $eid, title => $title, task => $task, reason => 'changed, --no-update' };
			next;
		}
		if ($claimed) {
			push @skipped, { id => $eid, title => $title, task => $task, reason => "changed but $status or claimed" };
			next;
		}
		if ($opt{'dry_run'}) {
			push @updated, { id => $eid, title => $title, task => $task };
			next;
		}
		my @argv = ( 'update', '--id', $eid, '--json',
			'--title', $title, '--body', $s->{'body'},
			'--source-ref', $source_ref, '--source-hash', $s->{'source_hash'} );
		push @argv, ( '--acceptance', $s->{'acceptance'} ) if length($s->{'acceptance'} // '');
		push @argv, ( '--order', $s->{'order'} ) if defined $s->{'order'};
		push @argv, ( '--estimate', $s->{'estimate'} ) if length($s->{'estimate'} // '');
		my ($urc, $uout, $uerr) = run_jobs($root, @argv);
		my $uans = eval { $JSON->decode($uout) };
		if ($urc == 0 && ref $uans eq 'HASH' && $uans->{'ok'}) {
			push @updated, { id => $eid, title => $title, task => $task, source_ref => $source_ref };
		}
		else {
			push @failed, { id => $eid, title => $title, task => $task,
				error => (length($uerr) ? $uerr : (length($uout) ? $uout : "exit $urc")) };
		}
		next;
	}
	if ($opt{'dry_run'}) {
		push @posted, { id => '', title => $title, task => $task, source_ref => $source_ref };
		next;
	}
	my @argv = ( 'post', '--json', '--agent', $agent,
		'--title', $title, '--body', $s->{'body'},
		'--label', 'slice', '--parent', $job_id, '--task', $task,
		'--source-ref', $source_ref, '--generated-by', 'doc-slicer',
		'--source-hash', $s->{'source_hash'} );
	push @argv, ( '--acceptance', $s->{'acceptance'} ) if length($s->{'acceptance'} // '');
	push @argv, ( '--order', $s->{'order'} ) if defined $s->{'order'};
	push @argv, ( '--estimate', $s->{'estimate'} ) if length($s->{'estimate'} // '');
	my ($prc, $pout, $perr) = run_jobs($root, @argv);
	my $pans = eval { $JSON->decode($pout) };
	if ($prc == 0 && ref $pans eq 'HASH' && ref $pans->{'job'} eq 'HASH') {
		my $pjob = $pans->{'job'};
		push @posted, { id => $pjob->{'id'}, title => $pjob->{'title'},
			task => $pjob->{'task'}, source_ref => $pjob->{'source_ref'} };
	}
	else {
		push @failed, { title => $title, task => $task,
			error => (length($perr) ? $perr : (length($pout) ? $pout : "exit $prc")) };
	}
}

if ($opt{'json'}) {
	print $JSON_OUT->encode({
		ok      => (@failed ? JSON::PP::false : JSON::PP::true),
		dry_run => ($opt{'dry_run'} ? JSON::PP::true : JSON::PP::false),
		job     => $job_id,
		doc     => $doc_rel,
		parsed  => scalar(@slices),
		posted  => \@posted,
		updated => \@updated,
		skipped => \@skipped,
		failed  => \@failed,
	}), "\n";
}
else {
	my $tag = $opt{'dry_run'} ? 'would post' : 'posted';
	for my $p (@posted) {
		print $tag, ' ', (length($p->{'id'} // '') ? $p->{'id'} . '  ' : ''), $p->{'task'}, '  ', $p->{'title'}, "\n";
	}
	for my $u (@updated) {
		my $utag = $opt{'dry_run'} ? 'would update ' : 'updated ';
		print $utag, $u->{'id'}, '  ', $u->{'task'}, '  ', $u->{'title'}, "\n";
	}
	for my $s (@skipped) {
		print 'present  ', ($s->{'id'} // ''), '  ', $s->{'task'}, '  ', $s->{'title'}, "\n";
	}
	for my $f (@failed) {
		print STDERR 'FAILED  ', ($f->{'task'} // ''), '  ', ($f->{'title'} // ''), ': ', ($f->{'error'} // ''), "\n";
	}
	printf "roadmap slices: job %s  doc %s  %d %s, %d updated, %d skipped, %d failed\n",
		$job_id, $doc_rel, scalar(@posted), $tag, scalar(@updated), scalar(@skipped), scalar(@failed);
}
exit(@failed ? 1 : 0);

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print {$fh} <<'USAGE';
roadmap_slices.pl - seed child slice jobs from a roadmap document

  perl scripts/roadmap_slices.pl --job JOB_ID [--root DIR] [--doc FILE]
                                 [--agent ID] [--no-update] [--dry-run] [--json]

Reads the roadmap job from scripts/agent_jobs.pl, takes the source document from
its "Source: docs/..." line (or its .md path), and creates one child job per
"### Slice N — title" section, labelled slice, with source_ref, order, Exit as
acceptance and a summary of landed versus open bullets. Re-running is idempotent:
an existing child with the same task or source_ref is skipped, and an unclaimed
open child is updated only when its source hash changed. --dry-run prints what
it would change and writes nothing.

USAGE
	exit $code;
}

sub fail {
	my ($code, $msg) = @_;
	$msg =~ s/\n$//;
	print STDERR "roadmap_slices: $msg\n";
	exit $code;
}

sub repo_root {
	my $cwd = getcwd();
	return undef unless defined $cwd && length $cwd;
	my ($code, $out) = run_git($cwd, 'rev-parse', '--show-toplevel');
	$out =~ s/\s+$//;
	return undef unless $code == 0 && length $out;
	return abs_path($out);
}

sub run_git {
	my ($dir, @argv) = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, 'git', '-C', $dir, @argv) };
	return (1, '') unless $pid;
	close $in;
	local $/;
	my $o = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $o);
}

sub run_jobs {
	my ($dir, @argv) = @_;
	my $script = "$dir/scripts/agent_jobs.pl";
	return (1, '', "no scripts/agent_jobs.pl in $dir") unless -f $script;
	my $old = getcwd();
	chdir($dir) or return (1, '', "chdir $dir: $!");
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, $script, @argv) };
	if (!$pid) {
		my $e = $@;
		chdir($old) if defined $old;
		return (1, '', "could not run agent_jobs.pl: $e");
	}
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $code = $? >> 8;
	chdir($old) if defined $old;
	return ($code, $o, $e);
}

sub pad_id {
	my ($id) = @_;
	$id = '' unless defined $id;
	return sprintf('%08d', $id) if $id =~ /^\d+$/;
	return $id;
}

sub trim {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	return $s;
}

sub plain_title {
	my ($s) = @_;
	$s = trim($s);
	$s =~ s/\*\*//g;
	$s =~ s/`//g;
	return $s;
}

sub slug {
	my ($s) = @_;
	$s = lc($s // '');
	$s =~ s/[^a-z0-9]+/-/g;
	$s =~ s/^-+|-+$//g;
	return length $s ? $s : 'slice';
}

sub parse_slices {
	my ($lines) = @_;
	my @out;
	my $i = 0;
	while ($i <= $#{$lines}) {
		my $l = $lines->[$i];
		if ($l =~ /^#{2,3}\s+Slice\b\s*(\d+)?\s*(?:[—–\-:]\s*)?(.*?)\s*$/) {
			my ($num, $raw_title) = ($1, $2);
			my $j = $i + 1;
			while ($j <= $#{$lines}) {
				last if $lines->[$j] =~ /^#{1,6}\s/;
				$j++;
			}
			my @sec = @{$lines}[$i .. $j - 1];
			my $title = plain_title($raw_title);
			my $key = (defined $num && $num =~ /^\d+$/) ? "slice-$num" : slug($title);
			my $order = (defined $num && $num =~ /^\d+$/) ? int($num) : scalar(@out) + 1;
			my ($exit, @bullets) = section_parts(\@sec);
			my $estimate = section_estimate(\@sec);
			my (@landed, @open);
			for my $b (@bullets) {
				if ($b =~ /^\*\*[^*]{0,140}?\b(?:landed|started|staged|done|complete(?:d)?)\b/i) {
					push @landed, $b;
				}
				else {
					push @open, $b;
				}
			}
			my $shown = @open > 20 ? 20 : scalar(@open);
			my @open_text = $shown ? map { '- ' . $open[$_] } (0 .. $shown - 1) : ('None named in the source section.');
			push @open_text, '- ... ' . (scalar(@open) - $shown) . ' more open bullet(s) in the source.' if scalar(@open) > $shown;
			my $heading = defined $num && $num =~ /^\d+$/ ? "Slice $num - $title" : "Slice - $title";
			my @parts = (
				"Source slice: $title",
				'Landed items summarised: ' . scalar(@landed),
				"Open work:\n" . join("\n", @open_text),
				(length $exit ? "Exit: $exit" : ()),
				"Source: $doc_rel#$key",
			);
			my $body = join("\n\n", @parts);
			$body = substr($body, 0, 6000) . "\n..." if length($body) > 6000;
			push @out, {
				key => $key,
				order => $order,
				title => $heading,
				body => $body,
				acceptance => $exit,
				source_ref => "$doc_rel#$key",
				source_hash => md5_hex(encode_utf8(join("\n", @sec))),
				landed => scalar(@landed),
				open => scalar(@open),
				(length $estimate ? (estimate => $estimate) : ()),
			};
			$i = $j;
		}
		else {
			$i++;
		}
	}
	return @out;
}

# The slice section's own estimate line, when it states one:
# "- **Estimate:** 2-3 d", "Estimate: 1w" or "**Estimate:** 5–7 person-weeks".
# Returns the duration text agent_jobs.pl --estimate parses, or ''.
sub section_estimate {
	my ($sec) = @_;
	for my $line (@{$sec}) {
		next unless $line =~ /Estimate:?\*+\s*:?\s*(.*)$/i || $line =~ /\bEstimate:\s*(.*)$/i;
		my $rest = $1 // '';
		if ($rest =~ /^\s*(\d+(?:\.\d+)?\s*(?:[-\x{2013}\x{2014}]|to)\s*\d+(?:\.\d+)?\s*(?:person-weeks?|weeks?|days?|hours?|minutes?|[smhdw]\b)?)/i) { return trim($1); }
		if ($rest =~ /^\s*(\d+(?:\.\d+)?\s*(?:person-weeks?|weeks?|days?|hours?|minutes?|[smhdw]\b)(?:\s*\d+(?:\.\d+)?\s*(?:person-weeks?|weeks?|days?|hours?|minutes?|[smhdw]\b))?)/i) { return trim($1); }
	}
	return '';
}

sub section_parts {
	my ($sec) = @_;
	my $exit = '';
	my @bullets;
	my $cur;
	my $mode = '';
	for my $line (@{$sec}[1 .. $#{$sec}]) {
		if ($line =~ /^\s*(?:\*\*)?Exit:?(?:\*\*)?\s*(.*)$/i) {
			$mode = 'exit';
			$exit = trim($1);
			next;
		}
		if ($line =~ /^\s*[-*]\s+(.*)$/) {
			$mode = 'bullet';
			$cur = { text => trim($1) };
			push @bullets, $cur;
			next;
		}
		if ($line =~ /^\s*$/) {
			$mode = '';
			next;
		}
		if ($mode eq 'exit') {
			my $t = trim($line);
			$exit = length($exit) && length($t) ? "$exit $t" : ($exit . $t);
		}
		elsif ($mode eq 'bullet' && $cur) {
			my $t = trim($line);
			$cur->{'text'} = length($cur->{'text'}) && length($t) ? $cur->{'text'} . ' ' . $t : ($cur->{'text'} . $t);
		}
	}
	return ($exit, map { $_->{'text'} } @bullets);
}
