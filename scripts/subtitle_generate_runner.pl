#!/usr/bin/perl
# subtitle_generate_runner.pl - one folder's subtitle job, outside the tree.
#
# The Music player's Generate subtitles button and the Always mode's single
# episode both start this script detached in its own session. It is not a tree
# program and its command line names no program in scripts/manager_killer.pl,
# so an update that restarts the Manager (or the whole tree) does not stop a
# season that is still transcribing. It writes its progress and its answer to
# the house cache itself, so nothing depends on the process that launched it.
#
#   perl scripts/subtitle_generate_runner.pl --folder DIR [--file FILE]
#
# One runner per folder: the lock file is taken with flock, so a second launch
# exits instead of transcribing the same episodes twice. The kernel releases
# the lock when this process exits, even on a signal; the next status poll sees
# the dead pid and lets the button start a fresh run.
use strict;
use warnings;
use FindBin;
use Fcntl qw(:flock);

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';

my ($folder, $file) = ('', '');
for (my $i = 0; $i < @ARGV; $i++) {
	$folder = $ARGV[$i + 1] if $ARGV[$i] eq '--folder' && defined $ARGV[$i + 1];
	$file = $ARGV[$i + 1] if $ARGV[$i] eq '--file' && defined $ARGV[$i + 1];
}
unless (length $folder && -d $folder) {
	print STDERR "subtitle_generate_runner: --folder is not a directory\n";
	exit 2;
}

my $key = &subs::music_subtitle_key($folder);
my $lock_path = &subs::home('~/.president/subtitle_generate.' . $key . '.lock');
open(my $lock, '>>', $lock_path) or do {
	print STDERR "subtitle_generate_runner: cannot open $lock_path: $!\n";
	exit 1;
};
unless (flock($lock, LOCK_EX | LOCK_NB)) {
	# Another runner owns this folder. That is a successful no-op.
	exit 0;
}

&subs::log_writer('subtitle runner: started ' . $folder . (length $file ? " (one file: $file)" : ''));
my $result = &subs::music_subtitle_run($folder, $file, $$);
my $failed = ref $result->{'failed'} eq 'ARRAY' ? scalar @{$result->{'failed'}} : 0;
&subs::log_writer('subtitle runner: ' . ($result->{'ok'} ? 'done' : 'failed')
	. ' total=' . ($result->{'total'} // 0)
	. ' present=' . ($result->{'present'} // 0)
	. ' extracted=' . ($result->{'extracted'} // 0)
	. ' generated=' . ($result->{'generated'} // 0)
	. ' failed=' . $failed
	. ($result->{'error'} ? ' error=' . $result->{'error'} : ''));
if (!$result->{'ok'}) {
	&subs::log_writer('subtitle generate runner: ' . ($result->{'error'} || 'the run failed'));
}
close($lock);
exit($result->{'ok'} ? 0 : 1);
