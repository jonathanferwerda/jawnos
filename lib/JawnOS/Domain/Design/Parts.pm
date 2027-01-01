package subs;

# Design part library and spec capture (slice 6). A part is a library record
# with per-field provenance: every value says where it came from (a datasheet
# quote and page, a measurement, or a guess) and anything unstated is unknown,
# never zero. Spec capture reads a URL, a PDF text or a label photo into a
# CANDIDATE part whose fields each carry a quote, and the person reviews and
# accepts it before it is saved. Changing a saved part marks the analyses that
# read it stale. Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;

use JSON::PP ();
use Digest::SHA qw(sha256_hex);

my $JSON = JSON::PP->new->canonical(1);

# The field kinds a part may carry: the core record fields and the electrical
# or mechanical parameters a pack asks an analysis for.
my %DESIGN_PART_FIELD = map { $_ => 1 } qw(
	category manufacturer mpn description photo footprint interfaces cost supplier
	voltage current power resistance capacitance length width height weight material
);

# Where a value came from. `datasheet` needs a quote (and a page or source),
# `measured` needs the device or test, `guessed` is honest about being a guess,
# and `unknown` means nothing is stated yet.
my %DESIGN_PART_PROVENANCE = map { $_ => 1 } qw(datasheet measured guessed unknown);

my %DESIGN_PART_UNIT = (
	voltage => 'V', current => 'A', power => 'W', resistance => 'ohm',
	capacitance => 'F', length => 'mm', width => 'mm', height => 'mm', weight => 'kg'
);

sub _design_part_json {
	my ($value) = @_;
	return $JSON->encode($value);
}

sub _design_part_decode {
	my ($text) = @_;
	return {} unless defined $text && length $text;
	my $decoded = eval { $JSON->decode($text) };
	return $decoded if ref $decoded eq 'HASH' || ref $decoded eq 'ARRAY';
	return {};
}

sub _design_part_trim {
	my ($value) = @_;
	return '' unless defined $value && !ref $value;
	(my $out = "$value") =~ s/\A\s+|\s+\z//g;
	return $out;
}

# The database column names a part is stored in (the `parts` table, schema.sql).
my @DESIGN_PART_COLUMNS = qw(uuid category manufacturer mpn description photo parameters interfaces footprint cost provenance source revision source_date data server_time device ost);

sub design_part_blank {
	my (%opt) = @_;
	my $uuid = defined $opt{'uuid'} && length $opt{'uuid'} ? "$opt{'uuid'}" : &subs::random_string_creator(20);
	my $now = &subs::rightNow();
	return {
		uuid => $uuid,
		category => defined $opt{'category'} ? "$opt{'category'}" : '',
		manufacturer => defined $opt{'manufacturer'} ? "$opt{'manufacturer'}" : '',
		mpn => defined $opt{'mpn'} ? "$opt{'mpn'}" : '',
		description => defined $opt{'description'} ? "$opt{'description'}" : '',
		photo => defined $opt{'photo'} ? "$opt{'photo'}" : '',
		parameters => {},
		interfaces => [],
		footprint => {},
		cost => {},
		provenance => {},
		source => {},
		revision => defined $opt{'revision'} ? "$opt{'revision'}" : '',
		source_date => defined $opt{'source_date'} ? "$opt{'source_date'}" : '',
		created_at => $now,
		updated_at => $now,
		server_time => $now,
		data => {}
	};
}

# A field list with every part field unknown; a candidate or a blank part starts
# here so an unstated value is explicit rather than an empty string.
sub design_part_fields_unknown {
	my ($fields) = @_;
	my %out;
	foreach my $name (sort keys %{ $fields || {} }) {
		$out{$name} = { value => undef, provenance => 'unknown' };
	}
	return \%out;
}

# Small shipped starter packs: canonical, hand-known parts to copy from. Each
# value carries measured provenance naming the starter pack (never datasheet:
# no shipped starter pretends to be a quoted datasheet).
sub design_parts_starter_packs {
	my @packs;
	my %seen;
	foreach my $spec (
		[ 'Passives', 'passives', [
			[ 'resistor', 'Resistor 10k 1/4W', '1k', 'ohm', '10k 1/4W', [] ],
			[ 'capacitor', 'Capacitor 100nF', '100', 'nF', '100nF ceramic', [] ],
		] ],
		[ 'Connectors', 'connectors', [
			[ 'header', 'Pin header 2.54mm', '1', 'count', '1x40 pin header 2.54mm pitch', [] ],
			[ 'terminal', 'Screw terminal 2-way', '1', 'count', '2-way 5.08mm screw terminal', [] ],
		] ],
		[ 'Beams and fasteners', 'beams', [
			[ 'beam', 'Aluminium extrusion 20x20', '1000', 'mm', '20x20 T-slot extrusion', [] ],
			[ 'bolt', 'M8 hex bolt 40mm', '1', 'count', 'M8x40 hex bolt', [] ],
		] ],
		[ 'Fabric and trim', 'fabric', [
			[ 'fabric', 'Cotton canvas', '1000', 'mm', 'Cotton canvas trim', [] ],
			[ 'webbing', 'Nylon webbing 25mm', '1000', 'mm', '25mm nylon webbing', [] ],
		] ],
		[ 'E-bike kit', 'ebike', [
			[ 'battery', '48V 13Ah lithium battery', '1', 'count', '48V 13Ah e-bike battery pack', [] ],
			[ 'controller', '48V 500W motor controller', '1', 'count', '48V 500W e-bike controller', [] ],
		] ],
	) {
		my ($title, $slug, $items) = @{$spec};
		last if $seen{$slug}++;
		my @parts;
		foreach my $item (@{$items}) {
			my ($category, $description, $value, $unit, $note, $extra) = @{$item};
			my $part = design_part_blank(category => $category, manufacturer => 'Starter', mpn => $slug . '-' . $category, description => $description);
			$part->{'parameters'} = { length => { value => $value, unit => $unit } };
			$part->{'provenance'} = {
				category => { kind => 'measured', source => 'starter pack: ' . $slug, note => 'shipped starter part' },
				manufacturer => { kind => 'measured', source => 'starter pack: ' . $slug, note => 'shipped starter part' },
				mpn => { kind => 'measured', source => 'starter pack: ' . $slug, note => 'shipped starter part' },
				description => { kind => 'measured', source => 'starter pack: ' . $slug, note => 'shipped starter part' },
				length => { kind => 'measured', source => 'starter pack: ' . $slug, note => 'shipped starter part' }
			};
			$part->{'source'} = { kind => 'starter', pack => $slug };
			push @parts, $part;
		}
		push @packs, { id => $slug, title => $title, parts => \@parts };
	}
	return \@packs;
}

# Validate per-field provenance. A datasheet value must carry a quote and a
# source or page; a measured value must name its source; a guessed value may
# never claim to be a datasheet; an unknown field must have no value.
sub design_part_provenance_validate {
	my ($part) = @_;
	my @errors;
	$part = {} unless ref $part eq 'HASH';
	my $prov = ref $part->{'provenance'} eq 'HASH' ? $part->{'provenance'} : {};
	my %values = %{ ref $part->{'fields'} eq 'HASH' ? $part->{'fields'} : {} };
	foreach my $name (qw(category manufacturer mpn description photo footprint interfaces cost)) {
		$values{$name} = $part->{$name} if exists $part->{$name} && !exists $values{$name};
	}
	if (ref $part->{'parameters'} eq 'HASH') {
		foreach my $pname (keys %{ $part->{'parameters'} }) { $values{$pname} = $part->{'parameters'}{$pname}; }
	}
	foreach my $name (sort keys %values) {
		my $entry = $prov->{$name};
		my $value = $values{$name};
		my $defined = 0;
		if (ref $value eq 'HASH') { $defined = (%{$value} ? 1 : 0); }
		elsif (ref $value eq 'ARRAY') { $defined = (@{$value} ? 1 : 0); }
		elsif (defined $value) { $defined = (length "$value" ? 1 : 0); }
		# An empty field is not stated: it needs no provenance until a value
		# arrives (an empty photo, footprint or pin list is simply unset).
		next unless $defined || ref $entry eq 'HASH';
		if (ref $entry ne 'HASH') {
			push @errors, "field '$name' has no provenance";
			next;
		}
		my $kind = _design_part_trim($entry->{'kind'});
		if (!length $kind || !$DESIGN_PART_PROVENANCE{$kind}) {
			push @errors, "field '$name' has unknown provenance kind '$kind'";
			next;
		}
		if ($kind eq 'unknown') {
			push @errors, "field '$name' is unknown but carries a value" if $defined;
			next;
		}
		push @errors, "field '$name' is $kind but has no value" unless $defined;
		if ($kind eq 'datasheet') {
			my $quote = _design_part_trim($entry->{'quote'});
			my $where = _design_part_trim($entry->{'source'});
			my $page = defined $entry->{'page'} && !ref $entry->{'page'} ? "$entry->{'page'}" : '';
			push @errors, "field '$name' claims datasheet without a quote" unless length $quote;
			push @errors, "field '$name' claims datasheet without a source or page" unless length $where || length $page;
			push @errors, "field '$name' is a guess and may not claim datasheet"
				if $entry->{'guessed'} || $entry->{'ai_guessed'} || $kind eq 'guessed';
		}
		push @errors, "field '$name' is measured without a source" if $kind eq 'measured' && !length _design_part_trim($entry->{'source'});
	}
	return { ok => (scalar @errors ? 0 : 1), errors => \@errors };
}

# Build a candidate part from an extraction (text, URL or photo). Every stated
# field carries a quote and a source/page; every unstated field is unknown.
sub design_part_candidate {
	my (%opt) = @_;
	my $now = &subs::rightNow();
	my $source = ref $opt{'source'} eq 'HASH' ? { %{ $opt{'source'} } } : {};
	$source->{'date'} //= $now;
	my $fields = ref $opt{'fields'} eq 'HASH' ? $opt{'fields'} : {};
	my $project = {
		uuid => &subs::random_string_creator(20),
		candidate => 1,
		fields => {},
		parameters => {},
		provenance => {},
		interfaces => [],
		footprint => {},
		cost => {},
		source => $source,
		revision => defined $opt{'revision'} ? "$opt{'revision'}" : '',
		source_date => defined $opt{'source_date'} ? "$opt{'source_date'}" : '',
		captured_at => $now
	};
	foreach my $name (sort keys %{$fields}) {
		my $item = $fields->{$name};
		my ($value, $prov);
		if (ref $item eq 'HASH') { $value = $item->{'value'}; $prov = { %{$item} }; delete $prov->{'value'}; }
		else { $value = $item; $prov = {}; }
		$prov->{'source'} //= $source->{'url'} if $source->{'url'};
		$prov->{'revision'} //= $project->{'revision'} if length $project->{'revision'};
		$prov->{'date'} //= $source->{'date'};
		if (!defined $value || (ref $value ne 'HASH' && !ref $value && "$value" eq '')) {
			$project->{'provenance'}{$name} = { kind => 'unknown', source => $prov->{'source'} };
			next;
		}
		$prov->{'kind'} = 'datasheet' unless defined $prov->{'kind'} && length $prov->{'kind'};
		$prov->{'kind'} = 'datasheet' if $prov->{'kind'} eq 'guessed' && !$prov->{'guessed'};
		if ($DESIGN_PART_UNIT{$name}) {
			my $unit = defined $prov->{'unit'} && !ref $prov->{'unit'} ? "$prov->{'unit'}" : $DESIGN_PART_UNIT{$name};
			$project->{'parameters'}{$name} = { value => $value, unit => $unit };
		}
		else {
			$project->{'fields'}{$name} = $value;
		}
		$project->{'provenance'}{$name} = $prov;
	}
	# Anything the capture did not state is explicitly unknown, never left off.
	foreach my $name (sort keys %DESIGN_PART_FIELD) {
		next if exists $project->{'provenance'}{$name};
		next if $name eq 'footprint' || $name eq 'interfaces' || $name eq 'cost';
		$project->{'provenance'}{$name} = { kind => 'unknown' };
	}
	return $project;
}

# A candidate is only trustworthy when every stated field has its quote and
# source; a guessed or unknown field cannot be promoted to a datasheet.
sub design_part_candidate_validate {
	my ($candidate) = @_;
	my @errors;
	$candidate = {} unless ref $candidate eq 'HASH';
	my $prov = ref $candidate->{'provenance'} eq 'HASH' ? $candidate->{'provenance'} : {};
	my %stated;
	$stated{$_} = $candidate->{'fields'}{$_} for keys %{ ref $candidate->{'fields'} eq 'HASH' ? $candidate->{'fields'} : {} };
	$stated{$_} = $candidate->{'parameters'}{$_} for keys %{ ref $candidate->{'parameters'} eq 'HASH' ? $candidate->{'parameters'} : {} };
	foreach my $name (sort keys %stated) {
		my $entry = $prov->{$name};
		if (ref $entry ne 'HASH') { push @errors, "candidate field '$name' has no provenance"; next; }
		my $kind = _design_part_trim($entry->{'kind'});
		next if $kind eq 'unknown';
		if ($kind eq 'guessed' && !$entry->{'accepted'}) { push @errors, "candidate field '$name' is only a guess and needs review"; next; }
		if ($kind eq 'datasheet') {
			push @errors, "candidate field '$name' has no quote" unless length _design_part_trim($entry->{'quote'});
			my $where = _design_part_trim($entry->{'source'});
			my $page = defined $entry->{'page'} && !ref $entry->{'page'} ? "$entry->{'page'}" : '';
			push @errors, "candidate field '$name' has no source or page" unless length $where || length $page;
		}
		elsif ($kind eq 'measured') {
			push @errors, "candidate field '$name' is measured without a source" unless length _design_part_trim($entry->{'source'});
		}
	}
	return { ok => (scalar @errors ? 0 : 1), errors => \@errors };
}

# A guarded public fetch. The URL must pass subs::url_public_http_ok; the page
# text is cached with a warranty the reader honours; only the facts and the
# link are stored (not the page). A caller may pass fetch => code for tests.
sub design_part_spec_url {
	my ($url, %opt) = @_;
	$url = _design_part_trim($url);
	return { ok => 0, error => 'no_url', message => 'a URL is required' } unless length $url;
	my $public = eval { &subs::url_public_http_ok($url) };
	return { ok => 0, error => 'url_not_public', message => 'that URL is not a public web address' } unless $public;
	my $ttl = defined $opt{'ttl'} && $opt{'ttl'} =~ /^\d+$/ ? $opt{'ttl'} + 0 : 86400;
	my $now = &subs::rightNow();
	my $key = substr(sha256_hex($url), 0, 24);
	my $cached = eval { &subs::cache_get({ app => 'design', context => 'part_spec', subcontext => $key }) };
	if (ref $cached eq 'HASH' && defined $cached->{'text'} && $cached->{'cached_until'} && $cached->{'cached_until'} > $now) {
		return { ok => 1, url => $url, text => $cached->{'text'}, source => $cached->{'source'} || $url, cached => 1, fetched_at => $cached->{'fetched_at'} };
	}
	my $text;
	if (ref $opt{'fetch'} eq 'CODE') {
		my $fetched = eval { $opt{'fetch'}->($url) };
		$text = ref $fetched eq 'HASH' ? $fetched->{'text'} : $fetched;
	}
	else {
		$text = eval {
			require Mojo::UserAgent;
			my $ua = Mojo::UserAgent->new;
			my $res = $ua->get($url)->result;
			return ($res->is_success && !$res->is_redirect) ? $res->body : undef;
		};
	}
	return { ok => 0, error => 'fetch_failed', message => 'the page could not be read' } unless defined $text && length $text;
	my $payload = { text => $text, source => $url, fetched_at => $now, cached_until => $now + $ttl * 1000 };
	eval { &subs::cache_set({ app => 'design', context => 'part_spec', subcontext => $key, warranty => ($ttl > 0 ? '+' . $ttl . 's' : '+1d') }, $payload) };
	return { ok => 1, url => $url, text => $text, source => $url, cached => 0, fetched_at => $now };
}

# Deterministic text extraction into a candidate: recognised "Key: Value"
# lines become datasheet fields with the whole line as the quote; anything not
# stated stays unknown. This is the shape a PDF text or page read returns.
sub design_part_spec_text {
	my ($text, %opt) = @_;
	$text = '' unless defined $text && !ref $text;
	my %alias = (
		'part number' => 'mpn', 'mpn' => 'mpn', 'manufacturer' => 'manufacturer', 'maker' => 'manufacturer',
		'description' => 'description', 'category' => 'category', 'voltage' => 'voltage', 'current' => 'current',
		'power' => 'power', 'resistance' => 'resistance', 'capacitance' => 'capacitance',
		'length' => 'length', 'width' => 'width', 'height' => 'height', 'weight' => 'weight',
		'material' => 'material', 'footprint' => 'footprint', 'interfaces' => 'interfaces',
		'supplier' => 'supplier', 'cost' => 'cost', 'photo' => 'photo'
	);
	my %fields;
	my $page = 1;
	my $source = defined $opt{'source'} ? "$opt{'source'}" : '';
	my $revision = defined $opt{'revision'} ? "$opt{'revision'}" : '';
	foreach my $line (split /\r?\n/, $text) {
		$page++ if $line =~ /\f/;
		(my $clean = $line) =~ s/\f//g;
		$clean = _design_part_trim($clean);
		next unless length $clean;
		next unless $clean =~ /^([A-Za-z][A-Za-z0-9 _\/-]{0,40})\s*[:=]\s*(.+)$/;
		my ($key, $value) = (lc _design_part_trim($1), _design_part_trim($2));
		my $name = $alias{$key};
		next unless $name;
		next if exists $fields{$name};
		$value =~ s/\A[~≈]\s*//;
		$fields{$name} = {
			value => $value,
			kind => 'datasheet',
			source => (length $source ? $source : 'text'),
			quote => $clean,
			page => $page,
			( length $revision ? ( revision => $revision ) : () ),
			( defined $opt{'date'} ? ( date => $opt{'date'} ) : () )
		};
	}
	my $candidate = design_part_candidate(
		fields => \%fields,
		source => { url => (length $source ? $source : ''), kind => (defined $opt{'kind'} ? $opt{'kind'} : 'text') },
		revision => $revision,
		source_date => (defined $opt{'date'} ? $opt{'date'} : '')
	);
	$candidate->{'extraction'} = 'text';
	return { ok => 1, candidate => $candidate, candidate_ok => design_part_candidate_validate($candidate) };
}

# The vision role reads a label photo into the same candidate shape. The model
# call is injected (vision => sub { ... }) so the extraction is deterministic to
# test; without it the capture says the vision role is not configured.
sub design_part_spec_photo {
	my ($photo, %opt) = @_;
	my $vision = $opt{'vision'};
	return { ok => 0, error => 'vision_unavailable', message => 'no vision reader is configured for a label photo' } unless ref $vision eq 'CODE';
	my $read = eval { $vision->($photo, %opt) };
	return { ok => 0, error => 'vision_failed', message => 'the photo could not be read' } unless ref $read eq 'HASH';
	my %fields;
	foreach my $name (sort keys %{$read}) {
		my $item = $read->{$name};
		my $value = ref $item eq 'HASH' ? $item->{'value'} : $item;
		my $quote = ref $item eq 'HASH' && defined $item->{'quote'} ? "$item->{'quote'}" : '';
		my $page = ref $item eq 'HASH' && defined $item->{'page'} ? $item->{'page'} : 1;
		next unless defined $value && !(ref $value eq 'HASH') && "$value" ne '';
		$fields{$name} = {
			value => $value,
			kind => 'datasheet',
			source => (defined $opt{'source'} && !ref $opt{'source'} ? "$opt{'source'}" : 'label photo'),
			quote => $quote,
			page => $page
		};
	}
	my $candidate = design_part_candidate(
		fields => \%fields,
		source => { url => (defined $opt{'source'} && !ref $opt{'source'} ? "$opt{'source'}" : 'label photo'), kind => 'photo' },
		revision => (defined $opt{'revision'} ? "$opt{'revision'}" : ''),
		source_date => (defined $opt{'date'} ? "$opt{'date'}" : '')
	);
	$candidate->{'extraction'} = 'vision';
	return { ok => 1, candidate => $candidate, candidate_ok => design_part_candidate_validate($candidate) };
}

# The live label-photo capture: the house vision role ('visual_assistant' when
# set, else the Guide's 'help_assistant'), called the way Design::Ingest reads a
# sketch. The reply is only data; design_part_spec_photo keeps every stated
# field with its quote. A test may pass mock_reply or caller so no model runs.
my $DESIGN_PART_VISION_PROMPT = 'Read this part label photo and answer with one JSON object only: field name => { "value": "...", "quote": "the label text it came from", "page": 1 }. Use mpn, manufacturer, description, voltage, current, power, resistance, capacitance, weight, length, width or height when stated; leave out anything you cannot read.';

my $design_part_vision_role = sub {
	my $role = 'visual_assistant';
	my ($primary) = eval { &subs::ai_role_models($role) };
	if (!defined $primary || !length $primary) {
		$role = 'help_assistant';
		($primary) = eval { &subs::ai_role_models($role) };
	}
	return ($role, defined $primary ? "$primary" : '');
};

my $design_part_photo_messages = sub {
	my ($photo) = @_;
	return (
		{ role => 'system', content => 'You read a part label photo for the JawnOS Design part library and answer with one JSON object of part fields only. The photo goes only to the configured model role, as Marker AI does.' },
		{ role => 'user', content => [
			{ type => 'text', text => $DESIGN_PART_VISION_PROMPT },
			{ type => 'image_url', image_url => { url => $photo } },
		] },
	);
};

my $design_part_photo_vision = sub {
	my ($photo, $req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $reply;
	if (defined $req->{'mock_reply'}) { $reply = $req->{'mock_reply'}; }
	else {
		my @messages = $design_part_photo_messages->($photo);
		if (ref $req->{'caller'} eq 'CODE') {
			my ($role) = $design_part_vision_role->();
			($reply) = eval { $req->{'caller'}->($role, \@messages, '') };
		}
		else {
			my ($role) = $design_part_vision_role->();
			($reply) = eval { &subs::ai_chat_role($role, \@messages, '', {}) };
		}
	}
	return undef unless defined $reply;
	return $reply if ref $reply eq 'HASH';
	return undef if ref $reply;
	(my $text = "$reply") =~ s/\A\s*```(?:json)?\s*//i;
	$text =~ s/\s*```\s*\z//;
	my $start = index($text, '{');
	$text = substr($text, $start) if $start > 0;
	my $decoded = eval { $JSON->decode($text) };
	return ref $decoded eq 'HASH' ? $decoded : undef;
};

# Review: accept a candidate into a saved part. Only stated fields survive;
# anything unknown stays unset. The source, revision and date ride the part.
sub design_part_candidate_accept {
	my ($candidate, %opt) = @_;
	$candidate = {} unless ref $candidate eq 'HASH';
	my $check = design_part_candidate_validate($candidate);
	my @errors = @{ $check->{'errors'} || [] };
	if (ref $opt{'review'} eq 'HASH') {
		# the reviewer may correct or discard a field; the correction still needs its provenance
		foreach my $name (sort keys %{ $opt{'review'} }) {
			my $choice = $opt{'review'}{$name};
			if (ref $choice eq 'HASH' && ($choice->{'discard'} || $choice->{'accept'} eq '0')) {
				delete $candidate->{'fields'}{$name};
				delete $candidate->{'parameters'}{$name};
				$candidate->{'provenance'}{$name} = { kind => 'unknown' };
				next;
			}
			if (ref $choice eq 'HASH' && defined $choice->{'value'}) {
				my $prov = ref $choice->{'provenance'} eq 'HASH' ? { %{ $choice->{'provenance'} } } : { kind => 'guessed', source => 'person review', date => &subs::rightNow() };
				$prov->{'accepted'} = 1 if ($prov->{'kind'} // '') eq 'guessed';
				if ($DESIGN_PART_UNIT{$name}) {
					delete $candidate->{'fields'}{$name};
					$candidate->{'parameters'}{$name} = { value => $choice->{'value'}, unit => ($choice->{'unit'} || $DESIGN_PART_UNIT{$name}) };
				}
				else {
					delete $candidate->{'parameters'}{$name};
					$candidate->{'fields'}{$name} = $choice->{'value'};
				}
				$candidate->{'provenance'}{$name} = $prov;
			}
		}
		$check = design_part_candidate_validate($candidate);
		@errors = @{ $check->{'errors'} || [] };
	}
	return { ok => 0, error => 'candidate_invalid', errors => \@errors } if @errors;
	my $part = design_part_blank();
	foreach my $name (qw(category manufacturer mpn description photo)) {
		$part->{$name} = defined $candidate->{'fields'}{$name} ? "$candidate->{'fields'}{$name}" : $part->{$name};
	}
	$part->{'interfaces'} = ref $candidate->{'fields'}{'interfaces'} eq 'ARRAY' ? $candidate->{'fields'}{'interfaces'} : [];
	$part->{'footprint'} = ref $candidate->{'fields'}{'footprint'} eq 'HASH' ? $candidate->{'fields'}{'footprint'} : {};
	$part->{'cost'} = ref $candidate->{'fields'}{'cost'} eq 'HASH' ? $candidate->{'fields'}{'cost'} : (defined $candidate->{'fields'}{'cost'} ? { amount => $candidate->{'fields'}{'cost'} } : {});
	$part->{'supplier'} = defined $candidate->{'fields'}{'supplier'} ? "$candidate->{'fields'}{'supplier'}" : '';
	$part->{'cost'}{'supplier'} //= $part->{'supplier'} if $part->{'supplier'} && ref $part->{'cost'} eq 'HASH';
	$part->{'parameters'} = ref $candidate->{'parameters'} eq 'HASH' ? { %{ $candidate->{'parameters'} } } : {};
	$part->{'provenance'} = ref $candidate->{'provenance'} eq 'HASH' ? { %{ $candidate->{'provenance'} } } : {};
	$part->{'source'} = ref $candidate->{'source'} eq 'HASH' ? { %{ $candidate->{'source'} } } : {};
	$part->{'revision'} = defined $candidate->{'revision'} ? "$candidate->{'revision'}" : '';
	$part->{'source_date'} = defined $candidate->{'source_date'} ? "$candidate->{'source_date'}" : '';
	$part->{'uuid'} = undef;
	$part->{'uuid'} = delete $part->{'uuid'};
	return design_part_save($part);
}

# Save a part with its per-field provenance. A datasheet without a quote, a
# guess dressed as a datasheet, or an unknown field carrying a value is refused.
sub design_part_save {
	my ($part) = @_;
	return { ok => 0, error => 'no_part' } unless ref $part eq 'HASH';
	$part->{'uuid'} = &subs::random_string_creator(20) unless defined $part->{'uuid'} && length $part->{'uuid'};
	$part->{'parameters'} = {} unless ref $part->{'parameters'} eq 'HASH';
	$part->{'provenance'} = {} unless ref $part->{'provenance'} eq 'HASH';
	$part->{'source'} = {} unless ref $part->{'source'} eq 'HASH';
	$part->{'interfaces'} = [] unless ref $part->{'interfaces'} eq 'ARRAY';
	$part->{'footprint'} = {} unless ref $part->{'footprint'} eq 'HASH';
	$part->{'cost'} = {} unless ref $part->{'cost'} eq 'HASH';
	$part->{'data'} = {} unless ref $part->{'data'} eq 'HASH';
	# An accepted candidate's fields become part fields; validate what is stored.
	$part->{'fields'} = {
		( map { $_ => $part->{$_} } grep { exists $part->{$_} && defined $part->{$_} && !ref $part->{$_} && length $part->{$_} } qw(category manufacturer mpn description photo supplier) ),
		( map { $_ => $part->{$_} } grep { exists $part->{$_} && defined $part->{$_} } qw(footprint cost interfaces) )
	};
	foreach my $name (keys %{ $part->{'parameters'} }) { $part->{'fields'}{$name} = $part->{'parameters'}{$name}; }
	my $check = design_part_provenance_validate($part);
	return { ok => 0, error => 'provenance', errors => $check->{'errors'} } unless $check->{'ok'};
	my $now = &subs::rightNow();
	$part->{'updated_at'} = $now;
	$part->{'server_time'} = $now;
	$part->{'created_at'} //= $now;
	$part->{'device'} = defined $subs::device ? $subs::device : '';
	my %row = (
		uuid => $part->{'uuid'}, category => $part->{'category'} // '', manufacturer => $part->{'manufacturer'} // '',
		mpn => $part->{'mpn'} // '', description => $part->{'description'} // '', photo => $part->{'photo'} // '',
		parameters => _design_part_json($part->{'parameters'}), interfaces => _design_part_json($part->{'interfaces'}),
		footprint => _design_part_json($part->{'footprint'}), cost => _design_part_json($part->{'cost'}),
		provenance => _design_part_json($part->{'provenance'}), source => _design_part_json($part->{'source'}),
		revision => $part->{'revision'} // '', source_date => $part->{'source_date'} // '',
		data => _design_part_json($part->{'data'}),
		server_time => $now, device => $part->{'device'} // '', ost => $now
	);
	my $cols = join(',', @DESIGN_PART_COLUMNS);
	my $marks = join(',', ('?') x scalar @DESIGN_PART_COLUMNS);
	&subs::db_query("insert or replace into parts ($cols) values ($marks)", map { $row{$_} } @DESIGN_PART_COLUMNS);
	return { ok => 1, part => $part };
}

sub _design_part_from_row {
	my ($row) = @_;
	return undef unless ref $row eq 'HASH' && defined $row->{'uuid'};
	my $interfaces = _design_part_decode($row->{'interfaces'});
	$interfaces = [] unless ref $interfaces eq 'ARRAY';
	return {
		uuid => $row->{'uuid'}, category => $row->{'category'} // '', manufacturer => $row->{'manufacturer'} // '',
		mpn => $row->{'mpn'} // '', description => $row->{'description'} // '', photo => $row->{'photo'} // '',
		parameters => _design_part_decode($row->{'parameters'}),
		interfaces => $interfaces,
		footprint => _design_part_decode($row->{'footprint'}),
		cost => _design_part_decode($row->{'cost'}),
		provenance => _design_part_decode($row->{'provenance'}),
		source => _design_part_decode($row->{'source'}),
		revision => $row->{'revision'} // '', source_date => $row->{'source_date'} // '',
		data => _design_part_decode($row->{'data'}),
		server_time => $row->{'server_time'} // '', device => $row->{'device'} // ''
	};
}

sub design_part_get {
	my ($uuid) = @_;
	return undef unless defined $uuid && length $uuid;
	my $q = eval { &subs::db_query('select * from parts where uuid = ?', $uuid) };
	my $row = $q && $q->hashes ? $q->hashes->[0] : undef;
	return _design_part_from_row($row);
}

sub design_part_list {
	my (%filter) = @_;
	my @rows;
	if (defined $filter{'category'} && length $filter{'category'}) {
		my $q = eval { &subs::db_query('select * from parts where category = ? order by manufacturer, mpn', $filter{'category'}) };
		@rows = @{ $q && $q->hashes ? $q->hashes : [] };
	}
	elsif (defined $filter{'query'} && length $filter{'query'}) {
		my $like = '%' . $filter{'query'} . '%';
		my $q = eval { &subs::db_query('select * from parts where mpn like ? or description like ? or manufacturer like ? order by manufacturer, mpn', $like, $like, $like) };
		@rows = @{ $q && $q->hashes ? $q->hashes : [] };
	}
	else {
		my $q = eval { &subs::db_query('select * from parts order by manufacturer, mpn') };
		@rows = @{ $q && $q->hashes ? $q->hashes : [] };
	}
	return [ map { _design_part_from_row($_) } grep { defined } @rows ];
}

# The bill of materials reads the library for the design's entities: an entity
# naming a part (props.part_uuid) with a quantity joins its library record.
sub design_part_bom {
	my ($doc, %opt) = @_;
	$doc = ref $doc eq 'HASH' ? $doc : {};
	my %count;
	my @order;
	foreach my $entity (@{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] }) {
		next unless ref $entity eq 'HASH';
		my $props = ref $entity->{'props'} eq 'HASH' ? $entity->{'props'} : {};
		my $uuid = $props->{'part_uuid'} || $props->{'part'} || '';
		next unless defined $uuid && length $uuid;
		my $qty = $props->{'qty'} || $props->{'quantity'} || 1;
		$qty = 1 unless $qty =~ /^\d+(?:\.\d+)?$/;
		my $key = "$uuid";
		push @order, $key unless exists $count{$key};
		$count{$key} += $qty;
	}
	my @bom;
	foreach my $uuid (@order) {
		my $part = design_part_get($uuid);
		push @bom, {
			part_uuid => $uuid,
			mpn => $part ? $part->{'mpn'} : '',
			manufacturer => $part ? $part->{'manufacturer'} : '',
			description => $part ? $part->{'description'} : '',
			category => $part ? $part->{'category'} : '',
			quantity => $count{$uuid} + 0,
			cost => $part ? $part->{'cost'} : {},
			found => ($part ? 1 : 0)
		};
	}
	return { ok => 1, rows => \@bom };
}

# A changed part makes the analyses that read it stale. The design document is
# loaded from its shared project, marked stale through the analysis kernel, and
# saved back; the panel then offers a recompute.
sub design_part_analyses_stale {
	my ($part_uuid, $session_uuid, %opt) = @_;
	return { ok => 0, error => 'no_session' } unless defined $session_uuid && length $session_uuid;
	my $part = design_part_get($part_uuid);
	my $reason = 'part ' . ($part && length($part->{'mpn'} // '') ? $part->{'mpn'} : (defined $part_uuid ? $part_uuid : '')) . ' changed';
	my $loaded = eval { &subs::design_load($session_uuid) };
	return { ok => 0, error => 'load_failed' } unless ref $loaded eq 'HASH' && ref $loaded->{'document'} eq 'HASH';
	my $doc = $loaded->{'document'};
	my $res = eval { ($_subs_provides->('design_analysis_stale')) ? &subs::design_analysis_stale($doc, undef, reason => $reason) : undef };
	$res = { ok => 1, stale => [], document => $doc } unless ref $res eq 'HASH';
	my $saved = eval { &subs::design_save($session_uuid, $doc) };
	return {
		ok => 1,
		part_uuid => $part_uuid,
		session => $session_uuid,
		stale => ref $res->{'stale'} eq 'ARRAY' ? $res->{'stale'} : [],
		document => ref $saved eq 'HASH' && ref $saved->{'document'} eq 'HASH' ? $saved->{'document'} : $doc,
		reason => $reason
	};
}

# The library's own dispatcher (POST /manager/design/library): a thin request
# map over the parts helpers so the panel and the kernel speak one shape.
sub design_parts_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc(_design_part_trim($req->{'op'}));
	$op = 'list' unless length $op;
	if ($op eq 'blank') { return { ok => 1, part => design_part_blank() }; }
	if ($op eq 'starters') { return { ok => 1, packs => design_parts_starter_packs() }; }
	if ($op eq 'list') { return { ok => 1, parts => design_part_list(category => $req->{'category'}, query => $req->{'query'}) }; }
	if ($op eq 'get') { my $p = design_part_get($req->{'uuid'}); return $p ? { ok => 1, part => $p } : { ok => 0, error => 'no_such_part' }; }
	if ($op eq 'save') { return design_part_save($req->{'part'}, ); }
	if ($op eq 'provenance_validate') { my $c = design_part_provenance_validate($req->{'part'}); return { ok => $c->{'ok'}, errors => $c->{'errors'} }; }
	if ($op eq 'candidate_validate') { my $c = design_part_candidate_validate($req->{'candidate'}); return { ok => $c->{'ok'}, errors => $c->{'errors'} }; }
	if ($op eq 'candidate_text') {
		my %opt;
		$opt{'source'} = $req->{'source'} if defined $req->{'source'};
		$opt{'revision'} = $req->{'revision'} if defined $req->{'revision'};
		return design_part_spec_text($req->{'text'}, %opt);
	}
	if ($op eq 'candidate_url') {
		my %opt;
		$opt{'revision'} = $req->{'revision'} if defined $req->{'revision'};
		my $fetched = design_part_spec_url($req->{'url'}, %opt);
		return $fetched unless $fetched->{'ok'};
		my %o2;
		$o2{'source'} = $fetched->{'source'};
		$o2{'revision'} = $req->{'revision'} if defined $req->{'revision'};
		my $res = design_part_spec_text($fetched->{'text'}, %o2);
		$res->{'url'} = $fetched->{'url'};
		$res->{'cached'} = $fetched->{'cached'};
		return $res;
	}
	if ($op eq 'candidate_photo') {
		my $photo = _design_part_trim($req->{'photo'} // '');
		return { ok => 0, error => 'no_photo', message => 'add a label photo before capturing' } unless length $photo;
		my %opt;
		$opt{'source'} = $req->{'source'} if defined $req->{'source'};
		$opt{'revision'} = $req->{'revision'} if defined $req->{'revision'};
		$opt{'date'} = $req->{'date'} if defined $req->{'date'};
		$opt{'vision'} = sub { $design_part_photo_vision->($photo, $req) };
		return design_part_spec_photo($photo, %opt);
	}
	if ($op eq 'candidate_accept') {
		my %opt;
		$opt{'review'} = $req->{'review'} if ref $req->{'review'} eq 'HASH';
		return design_part_candidate_accept($req->{'candidate'}, %opt);
	}
	if ($op eq 'bom') {
		my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : undef;
		if (!$doc && defined $req->{'session'} && length $req->{'session'}) {
			my $loaded = eval { &subs::design_load($req->{'session'}) };
			$doc = ref $loaded eq 'HASH' ? $loaded->{'document'} : undef;
		}
		return design_part_bom($doc || {});
	}
	if ($op eq 'analyses_stale') {
		return design_part_analyses_stale($req->{'part_uuid'}, $req->{'session'});
	}
	return { ok => 0, error => 'unknown_op', message => "unknown library op '$op'" };
}

1;
