package Minion::Backend::JawnQL;

# Minion::Backend::JawnQL - Minion backend over the JawnOS::DB seam
# (jawnql slice 9, job 709 child 813).
#
# Skeleton scope, honestly bounded:
#
# * Embedded mode (default): the full core queue lifecycle in memory —
#   enqueue, dequeue (delay/priority/queue/task/parent gating with the
#   same semantics as Minion::Backend::SQLite), finish/fail with
#   auto-retry, retry_job, remove_job, list_jobs, stats, reset, a
#   repair subset (expired inactive jobs dropped; active jobs whose
#   worker is gone failed), trivial worker registration and locks.
#   This mode exists so the backend contract is testable today.
# * DB-backed mode: waits on Fran's JawnOS::DB adapter seam (slice 3)
#   and George's service queue opcodes (slice 6 part 5). Passing
#   C<db => $obj> without C<embedded => 1> is refused loudly instead
#   of pretending persistence. The house switch in
#   Archive.pm minion_grabber (SQLite -> JawnQL) is a later shared
#   claim once both sides land; nothing here edits it.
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

has store           => sub { {} };
has workers         => sub { {} };
has locks           => sub { {} };
has dequeue_interval => 0.5;
has embedded        => 1;

sub new {
    my $self = shift->SUPER::new(@_);
    my %opts = @_;
    if (exists $opts{db} && !$self->embedded) {
        croak 'Minion::Backend::JawnQL: DB-backed mode waits on the JawnOS::DB '
            . 'adapter seam (Fran, slice 3) and the service queue opcodes '
            . '(George, slice 6); use embedded mode until they land';
    }
    $self->store->{jobs} ||= {};
    $self->store->{seq}  ||= 0;
    return $self;
}

sub _now { return int(Time::HiRes::time()) }

sub _jobs { return $_[0]->store->{jobs} }

# --- enqueue / dequeue --------------------------------------------------

sub enqueue {
    my ($self, $task, $args, $options) = @_;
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

sub finish_job { my $self = shift; return $self->_update(0, @_) }
sub fail_job   { my $self = shift; return $self->_update(1, @_) }

sub retry_job {
    my ($self, $id, $retries, $options) = @_;
    $options ||= {};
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
        $self->store->{jobs} = {};
        $self->store->{seq}  = 0;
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
registries), mirroring C<Minion::Backend::SQLite> semantics. The
DB-backed mode over C<JawnOS::DB> waits on Fran's adapter seam
(slice 3) and the service queue opcodes (slice 6); constructing the
backend with a C<db> option outside embedded mode is refused until
then. Schedules are not implemented in the skeleton.

=cut
