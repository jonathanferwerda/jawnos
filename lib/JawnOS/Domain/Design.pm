#!/usr/bin/perl
package subs;

# Design: the shared Design document (v1) that lives beside a Marker session
# and the kernel<->pack contract. The Design app opens the same project record
# as Marker, with the Marker drawing as its raster underlay, and keeps its own
# JSON document in the session's design key. Packs are data: a pack declares
# its entity schema, model primitives, rules, views, libraries and exporters
# and registers itself from its own JS part, so a new domain never edits the
# kernel. Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

use JSON::PP ();

# The display units a design may pick. Values are stored in SI (mm, kg, s, A,
# J, W, N); the unit is only how a value is shown and typed.
my %DESIGN_UNIT = map { $_ => 1 } qw(mm cm in);

# The general, product-neutral model primitives (docs/design-roadmap.md 4.4).
# A pack maps its parameters to these; a new primitive is a kernel change, a
# new pack is not.
my @DESIGN_PRIMITIVES = qw(
	mass_cg dc_power dc_circuit beam_deflection lumped_thermal
	longitudinal_motion route_motion acoustic geometry graph_flow
);

# The shared views a pack may draw in.
my @DESIGN_VIEWS = qw(sketch view3d graph sheet);

sub design_document_v1 {
	my (%opt) = @_;
	my $units = ref $opt{'units'} eq 'HASH' ? { %{ $opt{'units'} } } : {};
	my $display = defined $units->{'display'} ? $units->{'display'} : (defined $opt{'display_unit'} ? $opt{'display_unit'} : 'cm');
	$display = 'cm' unless defined $display && $DESIGN_UNIT{$display};
	$units->{'display'} = $display;
	my $doc = {
		version => 1,
		name => defined $opt{'name'} ? "$opt{'name'}" : '',
		units => $units,
		layers => [
			{ kind => 'raster', ref => defined $opt{'raster_ref'} ? "$opt{'raster_ref'}" : 'layer:0' },
			{ kind => 'sketch', geometry => [], constraints => [] }
		],
		features => [],
		entities => [],
		params => {},
		pack => defined $opt{'pack'} ? "$opt{'pack'}" : '',
		variants => [],
		exports => []
	};
	return design_document_normalise($doc);
}

# Normalise a Design document v1: fill every v1 key the document omits, keep
# unknown keys intact (a later slice may add fields), and make sure the two
# required layers exist - a raster underlay that names the Marker layer and
# one sketch layer collecting solid geometry and constraints.
sub design_document_normalise {
	my ($doc, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $base = {
		version => 1,
		name => defined $doc->{'name'} ? "$doc->{'name'}" : (defined $opt{'name'} ? "$opt{'name'}" : ''),
		units => { display => 'cm' },
		layers => [],
		features => [],
		entities => [],
		params => {},
		pack => '',
		variants => [],
		exports => []
	};
	my $units = ref $doc->{'units'} eq 'HASH' ? { %{ $doc->{'units'} } } : {};
	$units->{'display'} = 'cm' unless defined $units->{'display'} && $DESIGN_UNIT{$units->{'display'}};
	$base->{'units'} = $units;
	$base->{'pack'} = defined $doc->{'pack'} && !ref $doc->{'pack'} ? "$doc->{'pack'}" : '';
	$base->{'params'} = ref $doc->{'params'} eq 'HASH' ? $doc->{'params'} : {};
	for my $key (qw(layers features entities variants exports)) {
		$base->{$key} = ref $doc->{$key} eq 'ARRAY' ? $doc->{$key} : [];
	}
	my @layers = grep { ref $_ eq 'HASH' } @{ $base->{'layers'} };
	my $has_raster = grep { ($_->{'kind'} // '') eq 'raster' } @layers;
	my $has_sketch = grep { ($_->{'kind'} // '') eq 'sketch' } @layers;
	unshift @layers, { kind => 'raster', ref => defined $opt{'raster_ref'} ? "$opt{'raster_ref'}" : 'layer:0' } unless $has_raster;
	push @layers, { kind => 'sketch', geometry => [], constraints => [] } unless $has_sketch;
	foreach my $layer (@layers) {
		next unless ($layer->{'kind'} // '') eq 'sketch';
		$layer->{'geometry'} = ref $layer->{'geometry'} eq 'ARRAY' ? $layer->{'geometry'} : [];
		$layer->{'constraints'} = ref $layer->{'constraints'} eq 'ARRAY' ? $layer->{'constraints'} : [];
	}
	$base->{'layers'} = \@layers;
	# Unknown keys from a newer document survive the round trip.
	foreach my $key (keys %{$doc}) {
		$base->{$key} = $doc->{$key} unless exists $base->{$key};
	}
	return $base;
}

# Read the Design document attached to a Marker session uuid. The session store
# is the marker session cache row (app=marker, context=sessions, subcontext=the
# uuid) that marker_session_store writes. A missing session returns an empty
# session and a blank v1 document; a session without a design key returns its
# drawing as the raster underlay and a fresh v1 document.
sub design_load {
	my ($uuid) = @_;
	$uuid = '' unless defined $uuid;
	my $session = {};
	if (length $uuid) {
		my $q = eval { subs::db_query('select * from cache where app = ? and context = ? and subcontext = ?', 'marker', 'sessions', $uuid) };
		my $row = $q && $q->hashes ? ($q->hashes->[0] || {}) : {};
		if (defined $row->{'data'} && length $row->{'data'}) {
			my $decoded = eval { decode_sereal($row->{'data'}) };
			$session = $decoded if ref $decoded eq 'HASH';
		}
	}
	my $doc;
	if (ref $session->{'design'} eq 'HASH') {
		$doc = design_document_normalise($session->{'design'});
	}
	else {
		$doc = design_document_v1(
			name => (defined $session->{'name'} ? $session->{'name'} : ''),
			raster_ref => 'layer:0'
		);
	}
	return { session => $session, document => $doc };
}

# Save the Design document on a Marker session uuid, preserving every other
# part of the Marker session (layers, name, app, timestamp, thumbnail, ...).
# A missing session is created so a Design started from nothing still has its
# shared project record.
sub design_save {
	my ($uuid, $doc) = @_;
	$uuid = '' unless defined $uuid;
	$uuid = &subs::random_string_creator(20) unless length $uuid;
	my $loaded = design_load($uuid);
	my $session = ref $loaded->{'session'} eq 'HASH' ? $loaded->{'session'} : {};
	my $normalised = design_document_normalise($doc);
	if (!defined $normalised->{'name'} || $normalised->{'name'} eq '') {
		$normalised->{'name'} = defined $session->{'name'} ? "$session->{'name'}" : '';
	}
	$session->{'uuid'} = $uuid;
	$session->{'app'} = defined $session->{'app'} && length $session->{'app'} ? $session->{'app'} : 'marker';
	$session->{'layers'} = [] unless ref $session->{'layers'} eq 'ARRAY';
	$session->{'name'} = defined $session->{'name'} && length $session->{'name'} ? $session->{'name'} : ($normalised->{'name'} || 'session');
	$session->{'timestamp'} = defined $session->{'timestamp'} ? $session->{'timestamp'} : &subs::rightNow();
	$session->{'design'} = $normalised;
	&Manager::marker_session_store($session);
	return { session => $session, document => $normalised };
}

# The kernel<->pack contract skeleton: what a domain pack declares. Packs are
# data plus one JS part; the kernel owns the document, units, parameters, the
# analysis registry and the rule runner. Slice 17 verifies and documents this.
sub design_pack_contract {
	return {
		version => 1,
		registry => 'jawnosDesignPacks',
		js_part => {
			directory => 'public/js/manager/design/packs',
			pattern => '<id>.js',
			global => 'jawnosDesignPacks',
			register => 'registerDesignPack'
		},
		entity_schema => {
			required => [ 'type', 'id' ],
			props => 'hash',
			relations => 'array',
			provenance => 'hash'
		},
		primitives => [ @DESIGN_PRIMITIVES ],
		rules => {
			id => 'string',
			severity => [ 'info', 'warning', 'error' ],
			check => 'function',
			message => 'string'
		},
		views => [ @DESIGN_VIEWS ],
		libraries => {
			fields => 'hash',
			provenance => 'hash',
			source => 'string'
		},
		exporters => {
			id => 'string',
			format => 'string',
			label => 'string',
			run => 'function'
		}
	};
}

# Validate a pack declaration against the contract. Returns { ok, errors,
# warnings, id } - a pack is refused (ok 0) when it names an unknown primitive
# or view, misses its id, or carries a rule with an unsupported severity. A
# warning notes a gap the kernel can live with (no rules, no exporters yet).
sub design_pack_validate {
	my ($decl) = @_;
	my $contract = design_pack_contract();
	my @errors;
	my @warnings;
	$decl = {} unless ref $decl eq 'HASH';
	my $id = defined $decl->{'id'} ? "$decl->{'id'}" : (defined $decl->{'pack'} ? "$decl->{'pack'}" : '');
	$id =~ s/^\s+|\s+$//g;
	push @errors, 'pack id is required' unless length $id;
	push @errors, "pack id '$id' must be a lowercase slug" if length $id && $id !~ /\A[a-z][a-z0-9_-]*\z/;
	push @errors, 'entity_schema must be a hash or array' unless ref $decl->{'entity_schema'} && (ref $decl->{'entity_schema'} eq 'HASH' || ref $decl->{'entity_schema'} eq 'ARRAY');
	my %known_primitive = map { $_ => 1 } @{ $contract->{'primitives'} };
	my $primitives = $decl->{'primitives'};
	push @errors, 'primitives must be an array' unless ref $primitives eq 'ARRAY';
	if (ref $primitives eq 'ARRAY') {
		foreach my $name (@{$primitives}) {
			$name = ref $name eq 'HASH' ? ($name->{'name'} // '') : $name;
			$name = '' unless defined $name && !ref $name;
			push @errors, "unknown primitive ''" unless length $name;
			push @errors, "unknown primitive '$name'" if length $name && !$known_primitive{$name};
		}
	}
	my %known_view = map { $_ => 1 } @{ $contract->{'views'} };
	my $views = $decl->{'views'};
	if (defined $views && ref $views ne 'ARRAY') {
		push @errors, 'views must be an array';
	}
	elsif (ref $views eq 'ARRAY') {
		foreach my $v (@{$views}) {
			my $name = ref $v eq 'HASH' ? ($v->{'kind'} // '') : $v;
			$name = '' unless defined $name && !ref $name;
			push @errors, "unknown view '$name'" if length $name && !$known_view{$name};
		}
	}
	my %known_severity = map { $_ => 1 } @{ $contract->{'rules'}{'severity'} };
	my $rules = $decl->{'rules'};
	if (defined $rules && ref $rules ne 'ARRAY') {
		push @errors, 'rules must be an array';
	}
	elsif (ref $rules eq 'ARRAY') {
		push @warnings, 'no rules declared' unless scalar @{$rules};
		foreach my $rule (@{$rules}) {
			if (ref $rule ne 'HASH' || !defined $rule->{'id'} || ref $rule->{'id'}) {
				push @errors, 'every rule needs an id';
				next;
			}
			if (defined $rule->{'severity'} && !$known_severity{$rule->{'severity'}}) {
				push @errors, "rule '$rule->{'id'}' has an unknown severity";
			}
		}
	}
	my $exporters = $decl->{'exporters'};
	if (defined $exporters && ref $exporters ne 'ARRAY') {
		push @errors, 'exporters must be an array';
	}
	elsif (ref $exporters eq 'ARRAY') {
		foreach my $exporter (@{$exporters}) {
			if (ref $exporter ne 'HASH' || !defined $exporter->{'id'} || ref $exporter->{'id'}) {
				push @errors, 'every exporter needs an id';
				next;
			}
			if (defined $exporter->{'format'} && ref $exporter->{'format'}) {
				push @errors, "exporter '$exporter->{'id'}' has a non-text format";
			}
		}
	}
	if (defined $decl->{'libraries'} && ref $decl->{'libraries'} ne 'HASH' && ref $decl->{'libraries'} ne 'ARRAY') {
		push @errors, 'libraries must be a hash or array';
	}
	my $js_part = defined $decl->{'js_part'} && !ref $decl->{'js_part'} ? "$decl->{'js_part'}" : '';
	if (length $js_part && $js_part !~ m{public/js/manager/design/packs/[a-z0-9_-]+\.js\z}) {
		push @errors, 'js_part must live under public/js/manager/design/packs/';
	}
	return {
		ok => (scalar @errors ? 0 : 1),
		errors => \@errors,
		warnings => \@warnings,
		id => $id,
		js_part => (length $js_part ? $js_part : (length $id ? "public/js/manager/design/packs/$id.js" : '')),
		contract => $contract
	};
}

# --- saved design projects (Studio-style project library) ---------------------
# A Design project is a named, saved design document plus the Marker session it
# shares with Marker for the drawing underlay handoff. Rows live in appointments
# with type = 'design' (the same record store Studio uses for its songs), and
# the last project opened or saved is kept in the design app's last_project
# setting.
sub design_project_list {
	my $q = eval { &subs::db_query('select * from appointments where type = ? order by server_time desc', 'design') };
	my @rows = $q && $q->hashes ? @{ $q->hashes } : ();
	my @projects;
	foreach my $row (@rows) {
		next unless ref $row eq 'HASH';
		next unless defined $row->{'uuid'} && length $row->{'uuid'};
		push @projects, {
			uuid => "$row->{'uuid'}",
			name => defined $row->{'app'} && length $row->{'app'} ? "$row->{'app'}" : 'Design',
			timestamp => $row->{'timestamp'},
			server_time => $row->{'server_time'}
		};
	}
	return \@projects;
}

sub design_project_row {
	my ($uuid) = @_;
	$uuid = '' unless defined $uuid && !ref $uuid;
	$uuid = '' unless $uuid =~ /\A[A-Za-z0-9_.-]{1,90}\z/;
	return undef unless length $uuid;
	my $q = eval { &subs::db_query('select * from appointments where uuid = ? and type = ?', $uuid, 'design') };
	my $row = $q && $q->hashes ? ($q->hashes->[0] || undef) : undef;
	return ref $row eq 'HASH' ? $row : undef;
}

sub design_project_payload {
	my ($row) = @_;
	return {} unless ref $row eq 'HASH';
	my $data = eval { JSON::PP::decode_json($row->{'data'} // '') };
	$data = {} unless ref $data eq 'HASH';
	my $document = ref $data->{'document'} eq 'HASH' ? $data->{'document'}
		: (exists $data->{'version'} ? $data : {});
	my $session = defined $data->{'session'} && !ref $data->{'session'} ? "$data->{'session'}" : '';
	$session = '' unless $session =~ /\A[A-Za-z0-9_.-]{1,90}\z/;
	return { document => $document, session => $session };
}

sub design_project_load {
	my ($uuid) = @_;
	my $row = design_project_row($uuid);
	return { ok => 0, error => 'no_project' } unless $row;
	my $payload = design_project_payload($row);
	my $name = defined $row->{'app'} && length $row->{'app'} ? "$row->{'app'}" : 'Design';
	my $doc = design_document_normalise($payload->{'document'});
	$doc->{'name'} = $name unless defined $doc->{'name'} && length $doc->{'name'};
	my $session = $payload->{'session'};
	my $layers = [];
	if (length $session) {
		my $shared = design_load($session);
		$layers = $shared->{'session'}{'layers'}
			if ref $shared->{'session'} eq 'HASH' && ref $shared->{'session'}{'layers'} eq 'ARRAY';
	}
	$uuid = "$row->{'uuid'}";
	&subs::setting_setter({ app => 'design', setting => 'last_project', value => $uuid });
	return {
		ok => 1,
		uuid => $uuid,
		name => $name,
		document => $doc,
		session => $session,
		session_uuid => $session,
		layers => $layers,
		timestamp => $row->{'timestamp'},
		server_time => $row->{'server_time'}
	};
}

sub design_project_save {
	my ($uuid, $name, $doc, %opt) = @_;
	$uuid = '' unless defined $uuid && !ref $uuid;
	$uuid = '' unless $uuid =~ /\A[A-Za-z0-9_.-]{1,90}\z/;
	$name = '' unless defined $name && !ref $name;
	$name =~ s/\A\s+|\s+\z//g;
	return { ok => 0, error => 'name_too_long', message => 'a design project name is at most 120 bytes' }
		if length($name) > 120;
	$name = 'Design' unless length $name;
	my $raw_json = eval { JSON::PP::encode_json($doc) };
	return { ok => 0, error => 'document_too_large', message => 'a design document is at most 1 MiB of JSON' }
		if !defined $raw_json || ref $raw_json || length($raw_json) > 1048576;
	my $normalised = design_document_normalise($doc);
	$normalised->{'name'} = $name;
	my $session = defined $opt{'session_uuid'} && !ref $opt{'session_uuid'} ? "$opt{'session_uuid'}" : '';
	$session = '' unless $session =~ /\A[A-Za-z0-9_.-]{1,90}\z/;
	my $saved = eval { design_save($session, $normalised) };
	if (ref $saved eq 'HASH' && ref $saved->{'document'} eq 'HASH') {
		$normalised = $saved->{'document'};
		$session = "$saved->{'session'}{'uuid'}"
			if ref $saved->{'session'} eq 'HASH' && defined $saved->{'session'}{'uuid'};
	}
	$uuid = &subs::random_string_creator(20) unless length $uuid;
	my $now = eval { &subs::rightNow() } || 0;
	my $timestamp = defined $opt{'timestamp'} && $opt{'timestamp'} =~ /^\d+$/ ? "$opt{'timestamp'}" : "$now";
	my $payload = JSON::PP::encode_json({ document => $normalised, session => $session });
	my $write = {
		app => $name,
		type => 'design',
		timestamp => $timestamp,
		data => $payload,
		file => '[]',
		uuid => $uuid,
		duration => '0',
		server_time => "$now"
	};
	my $existing = design_project_row($uuid);
	if ($existing) {
		&subs::db_update('appointments', $write, { uuid => $uuid, type => 'design' });
	}
	else {
		&Manager::appointment_writer(undef, $write);
	}
	&subs::setting_setter({ app => 'design', setting => 'last_project', value => $uuid });
	return {
		ok => 1,
		uuid => $uuid,
		name => $name,
		document => $normalised,
		session => $session,
		session_uuid => $session,
		projects => design_project_list()
	};
}

sub design_project_delete {
	my ($uuid) = @_;
	$uuid = '' unless defined $uuid && !ref $uuid;
	$uuid = '' unless $uuid =~ /\A[A-Za-z0-9_.-]{1,90}\z/;
	return { ok => 0, error => 'no_project' } unless length $uuid;
	my $row = design_project_row($uuid);
	return { ok => 0, error => 'no_project' } unless $row;
	&subs::db_delete('appointments', { uuid => $uuid, type => 'design' });
	my $last = eval { &subs::setting_grabber({ app => 'design', setting => 'last_project' }) } || '';
	if (defined $last && $last eq $uuid) {
		&subs::setting_setter({ app => 'design', setting => 'last_project', value => '' });
	}
	return { ok => 1, uuid => $uuid, projects => design_project_list() };
}

sub design_project_last {
	my $uuid = eval { &subs::setting_grabber({ app => 'design', setting => 'last_project' }) };
	$uuid = defined $uuid && !ref $uuid ? "$uuid" : '';
	my $row = design_project_row($uuid);
	return { ok => 0, error => 'no_project' } unless $row;
	return {
		ok => 1,
		uuid => "$row->{'uuid'}",
		name => defined $row->{'app'} && length $row->{'app'} ? "$row->{'app'}" : 'Design',
		timestamp => $row->{'timestamp'},
		server_time => $row->{'server_time'}
	};
}

1;
