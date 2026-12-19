package subs;

# Face identity for the Guide's eye-tracking gate.
#
# The face descriptor is measured in the browser (face-api.js: one 128-number
# vector per face) and the profile is one sealed vector per person, compared by
# euclidean distance. It gates the eye-tracking pointer on this machine and
# nothing else: it is a measurement, never a password, and it never unlocks the
# house. A picture is never kept. `face_print_delete` is the way back out.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use Mojo::JSON qw(encode_json decode_json);

our $FACE_PRINT_DEFAULT_MODEL = 'face-api-128';
# face-api.js's own recognition threshold is a euclidean distance of 0.6; the
# gate keeps a little more room for the owner (0.55) so a locked desk asks for
# a clear match rather than a near one.
our $FACE_PRINT_DEFAULT_THRESHOLD = 0.55;
our $FACE_PRINT_SCHEMA;

sub face_print_threshold {
	my $setting = eval { &setting_grabber({ app => 'face', setting => 'face_threshold' }) };
	my $value = (defined $setting && !ref $setting && $setting =~ /^(?:0?\.\d+|1(?:\.0+)?)$/)
		? 0 + $setting : $FACE_PRINT_DEFAULT_THRESHOLD;
	return $value;
}

sub _face_print_ensure_schema {
	return 1 if $FACE_PRINT_SCHEMA;
	if (eval { &db_query('select 1 from face_profile limit 1') }) {
		$FACE_PRINT_SCHEMA = 1;
		return 1;
	}
	eval {
		&db_query('create table if not exists face_profile (
			uuid VARCHAR(255) unique,
			person_uuid VARCHAR(255),
			embedding LONGTEXT,
			dim INTEGER,
			model VARCHAR(255),
			source VARCHAR(25),
			created VARCHAR(25),
			timestamp VARCHAR(25),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)');
		&db_query('create index if not exists idx1_face_profile on face_profile (person_uuid)');
	};
	$FACE_PRINT_SCHEMA = 1;
	return 1;
}

sub _face_print_open_embedding {
	my ($sealed) = @_;
	return [] unless defined $sealed && length $sealed;
	my $plain = eval { &secret_open($sealed) };
	$plain = $sealed unless defined $plain && length $plain;
	my $values = eval { decode_json($plain) };
	return ref $values eq 'ARRAY' ? $values : [];
}

# A browser descriptor as a vector of finite numbers, or undef when malformed.
# The gate takes only a bounded list; an object, a short list or a NaN is not
# a face measurement.
sub _face_print_clean_vector {
	my ($embedding) = @_;
	return undef unless ref $embedding eq 'ARRAY';
	my $n = scalar @{$embedding};
	return undef unless $n >= 16 && $n <= 1024;
	my @values;
	for my $v ( @{$embedding} ) {
		return undef if ref $v;
		return undef unless defined $v && $v =~ /^-?(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][+-]?\d+)?$/;
		my $num = 0 + $v;
		return undef unless $num == $num && abs($num) <= 1e9;
		push @values, $num;
	}
	return \@values;
}

# The enrolled people, newest first, without their vectors.
sub face_print_list {
	&_face_print_ensure_schema();
	my $rows = eval {
		&db_query('select v.uuid, v.person_uuid, v.dim, v.model, v.source, v.created, p.name
			from face_profile v left join people p on p.uuid = v.person_uuid
			order by v.rowid desc')->hashes
	} || [];
	return [ map {
		{
			uuid        => $_->{'uuid'} // '',
			person_uuid => $_->{'person_uuid'} // '',
			name        => $_->{'name'} // '',
			dim         => 0 + ($_->{'dim'} // 0),
			model       => $_->{'model'} // '',
			source      => $_->{'source'} // '',
			created     => $_->{'created'} // '',
		}
	} @{$rows} ];
}

sub _face_print_rows_with_embedding {
	&_face_print_ensure_schema();
	my $rows = eval {
		&db_query('select v.uuid, v.person_uuid, v.embedding, v.dim, v.model, p.name
			from face_profile v left join people p on p.uuid = v.person_uuid
			order by v.rowid desc')->hashes
	} || [];
	my @out;
	for my $row (@{$rows}) {
		my $embedding = &_face_print_open_embedding($row->{'embedding'});
		next unless @{$embedding};
		push @out, {
			uuid        => $row->{'uuid'} // '',
			person_uuid => $row->{'person_uuid'} // '',
			name        => $row->{'name'} // '',
			dim         => 0 + ($row->{'dim'} // scalar @{$embedding}),
			embedding   => $embedding,
		};
	}
	return \@out;
}

sub face_print_distance {
	my ($a, $b) = @_;
	return undef unless ref $a eq 'ARRAY' && ref $b eq 'ARRAY';
	return undef unless @{$a} && @{$a} == @{$b};
	my $sum = 0;
	for my $i (0 .. $#$a) {
		my $d = (0 + $a->[$i]) - (0 + $b->[$i]);
		$sum += $d * $d;
	}
	return sqrt($sum);
}

# Enrol one face descriptor for a person. The row is written only on an
# explicit call: a profile is a biometric template, so this is the opt-in.
sub face_print_enroll {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	&_face_print_ensure_schema();
	my $person;
	my $uuid = $args->{'person_uuid'} // '';
	$uuid = '' if ref $uuid;
	if (length $uuid) {
		$person = eval { &db_select('people', undef, { uuid => $uuid, status => 'active' })->hash };
	}
	elsif (defined $args->{'name'} && !ref $args->{'name'} && length $args->{'name'}) {
		my $name = $args->{'name'};
		$person = eval {
			&db_query('select * from people where status = ? and lower(name) = lower(?) limit 1', 'active', $name)->hash
		};
		unless ($person) {
			my $app = eval { &unformat_name($name) } || '';
			$person = eval {
				&db_query('select * from people where status = ? and app = ? limit 1', 'active', $app)->hash
			} if length $app;
		}
	}
	return { ok => 0, error => 'no such active person' } unless ref $person eq 'HASH';
	my $settled = eval { &self_person_for_session($person) };
	$person = $settled if ref $settled eq 'HASH';
	my $embedding = &_face_print_clean_vector($args->{'embedding'});
	return { ok => 0, error => 'a face enrollment needs a face measurement' }
		unless ref $embedding eq 'ARRAY' && @{$embedding};
	my $plain = encode_json($embedding);
	my $sealed = eval { &secret_seal($plain) };
	$sealed = $plain unless defined $sealed && length $sealed;
	my $row_uuid = eval { &random_string_creator(25) } || ('face' . time());
	my $now = eval { &rightNow() } || (time() * 1000);
	&db_insert('face_profile', {
		uuid        => $row_uuid,
		person_uuid => $person->{'uuid'},
		embedding   => $sealed,
		dim         => scalar @{$embedding},
		model       => (($args->{'model'} // $FACE_PRINT_DEFAULT_MODEL) . ''),
		source      => (($args->{'source'} // 'intelligence') . ''),
		created     => $now,
		timestamp   => $now,
		server_time => $now,
		ost         => $now,
	});
	return {
		ok          => 1,
		uuid        => $row_uuid,
		person_uuid => $person->{'uuid'},
		name        => $person->{'name'} // '',
		dim         => scalar @{$embedding},
	};
}

# Remove a profile by its own uuid, or every profile a person has.
sub face_print_delete {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	&_face_print_ensure_schema();
	my $where;
	if (defined $args->{'uuid'} && !ref $args->{'uuid'} && length $args->{'uuid'}) {
		$where = { uuid => $args->{'uuid'} };
	}
	elsif (defined $args->{'person_uuid'} && !ref $args->{'person_uuid'} && length $args->{'person_uuid'}) {
		$where = { person_uuid => $args->{'person_uuid'} };
	}
	else {
		return { ok => 0, error => 'name a profile uuid or a person uuid' };
	}
	eval { &db_delete('face_profile', $where) };
	return { ok => 1 };
}

# Compare one descriptor to the enrolled profiles. When only_person_uuid is
# given (the owner's own face), only that person's rows can match: somebody
# else's enrolled face does not open the gate.
sub face_print_match {
	my ($embedding, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $clean = &_face_print_clean_vector($embedding);
	return { ok => 0, error => 'no face measurement' } unless ref $clean eq 'ARRAY';
	my $threshold = (defined $opts->{'threshold'} && !ref $opts->{'threshold'})
		? 0 + $opts->{'threshold'} : &face_print_threshold();
	my $only = (defined $opts->{'only_person_uuid'} && !ref $opts->{'only_person_uuid'})
		? "$opts->{'only_person_uuid'}" : '';
	my $rows = ref $opts->{'profiles'} eq 'ARRAY' ? $opts->{'profiles'} : &_face_print_rows_with_embedding();
	my $best;
	for my $row ( @{ $rows } ) {
		next unless ref $row eq 'HASH';
		next if length $only && ($row->{'person_uuid'} // '') ne $only;
		next unless ref $row->{'embedding'} eq 'ARRAY';
		my $distance = &face_print_distance($clean, $row->{'embedding'});
		next unless defined $distance;
		next if defined $best && $distance >= $best->{'distance'};
		$best = {
			uuid        => $row->{'uuid'} // '',
			person_uuid => $row->{'person_uuid'} // '',
			name        => $row->{'name'} // '',
			distance    => $distance,
		};
	}
	unless ($best) {
		return { ok => 1, verified => 0, match => 0, distance => undef,
			threshold => $threshold, profiles => scalar @{ $rows }, owner_only => (length $only ? 1 : 0) };
	}
	my $match = $best->{'distance'} <= $threshold ? 1 : 0;
	my $percent = int(0.5 + 100 * ($best->{'distance'} >= 1 ? 0 : (1 - $best->{'distance'})));
	return {
		ok          => 1,
		verified    => $match,
		match       => $match,
		person_uuid => $best->{'person_uuid'},
		name        => $match ? $best->{'name'} : undef,
		distance    => $best->{'distance'},
		percent     => $percent,
		threshold   => $threshold,
		profiles    => scalar @{ $rows },
		owner_only  => (length $only ? 1 : 0),
	};
}

1;
