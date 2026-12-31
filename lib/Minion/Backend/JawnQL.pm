package Minion::Backend::JawnQL;

# Minion::Backend::JawnQL - Minion backend over the JawnOS::DB seam
# (jawnql slice 9, job 709 child 813; DB-backed half job 00000888).
#
# * Embedded mode (`embedded => 1`, the default with no socket/db option): the
#   full core queue lifecycle in memory — enqueue, dequeue (delay/priority/queue/
#   task/parent gating with the same semantics as Minion::Backend::SQLite),
#   finish/fail with auto-retry, retry_job, remove_job, list_jobs, stats, reset,
#   a reap subset (expired inactive jobs dropped; active jobs whose worker is
#   gone failed), trivial worker registration and locks. This mode exists so
#   the backend contract is testable today.
# * DB-backed mode (`socket => PATH`, or `db => ...` without `embedded => 1`):
#   speaks the jawnqld local socket protocol (`docs/jawnql-service.md`, the
#   owner-only 0600 Unix socket / named pipe) with the Queue=11 opcode from
#   jawnql-service part 5: Hello session/token, then Enqueue `[1]`, Dequeue
#   `[2]`, Assistant `[3]`, Finish `[4]`, ListJobs `[5]`, Stats `[6]`,
#   RetryJob `[7]` and Reset `[8]` bodies (u16 length-prefixed UTF-8
#   strings, u32 length-prefixed args/result bytes, little-endian). A job handed
#   out carries `args` (JSON decoded) and `retries` = attempts already used
#   (`attempts - 1`); `attempts` enables the service's own retry budget.
#   Boundary of the Queue opcode: the service record carries only
#   id/queue/task/args/retry-budget/attempts, so DB-backed list_jobs reports
#   the remaining fields empty/undef, retry_job applies only the attempts
#   and queue options (delay/expire/lax/parents/priority are not carried,
#   as on enqueue), and finished/failed jobs are removed by the service
#   rather than kept for listing. Worker and lock registries, note
#   merging and reap stay per-process in memory (the service records
#   worker heartbeats through Assistant, which dequeue sends); a
#   locks-only reset clears the local locks.
# * Schedules (schedule/dispatch) are not implemented: dispatch_schedules
#   returns [] so a worker loop built on this backend stays alive, and
#   schedule() keeps the base class's not-implemented error.
#
# Semantics mirror Minion::Backend::SQLite (the backend it replaces):
# job states inactive/active/finished/failed, retries counted on the
# handed-out job, parents gating dequeue (finished always releases,
# failed releases only lax children, inactive releases until the
# parent expires; a missing parent does not block).

use strict;
use warnings;

use Mojo::Base 'Minion::Backend';
use Time::HiRes ();
use Carp qw(croak);
use Encode ();
use JSON::PP ();

# jawnqld frame opcodes (docs/jawnql-service.md).
my $OP_HELLO  = 1;
my $OP_RESULT = 6;
my $OP_ERROR  = 7;
my $OP_BYE    = 8;
my $OP_QUEUE  = 11;
my $QUEUE_ENQUEUE   = 1;
my $QUEUE_DEQUEUE   = 2;
my $QUEUE_ASSISTANT = 3;
my $QUEUE_FINISH    = 4;
my $QUEUE_LIST_JOBS = 5;
my $QUEUE_STATS     = 6;
my $QUEUE_RETRY_JOB = 7;
my $QUEUE_RESET     = 8;
my $MAX_PAYLOAD     = 16 * 1024 * 1024;
my $PROTOCOL_VERSION = 1;

has store           => sub { {} };
has workers         => sub { {} };
has locks           => sub { {} };
has dequeue_interval => 0.5;
has embedded        => 1;
has socket          => undef;
has timeout         => 5;

sub new {
    my $class = shift;
    my %opts = @_;
    my $embedded = $opts{embedded};
    if (!defined $embedded) {
        $embedded = (!defined $opts{socket} && !exists $opts{db}) ? 1 : 0;
    }
    my $self = $class->SUPER::new(%opts, embedded => $embedded ? 1 : 0);
    if (!$self->embedded) {
        my $db = $opts{db};
        if (!defined $self->socket && ref $db eq 'HASH' && defined $db->{socket}) {
            $self->socket($db->{socket});
        }
        $self->_db_open;
    }
    else {
        $self->store->{jobs} ||= {};
        $self->store->{seq}  ||= 0;
    }
    return $self;
}

sub _db_backed { return defined $_[0]->{qj} ? 1 : 0 }

sub _db_socket_path {
    my ($self) = @_;
    my $s = $self->socket;
    return $s if defined $s && length $s;
    my $run = $ENV{XDG_RUNTIME_DIR};
    return (defined $run && length $run)
        ? "$run/jawnqld.sock" : (($ENV{HOME} // '') . '/.president/jawnqld.sock');
}

sub _db_str16 {
    my ($text) = @_;
    $text = '' unless defined $text;
    my $b = utf8::is_utf8($text) ? Encode::encode('UTF-8', $text) : $text;
    return pack('v', length $b) . $b;
}

sub _db_bytes32 {
    my ($bytes) = @_;
    $bytes = '' unless defined $bytes;
    $bytes = Encode::encode('UTF-8', $bytes) if utf8::is_utf8($bytes);
    return pack('V', length $bytes) . $bytes;
}

sub _db_take_u16 {
    my ($buf, $pos) = @_;
    croak 'SVC_FRAME_TOO_LARGE: truncated u16' if $$pos + 2 > length $$buf;
    my $n = unpack('v', substr($$buf, $$pos, 2));
    $$pos += 2;
    croak 'SVC_FRAME_TOO_LARGE: truncated string' if $$pos + $n > length $$buf;
    my $s = substr($$buf, $$pos, $n);
    $$pos += $n;
    return $s;
}

sub _db_take_u32bytes {
    my ($buf, $pos) = @_;
    croak 'SVC_FRAME_TOO_LARGE: truncated u32' if $$pos + 4 > length $$buf;
    my $n = unpack('V', substr($$buf, $$pos, 4));
    $$pos += 4;
    croak 'SVC_FRAME_TOO_LARGE: truncated bytes' if $$pos + $n > length $$buf;
    my $s = substr($$buf, $$pos, $n);
    $$pos += $n;
    return $s;
}

sub _db_open {
    my ($self) = @_;
    require IO::Socket::UNIX;
    require IO::Select;
    require Socket;
    my $path = $self->_db_socket_path;
    my $fh = IO::Socket::UNIX->new(Type => Socket::SOCK_STREAM(), Peer => $path);
    croak "SVC_TRANSPORT: cannot connect to jawnqld at $path: $!" unless $fh;
    binmode $fh;
    $self->{qj} = { fh => $fh, request_id => 0, session_id => 0, token => '', socket => $path };
    my $name = 'jawnos-minion';
    my $reply = $self->_db_request($OP_HELLO,
        _db_str16($name) . pack('v', $PROTOCOL_VERSION));
    croak 'SVC_BAD_FRAME: jawnqld hello reply is too short'
        if !defined $reply || length($reply) < 24;
    my ($sid) = unpack('Q<', substr($reply, 0, 8));
    $self->{qj}{session_id} = $sid;
    $self->{qj}{token}      = substr($reply, 8, 16);
    return 1;
}

sub _db_write_all {
    my ($self, $bytes) = @_;
    my $fh = $self->{qj}{fh};
    my $off = 0;
    while ($off < length $bytes) {
        my $n = syswrite($fh, $bytes, length($bytes) - $off, $off);
        croak "SVC_TRANSPORT: jawnqld write failed: $!" unless defined $n && $n > 0;
        $off += $n;
    }
    return 1;
}

sub _db_read_exact {
    my ($self, $len) = @_;
    my $fh = $self->{qj}{fh};
    my $deadline = Time::HiRes::time() + ($self->timeout || 5);
    my $buf = '';
    while (length($buf) < $len) {
        my $left = $deadline - Time::HiRes::time();
        croak "SVC_TRANSPORT: jawnqld timed out at $self->{qj}{socket}" if $left <= 0;
        my $sel = IO::Select->new($fh);
        croak "SVC_TRANSPORT: jawnqld timed out at $self->{qj}{socket}"
            unless $sel->can_read($left);
        my $chunk = '';
        my $n = sysread($fh, $chunk, $len - length($buf));
        croak 'SVC_TRANSPORT: jawnqld closed the connection'
            unless defined $n && $n > 0;
        $buf .= $chunk;
    }
    return $buf;
}

# One request frame and its Result payload; an Error frame is raised as
# "SVC_*: message" (the service error frame the caller can match).
sub _db_request {
    my ($self, $opcode, $payload) = @_;
    my $qj = $self->{qj};
    my $rid = ++$qj->{request_id};
    $payload = '' unless defined $payload;
    croak 'SVC_FRAME_TOO_LARGE: request exceeds the 16 MiB cap'
        if length($payload) > $MAX_PAYLOAD;
    $self->_db_write_all(pack('V C C v V', length($payload), $opcode, 0, 0, $rid) . $payload);
    my $head = $self->_db_read_exact(12);
    my ($len, $rop, $flags, $reserved, $rrid) = unpack('V C C v V', $head);
    croak 'SVC_FRAME_TOO_LARGE: reply exceeds 16 MiB' if $len > $MAX_PAYLOAD;
    my $body = $len ? $self->_db_read_exact($len) : '';
    if ($rop == $OP_ERROR) {
        my ($code, $message) = split /\0/, $body, 2;
        $code = 'SVC_HANDLER_ERROR' unless defined $code && length $code;
        croak length($message // '') ? "$code: $message" : $code;
    }
    croak "SVC_BAD_FRAME: unexpected reply opcode $rop" unless $rop == $OP_RESULT;
    return $body;
}

sub _db_queue {
    my ($self, $body) = @_;
    my $qj = $self->{qj};
    $qj->{token} = '' unless defined $qj->{token};
    return $self->_db_request($OP_QUEUE,
        pack('Q<', $qj->{session_id}) . $qj->{token} . $body);
}

sub _db_enqueue {
    my ($self, $task, $args, $options) = @_;
    $args = [] unless defined $args;
    $options ||= {};
    my $queue = $options->{queue} // 'default';
    my $attempts = $options->{attempts} // 1;
    $attempts = 1 if !defined $attempts || $attempts < 1;
    $attempts = 65535 if $attempts > 65535;
    my $json = JSON::PP->new->utf8->canonical->allow_nonref->encode($args);
    my $reply = $self->_db_queue(pack('C', $QUEUE_ENQUEUE)
        . _db_str16($queue) . _db_str16($task)
        . _db_bytes32($json) . pack('v', $attempts));
    croak 'SVC_BAD_FRAME: enqueue reply is too short'
        if !defined $reply || length($reply) < 8;
    my ($id) = unpack('Q<', substr($reply, 0, 8));
    return $id;
}

sub _db_dequeue_once {
    my ($self, $worker_id, $queue) = @_;
    my $reply = $self->_db_queue(pack('C', $QUEUE_DEQUEUE) . _db_str16($queue));
    croak 'SVC_BAD_FRAME: dequeue reply is empty'
        if !defined $reply || length($reply) < 1;
    my $present = unpack('C', substr($reply, 0, 1));
    return undef unless $present;
    croak 'SVC_BAD_FRAME: dequeue job record is too short' if length($reply) < 21;
    my ($id) = unpack('Q<', substr($reply, 1, 8));
    my $pos = 9;
    my $q = _db_take_u16(\$reply, \$pos);
    my $task = _db_take_u16(\$reply, \$pos);
    my $args_bytes = _db_take_u32bytes(\$reply, \$pos);
    my $retries = unpack('v', substr($reply, $pos, 2));
    $pos += 2;
    my $attempts = unpack('v', substr($reply, $pos, 2));
    my $args = eval { JSON::PP->new->utf8->allow_nonref->decode($args_bytes) };
    $args = [] unless ref $args eq 'ARRAY';
    # Worker heartbeat for the queue (Assistant=3): the service records the
    # worker/queue/state row; the v1 opcode has no worker on Dequeue itself.
    if (defined $worker_id) {
        my $wid = "$worker_id";
        eval {
            $self->_db_queue(pack('C', $QUEUE_ASSISTANT)
                . _db_str16($wid) . _db_str16($q) . _db_str16('active'));
        };
    }
    return {
        id      => $id,
        args    => $args,
        retries => $attempts > 0 ? $attempts - 1 : 0,
        task    => $task,
    };
}

sub _db_dequeue {
    my ($self, $worker_id, $wait, $options) = @_;
    $wait //= 0;
    $options ||= {};
    my $queues = $options->{queues} || ['default'];
    return undef unless @$queues;
    my $try = sub {
        foreach my $queue (@$queues) {
            my $job = $self->_db_dequeue_once($worker_id, $queue);
            return $job if $job;
        }
        return undef;
    };
    my $job = $try->();
    return $job if $job;
    my $interval = $self->dequeue_interval || 0.5;
    my $end = Time::HiRes::time() + $wait;
    while (1) {
        my $remaining = $end - Time::HiRes::time();
        last if $remaining <= 0;
        my $sleep = $interval < $remaining ? $interval : $remaining;
        Time::HiRes::sleep($sleep);
        $job = $try->();
        return $job if $job;
    }
    return $try->();
}

sub _db_finish {
    my ($self, $ok, $id, $retries, $result) = @_;
    my $bytes = '';
    if (defined $result) {
        $bytes = eval { JSON::PP->new->utf8->canonical->allow_nonref->encode($result) };
        $bytes = '' unless defined $bytes;
    }
    my $reply = $self->_db_queue(pack('C', $QUEUE_FINISH)
        . pack('Q<', $id) . pack('C', $ok ? 1 : 0) . _db_bytes32($bytes));
    return (defined $reply && length($reply) && unpack('C', substr($reply, 0, 1))) ? 1 : 0;
}

sub _db_listed_job {
    my ($id, $queue, $task, $args_bytes, $budget, $attempts, $pending) = @_;
    my $args = eval { JSON::PP->new->utf8->allow_nonref->decode($args_bytes) };
    $args = [] unless ref $args eq 'ARRAY';
    return {
        id       => $id,
        args     => $args,
        attempts => $budget,
        children => [],
        created  => undef,
        delayed  => undef,
        expires  => undef,
        finished => undef,
        lax      => 0,
        notes    => {},
        parents  => [],
        priority => 0,
        queue    => $queue,
        result   => undef,
        retried  => undef,
        retries  => $attempts > 0 ? $attempts - 1 : 0,
        started  => undef,
        state    => $pending ? 'inactive' : 'active',
        task     => $task,
        time     => _now(),
        worker   => undef,
    };
}

sub _db_parse_list_reply {
    my ($self, $reply) = @_;
    croak 'SVC_BAD_FRAME: list_jobs reply is too short'
        if !defined $reply || length($reply) < 12;
    my ($total, $count) = unpack('Q< V', substr($reply, 0, 12));
    my $pos = 12;
    my @jobs;
    for (1 .. $count) {
        croak 'SVC_BAD_FRAME: list_jobs job record is too short' if $pos + 8 > length $reply;
        my ($id) = unpack('Q<', substr($reply, $pos, 8));
        $pos += 8;
        my $queue   = _db_take_u16(\$reply, \$pos);
        my $task    = _db_take_u16(\$reply, \$pos);
        my $args    = _db_take_u32bytes(\$reply, \$pos);
        croak 'SVC_BAD_FRAME: list_jobs job record is truncated'
            if $pos + 5 > length $reply;
        my ($budget, $attempts, $pending) = unpack('v v C', substr($reply, $pos, 5));
        $pos += 5;
        push @jobs, _db_listed_job($id, $queue, $task, $args, $budget, $attempts, $pending);
    }
    return ($total, \@jobs);
}

sub _db_list_jobs {
    my ($self, $offset, $limit, $options) = @_;
    $offset  //= 0;
    $limit   //= 10;
    $options ||= {};
    my $queues = $options->{queues};
    my $tasks  = $options->{tasks};
    my $states = $options->{states};
    # The wire filter is single-valued per dimension and has no ids list;
    # anything richer is fetched whole and filtered/paginated here with
    # the embedded mode's semantics.
    my $simple = !defined $options->{ids}
        && (!defined $queues || @$queues <= 1)
        && (!defined $tasks  || @$tasks <= 1)
        && (!defined $states || @$states <= 1);
    if ($simple) {
        my $queue  = ($queues && @$queues) ? $queues->[0] : '';
        my $task   = ($tasks  && @$tasks)  ? $tasks->[0]  : '';
        my $state  = ($states && @$states) ? $states->[0] : '';
        my $before = defined $options->{before} ? $options->{before} : 0;
        my $reply  = $self->_db_queue(pack('C V V', $QUEUE_LIST_JOBS, $offset, $limit)
            . _db_str16($queue) . _db_str16($task) . _db_str16($state)
            . pack('Q<', $before));
        my ($total, $jobs) = $self->_db_parse_list_reply($reply);
        return { jobs => $jobs, total => $total };
    }
    my $reply = $self->_db_queue(pack('C V V', $QUEUE_LIST_JOBS, 0, 0)
        . _db_str16('') . _db_str16('') . _db_str16('') . pack('Q<', 0));
    my (undef, $jobs) = $self->_db_parse_list_reply($reply);
    my @jobs = grep {
        my $job = $_;
        my $ok  = 1;
        $ok &&= $job->{id} < $options->{before} if defined $options->{before};
        $ok &&= (grep { $_ == $job->{id} } @{ $options->{ids} }) ? 1 : 0
            if defined $options->{ids};
        $ok &&= (grep { $_ eq $job->{queue} } @$queues) ? 1 : 0 if defined $queues;
        $ok &&= (grep { $_ eq $job->{state} } @$states) ? 1 : 0 if defined $states;
        $ok &&= (grep { $_ eq $job->{task} } @$tasks) ? 1 : 0 if defined $tasks;
        $ok;
    } @$jobs;
    @jobs = sort { $b->{id} <=> $a->{id} } @jobs;
    my $total = scalar @jobs;
    if ($limit > 0 && $offset < @jobs) {
        my $end = $offset + $limit - 1;
        $end = $#jobs if $end > $#jobs;
        @jobs = @jobs[$offset .. $end];
    }
    @jobs = () if $offset >= $total;
    return { jobs => \@jobs, total => $total };
}

sub _db_stats {
    my ($self) = @_;
    my $reply = $self->_db_queue(pack('C', $QUEUE_STATS));
    croak 'SVC_BAD_FRAME: stats reply has wrong length'
        if !defined $reply || length($reply) != 40;
    my ($enqueued, $pending, $active, $total, $assistants)
        = unpack('Q< Q< Q< Q< Q<', $reply);
    my $now = _now();
    my $active_locks = 0;
    foreach my $lock (values %{ $self->locks }) {
        $active_locks++ if $lock->{expires} > $now;
    }
    return {
        inactive_jobs       => $pending,
        active_jobs         => $active,
        failed_jobs         => 0,
        finished_jobs       => 0,
        delayed_jobs        => 0,
        active_locks        => $active_locks,
        schedules           => 0,
        inactive_schedules  => 0,
        active_workers      => $assistants,
        inactive_workers    => 0,
        enqueued_jobs       => $enqueued,
        workers             => $assistants,
        uptime              => undef,
    };
}

sub _db_retry_job {
    my ($self, $id, $retries, $options) = @_;
    $options ||= {};
    my $has_attempts = defined $options->{attempts} ? 1 : 0;
    my $attempts = $options->{attempts} // 0;
    $attempts = 0        if $attempts < 0;
    $attempts = 65535    if $attempts > 65535;
    my $used = $retries // 0;
    $used = 0     if $used < 0;
    $used = 65535 if $used > 65535;
    my $reply = $self->_db_queue(pack('C Q< v C v', $QUEUE_RETRY_JOB, $id, $used, $has_attempts, $attempts)
        . _db_str16($options->{queue} // ''));
    return (defined $reply && length($reply) && unpack('C', substr($reply, 0, 1))) ? 1 : 0;
}

sub _db_reset_all {
    my ($self) = @_;
    my $reply = $self->_db_queue(pack('C C', $QUEUE_RESET, 1));
    return (defined $reply && length($reply) && unpack('C', substr($reply, 0, 1))) ? 1 : 0;
}

sub _now { return int(Time::HiRes::time()) }

sub _jobs { return $_[0]->store->{jobs} }

# --- enqueue / dequeue --------------------------------------------------

sub enqueue {
    my ($self, $task, $args, $options) = @_;
    return $self->_db_enqueue($task, $args, $options) if $self->_db_backed;
    $args    = []  unless defined $args;
    $options = {}  unless defined $options;
    my $now = _now();
    my $id  = ++$self->store->{seq};
    $self->_jobs->{$id} = {
        id       => $id,
        task     => $task,
        args     => $args,
        queue    => $options->{queue}    // 'default',
        priority => $options->{priority} // 0,
        attempts => $options->{attempts} // 1,
        retries  => 0,
        delayed  => $now + ($options->{delay} // 0),
        expires  => defined $options->{expire} ? $now + $options->{expire} : undef,
        lax      => $options->{lax} ? 1 : 0,
        notes    => $options->{notes} || {},
        parents  => $options->{parents} || [],
        state    => 'inactive',
        worker   => undef,
        result   => undef,
        created  => $now,
        started  => undef,
        finished => undef,
        retried  => undef,
    };
    return $id;
}

sub _parents_released {
    my ($self, $job) = @_;
    my $now = _now();
    foreach my $pid (@{ $job->{parents} || [] }) {
        my $parent = $self->_jobs->{$pid} or next;    # missing parent does not block
        my $state  = $parent->{state};
        next if $state eq 'finished';
        next if $state eq 'failed' && $job->{lax};
        next if $state eq 'inactive'
            && (!defined $parent->{expires} || $parent->{expires} > $now);
        return 0;
    }
    return 1;
}

sub _try {
    my ($self, $worker_id, $options) = @_;
    $options ||= {};
    my $queues = $options->{queues} || ['default'];
    my $tasks  = $options->{tasks};
    if (!$tasks) {
        $tasks = $self->minion ? [keys %{ $self->minion->tasks }] : undef;
    }
    return undef unless @$queues;
    return undef if $tasks && !@$tasks;

    my $now = _now();
    my @candidates = sort {
        $b->{priority} <=> $a->{priority} || $a->{id} <=> $b->{id}
    } grep {
        my $job = $_;
        $job->{state} eq 'inactive'
            && $job->{delayed} <= $now
            && (!defined $job->{expires} || $job->{expires} > $now)
            && (!defined $options->{id} || $job->{id} == $options->{id})
            && (!defined $options->{min_priority} || $job->{priority} >= $options->{min_priority})
            && (grep { $job->{queue} eq $_ } @$queues)
            && (!$tasks || grep { $job->{task} eq $_ } @$tasks)
    } values %{ $self->_jobs };

    foreach my $job (@candidates) {
        next unless $self->_parents_released($job);
        $job->{started} = $now;
        $job->{state}   = 'active';
        $job->{worker}  = $worker_id;
        return {
            id      => $job->{id},
            args    => $job->{args},
            retries => $job->{retries},
            task    => $job->{task},
        };
    }
    return undef;
}

sub dequeue {
    my ($self, $id, $wait, $options) = @_;
    return $self->_db_dequeue($id, $wait, $options) if $self->_db_backed;
    $wait //= 0;
    my $job = $self->_try($id, $options);
    return $job if $job;
    my $interval = $self->dequeue_interval || 0.5;
    my $end      = Time::HiRes::time() + $wait;
    my $remaining;
    while (($remaining = $end - Time::HiRes::time()) > 0) {
        my $sleep = $interval < $remaining ? $interval : $remaining;
        Time::HiRes::sleep($sleep);
        $job = $self->_try($id, $options);
        return $job if $job;
    }
    return $self->_try($id, $options);
}

# --- finish / fail / retry ----------------------------------------------

sub _update {
    my ($self, $fail, $id, $retries, $result) = @_;
    my $job = $self->_jobs->{$id};
    return undef
        unless $job && $job->{state} eq 'active' && $job->{retries} == $retries;
    $job->{finished} = _now();
    $job->{result}   = $result;
    $job->{state}    = $fail ? 'failed' : 'finished';
    return $fail ? $self->auto_retry_job($id, $retries, $job->{attempts}) : 1;
}

sub finish_job {
    my $self = shift;
    return $self->_db_finish(1, @_) if $self->_db_backed;
    return $self->_update(0, @_);
}
sub fail_job {
    my $self = shift;
    return $self->_db_finish(0, @_) if $self->_db_backed;
    return $self->_update(1, @_);
}

sub retry_job {
    my ($self, $id, $retries, $options) = @_;
    $options ||= {};
    return $self->_db_retry_job($id, $retries, $options) if $self->_db_backed;
    my $job = $self->_jobs->{$id};
    return 0 unless $job && $job->{retries} == $retries;
    my $now = _now();
    $job->{attempts} = $options->{attempts} if defined $options->{attempts};
    $job->{delayed}  = $now + ($options->{delay} // 0);
    $job->{expires}  = $now + $options->{expire} if defined $options->{expire};
    $job->{lax}      = $options->{lax} ? 1 : 0 if exists $options->{lax};
    $job->{parents}  = $options->{parents} if defined $options->{parents};
    $job->{priority} = $options->{priority} if defined $options->{priority};
    $job->{queue}    = $options->{queue}    if defined $options->{queue};
    $job->{retried}  = $now;
    $job->{retries}++;
    $job->{state} = 'inactive';
    return 1;
}

sub remove_job {
    my ($self, $id) = @_;
    return $self->_db_finish(1, $id, 0, undef) if $self->_db_backed;
    return delete $self->_jobs->{$id} ? 1 : 0;
}

# --- listing / stats / maintenance ---------------------------------------

sub list_jobs {
    my ($self, $offset, $limit, $options) = @_;
    $offset  //= 0;
    $limit   //= 10;
    $options ||= {};
    croak 'Listing jobs by existence of notes is unimplemented'
        if defined $options->{notes};
    return $self->_db_list_jobs($offset, $limit, $options) if $self->_db_backed;

    my $now = _now();
    my @jobs = grep {
        my $job = $_;
        my $ok = 1;
        $ok &&= $job->{id} < $options->{before} if defined $options->{before};
        if (defined $options->{ids}) {
            $ok &&= (grep { $_ == $job->{id} } @{ $options->{ids} }) ? 1 : 0;
        }
        if (defined $options->{queues}) {
            $ok &&= (grep { $_ eq $job->{queue} } @{ $options->{queues} }) ? 1 : 0;
        }
        if (defined $options->{states}) {
            $ok &&= (grep { $_ eq $job->{state} } @{ $options->{states} }) ? 1 : 0;
        }
        if (defined $options->{tasks}) {
            $ok &&= (grep { $_ eq $job->{task} } @{ $options->{tasks} }) ? 1 : 0;
        }
        $ok &&= !($job->{state} eq 'inactive'
            && defined $job->{expires} && $job->{expires} <= $now);
        $ok;
    } values %{ $self->_jobs };

    @jobs = sort { $b->{id} <=> $a->{id} } @jobs;
    my $total = scalar @jobs;
    if ($limit > 0 && $offset < @jobs) {
        my $end = $offset + $limit - 1;
        $end = $#jobs if $end > $#jobs;
        @jobs = @jobs[$offset .. $end];
    }
    @jobs = () if $offset >= $total;

    my $children_of = sub {
        my ($id) = @_;
        return [
            sort { $a <=> $b }
            map  { $_->{id} }
            grep { grep { $_ == $id } @{ $_->{parents} || [] } }
            values %{ $self->_jobs }
        ];
    };

    return {
        jobs => [
            map {
                {
                    id       => $_->{id},
                    args     => $_->{args},
                    attempts => $_->{attempts},
                    children => $children_of->($_->{id}),
                    created  => $_->{created},
                    delayed  => $_->{delayed},
                    expires  => $_->{expires},
                    finished => $_->{finished},
                    lax      => $_->{lax},
                    notes    => $_->{notes},
                    parents  => $_->{parents},
                    priority => $_->{priority},
                    queue    => $_->{queue},
                    result   => $_->{result},
                    retried  => $_->{retried},
                    retries  => $_->{retries},
                    started  => $_->{started},
                    state    => $_->{state},
                    task     => $_->{task},
                    time     => $now,
                    worker   => $_->{worker},
                }
            } @jobs
        ],
        total => $total,
    };
}

sub stats {
    my ($self) = @_;
    return $self->_db_stats if $self->_db_backed;
    my $now  = _now();
    my $jobs = $self->_jobs;
    my %stats = (
        inactive_jobs       => 0,
        active_jobs         => 0,
        failed_jobs         => 0,
        finished_jobs       => 0,
        delayed_jobs        => 0,
        active_locks        => 0,
        schedules           => 0,
        inactive_schedules  => 0,
        active_workers      => 0,
        enqueued_jobs       => $self->store->{seq} || 0,
        workers             => scalar(keys %{ $self->workers }),
        uptime              => undef,
    );
    my %active_workers;
    foreach my $job (values %$jobs) {
        if ($job->{state} eq 'inactive') {
            $stats{inactive_jobs}++
                if !defined $job->{expires} || $job->{expires} > $now;
            $stats{delayed_jobs}++ if $job->{delayed} > $now;
        }
        elsif ($job->{state} eq 'active') {
            $stats{active_jobs}++;
            $active_workers{ $job->{worker} } = 1 if defined $job->{worker};
        }
        elsif ($job->{state} eq 'failed')   { $stats{failed_jobs}++ }
        elsif ($job->{state} eq 'finished') { $stats{finished_jobs}++ }
    }
    foreach my $lock (values %{ $self->locks }) {
        $stats{active_locks}++ if $lock->{expires} > $now;
    }
    $stats{active_workers}    = scalar keys %active_workers;
    $stats{inactive_workers}  = $stats{workers} - $stats{active_workers};
    return \%stats;
}

sub reset {
    my ($self, $options) = @_;
    $options ||= {};
    if ($options->{all}) {
        if ($self->_db_backed) {
            $self->_db_reset_all;
            $self->store->{jobs} = {} if $self->store;
        }
        else {
            $self->store->{jobs} = {};
            $self->store->{seq}  = 0;
        }
        $self->locks({});
        $self->workers({});
    }
    elsif ($options->{locks}) {
        $self->locks({});
    }
    return;
}

# Embedded repair subset: expired inactive jobs are dropped; active
# jobs whose worker never registered (or is gone) are failed so the
# normal auto-retry path can pick them up. Schedule/worker expiry
# sweeps land with the DB-backed store.
sub repair {
    my ($self) = @_;
    my $now = _now();
    foreach my $job (values %{ $self->_jobs }) {
        if ($job->{state} eq 'inactive'
            && defined $job->{expires} && $job->{expires} <= $now) {
            delete $self->_jobs->{ $job->{id} };
        }
        elsif ($job->{state} eq 'active'
            && (!defined $job->{worker} || !$self->workers->{ $job->{worker} })) {
            $self->fail_job($job->{id}, $job->{retries}, 'Worker went away');
        }
    }
    return;
}

# --- workers and locks (trivial in-memory) --------------------------------

sub register_worker {
    my ($self, $id) = @_;
    $self->workers->{$id} = { id => $id, notified => _now(), done => 0 };
    return;
}

sub unregister_worker {
    my ($self, $id) = @_;
    delete $self->workers->{$id};
    return;
}

sub list_workers {
    my ($self, $offset, $limit, $options) = @_;
    $offset ||= 0;
    $limit  ||= 10;
    my @workers = sort { $a->{id} <=> $b->{id} } values %{ $self->workers };
    my $total = scalar @workers;
    if ($limit > 0 && $offset < @workers) {
        my $end = $offset + $limit - 1;
        $end = $#workers if $end > $#workers;
        @workers = @workers[$offset .. $end];
    }
    return { workers => \@workers, total => $total };
}

sub lock {
    my ($self, $name, $ttl) = @_;
    my $now = _now();
    return 0 if $self->locks->{$name} && $self->locks->{$name}{expires} > $now;
    $self->locks->{$name} = { name => $name, expires => $now + ($ttl // 3600) };
    return 1;
}

sub unlock {
    my ($self, $name) = @_;
    my $now = _now();
    return 0 unless $self->locks->{$name} && $self->locks->{$name}{expires} > $now;
    delete $self->locks->{$name};
    return 1;
}

sub list_locks {
    my ($self, $offset, $limit, $options) = @_;
    $offset ||= 0;
    $limit  ||= 10;
    my $now = _now();
    my @locks = sort { $a->{name} cmp $b->{name} }
        grep { $_->{expires} > $now } values %{ $self->locks };
    my $total = scalar @locks;
    if ($limit > 0 && $offset < @locks) {
        my $end = $offset + $limit - 1;
        $end = $#locks if $end > $#locks;
        @locks = @locks[$offset .. $end];
    }
    return { locks => \@locks, total => $total };
}

# Minion::Job writes result/notes through here during perform/reap
# (mirrors the SQLite backend: merge keys, undef deletes, dotted
# keys refused).
sub note {
    my ($self, $id, $merge) = @_;
    foreach my $key (keys %$merge) {
        croak qq{Invalid note key '$key'; must not contain '.', '[', or ']'}
            if $key =~ m/[\[\].]/;
    }
    my $job = $self->_jobs->{$id} or return 0;
    foreach my $key (keys %$merge) {
        if (defined $merge->{$key}) { $job->{notes}{$key} = $merge->{$key} }
        else                        { delete $job->{notes}{$key} }
    }
    return 1;
}

# No schedules in the skeleton: a worker loop calling this stays alive.
sub dispatch_schedules { return [] }

1;

__END__

=head1 NAME

Minion::Backend::JawnQL - Minion backend over the JawnOS::DB seam

=head1 SYNOPSIS

  use Minion;
  use Minion::Backend::JawnQL;

  my $backend = Minion::Backend::JawnQL->new(embedded => 1);
  my $minion  = Minion->new(JawnQL => embedded => 1);
  $minion->add_task(hello => sub { my ($job, @args) = @_; });
  my $id   = $minion->enqueue('hello', [42]);
  my $info = $minion->backend->dequeue(1, 0.5);
  my $job  = Minion::Job->new(minion => $minion, %{$info});
  $job->execute;   # in-process; perform() forks (needs a shared store)
  $job->finish('done');

=head1 DESCRIPTION

Embedded mode implements the core Minion queue lifecycle in memory
(enqueue/dequeue/finish/fail/retry/list/stats/reset, worker and lock
registries), mirroring C<Minion::Backend::SQLite> semantics. DB-backed
mode (C<socket => PATH>, or C<db> without C<embedded>) speaks the
jawnqld Queue=11 opcode: enqueue/dequeue/finish/fail/remove,
list_jobs (offset/limit plus queue/task/state/before filters, or an
ids list filtered client-side), stats, retry_job (attempts/queue
options) and reset(all) over the durable service store. The service
record carries no delay/expire/priority/parents/notes, so DB-backed
listings report those fields empty/undef and retry_job ignores those
options, as enqueue does. Schedules are not implemented.

=cut
