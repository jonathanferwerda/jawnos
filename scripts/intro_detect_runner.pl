#!/usr/bin/env perl
# intro_detect_runner.pl - one season's intro scan, outside the tree.
#
# The Music app's Learn this season starts this script detached in its own
# session. It is not a tree program, and its command line names no program in
# scripts/manager_killer.pl, so an update that restarts the Manager (or the
# whole tree) does not stop a long scan. It writes its progress and its answer
# to the house cache itself, so nothing depends on the process that launched it.
#
#   perl scripts/intro_detect_runner.pl --folder DIR
#
# One runner per folder: the lock file is taken with flock, so a second launch
# exits instead of scanning twice. The kernel releases the lock when this
# process exits, even on a signal; the next status poll sees the dead pid and
# lets Learn this season start a fresh run.
use strict;
use warnings;
use FindBin;
use Fcntl qw(:flock);
require Mojo::JSON;
chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';

# --priority is the file the person is playing: it is read first so the open
# player can skip its intro and credits. --file is the credits-only run's one
# file (a movie loose in a library root). --chapters-only is the self-heal for a
# season whose windows are already learned: only the subtitle chapter pass runs.
my $folder = '';
my $file = '';
my $priority = '';
my $credits_only = 0;
my $chapters_only = 0;
for (my $i = 0; $i < @ARGV; $i++) {
	$folder = $ARGV[$i + 1] if $ARGV[$i] eq '--folder' && defined $ARGV[$i + 1];
	$file = $ARGV[$i + 1] if $ARGV[$i] eq '--file' && defined $ARGV[$i + 1];
	$priority = $ARGV[$i + 1] if $ARGV[$i] eq '--priority' && defined $ARGV[$i + 1];
	$credits_only = 1 if $ARGV[$i] eq '--credits-only';
	$chapters_only = 1 if $ARGV[$i] eq '--chapters-only';
}
unless (length $folder && -d $folder) {
	print STDERR "intro_detect_runner: --folder is not a directory\n";
	exit 2;
}

my $key = &subs::music_intro_key($folder);
my $lock_path = &subs::home('~/.president/intro_detect.' . $key . '.lock');
open(my $lock, '>>', $lock_path) or do {
	print STDERR "intro_detect_runner: cannot open $lock_path: $!\n";
	exit 1;
};
unless (flock($lock, LOCK_EX | LOCK_NB)) {
	# Another runner owns this folder. That is a successful no-op.
	exit 0;
}

my $result = &subs::music_intro_detector_run($folder, $$, $file, $credits_only, $priority, $chapters_only);
if (!$result->{'ok'}) {
	&subs::log_writer('intro detect runner: ' . ($result->{'error'} || 'the scan failed'));
}
close($lock);
exit($result->{'ok'} ? 0 : 1);
