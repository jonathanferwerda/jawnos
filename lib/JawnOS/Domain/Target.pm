package subs;

# Target: one way to resolve a command target into a list of machines.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
#
# A target is a structured spec ({ scope => ..., type => ..., name => ...,
# exclude => [...] }) or a short string. The short forms are:
#
#   self, this machine                  this machine only
#   all, everyone, every machine        every active peer plus this machine
#   a device type                       a type word, its plural, or the
#                                       phrase form ("computer", "computers",
#                                       "computer devices")
#   a machine name or signatorial       one roster row, preferring an active
#                                       copy when the roster holds duplicates
#
# The resolver reads the roster through remote_machine_lister unless the caller
# injects `rows`, which is what tests use. It never writes and never does HTTP;
# target_fanout hands each remote target to the caller's callback.
use strict;
use warnings;

# The closed device vocabulary. gb.pl carries the same list; this literal is a
# fallback so a direct require (a unit test) resolves without the app booted.
my @target_types = qw(hmmm printer watch teletype computer router mobile server client controller microcontroller);

# Plurals that are not a bare `s`.
my %target_plural = ( watch => 'watches' );

# A display word: trimmed, lowercased, one space between words, no sentence
# punctuation. Every name and type is compared in this form.
my $target_word = sub {
	my $s = shift;
	return '' unless defined $s && !ref $s;
	$s = lc $s;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	$s =~ s/[.!?,;:]+$//;
	return $s;
};

# The accepted type words: the type itself, its plural, and the phrase form.
my $target_words = sub {
	my @types = @gb::all_device_types ? @gb::all_device_types : @target_types;
	my %seen;
	@types = grep { !$seen{$_}++ } @types;
	my %words;
	for my $type (@types) {
		my $plural = $target_plural{$type} || ( $type =~ /s$/ ? $type : $type . 's' );
		$words{$type} = $type;
		$words{$plural} = $type;
		$words{"$type device"} = $type;
		$words{"$type devices"} = $type;
	}
	return { types => \@types, words => \%words };
};

sub target_type_words {
	return $target_words->();
}

# A row the roster believes is up. A row with no connection field is treated as
# reachable: the injected test rows and a few older roster rows carry none.
my $target_active = sub {
	my $row = shift;
	my $connection = ref $row eq 'HASH' ? ( $row->{'connection'} // '' ) : '';
	return 1 if !length $connection || $connection eq 'active';
	return 0;
};

# One machine per signatorial; uuid and hostname are only fallbacks for a row
# that has no signatorial yet.
my $target_key = sub {
	my $target = shift;
	return 'sig:' . $target->{'signatorial'} if length( $target->{'signatorial'} // '' );
	return 'uuid:' . $target->{'uuid'} if length( $target->{'uuid'} // '' );
	return 'host:' . lc( $target->{'hostname'} // '' ) if length( $target->{'hostname'} // '' );
	return '';
};

# Whether a roster row answers to a name or signatorial. "the table" and
# "table" are the same machine.
my $target_match = sub {
	my ($row, $want) = @_;
	my $w = $target_word->($want);
	return 0 unless length $w;
	(my $w_bare = $w) =~ s/^the //;
	for my $field ( qw(signatorial uuid hostname name domain fqdn) ) {
		my $v = $target_word->( $row->{$field} );
		next unless length $v;
		return 1 if $v eq $w;
		(my $v_bare = $v) =~ s/^the //;
		return 1 if $v_bare eq $w_bare;
	}
	return 0;
};

# The local device class, resolved the way the roster/config resolves it. A
# direct require (no Loader) cannot answer, so it returns ''; a type target then
# leaves this machine out.
my $target_self_device = sub {
	my $opts = shift;
	return $opts->{'self_device'} if exists $opts->{'self_device'} && defined $opts->{'self_device'};
	my $device = eval { &subs::device_setter() };
	return defined $device ? $device : '';
};

# This machine as a target. The identity is injectable so a test never reads the
# live install; the app defaults to the same signatorial and hostname it shows.
my $target_local = sub {
	my $opts = shift;
	my $me = ( exists $opts->{'me'} && defined $opts->{'me'} )
		? $opts->{'me'}
		: eval { &subs::signatorial_designer() };
	$me = '' unless defined $me;
	my $hostname = ( exists $opts->{'self_hostname'} && defined $opts->{'self_hostname'} )
		? $opts->{'self_hostname'}
		: eval { &subs::machine_hostname() };
	$hostname = '' unless defined $hostname;
	my $uuid = defined $opts->{'self_uuid'} ? $opts->{'self_uuid'} : '';
	$uuid = '' unless defined $uuid;
	return {
		signatorial => $me,
		uuid => $uuid,
		hostname => $hostname,
		device => ( exists $opts->{'self_device'} && defined $opts->{'self_device'} ) ? $opts->{'self_device'} : '',
		local => 1,
	};
};

# The roster. `rows` wins and is returned as-is (copied), so a test supplies a
# deterministic list and no database is opened.
my $target_rows = sub {
	my $opts = shift;
	if ( exists $opts->{'rows'} ) {
		my $rows = $opts->{'rows'};
		return ref $rows ? [ @{$rows} ] : [];
	}
	my $rms = eval { &subs::remote_machine_lister({}) };
	return ref $rms ? [ @{$rms} ] : [];
};

sub target_resolve {
	my ($spec, @rest) = @_;
	my %opts = ( @rest == 1 && ref $rest[0] eq 'HASH' ) ? %{ $rest[0] } : @rest;
	my $self = $target_local->( \%opts );
	my $me = $self->{'signatorial'};

	# Read the spec before the roster: a self target never needs the peers, and
	# a volume tap on this machine must not pay for a roster read.
	my ($scope, $type, $name) = ('', '', '');
	if ( ref $spec eq 'HASH' ) {
		$scope = defined $spec->{'scope'} ? $spec->{'scope'} : '';
		$type = defined $spec->{'type'} ? $spec->{'type'} : '';
		$name = defined $spec->{'name'} ? $spec->{'name'} : '';
		$name = $spec->{'machine'} if !length $name && defined $spec->{'machine'};
		$name = $spec->{'signatorial'} if !length $name && defined $spec->{'signatorial'};
		$name = $spec->{'target'} if !length $name && defined $spec->{'target'};
		$scope = length $type ? 'type' : ( length $name ? 'machine' : 'all' ) unless length $scope;
	}
	else {
		my $word = $target_word->($spec);
		if ( $word eq 'self' || $word eq 'this machine' ) { $scope = 'self' }
		elsif ( $word eq 'all' || $word eq 'everyone' || $word eq 'every machine'
			|| $word eq 'the whole house' || $word eq 'whole house' ) { $scope = 'all' }
		elsif ( my $canon = $target_words->()->{'words'}{$word} ) { $scope = 'type'; $type = $canon }
		elsif ( length $word ) { $scope = 'machine'; $name = $spec }
		else { $scope = 'all' }
	}

	# Peers, deduped by signatorial, with an active copy preferred over a stale
	# mirror of the same machine. The lister's own self row is dropped; this
	# machine is re-added from its identity below.
	my (@peers, %at);
	if ( $scope ne 'self' ) {
		my $rows = $target_rows->( \%opts );
		for my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			my %target = %{$row};
			$target{'signatorial'} = '' unless defined $target{'signatorial'};
			$target{'uuid'} = '' unless defined $target{'uuid'};
			$target{'hostname'} = '' unless defined $target{'hostname'};
			$target{'device'} = '' unless defined $target{'device'};
			$target{'local'} = 0;
			next if length $me && $target{'signatorial'} eq $me;
			my $key = $target_key->( \%target );
			if ( length $key && exists $at{$key} ) {
				my $i = $at{$key};
				$peers[$i] = \%target
					if $target_active->( \%target ) && !$target_active->( $peers[$i] );
				next;
			}
			$at{$key} = scalar @peers if length $key;
			push @peers, \%target;
		}
	}

	my (@targets, @skipped, $error);

	if ( $scope eq 'self' ) {
		@targets = ($self);
	}
	elsif ( $scope eq 'all' ) {
		@targets = grep { $target_active->($_) } @peers;
		push @targets, $self;
	}
	elsif ( $scope eq 'type' ) {
		my $canon = $target_words->()->{'words'}{ $target_word->($type) };
		if ( !defined $canon ) {
			$error = 'unknown_target';
			push @skipped, { name => ( defined $type && length $type ? $type : '' ), reason => 'unknown_type' };
		}
		else {
			$type = $canon;
			# The local class is only needed here, so a self/all target never
			# runs a platform probe for it.
			$self->{'device'} = $target_self_device->( \%opts )
				unless exists $opts{'self_device'};
			@targets = grep { $target_word->( $_->{'device'} ) eq $canon } @peers;
			push @targets, $self if $target_word->( $self->{'device'} ) eq $canon;
		}
	}
	elsif ( $scope eq 'machine' ) {
		my @match = grep { $target_match->( $_, $name ) } ( @peers, $self );
		@match = sort { $target_active->($b) <=> $target_active->($a) } @match;
		if ( !@match ) {
			$error = 'unknown_target';
			push @skipped, { name => ( defined $name && length $name ? $name : '' ), reason => 'unknown_name' };
		}
		else {
			@targets = ( $match[0] );
			$name = $match[0]{'hostname'} || $match[0]{'signatorial'} || $name;
		}
	}
	else {
		$error = 'unknown_target';
		push @skipped, { name => ( defined $scope ? $scope : '' ), reason => 'unknown_scope' };
	}

	# Exclusions are applied last, by the same name rule the selector uses.
	my $exclude = ( ref $spec eq 'HASH' && ref $spec->{'exclude'} eq 'ARRAY' )
		? $spec->{'exclude'}
		: ( ref $opts{'exclude'} eq 'ARRAY' ? $opts{'exclude'} : [] );
	if ( @targets && @{$exclude} ) {
		my @keep;
		for my $target ( @targets ) {
			my $hit;
			for my $ex ( @{$exclude} ) {
				if ( ref $ex eq 'HASH' ) {
					$hit = 1 if defined $ex->{'signatorial'} && length $ex->{'signatorial'}
						&& ( $target->{'signatorial'} // '' ) eq $ex->{'signatorial'};
					$hit = 1 if !$hit && defined $ex->{'name'} && $target_match->( $target, $ex->{'name'} );
					$hit = 1 if !$hit && defined $ex->{'hostname'} && $target_match->( $target, $ex->{'hostname'} );
				}
				else {
					$hit = 1 if $target_match->( $target, $ex );
					$hit = 1 if ( $target->{'signatorial'} // '' ) eq $target_word->($ex);
				}
				last if $hit;
			}
			if ($hit) {
				push @skipped, { name => ( $target->{'hostname'} || $target->{'signatorial'} || 'target' ), reason => 'excluded' };
			}
			else {
				push @keep, $target;
			}
		}
		@targets = @keep;
	}

	return {
		ok => $error ? 0 : 1,
		scope => $scope,
		type => $type,
		name => $name,
		targets => \@targets,
		skipped => \@skipped,
		error => $error || '',
	};
}

sub target_label {
	my ($spec) = @_;
	my $machine_label = sub {
		my $name = shift;
		$name = '' unless defined $name && !ref $name;
		$name =~ s/^\s+|\s+$//g;
		return 'that machine' unless length $name;
		return $name if $name =~ /^the\s/i;
		return 'the ' . $name;
	};
	if ( ref $spec eq 'HASH' ) {
		my $scope = defined $spec->{'scope'} ? $spec->{'scope'} : '';
		my $type = defined $spec->{'type'} ? $spec->{'type'} : '';
		my $name = defined $spec->{'name'} ? $spec->{'name'} : '';
		return 'this machine' if $scope eq 'self';
		return 'the whole house' if $scope eq 'all';
		if ( $scope eq 'type' ) {
			my $canon = $target_words->()->{'words'}{ $target_word->($type) } || $type;
			return 'every ' . $canon;
		}
		if ( $scope eq 'machine' ) {
			if ( !length $name && ref $spec->{'targets'} eq 'ARRAY' && @{ $spec->{'targets'} } ) {
				$name = $spec->{'targets'}[0]{'hostname'} || $spec->{'targets'}[0]{'signatorial'} || '';
			}
			return $machine_label->($name);
		}
	}
	my $word = $target_word->($spec);
	return 'the whole house' if $word eq 'all' || $word eq 'everyone' || $word eq 'every machine';
	return 'this machine' if $word eq 'self' || $word eq 'this machine';
	if ( my $canon = $target_words->()->{'words'}{$word} ) { return 'every ' . $canon }
	return $machine_label->($spec);
}

sub target_fanout {
	my ($spec, $callback, @rest) = @_;
	my %opts = ( @rest == 1 && ref $rest[0] eq 'HASH' ) ? %{ $rest[0] } : @rest;
	$callback = sub {} unless ref $callback eq 'CODE';
	my $resolved = target_resolve( $spec, %opts );
	my @remote = grep { ref $_ eq 'HASH' && !$_->{'local'} } @{ $resolved->{'targets'} || [] };
	my $expected = scalar @remote;
	my $limit = $opts{'limit'};
	my $sent = 0;
	my @results;
	for my $target ( @remote ) {
		last if defined $limit && $limit >= 0 && $sent >= $limit;
		my $entry = { target => $target, ok => 0 };
		my $ok = eval { $callback->($target); 1 };
		if ($ok) {
			$sent++;
			$entry->{'ok'} = 1;
		}
		else {
			my $why = $@ || 'callback failed';
			$why =~ s/\s+/ /g;
			$entry->{'error'} = $why;
		}
		push @results, $entry;
	}
	my $ok = $resolved->{'ok'} ? 1 : 0;
	$ok = 0 if grep { !$_->{'ok'} } @results;
	$ok = 0 if $sent != $expected;
	return {
		ok => $ok ? 1 : 0,
		sent => $sent,
		expected => $expected,
		skipped => $resolved->{'skipped'} || [],
		results => \@results,
		error => $resolved->{'error'} || '',
	};
}
# Whether one machine's device class may run a capability. `applies` names the
# machines that RUN the action (the executor), not the thing it points at; an
# empty list means no declared restriction. A plural or an alias is accepted so
# a rota's own words and the registry's word agree.
sub target_device_applies {
	my ($device, $applies) = @_;
	return 1 unless ref $applies eq 'ARRAY' && @{$applies};
	my $want = $target_word->($device);
	$want = $target_words->()->{'words'}{$want} // $want;
	# An unknown class is not a refusal: a roster row that never reported a
	# device must still take the command, or a volume tap would stop reaching a
	# peer whose row is simply old.
	return 1 unless length $want;
	foreach my $ok ( @{$applies} ) {
		next unless defined $ok && !ref $ok;
		my $w = $target_word->($ok);
		$w = $target_words->()->{'words'}{$w} // $w;
		return 1 if $w eq '*' || $w eq 'all' || $w eq $want;
	}
	return 0;
}

# Resolve a target, then drop every machine whose device class the capability
# does not apply to. The skipped list names each one and why, so a caller can
# say "the deck was left out" instead of silently missing it.
sub target_filter_applies {
	my ($spec, $applies, @rest) = @_;
	my %opts = ( @rest == 1 && ref $rest[0] eq 'HASH' ) ? %{ $rest[0] } : @rest;
	my $resolved = target_resolve( $spec, %opts );
	return $resolved unless ref $resolved eq 'HASH';
	return $resolved unless ref $applies eq 'ARRAY' && @{$applies};
	my (@keep, @skipped);
	push @skipped, @{ $resolved->{'skipped'} || [] };
	foreach my $target ( @{ $resolved->{'targets'} || [] } ) {
		next unless ref $target eq 'HASH';
		my $device = $target->{'device'} // '';
		if ( $target->{'local'} && !length $device ) {
			$device = $opts{'self_device'} // eval { &subs::device_setter() } // '';
			$target->{'device'} = $device;
		}
		if ( target_device_applies( $device, $applies ) ) {
			push @keep, $target;
		}
		else {
			push @skipped, {
				name => ( $target->{'hostname'} || $target->{'signatorial'} || 'target' ),
				reason => 'not_applicable',
				device => $device,
			};
		}
	}
	$resolved->{'targets'} = \@keep;
	$resolved->{'skipped'} = \@skipped;
	$resolved->{'ok'} = @keep ? 1 : 0;
	return $resolved;
}

1;
