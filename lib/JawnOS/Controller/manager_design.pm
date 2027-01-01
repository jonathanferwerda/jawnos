package Manager;

# Design app controller (slice 1a): the page shell, the Design document read,
# the save into the shared project record and the kernel <-> pack contract.
# Routes live in lib/JawnOS/Routes/manager_design.pm; the domain subs
# (subs::design_document_v1, design_load, design_save, design_pack_contract)
# live in lib/JawnOS/Domain/Design.pm (slice 1b).
use strict;
use warnings;

my $DESIGN_SESSION_RE = qr/\A[A-Za-z0-9_.-]{1,80}\z/;

# The v1 fallback document, used only when the domain layer is not loaded yet
# so the page still renders one sketch layer and a cm display unit.
sub _design_fallback_doc {
	my ($name) = @_;
	$name = 'Design' unless defined $name && length $name;
	return {
		version => 1,
		name => $name,
		units => { display => 'cm' },
		layers => [
			{ kind => 'raster', ref => 'layer:0' },
			{ kind => 'sketch', geometry => [], constraints => [] },
		],
		features => [],
		entities => [],
		params => {},
		pack => '',
		variants => [],
		exports => [],
	};
}

sub _design_fresh_doc {
	my ($name) = @_;
	my $doc = eval { &subs::design_document_v1() };
	return $doc if ref $doc eq 'HASH';
	return &_design_fallback_doc($name);
}

# GET /manager/design
# The Design page inside Manager::window_maker, the way Marker's page is made
# (action_44680). ?session=<uuid> opens the shared project record that Marker's
# "Design this drawing" handed over: its raster layer is the drawing underlay
# and its `design` section is the document.
sub action_44890 {
	my $c = shift;
	my $session = $c->param('session') || $c->param('session_uuid') || '';
	$session = '' unless defined $session && $session =~ $DESIGN_SESSION_RE;
	my $document = &_design_fresh_doc();
	if (length $session) {
		my $loaded = eval { &subs::design_load($session) };
		if (ref $loaded eq 'HASH' && ref $loaded->{'document'} eq 'HASH') {
			$document = $loaded->{'document'};
		}
	}
	my $settings = &subs::settings_grabber({ app => 'design' });

	my $contents = $c->render_to_string(
		template => 'design',
		window_maker => 'yes',
		session => $session,
		document => $document,
		units => [ 'mm', 'cm', 'in' ],
		settings => $settings
	);

	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'design', contents => $contents }, $c->param('timestamp'));
	$c->render(text => $website);
}

# GET /manager/design/document
# The shared project record's Design document: subs::design_load($uuid)
# answers { session, document }. The session's raster layers ride along so the
# page can show the drawing (session.layers[0] is the Marker PNG data URL) as
# its underlay.
sub action_44891 {
	my $c = shift;
	my $session = $c->param('session') || $c->param('session_uuid') || '';
	unless (defined $session && $session =~ $DESIGN_SESSION_RE) {
		return $c->render(json => { ok => 0, error => 'no session' }, status => 400);
	}
	my $loaded = eval { &subs::design_load($session) } || {};
	my $project = $loaded->{'session'};
	my $layers = ref $project eq 'HASH' && ref $project->{'layers'} eq 'ARRAY' ? $project->{'layers'} : [];
	$c->render(json => {
		ok => 1,
		session => $session,
		document => ref $loaded->{'document'} eq 'HASH' ? $loaded->{'document'} : &_design_fresh_doc(),
		layers => $layers,
		name => ( ref $project eq 'HASH' && defined $project->{'name'} ) ? $project->{'name'} : undef,
	});
}

# POST /manager/design/save
# Save the Design document into the shared project record:
# subs::design_save($uuid, $doc) answers { session, document }. The Marker
# session keeps its raster layers beside the document.
sub action_44892 {
	my $c = shift;
	my $raw = $c->param('document');
	$raw = $c->param('design') if !defined $raw || ref $raw;
	my $doc = eval { return decode_json $raw } if defined $raw && !ref $raw;
	$doc = $raw if ref $raw eq 'HASH';
	return $c->render(json => { ok => 0, error => 'no design document' }) unless ref $doc eq 'HASH';

	my $session = $c->param('session_uuid') || $c->param('session') || '';
	$session = '' unless defined $session && $session =~ $DESIGN_SESSION_RE;

	my $saved = eval { &subs::design_save($session, $doc) };
	if ($@ || ref $saved ne 'HASH') {
		return $c->render(json => { ok => 0, error => 'could not save the design' });
	}
	my $project = $saved->{'session'};
	my $uuid = ref $project eq 'HASH' && defined $project->{'uuid'} ? $project->{'uuid'} : $session;
	$c->render(json => {
		ok => 1,
		session => $uuid,
		session_uuid => $uuid,
		document => ref $saved->{'document'} eq 'HASH' ? $saved->{'document'} : $doc,
		layers => ref $project eq 'HASH' && ref $project->{'layers'} eq 'ARRAY' ? $project->{'layers'} : [],
	});
}

# GET /manager/design/packs
# The kernel <-> pack contract: the keys a pack declares (entity_schema,
# primitives, rules, views, libraries, exporters, js_part) and how its JS part
# registers itself, so a pack never edits the kernel.
sub action_44893 {
	my $c = shift;
	my $contract = eval { &subs::design_pack_contract() };
	$c->render(json => {
		ok => 1,
		contract => ref $contract eq 'HASH' ? $contract : {
			entity_schema => {}, primitives => [], rules => [], views => [],
			libraries => [], exporters => [], js_part => 'public/js/manager/design/packs/<name>.js',
		},
	});
}

# POST /manager/design/kernel
# One dispatcher for the analysis kernel (slice 5): the request is a JSON
# object (param 'request', or individual params) with op => registry | params |
# param_set | run | recompute | stale | derived_write | rules | variant | summary
# and session => <uuid>; subs::design_kernel_handle answers JSON-ready. The
# call is direct (&subs::design_kernel_handle) so the Domain Loader AUTOLOAD
# loads Analysis.pm; a defined-& dynamic guard never triggers AUTOLOAD and
# always answered that it was unavailable on the live page.
sub action_44894 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op session)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $out = eval { &subs::design_kernel_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'kernel_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/sketch
# The 2D sketch and constraint solver dispatcher (slice 2): the request is a
# JSON object (param 'request', or individual params) with op => tools |
# normalise | solve | add | constrain | snap | dimensions | delete | move |
# trim | extend, plus the sketch layer and the op's own fields; the solver and
# the model live in lib/JawnOS/Domain/Design/Sketch.pm.
sub action_44895 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op tool unit x y radius grid dx dy id other other_id)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	$req->{'other'} = $req->{'other_id'} if !defined $req->{'other'} && defined $req->{'other_id'};
	my $sketch = $c->param('sketch');
	if (defined $sketch && !ref $sketch && length $sketch) {
		my $decoded = eval { decode_json $sketch };
		$req->{'sketch'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $sketch eq 'HASH') { $req->{'sketch'} = $sketch; }
	my $constraint = $c->param('constraint');
	if (defined $constraint && !ref $constraint && length $constraint) {
		my $decoded = eval { decode_json $constraint };
		$req->{'constraint'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $constraint eq 'HASH') { $req->{'constraint'} = $constraint; }
	for my $k (qw(from to centre points edge)) {
		next if defined $req->{$k};
		my $v = $c->param($k);
		$req->{$k} = $v if defined $v;
	}
	my $out = eval { &subs::design_sketch_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'sketch_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/house
# The house pack dispatcher (slice 7): the request is a JSON object (param
# 'request', or individual params) with op => schema | normalise | add_wall |
# add_opening | set_wall | delete | rooms | areas | rules | dimensions | snap |
# equal_spacing, the Design document (entities) and the op's own fields. The
# model, room detection and the advisory checks live in
# lib/JawnOS/Domain/Design/Pack/House.pm.
sub action_44896 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op unit wall id kind thickness_mm height_mm width_mm offset_mm sill_mm x y min_storey_height_mm max_storey_height_mm tol grid radius)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	for my $k (qw(from to)) {
		next if defined $req->{$k};
		my $v = $c->param($k);
		next unless defined $v && !ref $v && length $v && $v =~ /\A\s*\{/;
		my $decoded = eval { decode_json $v };
		$req->{$k} = $decoded if ref $decoded eq 'HASH';
	}
	my $out = eval { &subs::design_house_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'house_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/geometry
# The 2.5D geometry dispatcher (slice 4): JSON request (param 'request') with
# op => registry | loops | mesh | view | export (format stl|obj|glb) and
# session or document; lib/JawnOS/Domain/Design/Geometry.pm answers.
sub action_44897 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op session format)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $out = eval { &subs::design_geometry_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'geometry_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/board
# The board pack dispatcher (slice 10): the request is a JSON object (param
# 'request', or individual params) with op => schema | footprints | normalise |
# add_board | add_footprint | set_footprint | add_trace | add_via | delete |
# connectivity | drc | bom | snap, the Design document (entities) and the op's
# own fields. The model, footprint library, connectivity and DRC live in
# lib/JawnOS/Domain/Design/Pack/Board.pm.
sub action_44898 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op id type ref side layer net width_mm drill_mm diameter_mm x y rotation width_mm height_mm min_trace_mm min_space_mm min_drill_mm edge_clearance_mm grid radius)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	$req->{'height_mm'} = $c->param('height_mm') if !defined $req->{'height_mm'} && defined $c->param('height_mm');
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	for my $k (qw(points nets)) {
		next if defined $req->{$k} && ( ref $req->{$k} || $k eq 'nets' );
		my $v = $c->param($k);
		next unless defined $v && !ref $v && length $v;
		my $decoded = eval { decode_json $v };
		$req->{$k} = $decoded if ref $decoded eq 'ARRAY' || ref $decoded eq 'HASH';
	}
	my $out = eval { &subs::design_board_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'board_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/sewing
# The sewing pack dispatcher (slice 13): the request is a JSON object (param
# 'request', or individual params) with op => schema | blocks | measurements |
# normalise | set_measurement | draft | set_piece | delete | add_seam | offset |
# lengths | fabric | rules | snap, the Design document (entities) and the op's
# own fields. The blocks, drafting, seam allowance offset and rules live in
# lib/JawnOS/Domain/Design/Pack/Sewing.pm.
sub action_44899 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op block name id piece piece_a piece_b seam_type fold x y ease_mm seam_allowance_mm fabric_width_mm chest_mm waist_mm hip_mm inseam_mm sleeve_mm neck_mm height_mm cut_count edge_a edge_b grid radius)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	for my $k (qw(outline grainline notches labels)) {
		next if defined $req->{$k} && ref $req->{$k};
		my $v = $c->param($k);
		next unless defined $v && !ref $v && length $v;
		my $decoded = eval { decode_json $v };
		$req->{$k} = $decoded if ref $decoded eq 'ARRAY' || ref $decoded eq 'HASH';
	}
	my $out = eval { &subs::design_sewing_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'sewing_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/network
# The network pack dispatcher (slice 12): the request is a JSON object (param
# 'request', or individual params) with op => schema | devices | normalise |
# add_device | set_device | add_interface | add_link | add_vlan | add_subnet |
# add_address | add_dhcp_range | add_route | add_room | add_rack | add_port |
# delete | rules | ip_plan | cabling | config | packet | topology, the Design
# document (entities) and the op's own fields. The model, advisory rules and
# generators live in lib/JawnOS/Domain/Design/Pack/Network.pm.
sub action_44900 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op id name kind vendor model from to vlan vlan_id cidr gateway dhcp ip subnet host start end destination via metric room rack port mode speed_mbps length_m run_path from_interface to_interface type device interface x y height_u size purpose)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	for my $k (qw(vlans)) {
		next if defined $req->{$k} && ref $req->{$k};
		my $v = $c->param($k);
		next unless defined $v && !ref $v && length $v;
		if ($v =~ /\A\s*\[/) {
			my $decoded = eval { decode_json $v };
			$req->{$k} = $decoded if ref $decoded eq 'ARRAY';
		}
		else {
			my @list = grep { length } split /[,\s]+/, $v;
			$req->{$k} = \@list if @list;
		}
	}
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	my $out = eval { &subs::design_network_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'network_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/graph
# The Graph view dispatcher (slice 12): the request is a JSON object (param
# 'request') with op => data | layout | svg | pdf and the Design document
# (entities), or op => move with id, x and y to store a dragged node
# position on its entity. subs::design_graph_handle lives in
# lib/JawnOS/Domain/Design/Graph.pm.
sub action_44902 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op id x y size name)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	if (($req->{'op'} // '') eq 'move') {
		my $out = eval { &subs::design_graph_move( $req->{'document'}, $req->{'id'}, $req->{'x'}, $req->{'y'} ) };
		my $err = $@;
		$out = { ok => 0, error => 'graph_failed', detail => "$err" } unless ref $out eq 'HASH';
		$c->render(json => $out);
		return;
	}
	my $out = eval { &subs::design_graph_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'graph_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/consultant
# The Design consultant dispatcher (slice 9): JSON request (param 'request') with
# op => tools | context | plan | ask | apply and session or document;
# lib/JawnOS/Domain/Design/Consultant.pm answers. A derived write is refused.
sub action_44903 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op session question)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $out = eval { &subs::design_consultant_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'consultant_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/vehicle
# The vehicle pack dispatcher (slice 15): the request is a JSON object (param
# 'request', or individual params) with op => schema | library | normalise |
# add_tube | set_tube | tube_sweep | add_assembly | set_assembly | add_part |
# set_part | add_fastener | add_drill | delete | mass | tree | interference |
# fasteners | bom | analyses | rules | packet, the Design document (entities)
# and the op's own fields. The sweep, assembly tree, clearance checks and the
# product-neutral analyses live in
# lib/JawnOS/Domain/Design/Pack/Vehicle.pm.
sub action_44904 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op id name profile diameter_mm width_mm height_mm wall_mm hollow material density_kg_m3 mass_kg volume_mm3 kind assembly tube library_ref from_library part fastener size length_mm qty depth_mm through thickness_mm route motor_power efficiency rolling_coefficient drag_area speed_limit_kmh battery_energy voltage current duration wire_length wire_area acceptable_drop_percent thermal_power thermal_resistance ambient clearance_mm gap_mm dxf)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	for my $k (qw(path position envelope electrical holes)) {
		next if defined $req->{$k} && ref $req->{$k};
		my $v = $c->param($k);
		next unless defined $v && !ref $v && length $v;
		my $decoded = eval { decode_json $v };
		$req->{$k} = $decoded if ref $decoded eq 'ARRAY' || ref $decoded eq 'HASH';
	}
	my $out = eval { &subs::design_vehicle_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'vehicle_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/ingest
# The sketch ingestion and calibration dispatcher (slice 3): JSON request (param
# 'request') with op => tools | underlay | calibrate | check | threshold |
# trace | validate | vision | candidates | accept | discard and a session or
# document; lib/JawnOS/Domain/Design/Ingest.pm answers. Assisted geometry
# lands as candidate geometry and is never written into the sketch layer until
# the person accepts it.
sub action_44906 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op session id frame threshold distance unit p1 p2 src name prompt model mock_reply)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	my $out = eval { &subs::design_ingest_handle($req) };
	my $err = $@;
	$out = { ok => 0, error => 'ingest_failed', detail => "$err" } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/library
# The Design part library and spec capture dispatcher (slice 6): JSON request
# (param 'request') with op => blank | starters | list | get | save |
# provenance_validate | candidate_validate | candidate_text | candidate_url |
# candidate_accept | bom | analyses_stale and the op's own fields; the request
# may also arrive as individual params (candidate/review/document as JSON
# strings). The call is direct (&subs::design_parts_handle) so the Domain
# Loader AUTOLOAD loads Parts.pm; a defined-& dynamic guard never triggers
# AUTOLOAD and would answer that the library was unavailable on the live page.
sub action_44907 {
	my $c = shift;
	my $raw = $c->param('request');
	my $req = {};
	if (defined $raw && !ref $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $raw eq 'HASH') { $req = { %$raw }; }
	for my $k (qw(op category query uuid part candidate review text source revision url document session part_uuid)) {
		$req->{$k} = $c->param($k) if !defined $req->{$k} && defined $c->param($k);
	}
	for my $k (qw(candidate review document)) {
		next if defined $req->{$k} && ref $req->{$k};
		my $v = $c->param($k);
		next unless defined $v && !ref $v && length $v;
		my $decoded = eval { decode_json $v };
		$req->{$k} = $decoded if ref $decoded eq 'HASH';
	}
	my $out = eval { &subs::design_parts_handle($req) };
	my $err = $@;
	if ($err) { warn "design/library failed: $err\n"; }
	$out = { ok => 0, error => 'library_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/project/save
# Save the Design document as a named project in the Studio-style project
# library: subs::design_project_save stores an appointments row (type 'design')
# carrying the document and its shared Marker session, and updates the design's
# last_project setting. A new project mints a uuid; an existing uuid updates.
sub action_44908 {
	my $c = shift;
	my $raw = $c->param('document');
	my $doc = eval { decode_json $raw } if defined $raw && !ref $raw;
	$doc = $raw if ref $raw eq 'HASH';
	return $c->render(json => { ok => 0, error => 'no_document' }) unless ref $doc eq 'HASH';
	my $uuid = $c->param('uuid') || '';
	my $name = $c->param('name') || '';
	my $session = $c->param('session_uuid') || $c->param('session') || '';
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	my $out = eval { &subs::design_project_save($uuid, $name, $doc, session_uuid => $session, timestamp => $timestamp) };
	my $err = $@;
	if ($err) { warn "design/project/save failed: $err\n"; }
	$out = { ok => 0, error => 'project_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# GET /manager/design/projects
# The saved design projects, newest first: uuid, name, timestamp and record
# time, the list the shell's Open dialog and right-rail Projects group read.
sub action_44909 {
	my $c = shift;
	my $projects = eval { &subs::design_project_list() };
	my $err = $@;
	if ($err) { warn "design/projects failed: $err\n"; }
	$projects = [] unless ref $projects eq 'ARRAY';
	my %answer = ( ok => 1, projects => $projects );
	$answer{'error'} = 'project_failed' if $err;
	$c->render(json => \%answer);
}

# GET /manager/design/project/load
# Open a saved design project: the document and its shared Marker session's
# layers come back together so the underlay and the Marker handoff survive.
sub action_44910 {
	my $c = shift;
	my $uuid = $c->param('uuid') || '';
	my $out = eval { &subs::design_project_load($uuid) };
	my $err = $@;
	if ($err) { warn "design/project/load failed: $err\n"; }
	$out = { ok => 0, error => 'project_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# POST /manager/design/project/delete
# Delete a saved design project row and return the remaining project list.
sub action_44911 {
	my $c = shift;
	my $uuid = $c->param('uuid') || '';
	my $out = eval { &subs::design_project_delete($uuid) };
	my $err = $@;
	if ($err) { warn "design/project/delete failed: $err\n"; }
	$out = { ok => 0, error => 'project_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# GET /manager/design/last_project
# The design project this machine saved or opened last, for the shell and the
# Guide; no saved project is an honest zero.
sub action_44912 {
	my $c = shift;
	my $out = eval { &subs::design_project_last() };
	my $err = $@;
	if ($err) { warn "design/last_project failed: $err\n"; }
	$out = { ok => 0, error => 'project_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# GET /manager/design/kernel
# The read-only side of the analysis kernel for the Guide's :read app action
# (t/484: a read is a GET that cannot write). Only registry, params and
# summary are served; param_set, run, recompute, stale, variant, packet and
# derived_write stay on the POST route 44894.
sub action_44914 {
	my $c = shift;
	my $req = {};
	my $raw = $c->param('request');
	if (defined $raw && !ref $raw && length $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	my $op = $c->param('op');
	$op = $req->{'op'} unless defined $op && !ref $op && length $op;
	$op = defined $op && !ref $op ? lc("$op") : 'registry';
	my %read_op = map { $_ => 1 } qw(registry params summary);
	return $c->render(json => { ok => 0, error => 'read_only', message => 'this route serves registry, params or summary; edits use the design kernel action' })
		unless $read_op{$op};
	$req->{'op'} = $op;
	my $session = $c->param('session');
	$req->{'session'} = "$session" if defined $session && !ref $session && length $session;
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	my $out = eval { &subs::design_kernel_handle($req) };
	if ($@) { warn "design/kernel read failed: $@\n"; }
	$out = { ok => 0, error => 'kernel_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# GET /manager/design/sketch
# The read-only sketch ops for the Guide's :read app action: tools, normalise,
# solve, snap and dimensions. The sketch edits (add, constrain, delete, move,
# trim, extend) stay on the POST route 44895.
sub action_44915 {
	my $c = shift;
	my $req = {};
	my $raw = $c->param('request');
	if (defined $raw && !ref $raw && length $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	my $op = $c->param('op');
	$op = $req->{'op'} unless defined $op && !ref $op && length $op;
	$op = defined $op && !ref $op ? lc("$op") : 'tools';
	my %read_op = map { $_ => 1 } qw(tools normalise solve snap dimensions);
	return $c->render(json => { ok => 0, error => 'read_only', message => 'this route serves tools, normalise, solve, snap or dimensions; edits use the design sketch action' })
		unless $read_op{$op};
	$req->{'op'} = $op;
	for my $k (qw(unit x y radius grid)) {
		my $v = $c->param($k);
		$req->{$k} = "$v" if defined $v && !ref $v && length $v;
	}
	my $sketch = $c->param('sketch');
	if (defined $sketch && !ref $sketch && length $sketch) {
		my $decoded = eval { decode_json $sketch };
		$req->{'sketch'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $sketch eq 'HASH') { $req->{'sketch'} = $sketch; }
	my $out = eval { &subs::design_sketch_handle($req) };
	if ($@) { warn "design/sketch read failed: $@\n"; }
	$out = { ok => 0, error => 'sketch_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# GET /manager/design/graph
# The read-only graph ops for the Guide's :read app action: data (nodes/edges),
# layout, svg and pdf. Storing a dragged node position (op move) stays on the
# POST route 44902.
sub action_44916 {
	my $c = shift;
	my $req = {};
	my $raw = $c->param('request');
	if (defined $raw && !ref $raw && length $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	my $op = $c->param('op');
	$op = $req->{'op'} unless defined $op && !ref $op && length $op;
	$op = defined $op && !ref $op ? lc("$op") : 'data';
	my %read_op = map { $_ => 1 } qw(data nodes edges layout svg export_svg pdf export_pdf);
	return $c->render(json => { ok => 0, error => 'read_only', message => 'this route serves data, layout, svg or pdf; a moved node uses the design graph action' })
		unless $read_op{$op};
	$req->{'op'} = $op;
	my $document = $c->param('document');
	if (defined $document && !ref $document && length $document) {
		my $decoded = eval { decode_json $document };
		$req->{'document'} = $decoded if ref $decoded eq 'HASH';
	}
	elsif (ref $document eq 'HASH') { $req->{'document'} = $document; }
	if (ref $req->{'document'} ne 'HASH') {
		my $session = $c->param('session');
		if (defined $session && !ref $session && $session =~ $DESIGN_SESSION_RE) {
			my $loaded = eval { &subs::design_load($session) };
			$req->{'document'} = $loaded->{'document'}
				if ref $loaded eq 'HASH' && ref $loaded->{'document'} eq 'HASH';
		}
	}
	my $out = eval { &subs::design_graph_handle($req) };
	if ($@) { warn "design/graph read failed: $@\n"; }
	$out = { ok => 0, error => 'graph_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

# GET /manager/design/library
# The read-only part library ops for the Guide's :read app action: blank,
# starters, list, get, provenance_validate, candidate_validate and bom. Saving a
# part, accepting a candidate and marking analyses stale stay on the POST
# route 44907.
sub action_44917 {
	my $c = shift;
	my $req = {};
	my $raw = $c->param('request');
	if (defined $raw && !ref $raw && length $raw) {
		my $decoded = eval { decode_json $raw };
		$req = $decoded if ref $decoded eq 'HASH';
	}
	my $op = $c->param('op');
	$op = $req->{'op'} unless defined $op && !ref $op && length $op;
	$op = defined $op && !ref $op ? lc("$op") : 'list';
	my %read_op = map { $_ => 1 } qw(blank starters list get provenance_validate candidate_validate bom);
	return $c->render(json => { ok => 0, error => 'read_only', message => 'this route serves blank, starters, list, get, provenance_validate, candidate_validate or bom; edits use the design library action' })
		unless $read_op{$op};
	$req->{'op'} = $op;
	for my $k (qw(category query uuid session part_uuid)) {
		my $v = $c->param($k);
		$req->{$k} = "$v" if defined $v && !ref $v && length $v;
	}
	for my $k (qw(document part candidate)) {
		my $v = $c->param($k);
		if (defined $v && !ref $v && length $v) {
			my $decoded = eval { decode_json $v };
			$req->{$k} = $decoded if ref $decoded eq 'HASH';
		}
		elsif (ref $v eq 'HASH') { $req->{$k} = $v; }
	}
	my $out = eval { &subs::design_parts_handle($req) };
	if ($@) { warn "design/library read failed: $@\n"; }
	$out = { ok => 0, error => 'library_failed' } unless ref $out eq 'HASH';
	$c->render(json => $out);
}

1;
