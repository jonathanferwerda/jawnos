#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Pack/Demo.pm public/js/manager/design/packs/demo.js lib/JawnOS/Domain/Loader.pm docs/design-pack-authoring.md docs/design-roadmap.md
# covers:    Design slice 17: the pack contract (keys, registry, js_part pattern), the
#            kernel validator against every shipped pack declaration (house, board,
#            network, sewing, vehicle) and the example pack (demo), the validator's
#            refusals, the example pack's ops (add_item, rules, mass through the
#            general mass_cg primitive, CSV export) and that a new pack is declared
#            and runs with no kernel edit.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

my $root = "$FindBin::Bin/..";

package subs;
sub rightNow { return 1767225600000 }

package main;

require "$root/lib/JawnOS/Domain/Design.pm";
require "$root/lib/JawnOS/Domain/Design/Analysis.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/House.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Board.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Network.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Sewing.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Vehicle.pm";
require "$root/lib/JawnOS/Domain/Design/Pack/Demo.pm";

# --- The contract -------------------------------------------------------------
my $contract = subs::design_pack_contract();
ok( $contract->{version}, 'the contract carries a version' );
is( $contract->{registry}, 'jawnosDesignPacks', 'the contract names the JS registry' );
is( $contract->{js_part}{directory}, 'public/js/manager/design/packs', 'the contract fixes the pack JS directory' );
is( $contract->{js_part}{pattern}, '<id>.js', 'the contract fixes the pack JS file pattern' );
is( $contract->{js_part}{register}, 'registerDesignPack', 'the contract names the JS register call' );
is( ref $contract->{entity_schema}, 'HASH', 'the contract describes the entity schema' );
ok( ref $contract->{primitives} eq 'ARRAY' && scalar @{ $contract->{primitives} } >= 9, 'the contract lists the kernel primitives' );
ok( (grep { $_ eq 'mass_cg' } @{ $contract->{primitives} }), 'mass_cg is a contract primitive' );
ok( ref $contract->{views} eq 'ARRAY' && (grep { $_ eq 'sketch' } @{ $contract->{views} }), 'the contract lists the views' );
is( ref $contract->{rules}{severity}, 'ARRAY', 'the contract lists the rule severities' );
ok( ref $contract->{exporters} eq 'HASH', 'the contract describes the exporters' );
ok( ref $contract->{libraries} eq 'HASH', 'the contract describes the libraries' );
my %known_primitive = map { $_ => 1 } @{ $contract->{primitives} };
my %known_view = map { $_ => 1 } @{ $contract->{views} };
my %known_sev = map { $_ => 1 } @{ $contract->{rules}{severity} };

# --- Every shipped pack declaration validates ---------------------------------
my %schema_sub = (
	house => 'design_house_schema',
	board => 'design_board_schema',
	network => 'design_network_schema',
	sewing => 'design_sewing_schema',
	vehicle => 'design_vehicle_schema',
	demo => 'design_demo_schema',
);
foreach my $id (sort keys %schema_sub) {
	my $sub = $schema_sub{$id};
	my $d = eval { no strict 'refs'; &{"subs::$sub"}() };
	ok( ref $d eq 'HASH', "the $id pack has a declaration ($sub)" ) or next;
	is( $d->{id}, $id, "the $id declaration names its id" );
	my $val = subs::design_pack_validate($d);
	ok( $val->{ok}, "the $id declaration passes the kernel validator" )
		or diag(join('; ', @{ $val->{errors} || [] }));
	is( $val->{js_part}, "public/js/manager/design/packs/$id.js", "the $id pack's JS part follows the contract pattern" );
	my @bad_prim = grep { !$known_primitive{$_} } map { ref $_ eq 'HASH' ? ($_->{name} // '') : $_ } @{ ref $d->{primitives} eq 'ARRAY' ? $d->{primitives} : [] };
	is( scalar @bad_prim, 0, "the $id pack uses only contract primitives" ) or diag("unknown: @bad_prim");
	my @bad_view = grep { !$known_view{$_} } map { ref $_ eq 'HASH' ? ($_->{kind} // '') : $_ } @{ ref $d->{views} eq 'ARRAY' ? $d->{views} : [] };
	is( scalar @bad_view, 0, "the $id pack uses only contract views" ) or diag("unknown: @bad_view");
	my @bad_sev = grep { !$known_sev{$_} } map { $_->{severity} // 'warning' } @{ ref $d->{rules} eq 'ARRAY' ? $d->{rules} : [] };
	is( scalar @bad_sev, 0, "the $id pack uses only contract rule severities" ) or diag("unknown: @bad_sev");
	my @rules = @{ ref $d->{rules} eq 'ARRAY' ? $d->{rules} : [] };
	is( scalar @rules, scalar @{ $d->{rules} }, "the $id pack counts its rules" );
	foreach my $r (@rules) {
		ok( defined $r->{id} && length $r->{id}, "the $id rule $r->{id} has an id" );
		ok( defined $r->{severity} && !ref $r->{severity}, "the $id rule $r->{id} names its severity" );
	}
	foreach my $ex ( @{ ref $d->{exporters} eq 'ARRAY' ? $d->{exporters} : [] } ) {
		ok( defined $ex->{id} && defined $ex->{format}, "the $id exporter $ex->{id} has a format" );
	}
	my $part = "$root/public/js/manager/design/packs/$id.js";
	ok( -f $part, "the $id pack ships its JS part $part" );
	if (-f $part) {
		open( my $fh, '<', $part ) or die "open $part: $!";
		local $/;
		my $js = <$fh>;
		close $fh;
		like( $js, qr/registerDesignPack\(\s*'$id'/, "the $id JS part registers itself in the pack registry" );
		like( $js, qr/id:\s*'$id'|registerDesignPack\(\s*'$id'/, "the $id JS part names its id" );
	}
}

# --- The validator's refusals -------------------------------------------------
my $bad = subs::design_pack_validate({});
ok( !$bad->{ok}, 'an empty declaration is refused' );
ok( (grep { /pack id is required/ } @{ $bad->{errors} }), 'the missing id is named' );
my $bad_id = subs::design_pack_validate({ id => 'Bad Pack!', entity_schema => {} });
ok( !$bad_id->{ok}, 'a non-slug id is refused' );
like( join('; ', @{ $bad_id->{errors} }), qr/must be a lowercase slug/, 'the slug rule is explained' );
my $bad_prim = subs::design_pack_validate({ id => 'okpack', entity_schema => {}, primitives => [ 'warp_drive' ] });
ok( !$bad_prim->{ok}, 'an unknown primitive is refused' );
like( join('; ', @{ $bad_prim->{errors} }), qr/unknown primitive 'warp_drive'/, 'the unknown primitive is named' );
my $bad_view = subs::design_pack_validate({ id => 'okpack', entity_schema => {}, views => [ 'hologram' ] });
ok( !$bad_view->{ok}, 'an unknown view is refused' );
my $bad_sev = subs::design_pack_validate({ id => 'okpack', entity_schema => {}, rules => [ { id => 'r1', severity => 'panic' } ] });
ok( !$bad_sev->{ok}, 'an unknown rule severity is refused' );
my $bad_exp = subs::design_pack_validate({ id => 'okpack', entity_schema => {}, exporters => [ { format => 'csv' } ] });
ok( !$bad_exp->{ok}, 'an exporter with no id is refused' );
my $bad_js = subs::design_pack_validate({ id => 'okpack', entity_schema => {}, js_part => 'public/js/manager/design/core.js' });
ok( !$bad_js->{ok}, 'a JS part outside the packs directory is refused' );
my $minimal = subs::design_pack_validate({ id => 'okpack', entity_schema => {}, primitives => [], rules => [ { id => 'r1', check => 'some_sub' } ], exporters => [] });
ok( $minimal->{ok}, 'a minimal pack declaration validates' );
is( $minimal->{js_part}, 'public/js/manager/design/packs/okpack.js', 'a missing js_part takes the contract default' );

# --- The example pack runs without kernel edits -------------------------------
my $schema = subs::design_demo_handle({ op => 'schema' });
ok( $schema->{ok}, 'the demo pack schema op validates its own declaration' );
is( $schema->{schema}{id}, 'demo', 'the demo pack is named demo' );
like( $schema->{privacy}, qr/project record/, 'the demo pack carries the privacy note' );

my $doc = { version => 1, name => 'Demo', layers => [], entities => [], params => {}, derived => {} };
my $added = subs::design_demo_handle({ op => 'add_item', document => $doc, name => 'bracket', mass_kg => 1.5, qty => 2, x_mm => 100, y_mm => 0, z_mm => 0, length_mm => 80 });
ok( $added->{ok}, 'the demo pack adds an item' );
is( $added->{id}, 'it1', 'the first item is it1' );
is( $added->{item}{type}, 'item', 'the item is an ordinary design entity' );
is( $added->{item}{props}{qty}, 2, 'the item keeps its quantity' );
is( $added->{item}{props}{length_mm}, 80, 'the item keeps its length' );
is( $added->{item}{provenance}{kind}, 'guessed', 'an un-stated item mass is guessed provenance' );
$doc = $added->{document};
my $noid = subs::design_demo_handle({ op => 'add_item', document => $doc });
is( $noid->{error}, 'no_name', 'an item without a name is refused' );
my $added2 = subs::design_demo_handle({ op => 'add_item', document => $doc, name => 'rod', mass_kg => 0.5, x_mm => 0, y_mm => 200 });
$doc = $added2->{document};
is( $added2->{id}, 'it2', 'the second item is it2' );
my $items = subs::design_demo_handle({ op => 'items', document => $doc });
is( scalar @{ $items->{items} }, 2, 'two items are listed' );

my $rules = subs::design_demo_handle({ op => 'rules', document => $doc });
ok( $rules->{ok}, 'the demo rules run' );
is( $rules->{failed}, 0, 'the two complete items pass both rules' );
my $massrules = subs::design_demo_rules({ entities => [ { type => 'item', id => 'x1', props => { name => 'odd' } }, { type => 'item', id => 'x2', props => { mass_kg => 2 } } ] });
is( $massrules->{failed}, 2, 'an item with no mass and an item with no name both fail' );
my ($r_nomass) = grep { $_->{id} eq 'item_no_mass' } @{ $massrules->{results} };
is( $r_nomass->{severity}, 'warning', 'item_no_mass is a warning' );
is( $r_nomass->{refs}[0], 'x1', 'the failing item is named' );

# mass rolls up through the kernel's general mass_cg primitive
my $mass = subs::design_demo_handle({ op => 'mass', document => $doc });
ok( $mass->{ok}, 'the demo mass runs the kernel primitive' )
	or diag(($mass->{message} || ''));
is( $mass->{record}{primitive}, 'mass_cg', 'the record uses the mass_cg primitive' );
is( $mass->{record}{title}, 'Demo items mass and CG', 'the record carries its title' );
my $total = $mass->{record}{outputs}{mass};
ok( $total, 'the record reports a total mass' );
is( $total->{value}, 3.5, '1.5 kg x 2 + 0.5 kg is 3.5 kg' );
is( $mass->{document}{derived}{demo_mass}{primitive}, 'mass_cg', 'the derived record is stored on the document' );
is( $mass->{document}{derived}{demo_mass}{stale}, 0, 'the stored record is fresh' );
my $cg_x = $mass->{record}{outputs}{cg_x};
ok( $cg_x, 'the record reports cg_x' );
ok( abs($cg_x->{value} - 85.7142857) < 0.001, '3 kg at 100 mm and 0.5 kg at 0 mm put the CG at 85.71 mm' );
my $nomass = subs::design_demo_handle({ op => 'mass', document => { version => 1, entities => [ { type => 'item', id => 'z', props => { name => 'z' } } ] } });
is( $nomass->{error}, 'no_mass_items', 'a mass roll-up with no masses is refused' );

my $csv = subs::design_demo_handle({ op => 'export_csv', document => $doc });
ok( $csv->{ok}, 'the CSV exporter runs' );
is( $csv->{format}, 'csv', 'the exporter reports its format' );
my @lines = split /\n/, $csv->{content};
is( $lines[0], 'id,name,qty,mass_kg,x_mm,y_mm,z_mm,length_mm', 'the CSV header matches the exporter declaration' );
is( scalar @lines, 3, 'the CSV has a header and two item rows' );
is( $lines[1], 'it1,bracket,2,1.5,100,0,0,80', 'the first CSV row reads back' );

is( subs::design_demo_handle({ op => 'bogus', document => $doc })->{error}, 'unknown_op', 'an unknown demo op is refused' );
is( subs::design_demo_handle({ op => 'items' })->{error}, 'no_document', 'an op without a document is refused' );

done_testing();
