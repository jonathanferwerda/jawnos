package subs;

# EngineStatus: extracted into the domain layer (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
#
# A read-only view of the two engine supervisors' status files for the
# Configure -> Sys panel: ~/.president/audio.json (perl/Audio.pl) and
# ~/.president/video.json (perl/Video.pl). The supervisors write them
# atomically after every start and exit; this reader only reads them. It
# never probes an engine socket, so a wedged engine cannot wedge a web
# request, and a missing or corrupt file is a row on the panel, not an error.
use strict;
use warnings;
use utf8;
use JSON::PP ();

# How old a status file may be before the panel calls it stale. The
# supervisors write on every start, exit and quit ask, so a running
# supervisor keeps the file fresh; an old stamp means the writer has gone.
my $ENGINE_STATUS_STALE_AFTER = 120;

sub engine_status_read {
	my ($path, $kind, $now) = @_;
	my $name = ($kind || '') eq 'video' ? 'Video' : 'Audio';
	$kind = ($name eq 'Video' ? 'video' : 'audio');
	$now = time unless defined $now && !ref $now && $now =~ /\A[0-9]+\z/;

	my $row = {
		kind             => $kind,
		name             => $name,
		path             => $path,
		present          => 0,
		corrupt          => 0,
		running          => 0,
		stale            => 0,
		adopted          => 0,
		pid              => undef,
		supervisor_pid   => undef,
		restarts         => undef,
		backoff          => undef,
		last_error       => undef,
		last_exit        => undef,
		last_quit_reason => undef,
		backend          => undef,
		device           => undef,
		socket           => undef,
		updated_at       => undef,
		age_seconds      => undef,
	};
	return $row unless defined $path && length $path;
	if (!-e $path) {
		return $row;
	}
	open(my $fh, '<', $path) or do {
		$row->{'corrupt'} = 1;
		return $row;
	};
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->decode($raw // '') };
	unless (ref $data eq 'HASH') {
		$row->{'corrupt'} = 1;
		return $row;
	}

	my $text = sub {
		my ($value) = @_;
		return undef if !defined $value || ref $value;
		my $s = "$value";
		return length $s ? $s : undef;
	};
	my $num = sub {
		my ($value) = @_;
		return undef if !defined $value || ref $value;
		return $value + 0 if $value =~ /\A-?[0-9]+(?:\.[0-9]+)?\z/;
		return undef;
	};

	$row->{'present'} = 1;
	$row->{'pid'}            = $num->($data->{'pid'});
	$row->{'supervisor_pid'} = $num->($data->{'supervisor_pid'});
	$row->{'restarts'}       = $num->($data->{'restarts'});
	$row->{'backoff'}        = $num->($data->{'backoff'});
	if (defined $row->{'restarts'}) {
		$row->{'restarts'} = int($row->{'restarts'});
	}
	if (defined $row->{'backoff'}) {
		$row->{'backoff'} = int($row->{'backoff'});
	}
	$row->{'adopted'} = $data->{'adopted'} ? 1 : 0;
	$row->{'last_error'}       = $text->($data->{'last_error'});
	$row->{'last_exit'}        = $text->($data->{'last_exit'});
	$row->{'last_quit_reason'} = $text->($data->{'last_quit_reason'});
	$row->{'backend'}          = $text->($data->{'backend'});
	$row->{'device'}           = $text->($data->{'device'});
	$row->{'socket'}           = $text->($data->{'socket'});
	$row->{'updated_at'}       = $num->($data->{'updated_at'});

	# Video records `running` itself; audio predates the field, so there a
	# child pid (or an adopted engine) is the running state.
	if (exists $data->{'running'}) {
		$row->{'running'} = $data->{'running'} ? 1 : 0;
	}
	else {
		$row->{'running'} = ($row->{'adopted'}
			|| (defined $row->{'pid'} && $row->{'pid'} > 0)) ? 1 : 0;
	}

	if (defined $row->{'updated_at'}) {
		my $age = $now - $row->{'updated_at'};
		$age = 0 if $age < 0;
		$row->{'age_seconds'} = int($age);
		$row->{'stale'} = $age > $ENGINE_STATUS_STALE_AFTER ? 1 : 0;
	}
	return $row;
}

sub engine_status_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now = $opt->{'now'};
	if (!defined $now || ref $now || "$now" !~ /\A[0-9]+\z/) {
		$now = time;
	}
	my $dir = $opt->{'dir'};
	if (!defined $dir || ref $dir || !length "$dir") {
		my $home = $ENV{'HOME'};
		if (!defined $home || !length $home) {
			my $passwd = eval { (getpwuid($<))[7] };
			$home = (defined $passwd && length $passwd) ? $passwd : '.';
		}
		$dir = "$home/.president";
	}
	return [
		&engine_status_read("$dir/audio.json", 'audio', $now),
		&engine_status_read("$dir/video.json", 'video', $now),
	];
}

1;
