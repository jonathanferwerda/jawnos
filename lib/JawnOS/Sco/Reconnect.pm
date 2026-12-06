package JawnOS::Sco::Reconnect;

# The phone walked out of range and came back with its Bluetooth link gone.
#
# Nothing retries that on a quiet table: the ACL was dropped, so the next call
# finds no Hands-Free audio at all and the caller hears nothing. While the
# gateway waits for the next call this asks the phone to connect again - only
# when the link is really down, and on a backoff so a phone that is still away
# is not asked every few seconds.
#
# The runner is a parameter so the decision can be tested without a radio.
use strict;
use warnings;

sub new {
	my ($class, %args) = @_;
	return bless {
		peer => $args{'peer'} || '',
		run => $args{'run'} || \&bluetoothctl,
		wait => $args{'wait'} || 30,
		# a minute is the ceiling for a phone that is merely away: walking back
		# to the table should not wait five minutes for the next look
		max_wait => $args{'max_wait'} || 60,
		# A link that comes up and drops again before it has stood this long is
		# flapping, not merely away. It gets its own, much longer ceiling: the
		# phone is reachable and rejecting the profile, so asking every minute
		# only produces a connect/disconnect notification every minute.
		stable => defined $args{'stable'} ? $args{'stable'} : 30,
		flap_max => $args{'flap_max'} || 300,
		last => 0,
		backoff => 0,
		tries => 0,
		connected_at => 0,
		flap => 0,
	}, $class;
}

# `bluetoothctl info|connect <addr>`. A timeout bounds it: a radio that is
# there but not answering must not wedge the worker that keeps the gateway
# armed.
sub bluetoothctl {
	my ($cmd, $peer) = @_;
	my $out = `timeout 10 bluetoothctl $cmd $peer 2>&1`;
	return defined $out ? $out : '';
}

sub peer { return $_[0]->{'peer'} }

# One look. '' when there is no address to ask about; 'too soon' while the
# backoff runs; 'connected' when the link is already up; 'reconnected' when
# asking brought it back; 'unreachable' when it did not.
sub tick {
	my ($self, $now) = @_;
	$now = time unless defined $now;
	return '' unless $self->{'peer'} =~ /^[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}$/;
	# A link that has not yet stood the stability window is still proving
	# itself: look every tick, because the drop that makes it a flap happens
	# seconds after the connect. Once it is no longer recent, a running backoff
	# is reason enough not to ask yet.
	my $proving = $self->{'connected_at'}
		&& ($now - $self->{'connected_at'}) < $self->{'stable'};
	return 'too soon' if !$proving && $self->{'last'}
		&& $now - $self->{'last'} < $self->{'backoff'};
	my $info = $self->{'run'}->('info', $self->{'peer'});
	if (defined $info && $info =~ /Connected:\s+yes/i) {
		$self->{'connected_at'} ||= $now;
		# Only a link that has stood the stability window may clear the
		# backoff. A connect that succeeds and drops is not proof, and resetting
		# here is what made a phone that resets the profile loop every 3 s.
		if ($now - $self->{'connected_at'} >= $self->{'stable'}) {
			$self->{'backoff'} = 0;
			$self->{'tries'} = 0;
			$self->{'flap'} = 0;
		}
		return 'connected';
	}
	# The link is down. If the success that made it is still inside the
	# stability window, this is a flap: keep the longer ceiling and raise the
	# next wait instead of resetting it.
	if ($proving) { $self->{'flap'} = 1; }
	$self->{'connected_at'} = 0;
	# The look above observed the drop, but the backoff from the last attempt
	# may still be running: the next connect waits for it.
	return 'too soon' if $self->{'last'} && $now - $self->{'last'} < $self->{'backoff'};
	$self->{'last'} = $now;
	my $cap = $self->{'flap'} ? $self->{'flap_max'} : $self->{'max_wait'};
	my $out = $self->{'run'}->('connect', $self->{'peer'});
	$self->{'tries'}++;
	my $wait = $self->{'wait'} * (2 ** ($self->{'tries'} - 1));
	$self->{'backoff'} = $wait > $cap ? $cap : $wait;
	if (defined $out && $out =~ /Connection successful|Connected:\s+yes/i) {
		# The connect succeeded, but the link has not proved itself. Arm the
		# backoff now so a drop in the next few seconds waits instead of being
		# asked again on the next tick.
		$self->{'connected_at'} = $now;
		return 'reconnected';
	}
	return 'unreachable';
}

1;
