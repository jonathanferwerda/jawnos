package JawnOS::Log;

# A Mojo::Log whose append never waits on the log file's lock.
#
# Mojo::Log::append wraps every line in a blocking flock(LOCK_EX). Every worker
# of a tree appends to the same ~/manager.log, so when one worker is stuck in
# that write (a hung filesystem, a full disk) it holds the lock while every
# other worker, and the master, queue behind it on locks_lock_inode_wait. They
# stop accepting connections: on 2027-01-01 dev's Manager :3001 backed up 2500
# queued connections and the laptop's claim-board request timed out at 30s, so
# the Claims panel never loaded. A log line is never worth a wedged tree: take
# the lock only if it is free, and append anyway. O_APPEND puts each line at
# the end of the file, and a rare interleaved line is far cheaper than a tree
# that will not answer.

use Mojo::Base 'Mojo::Log';
use Carp qw(croak);
use Fcntl qw(:flock);
use Mojo::Util qw(encode);

sub append {
	my ($self, $msg) = @_;

	return unless my $handle = $self->handle;
	my $locked = eval { flock $handle, LOCK_EX | LOCK_NB };
	my $ok = $handle->print(encode('UTF-8', $msg));
	# flush, not only the unlock: Mojo::Log's flock(LOCK_UN) flushed the line out,
	# so without a lock we must flush here or the line sits in the buffer.
	$handle->flush;
	flock $handle, LOCK_UN if $locked;
	croak "Can't write to log: $!" unless $ok;
	return;
}

1;
