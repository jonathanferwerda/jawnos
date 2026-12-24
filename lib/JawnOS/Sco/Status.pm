package JawnOS::Sco::Status;

# The gateway's status file, read from this side without touching the gateway.
#
# JawnOS::Sco::Gateway rewrites ~/.president/sco.json every three seconds while
# it runs (and on every state move), with `state`, `updated`, the plan, the
# caller and the rest of its status(). That file is the cheap, read-only answer
# to "is a call up right now" - no socket dial, no `pactl`, no audio started.
#
# The reader is deliberately small and honest:
#
#   sco_status_read()              { ok => 1, state => 'in_call', active => 1,
#                                    updated => 1765000000, stale => 0 }
#   sco_status_read()              { ok => 0, state => '', active => undef,
#                                    updated => undef, stale => 1,
#                                    error => 'missing' | 'malformed'
#                                              | 'unreadable' | 'stale' }
#
# `ok` is true only when the file was read, decoded and fresh; that is the
# answer's trustworthiness, not the gateway's own `ok` field. `state` is
# whatever the file said (empty when it said nothing), so a stale answer still
# carries a diagnostic word. `active` is 1 for `in_call` or for a pipe-mode line
# whose streams are already ours (`line_up`); idle, armed, waiting without a
# line, starting and done are not a call. When the answer is not trustworthy
# `active` is undef, `stale` is 1 and `error` names why - a caller must never
# read a missing file as "no call".
#
# Freshness: the writer's cadence is three seconds, so a file older than ten
# seconds is a gateway that stopped (or a machine that no longer owns the
# line). Ten seconds is four missed writes, late enough to ride out a slow
# tick and short enough that a dead gateway is not mistaken for a quiet house.
#
# The path may be overridden for a test or a house that keeps its state
# elsewhere: `status_path` in the options wins over JAWNOS_SCO_STATUS_FILE,
# which wins over the default. Nothing here writes, locks or creates the file.
use strict;
use warnings;
use Mojo::JSON qw(decode_json);

my $FRESH_SECONDS = 10;

sub sco_status_read {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';

	my $path = status_path($opts);

	unless (defined $path && length $path && -e $path) {
		return _unknown('missing');
	}

	my $raw;
	my $fh;
	unless (open($fh, '<', $path)) {
		return _unknown('unreadable');
	}
	{
		local $/;
		$raw = <$fh>;
	}
	close $fh;

	my $data = eval { decode_json(defined $raw ? $raw : '') };
	unless (ref $data eq 'HASH' && defined $data->{'state'} && !ref $data->{'state'}) {
		return _unknown('malformed');
	}

	my $state = "$data->{'state'}";
	my $line_up = $data->{'line_up'} ? 1 : 0;
	my $updated = $data->{'updated'};
	my $fresh = (defined $updated && !ref $updated
		&& "$updated" =~ /^\d+(?:\.\d+)?$/);

	# An unparseable or absent `updated` cannot prove freshness, so it is
	# treated exactly like an old one: the state word is kept for diagnosis.
	if (!$fresh || time - $updated > $FRESH_SECONDS) {
		return {
			ok      => 0,
			state   => $state,
			line_up => $line_up,
			active  => undef,
			updated => $fresh ? $updated + 0 : undef,
			stale   => 1,
			error   => 'stale',
		};
	}

	return {
		ok      => 1,
		state   => $state,
		line_up => $line_up,
		active  => ($state eq 'in_call' || $line_up) ? 1 : 0,
		updated => $updated + 0,
		stale   => 0,
	};
}

# A live reading from the gateway itself, over its socket or the configured
# remote gateway (JawnOS::Sco::Client). The file reader above is the cheap path
# on this machine; this answers for a gateway on another machine, or one whose
# status file has gone stale while the daemon still answers. The dial is bounded
# (connect 1 s, reply 2 s by default) and a failed endpoint is remembered for a
# few seconds, so a scene request never hangs on an absent gateway. The shape
# matches sco_status_read(); an absent or malformed answer is unknown, never
# "no call".
sub sco_status_live {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $answer = eval {
		require JawnOS::Sco::Client;
		my %args = (
			timeout           => defined $opts->{'timeout'} ? $opts->{'timeout'} : 2,
			connect_timeout   => defined $opts->{'connect_timeout'} ? $opts->{'connect_timeout'} : 1,
			cache_ttl         => defined $opts->{'cache_ttl'} ? $opts->{'cache_ttl'} : 5,
		);
		$args{'machine'} = $opts->{'gateway_machine'}
			if defined $opts->{'gateway_machine'} && length $opts->{'gateway_machine'};
		my $client = JawnOS::Sco::Client->new(%args);
		$client->call({ cmd => 'status' });
	};
	if ($@ || ref $answer ne 'HASH') {
		my $failure = _unknown('unreachable');
		$failure->{'detail'} = 'no gateway answer';
		return $failure;
	}
	unless ($answer->{'ok'}) {
		my $reason = defined $answer->{'error'} && !ref $answer->{'error'} ? "$answer->{'error'}" : '';
		$reason =~ s/^\s+|\s+$//g;
		my $failure = _unknown('unreachable');
		$failure->{'detail'} = $reason if length $reason;
		return $failure;
	}
	my $state = defined $answer->{'state'} && !ref $answer->{'state'} ? "$answer->{'state'}" : '';
	return _unknown('malformed') unless length $state;
	my $line_up = $answer->{'line_up'} ? 1 : 0;
	my %live = (
		ok      => 1,
		state   => $state,
		line_up => $line_up,
		active  => ($state eq 'in_call' || $line_up) ? 1 : 0,
		updated => time,
		stale   => 0,
		source  => 'live',
	);
	$live{'since'} = 0 + $answer->{'since'}
		if defined $answer->{'since'} && !ref $answer->{'since'} && "$answer->{'since'}" =~ /^\d+$/;
	return \%live;
}

# The file this reader opens: an explicit `status_path`, else the environment
# override, else the gateway's own default beside the control socket.
sub status_path {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return $opts->{'status_path'}
		if defined $opts->{'status_path'} && length $opts->{'status_path'};
	return $ENV{'JAWNOS_SCO_STATUS_FILE'}
		if defined $ENV{'JAWNOS_SCO_STATUS_FILE'} && length $ENV{'JAWNOS_SCO_STATUS_FILE'};
	my $home = eval { &subs::home('~/.president/sco.json') };
	return (defined $home && !ref $home) ? $home : '';
}

sub _unknown {
	my ($reason) = @_;
	return {
		ok      => 0,
		state   => '',
		active  => undef,
		updated => undef,
		stale   => 1,
		error   => $reason,
	};
}

1;
