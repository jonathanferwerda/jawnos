#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Design.pm lib/JawnOS/Manager/Part35.pm public/js/manager/marker.js templates/marker.html.ep docs/design-roadmap.md
# covers:    Slice 1b: the Design document v1 beside a Marker session (design_document_v1,
#            design_load, design_save, the pack contract/validate), a Marker autosave keeping the
#            design key on the same uuid, and the "Design this drawing" / ?session= handoff.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Sereal::Encoder qw(encode_sereal);
use Sereal::Decoder qw(decode_sereal);
use RepoSource;

my $root = repo_root();

package subs;
sub encode_sereal { return Sereal::Encoder::encode_sereal($_[0]) }
sub decode_sereal { return Sereal::Decoder::decode_sereal($_[0]) }
package main;

require "$root/lib/JawnOS/Domain/Design.pm";
require "$root/lib/JawnOS/Manager/Part35.pm";

package FakeCache;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
package main;

# an in-memory cache table: the marker session store is the one cache row
my %CACHE;
local *subs::rightNow = sub { return 5000 };
local *subs::ago_calc = sub { return 100 };
local *subs::random_string_creator = sub { return 'made-uuid' };
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /^\s*select .* from cache where app = \? and context = \? and subcontext = \?/) {
		my ($app, $context, $sub) = @args;
		my $row = $CACHE{"$app|$context|$sub"};
		return FakeCache->new($row ? [ { %{$row} } ] : []);
	}
	if ($sql =~ /insert or replace into cache/) {
		my ($uuid, $app, $context, $sub, $data, $timestamp, $server_time) = @args;
		$CACHE{"$app|$context|$sub"} = {
			uuid => $uuid, app => $app, context => $context, subcontext => $sub,
			data => $data, timestamp => $timestamp, server_time => $server_time
		};
		return FakeCache->new([]);
	}
	return FakeCache->new([]);
};

# --- the blank v1 document ---------------------------------------------------
my $blank = subs::design_document_v1();
is($blank->{'version'}, 1, 'design_document_v1 builds version 1');
is($blank->{'units'}{'display'}, 'cm', 'the display unit defaults to cm');
is_deeply([ map { $_->{'kind'} } @{ $blank->{'layers'} } ], [qw(raster sketch)],
	'one raster underlay layer and one sketch layer');
is($blank->{'layers'}[0]{'ref'}, 'layer:0', 'the raster underlay names the Marker layer');
is_deeply($blank->{'layers'}[1], { kind => 'sketch', geometry => [], constraints => [] },
	'the sketch layer carries geometry and constraints');
for my $key (qw(entities params pack variants exports features)) {
	ok(exists $blank->{$key}, "the blank document carries $key");
}
my $named = subs::design_document_v1(name => 'Porch', units => { display => 'in' }, raster_ref => 'layer:2');
is($named->{'name'}, 'Porch', 'the name is kept');
is($named->{'units'}{'display'}, 'in', 'a chosen display unit is kept');
is($named->{'layers'}[0]{'ref'}, 'layer:2', 'the raster layer ref is kept');

# --- normalisation -----------------------------------------------------------
my $normalised = subs::design_document_normalise({
	name => 'Shed',
	units => { display => 'furlong' },
	entities => [ { type => 'wall', id => 'w1', props => { length_mm => 3000 } } ],
	params => { height => { value => 2400, unit => 'mm' } },
	pack => 'house',
	future_key => { kept => 1 }
});
is($normalised->{'units'}{'display'}, 'cm', 'an unknown display unit falls back to cm');
is($normalised->{'pack'}, 'house', 'the pack id is kept');
is(scalar @{ $normalised->{'entities'} }, 1, 'a typed entity survives');
is($normalised->{'params'}{'height'}{'value'}, 2400, 'a named parameter survives');
is_deeply($normalised->{'future_key'}, { kept => 1 }, 'unknown keys are kept intact');
is_deeply([ map { $_->{'kind'} } @{ $normalised->{'layers'} } ], [qw(raster sketch)],
	'normalisation adds the missing raster and sketch layers');

# --- a missing session -------------------------------------------------------
my $missing = subs::design_load('no-such-session');
is_deeply($missing->{'session'}, {}, 'a missing session reads as an empty session');
is($missing->{'document'}{'version'}, 1, 'with a blank v1 document');

# --- an existing Marker session without a design -----------------------------
$CACHE{'marker|sessions|sess-a'} = {
	uuid => 'sess-a', app => 'marker', context => 'sessions', subcontext => 'sess-a',
	data => encode_sereal({
		uuid => 'sess-a', name => 'Kitchen sketch', app => 'marker',
		layers => [ { name => 'Layer 1', visible => 1, image => 'data:image/png;base64,AAAA' } ],
		timestamp => 1234, thumbnail => 'data:image/png;base64,THUMB'
	}),
	timestamp => 1234, server_time => 1234
};
my $loaded = subs::design_load('sess-a');
is($loaded->{'session'}{'name'}, 'Kitchen sketch', 'the Marker session comes back with its name');
is($loaded->{'document'}{'name'}, 'Kitchen sketch', 'the blank design takes the session name');
is($loaded->{'document'}{'layers'}[0]{'ref'}, 'layer:0', 'the drawing is the raster underlay');

# --- design_save preserves the session around the document -------------------
my $saved = subs::design_save('sess-a', {
	name => 'Kitchen', pack => 'house',
	entities => [ { type => 'wall', id => 'w1' } ],
	units => { display => 'mm' }
});
is($saved->{'document'}{'pack'}, 'house', 'design_save normalises and returns the document');
is($saved->{'session'}{'name'}, 'Kitchen sketch', 'the Marker session name is preserved');
is(scalar @{ $saved->{'session'}{'layers'} }, 1, 'the Marker layers are preserved');
is($saved->{'session'}{'thumbnail'}, 'data:image/png;base64,THUMB', 'the thumbnail is preserved');
is($saved->{'session'}{'timestamp'}, 1234, 'the timestamp is preserved');
is($saved->{'session'}{'design'}{'version'}, 1, 'the design sits on the session');
my $again = subs::design_load('sess-a');
is($again->{'document'}{'pack'}, 'house', 'the design round-trips through the session store');
is($again->{'document'}{'units'}{'display'}, 'mm', 'the unit choice round-trips');
is($again->{'document'}{'entities'}[0]{'id'}, 'w1', 'the entity round-trips');

# --- a Marker autosave must not drop the Design document ---------------------
Manager::marker_session_store({
	uuid => 'sess-a',
	name => 'Kitchen sketch',
	app => 'marker',
	working => 0,
	thumbnail => 'data:image/png;base64,THUMB2',
	timestamp => 6000,
	layers => [ { name => 'Layer 1', visible => 1, image => 'data:image/png;base64,BBBB' } ]
});
my $after_autosave = subs::design_load('sess-a');
is($after_autosave->{'session'}{'name'}, 'Kitchen sketch', 'the autosave still updates the session name');
is($after_autosave->{'session'}{'thumbnail'}, 'data:image/png;base64,THUMB2', 'the autosave updates the thumbnail');
is($after_autosave->{'session'}{'layers'}[0]{'image'}, 'data:image/png;base64,BBBB', 'the autosave updates the layers');
is($after_autosave->{'document'}{'pack'}, 'house', 'the Design document survives a Marker autosave');
is($after_autosave->{'document'}{'entities'}[0]{'id'}, 'w1', 'and its entities survive too');

# --- a design with no session creates the shared project record --------------
my $fresh = subs::design_save('', { name => 'New bench', pack => 'vehicle' });
is($fresh->{'session'}{'uuid'}, 'made-uuid', 'design_save mints a session uuid when given none');
is($fresh->{'session'}{'app'}, 'marker', 'the created session is a marker session');
is(ref $fresh->{'session'}{'layers'}, 'ARRAY', 'the created session carries a layers list');
is($fresh->{'document'}{'layers'}[0]{'kind'}, 'raster', 'the document still carries its raster underlay');
my $fresh_read = subs::design_load('made-uuid');
is($fresh_read->{'document'}{'pack'}, 'vehicle', 'the created record reads back');

# --- the pack contract and validation ----------------------------------------
my $contract = subs::design_pack_contract();
is($contract->{'version'}, 1, 'the pack contract has a version');
for my $key (qw(entity_schema primitives rules views libraries exporters js_part)) {
	ok(exists $contract->{$key}, "the pack contract declares $key");
}
ok((grep { $_ eq 'mass_cg' } @{ $contract->{'primitives'} }), 'the contract lists the general primitives');
like($contract->{'js_part'}{'pattern'}, qr/\<id\>\.js/, 'a pack registers from its own JS part');

my $good = subs::design_pack_validate({
	id => 'house',
	entity_schema => { walls => { fields => [qw(centre thickness height)] } },
	primitives => [ 'geometry', 'beam_deflection' ],
	views => [ 'sketch', 'view3d', 'sheet' ],
	rules => [ { id => 'unclosed_room', severity => 'warning' } ],
	exporters => [ { id => 'plan_pdf', format => 'pdf' } ],
	libraries => { walls => {} }
});
ok($good->{'ok'}, 'a well-formed pack declaration validates') or diag(join '; ', @{ $good->{'errors'} });
is($good->{'js_part'}, 'public/js/manager/design/packs/house.js', 'the pack JS part is named from its id');

my $bad_primitive = subs::design_pack_validate({
	id => 'house', entity_schema => {}, primitives => [ 'nonsense_primitive' ]
});
ok(!$bad_primitive->{'ok'}, 'an unknown primitive is refused');
like(join(' ', @{ $bad_primitive->{'errors'} }), qr/nonsense_primitive/, 'and the error names it');

my $bad_id = subs::design_pack_validate({ id => 'House Plan', entity_schema => {}, primitives => [] });
ok(!$bad_id->{'ok'}, 'a pack id must be a lowercase slug');
my $bad_severity = subs::design_pack_validate({
	id => 'house', entity_schema => {}, primitives => [],
	rules => [ { id => 'r1', severity => 'fatal' } ]
});
ok(!$bad_severity->{'ok'}, 'an unknown rule severity is refused');
my $bad_js = subs::design_pack_validate({
	id => 'house', entity_schema => {}, primitives => [],
	js_part => 'templates/design.html.ep'
});
ok(!$bad_js->{'ok'}, 'a pack JS part must live under public/js/manager/design/packs/');

# --- the Marker handoff in source --------------------------------------------
my $marker_js = read_file("$root/public/js/manager/marker.js");
my $marker_page = read_file("$root/templates/marker.html.ep");
like($marker_page, qr/class="button marker_design_drawing hover"[^>]*hint="Open this drawing in Design"/,
	'Marker offers a "Design this drawing" button in the save row');
like($marker_js, qr/function markerDesignDrawing\(\)/, 'the Design this drawing handler exists');
like($marker_js, qr/window\.location\.href = '\/manager\/design\?session=' \+ encodeURIComponent\(uuid\)/,
	'it opens Design on the shared session uuid');
like($marker_js, qr/url: '\/manager\/marker\/session\/save'/, 'it saves the drawing as a session first');
like($marker_js, qr/function markerSessionFromUrl\(\)/, 'Marker reads a ?session= uuid from its URL');
like($marker_js, qr/var named = markerSessionFromUrl\(\);\s*\n\s*if \(named\) \{ markerSessionLoad\(named\); return; \}/,
	'and loads that session on init so Design can open the drawing again');
like($marker_js, qr/\.on\('click', '\.marker_design_drawing'/, 'the button has its click handler');

# --- the loader maps the Design helpers ---------------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Design' for qw\([^)]*\bdesign_document_v1\b[^)]*\bdesign_save\b/,
	'the Design helpers are in the domain map');

# --- the roadmap records slice 1 ---------------------------------------------
my $roadmap = read_file("$root/docs/design-roadmap.md");
like($roadmap, qr/Design document v1/, 'the roadmap names the Design document v1');

done_testing();
