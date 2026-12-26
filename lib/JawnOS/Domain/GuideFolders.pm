package subs;

# The Guide's folders answers: the copy/archive/cloud jobs the Folders app
# shows, what is waiting in its queue, the free space a machine has for a
# CloudSync, and one home folder's listing - read-only and bounded.
#
# Folders is a fingerprint-gated hidden app: the same unlock folders, music
# and gallery require is subs::private_reachable_now() together with
# subs::private_revealed($device) (lib/JawnOS/Domain/Appointment.pm, and
# docs/jawncode.md "The fingerprint rule"). The folders app_actions
# (job, queue, space in perl/gb/app_actions.jawncode) carry no fingerprint
# mark of their own - the compiler marks only compute/run-command bodies -
# so this gate lives here, at the answer, exactly as the panel's padlock
# lives on its listing: when the private lock is not open on this device
# every mode returns the one locked speech below and no job, folder, file
# or space data is read at all. The route passes no device of its own, so a
# query cannot name another device's grant; internal callers may pass
# "device" (the voice chip) and it is handed to private_revealed as-is.
#
# Reads use the same sources the Folders routes use, read directly because
# a Domain sub may not call Manager subs (t/49):
# - one job: subs::minion_grabber (Domain/Archive.pm), the job's info, shaped
#   as manager_folders.pm action_30174 shapes it (state, progress note,
#   archive fallback for archive_ tasks, cancelled payload);
# - the queue: the same minion backend list_jobs call action_30392 makes
#   (tasks archive_transfer, archive_manifest_rescan, archive_fetch_home,
#   cloud_sync), without that route's locations, which need Manager's
#   misc_setting_list;
# - space: subs::cloud_sync_base_for, subs::home and subs::cloud_sync_free_space
#   for this machine, subs::cloud_sync_space_rows for a named peer, matched
#   the way action_99754 matches (self names first, then a fuzzy hostname
#   match that must settle on exactly one row);
# - a listing: the readdir rule of Manager::folders_entry_names
#   (Manager/Part23.pm): dotfiles out, case-insensitive order. The panel's
#   folders_listing (Manager/Part24.pm) also filters by owning app and
#   archive/cloud badges; those need Manager homes, so this read is bounded
#   to folders inside the person's home (subs::path_is_within, which resolves
#   symlinks and ..) and a sealed (.enc) name is named sealed, never opened
#   or guessed at - no file content is read in any mode.
#
# There is no staged folders write action to route a command to: the only
# folders app_actions are the three reads above, so create/delete/move/
# cancel/seal shapes decline in the voice funnel and the Guide rule rather
# than inventing a folder write here. Cancellation stays with the Folders
# window's own job dialog.
#
# Ephemeral history (built, GuidePrivate.pm): revealed answers gain
# ephemeral => 1 and the locked answer gains needs_fingerprint => 1, so the
# executor layer keeps folders answers out of guide_turn, the answer caches,
# guide_memory_note and lessons, and vanishes them when the lock returns.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Basename qw(basename);

sub _guide_folders_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s/\s+/ /g;
	return $v;
}

sub _guide_folders_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

# The one locked speech. It names the fingerprint unlock and nothing else:
# no counts, no names, no hint that any particular job or folder exists.
sub _guide_folders_locked_speech {
	return 'Folders are locked. Unlock them with your fingerprint first, and I can read your jobs, queue, space and folders.';
}

sub _guide_folders_private_open {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $device = $args->{'device'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $reachable = eval { &subs::private_reachable_now() } ? 1 : 0;
	return 0 unless $reachable;
	return eval { &subs::private_revealed($device) } ? 1 : 0;
}

sub _guide_folders_minion {
	my $m = eval { &subs::minion_grabber() };
	return undef unless $m && ref $m && $m->can('job');
	return $m;
}

# The queue rows, shaped as action_30392 shapes them (without locations).
sub _guide_folders_jobs {
	my $m = _guide_folders_minion();
	return [] unless $m;
	my $backend = eval { $m->backend };
	return [] unless $backend && $backend->can('list_jobs');
	my $list = eval {
		$backend->list_jobs(0, 200, { tasks => ['archive_transfer', 'archive_manifest_rescan', 'archive_fetch_home', 'cloud_sync'] })->{'jobs'} || [] };
	$list = [] unless ref $list eq 'ARRAY';
	my @jobs;
	foreach my $job (@{$list}) {
		next unless ref $job eq 'HASH';
		my $item = (ref $job->{'args'} eq 'ARRAY' ? ($job->{'args'}->[0] || {}) : {});
		$item = {} unless ref $item eq 'HASH';
		my $result = ref $job->{'result'} eq 'HASH' ? $job->{'result'} : {};
		my $notes = ref $job->{'notes'} eq 'HASH' ? $job->{'notes'} : {};
		my $archive = ref $notes->{'archive'} eq 'HASH' ? $notes->{'archive'} : undef;
		my $state = _guide_folders_clean($job->{'state'});
		if (!$archive) {
			my $fallback = $state eq 'inactive' ? 'queued' : $state eq 'active' ? 'copying' : $state;
			$archive = { state => $fallback };
		}
		push @jobs, {
			id => _guide_folders_clean($job->{'id'}),
			task => _guide_folders_clean($job->{'task'}),
			state => $state,
			attempts => _guide_folders_num($job->{'attempts'}),
			retries => _guide_folders_num($job->{'retries'}),
			item => $item,
			progress => _guide_folders_clean($notes->{'progress'}),
			archive => $archive,
			resumable => ($result->{'cancelled'} ? 0 : ($archive->{'resumable'} ? 1 : 0)),
			cancelled => ($result->{'cancelled'} ? 1 : 0),
			sent => _guide_folders_num($result->{'sent'}),
			skipped => _guide_folders_num($result->{'skipped'}),
			bytes => _guide_folders_num($result->{'bytes'}),
			files => _guide_folders_num($result->{'files'}),
			resumed => _guide_folders_num($result->{'resumed'}),
			deleted => _guide_folders_num($result->{'deleted'}),
			rows => _guide_folders_num($result->{'rows'}),
			errors => $result->{'errors'},
		};
	}
	return \@jobs;
}

# One job, shaped as action_30174 shapes it. Returns undef when the minion
# has no such job.
sub _guide_folders_job_one {
	my ($id) = @_;
	my $m = _guide_folders_minion();
	return undef unless $m;
	my $job = eval { $m->job($id) };
	return undef unless $job;
	my $info = eval { $job->info } || {};
	$info = {} unless ref $info eq 'HASH';
	my $payload = $info->{'result'} || $info->{'error'} || {};
	$payload = {} unless ref $payload eq 'HASH';
	my $notes = ref $info->{'notes'} eq 'HASH' ? $info->{'notes'} : {};
	my $archive = ref $notes->{'archive'} eq 'HASH' ? $notes->{'archive'} : undef;
	my $state = _guide_folders_clean($info->{'state'});
	if (!$archive && (_guide_folders_clean($info->{'task'}) || '') =~ /^archive_/) {
		my $fallback = $state eq 'inactive' ? 'queued' : $state eq 'active' ? 'copying' : $state;
		$archive = { state => $fallback };
	}
	my $args = ref $info->{'args'} eq 'ARRAY' ? $info->{'args'} : [];
	my $item = (ref $args->[0] eq 'HASH') ? $args->[0] : {};
	return {
		id => _guide_folders_clean($id),
		task => _guide_folders_clean($info->{'task'}),
		state => $state,
		progress => _guide_folders_clean($notes->{'progress'}),
		archive => $archive,
		resumable => ($archive && $archive->{'resumable'} ? 1 : 0),
		cancelled => ($payload->{'cancelled'} ? 1 : 0),
		errors => $payload->{'errors'},
		item => $item,
	};
}

sub _guide_folders_short {
	my ($v, $max) = @_;
	$v = _guide_folders_clean($v);
	$max = 160 unless defined $max && $max > 0;
	$v = substr($v, 0, $max) . '...' if length($v) > $max;
	return $v;
}

# One job as one spoken line: id, what it is doing, where it got to, and the
# item it carries by its base name (a sealed name stays named sealed).
sub _guide_folders_job_line {
	my ($job) = @_;
	return '' unless ref $job eq 'HASH';
	my $id = _guide_folders_clean($job->{'id'});
	my $task = _guide_folders_clean($job->{'task'});
	$task =~ s/_/ /g;
	my $state = _guide_folders_clean($job->{'state'});
	$state = _guide_folders_clean(($job->{'archive'} || {})->{'state'}) if length _guide_folders_clean(($job->{'archive'} || {})->{'state'});
	my @parts;
	push @parts, 'job ' . $id if length $id;
	push @parts, $task if length $task;
	push @parts, length($state) ? "is $state" : 'state unknown';
	my $item = ref $job->{'item'} eq 'HASH' ? $job->{'item'} : {};
	my $path = _guide_folders_clean($item->{'path'} // $item->{'from'} // $item->{'to'} // '');
	if (length $path) {
		my $name = basename($path);
		$name .= ' (sealed)' if $name =~ /\.enc$/i;
		push @parts, 'for ' . $name;
	}
	my $progress = _guide_folders_short($job->{'progress'}, 120);
	push @parts, $progress if length $progress;
	push @parts, 'resumable' if $job->{'resumable'};
	push @parts, 'cancelled' if $job->{'cancelled'};
	my $errors = $job->{'errors'};
	if (ref $errors eq 'ARRAY' && @{$errors}) {
		push @parts, scalar(@{$errors}) . ' error' . (@{$errors} == 1 ? '' : 's');
	}
	elsif (defined $errors && !ref $errors && length "$errors") {
		push @parts, 'with errors';
	}
	my $counted = _guide_folders_num($job->{'files'});
	my $raw_state = $job->{'state'} // '';
	push @parts, $counted . ' file' . ($counted == 1 ? '' : 's') if defined $counted && $counted > 0 && $raw_state ne 'inactive' && $raw_state ne 'active';
	return _guide_folders_short(join('; ', @parts), 240);
}

sub _guide_folders_pending {
	my ($jobs) = @_;
	my @pending = grep { ref $_ eq 'HASH' && (($_->{'state'} // '') eq 'inactive' || ($_->{'state'} // '') eq 'active') } @{$jobs || []};
	return \@pending;
}

sub _guide_folders_home_dir {
	my $home = eval { &subs::home('~') } || '';
	$home =~ s{/+$}{} unless $home eq '/';
	return $home;
}

# This machine's space, the way action_99754 reads it for the machine itself.
sub _guide_folders_self_space {
	# The route passes home('~') to cloud_sync_base_for, as action_99754 does.
	my $base = eval { &subs::cloud_sync_base_for(&subs::home('~')) };
	$base = _guide_folders_home_dir() unless defined $base && length $base;
	my $space = eval { &subs::cloud_sync_free_space($base) } || {};
	$space = {} unless ref $space eq 'HASH';
	return $space;
}

sub _guide_folders_data_text {
	my ($bytes) = @_;
	return undef unless defined $bytes && !ref $bytes && "$bytes" =~ /^[0-9]+$/;
	my $human = eval { &subs::data_size($bytes) };
	return $human if defined $human && length $human && $human =~ /\S/;
	return undef;
}

# Peer space, matched as action_99754 matches: self names answer for this
# machine, otherwise a fuzzy hostname match over cloud_sync_space_rows must
# settle on exactly one answering row.
sub _guide_folders_space_speech {
	my ($host_arg) = @_;
	my $want = _guide_folders_clean($host_arg);
	my $key = sub {
		my $s = lc(defined $_[0] ? $_[0] : '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	my $wkey = length $want ? $key->(eval { &subs::unformat_name($want) } || $want) : '';
	my $self_label = undef;
	foreach my $name ( (eval { &subs::machine_name() }) || '', (eval { &subs::machine_hostname() }) || '' ) {
		next unless defined $name && length _guide_folders_clean($name);
		$self_label = _guide_folders_clean($name) unless defined $self_label;
		if (!length $want || $key->($name) eq $wkey) {
			my $space = _guide_folders_self_space();
			return 'The free space here could not be read.' unless ($space->{'status'} // '') eq 'ok';
			my $free = _guide_folders_data_text($space->{'free_bytes'});
			my $total = _guide_folders_data_text($space->{'total_bytes'});
			my $speech = 'This machine (' . $self_label . ') has ' . ($free // 'an unknown amount') . ' free';
			$speech .= ' of ' . $total if defined $total;
			return $speech . '.';
		}
	}
	$self_label = 'this machine' unless defined $self_label;
	return 'Name a machine to measure.' unless length $want;
	my $base = eval { &subs::cloud_sync_base_for(&subs::home('~')) };
	$base = _guide_folders_home_dir() unless defined $base && length $base;
	my $rows = eval { &subs::cloud_sync_space_rows($base, 0) } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my @match = grep {
		ref $_ eq 'HASH' && (
			$key->($_->{'hostname'}) eq $wkey
			|| (length $wkey && length $key->($_->{'hostname'}) && index($key->($_->{'hostname'}), $wkey) >= 0)
			|| (length $wkey && length $key->($_->{'hostname'}) && index($wkey, $key->($_->{'hostname'})) >= 0)
		)
	} @{$rows};
	@match = grep { defined $_->{'hostname'} && length $_->{'hostname'} } @match;
	return 'I do not know a machine called ' . $want . '.' unless @match;
	return 'That name matches more than one machine, so I cannot measure one.' if @match > 1;
	my $row = $match[0];
	return ($row->{'hostname'} . ' did not answer, so its free space cannot be read.')
		unless defined $row->{'free_bytes'};
	my $free = _guide_folders_data_text($row->{'free_bytes'}) || $row->{'free_human'} || 'an unknown amount';
	$free = _guide_folders_clean($free);
	my $speech = $row->{'hostname'} . ' has ' . $free . ' free';
	$speech .= ' (that is enough for the sync)' if defined $row->{'needed'} && "$row->{'needed'}" =~ /^[0-9]+$/ && 0 + $row->{'needed'} > 0 && 0 + $row->{'free_bytes'} >= 0 + $row->{'needed'};
	return $speech . '.';
}

# The names in a folder, the panel's rule: readdir, dotfiles out, sorted
# case-insensitively (Manager::folders_entry_names, Manager/Part23.pm).
sub _guide_folders_entry_names {
	my ($folder) = @_;
	return () unless defined $folder && length $folder && -d $folder;
	opendir(my $dh, $folder) or return ();
	my @names = grep { $_ ne '.' && $_ ne '..' && substr($_, 0, 1) ne '.' } readdir $dh;
	closedir $dh;
	return sort { lc($a) cmp lc($b) || $a cmp $b } @names;
}

sub _guide_folders_display_name {
	my ($path) = @_;
	my $home = _guide_folders_home_dir();
	return 'your home folder' if length $home && $path eq $home;
	if (length $home && index($path, $home . '/') == 0) {
		my $rel = substr($path, length($home) + 1);
		my @parts = grep { length } split m{/}, $rel;
		my $pretty = eval { &subs::format_name($parts[-1]) };
		return (defined $pretty && length $pretty ? $pretty : $parts[-1]) if @parts;
	}
	my $name = basename($path);
	my $pretty = eval { &subs::format_name($name) };
	return defined $pretty && length $pretty ? $pretty : $name;
}

sub _guide_folders_resolve_path {
	my ($want) = @_;
	$want = _guide_folders_clean($want);
	my $home = _guide_folders_home_dir();
	return $home unless length $want;
	my $path;
	if ($want =~ m{^~} || $want =~ m{^/}) {
		$path = eval { &subs::home($want) } || $want;
	}
	else {
		$path = $home . '/' . $want;
	}
	$path =~ s{/+$}{} unless $path eq '/';
	return $path;
}

sub _guide_folders_list_speech {
	my ($args, $count) = @_;
	my $want = _guide_folders_clean($args->{'path'} // $args->{'folder'} // $args->{'dir'} // $args->{'directory'} // '');
	my $path = _guide_folders_resolve_path($want);
	my $home = _guide_folders_home_dir();
	my $under = eval { &subs::path_is_under($path, $home) };
	return 'That folder is not inside your home, so I cannot list it here.' unless $under;
	# a spoken path arrives lowercased; settle each component against the
	# real names in its parent, still inside home, rather than guessing case
	if (!-d $path && $path ne $home) {
		my $rel = substr($path, length($home) + 1);
		my @parts = grep { length } split m{/}, $rel;
		my $walk = $home;
		my $settled = 1;
		foreach my $part (@parts) {
			my @entries = _guide_folders_entry_names($walk);
			my %by_lc = map { lc($_) => $_ } @entries;
			my $hit = $by_lc{ lc $part };
			if (defined $hit) { $walk .= '/' . $hit; next; }
			$settled = 0;
			last;
		}
		$path = $walk if $settled;
	}
	my $label = _guide_folders_display_name($path);
	return 'There is no folder called ' . $label . ' in your home.' unless -d $path;
	# a symlink inside home that points out of it is not a home folder
	my $within = eval { &subs::path_is_within($path, $home) };
	return 'That folder is not inside your home, so I cannot list it here.' unless $within;
	my $q = _guide_folders_clean($args->{'q'} // $args->{'search'} // '');
	my @names = _guide_folders_entry_names($path);
	if (length $q) {
		my $lq = lc $q;
		@names = grep { index(lc($_), $lq) >= 0 } @names;
	}
	my (@folders, @files);
	foreach my $name (@names) {
		my $full = $path . '/' . $name;
		if (-d $full) { push @folders, $name; next; }
		push @files, $name;
	}
	my $total = @folders + @files;
	my $where = length $q ? (' matching ' . $q) : '';
	return 'In ' . $label . $where . ' there is nothing to list.' unless $total;
	my @order = (@folders, @files);
	# the panel lists folders first, then files, each name-sorted (its entry
	# order); keep that order inside each kind here too.
	my @shown = @order < $count ? @order : @order[0 .. $count - 1];
	my @spoken;
	foreach my $name (@shown) {
		my $full = $path . '/' . $name;
		my $sealed = $name =~ /\.enc$/i ? 1 : 0;
		if (-d $full) {
			push @spoken, $name . ' folder' . ($sealed ? ' (sealed)' : '');
		}
		elsif ($sealed) {
			push @spoken, $name . ' sealed file';
		}
		else {
			my $size = _guide_folders_data_text(-s $full);
			push @spoken, $name . ' file' . (defined $size ? ', ' . $size : '');
		}
	}
	my $speech = 'In ' . $label . $where . ' (' . scalar(@folders) . ' folder' . (@folders == 1 ? '' : 's')
		. ', ' . scalar(@files) . ' file' . (@files == 1 ? '' : 's') . '): ' . join('; ', @spoken);
	$speech .= '; and ' . ($total - $count) . ' more' if $total > $count;
	return $speech . '.';
}

# Answer one folders question. $args: mode (status, queue, jobs, job, space,
# list, counts), id/job/uuid (one job), host/machine (space), path/folder/
# dir (list), q/search (list filter), count, device (internal only), and
# timestamp (accepted, unused). Returns {ok, speech} or {ok => 0, error}.
sub guide_folders_answer {
	my ($args) = @_;
	my $r = _guide_folders_answer_inner($args);
	# The private-unlock contract (GuidePrivate.pm): revealed answers are
	# ephemeral history; the locked answer carries needs_fingerprint from
	# the inner gate below. A refused (unknown mode) answer gains neither.
	if (ref $r eq 'HASH' && $r->{'ok'} && !$r->{'needs_fingerprint'}) {
		$r->{'ephemeral'} = 1;
	}
	return $r;
}

sub _guide_folders_answer_inner {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	# The fingerprint gate comes first, before any source is read: a locked
	# answer carries no data in any mode, known or not.
	return { ok => 1, speech => _guide_folders_locked_speech(), needs_fingerprint => 1 }
		unless _guide_folders_private_open($args);

	my $mode = lc _guide_folders_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode =~ s/_+$//;
	$mode = 'status' if $mode eq 'summary' || $mode eq 'overview';
	$mode = 'queue' if $mode eq 'pending' || $mode eq 'waiting' || $mode eq 'queued';
	$mode = 'jobs' if $mode eq 'job_list' || $mode eq 'recent' || $mode eq 'all_jobs';
	$mode = 'job' if $mode eq 'one' || $mode eq 'single';
	$mode = 'space' if $mode eq 'free_space' || $mode eq 'disk' || $mode eq 'peer_space';
	$mode = 'list' if $mode eq 'folder' || $mode eq 'folders' || $mode eq 'files' || $mode eq 'contents' || $mode eq 'dir' || $mode eq 'directory' || $mode eq 'ls';
	$mode = 'counts' if $mode eq 'count';
	$mode = 'status' unless length $mode;
	my %known = map { $_ => 1 } qw(status queue jobs job space list counts);
	return { ok => 0, error => 'I could not read that folders question.' } unless $known{$mode};

	my $count = _guide_folders_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	if ($mode eq 'job') {
		my $id = _guide_folders_clean($args->{'id'} // $args->{'job'} // $args->{'uuid'} // '');
		return { ok => 1, speech => 'Which job did you mean? Name a job id from the Folders queue.' } unless length $id;
		my $job = _guide_folders_job_one($id);
		return { ok => 1, speech => 'No job matches that id.' } unless $job;
		my $line = _guide_folders_job_line($job);
		return { ok => 1, speech => (length $line ? ucfirst($line) . '.' : 'That job has no state I can read.') };
	}

	if ($mode eq 'queue' || $mode eq 'jobs') {
		my $jobs = _guide_folders_jobs();
		my $rows = $mode eq 'queue' ? _guide_folders_pending($jobs) : $jobs;
		if ($mode eq 'queue') {
			return { ok => 1, speech => 'Nothing is waiting in the archive queue.' } unless @{$rows};
		}
		else {
			return { ok => 1, speech => 'No copy, archive or cloud jobs are listed.' } unless @{$rows};
		}
		my @newest = @{$rows};
		my $last = @newest < $count ? $#newest : $count - 1;
		my @spoken = map { _guide_folders_job_line($newest[$_]) } 0 .. $last;
		my $head = $mode eq 'queue'
			? 'In the archive queue (' . scalar(@{$rows}) . ' waiting): '
			: 'Jobs (' . scalar(@{$rows}) . ' listed): ';
		my $speech = $head . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@{$rows}) - $count) . ' more' if @{$rows} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'counts') {
		my $jobs = _guide_folders_jobs();
		my $pending = _guide_folders_pending($jobs);
		my $active = grep { ($_->{'state'} // '') eq 'active' } @{$pending};
		my $queued = grep { ($_->{'state'} // '') eq 'inactive' } @{$pending};
		my $speech = scalar(@{$pending}) . ' job' . (@{$pending} == 1 ? '' : 's') . ' waiting'
			. " ($active active, $queued queued); " . scalar(@{$jobs}) . ' in the recent list.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'space') {
		my $host = _guide_folders_clean($args->{'host'} // $args->{'machine'} // '');
		return { ok => 1, speech => _guide_folders_space_speech($host) };
	}

	if ($mode eq 'list') {
		# a list question may carry its own count, defaulting wider than jobs
		my $list_count = _guide_folders_num($args->{'count'});
		$list_count = 10 unless defined $list_count && $list_count >= 1;
		$list_count = 20 if $list_count > 20;
		return { ok => 1, speech => _guide_folders_list_speech($args, int($list_count)) };
	}

	# status: one bounded line - what is waiting, the newest job, this
	# machine's free space when it can be read.
	my $jobs = _guide_folders_jobs();
	my $pending = _guide_folders_pending($jobs);
	my @parts;
	push @parts, scalar(@{$pending}) . ' job' . (@{$pending} == 1 ? '' : 's') . ' waiting in the archive queue';
	if (@{$jobs}) {
		my $line = _guide_folders_job_line($jobs->[0]);
		push @parts, 'newest: ' . lcfirst($line) if length $line;
	}
	my $space = _guide_folders_self_space();
	if (($space->{'status'} // '') eq 'ok') {
		my $free = _guide_folders_data_text($space->{'free_bytes'});
		push @parts, 'this machine has ' . ($free // 'unknown free space') . ' free' if defined $free;
	}
	return { ok => 1, speech => 'Folders: ' . join('; ', @parts) . '.' };
}

# One home folder's listing for the native Folders screen. It keeps the
# spoken answer's private gate and home-only bound, reads names with readdir
# only (dotfiles out) and never opens a sealed name. Folders sort first.
sub folders_home_listing {
	my ($want) = @_;
	unless (_guide_folders_private_open({})) {
		return { ok => 0, locked => 1, name => '', path => '', entries => [],
			error => _guide_folders_locked_speech() };
	}
	my $path = _guide_folders_resolve_path($want);
	my $home = _guide_folders_home_dir();
	my $under = eval { &subs::path_is_under($path, $home) };
	my $label = _guide_folders_display_name($path);
	unless ($under) {
		return { ok => 0, name => $label, path => '', entries => [],
			error => 'That folder is not inside your home.' };
	}
	my $within = eval { &subs::path_is_within($path, $home) };
	unless ($within) {
		return { ok => 0, name => $label, path => '', entries => [],
			error => 'That folder is not inside your home.' };
	}
	unless (-d $path) {
		return { ok => 0, name => $label, path => '', entries => [],
			error => 'There is no folder called ' . $label . ' in your home.' };
	}
	my @entries;
	foreach my $name (_guide_folders_entry_names($path)) {
		my $full = $path . '/' . $name;
		push @entries, {
			name => $name,
			dir => (-d $full ? 1 : 0),
			sealed => ($name =~ /\.enc$/i ? 1 : 0),
		};
	}
	@entries = sort {
		$b->{'dir'} <=> $a->{'dir'}
			|| lc($a->{'name'}) cmp lc($b->{'name'})
			|| $a->{'name'} cmp $b->{'name'}
	} @entries;
	return { ok => 1, name => $label, path => $path, entries => \@entries };
}

# The archive/pending job queue for the native Folders screen: the same
# pending rule as the spoken status (inactive/active jobs), each as one
# bounded line, with the job id, task and state.
sub folders_pending_queue {
	my ($limit) = @_;
	$limit = 50 unless defined $limit && "$limit" =~ /^\d+$/ && $limit > 0;
	$limit = 200 if $limit > 200;
	my $jobs = _guide_folders_pending(_guide_folders_jobs());
	my @out;
	foreach my $job (@{ ref $jobs eq 'ARRAY' ? $jobs : [] }) {
		last if scalar(@out) >= $limit;
		next unless ref $job eq 'HASH';
		push @out, {
			id => _guide_folders_clean($job->{'id'}),
			task => _guide_folders_clean($job->{'task'}),
			state => _guide_folders_clean($job->{'state'}),
			line => _guide_folders_job_line($job),
		};
	}
	return \@out;
}

# This machine's free space for the native Folders screen, read the same way
# the spoken status reads it.
sub folders_home_status {
	my $space = _guide_folders_self_space();
	return { ok => 0, free_bytes => 0, free_text => '', total_text => '' }
		unless ref $space eq 'HASH' && ($space->{'status'} // '') eq 'ok';
	my $free = _guide_folders_data_text($space->{'free_bytes'});
	my $total = _guide_folders_data_text($space->{'total_bytes'});
	return {
		ok => 1,
		free_bytes => (defined $space->{'free_bytes'} ? 0 + $space->{'free_bytes'} : 0),
		free_text => (defined $free ? "$free" : ''),
		total_text => (defined $total ? "$total" : ''),
	};
}

1;
