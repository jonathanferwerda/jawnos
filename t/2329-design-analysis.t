#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Analysis.pm lib/JawnOS/Domain/Loader.pm docs/design-roadmap.md
# covers:    Design slice 5: quantities and units (with the house Measures catalogue as
#            names/aliases), parameter expressions with dimension checks, the analysis registry
#            and its golden numbers, derived values read-only and stale on input change, the
#            advisory rule runner, variants clone/set/compare/keep/discard, the engineering
#            summary sheet and its packet attachment, and the kernel dispatcher.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

my $root = "$FindBin::Bin/..";

package Manager;
# The house unit catalogue as Manager::measures_all merges it: built-in
# $gb::measures plus the units saved in the Measures app. Only the names and
# aliases matter to the kernel.
sub measures_all {
	return {
		cm => { name => 'centimetre', plural => 'centimetres', types => [ 'distance' ] },
		m  => { name => 'metre', plural => 'metres', types => [ 'distance' ] },
		ft => { name => 'foot', plural => 'feet', types => [ 'distance' ], symbol => "'" },
		C  => { name => 'celsius', types => [ 'temperature' ], symbol => "\x{b0}" },
		F  => { name => 'fahrenheit', types => [ 'temperature'] },
		V  => { name => 'volt', types => [ 'power' ] },
		A  => { name => 'amp', types => [ 'power' ] },
		ohm => { name => 'resistance', types => [ 'power' ] },
		'km/h' => { name => 'km/h', types => [ 'speed' ] },
		kpa => { name => 'kilopascals' },
		each => { name => 'each' },
		'customwidget' => { name => 'customwidget' },
	};
}

package subs;
sub rightNow { return 1767225600000 }

package main;

require "$root/lib/JawnOS/Domain/Design/Analysis.pm";

my $u = subs::design_units();
is( $u->{ok}, 1, 'design_units answers ok' );
ok( $u->{units}{cm}, 'design_units knows cm' );
is( $u->{units}{cm}{source}, 'measures', 'cm comes from the Measures catalogue' );
is( $u->{units}{degC}{measure_key}, 'C', 'Celsius is the Measures C key' );

my ($k1) = subs::design_unit_resolve('centimetres');
is( $k1, 'cm', 'a Measures name resolves (centimetres -> cm)' );
my ($k2) = subs::design_unit_resolve('C');
is( $k2, 'degC', 'Measures C resolves to degC (not coulomb)' );
my ($k3) = subs::design_unit_resolve('F');
is( $k3, 'degF', 'Measures F resolves to degF' );
my ($k4) = subs::design_unit_resolve('kpa');
is( $k4, 'kPa', 'a saved Measures unit resolves (kpa -> kPa)' );
my ($k5) = subs::design_unit_resolve('customwidget');
ok( !defined $k5, 'a Measures unit with no design dimension is refused' );
my ($k6) = subs::design_unit_resolve('coulomb');
is( $k6, 'C', 'coulomb still resolves by its name' );

# Quantities: SI storage, conversion, dimension refusal.
my $q = subs::design_quantity(12, 'cm');
ok( $q->{ok}, 'quantity 12 cm' );
approx( $q->{si}, 0.12, 1e-12, '12 cm is 0.12 m in SI' );
is( $q->{display}, '12 cm', 'quantity displays in its unit' );
my $mm = subs::design_quantity_convert($q, 'mm');
ok( $mm->{ok}, 'cm to mm converts' );
approx( $mm->{value}, 120, 1e-9, '12 cm is 120 mm' );
my $bad = subs::design_quantity_convert($q, 'kg');
ok( !$bad->{ok}, 'm to kg is refused' );
is( $bad->{error}, 'dimension_mismatch', 'refusal names the dimension mismatch' );
my $zero = subs::design_quantity(0, 'degC');
approx( $zero->{si}, 273.15, 1e-9, '0 degC is 273.15 K' );
my $freeze = subs::design_quantity_convert(subs::design_quantity(32, 'degF'), 'degC');
approx( $freeze->{value}, 0, 1e-9, '32 degF is 0 degC' );
my $boil = subs::design_quantity_convert(subs::design_quantity(100, 'degC'), 'degF');
approx( $boil->{value}, 212, 1e-9, '100 degC is 212 degF' );
ok( !subs::design_quantity(5, 'bogus')->{ok}, 'unknown unit refused' );

# Expressions: unit literals, dimension checks, functions.
my $e1 = subs::design_expression_eval('12 cm + 5 mm', {});
ok( $e1->{ok}, '12 cm + 5 mm evaluates' );
is( $e1->{display}, '12.5 cm', 'addition keeps the left unit' );
my $e2 = subs::design_expression_eval('12 cm + 1 kg', {});
ok( !$e2->{ok}, 'adding a length and a mass is refused' );
like( $e2->{error}, qr/dimension_mismatch/, 'refusal is a dimension mismatch' );
my $e3 = subs::design_expression_eval('2 m * 3 m', {});
ok( $e3->{ok}, 'length * length evaluates' );
approx( $e3->{si}, 6, 1e-12, '2 m * 3 m is 6 m2' );
is( $e3->{dim_name}, 'AREA', 'the product has area dimension' );
my $e4 = subs::design_expression_eval('sqrt(9 m2)', {});
ok( $e4->{ok}, 'sqrt of an area evaluates' );
approx( $e4->{si}, 3, 1e-12, 'sqrt(9 m2) is 3 m' );
is( $e4->{dim_name}, 'LEN', 'sqrt halves the dimension' );
my $e5 = subs::design_expression_eval('sqrt(9 m)', {});
ok( !$e5->{ok}, 'sqrt of an odd dimension is refused' );
my $e6 = subs::design_expression_eval('10 m / 2 s', {});
ok( $e6->{ok}, 'length / time evaluates' );
approx( $e6->{si}, 5, 1e-12, '10 m / 2 s is 5 m/s' );
my $e7 = subs::design_expression_eval('1 / 0', {});
ok( !$e7->{ok}, 'division by zero is refused' );
is( $e7->{error}, 'division_by_zero', 'division by zero is named' );
my $e8 = subs::design_expression_eval('9.81 m/s2 * 2 kg', {});
ok( $e8->{ok}, 'acceleration * mass evaluates' );
approx( $e8->{si}, 19.62, 1e-9, 'g * 2 kg is 19.62 N' );
is( $e8->{dim_name}, 'FORCE', 'mass * acceleration has force dimension' );
my $e9 = subs::design_expression_eval('nope + 1', {});
ok( !$e9->{ok}, 'an unknown name is refused' );
my $e10 = subs::design_expression_eval('2 % * 500 W', {});
ok( $e10->{ok}, 'a percent literal works' );
approx( $e10->{si}, 10, 1e-9, '2% of 500 W is 10 W' );
my $e11 = subs::design_expression_eval('100 km/h', {});
ok( $e11->{ok}, 'a compound speed unit literal works' );
approx( $e11->{si}, 27.7777777778, 1e-6, '100 km/h in m/s' );

# Parameters: expressions, dependency order, cycles, set marks stale.
my $doc = {
	version => 1,
	name => 'Kernel fixture',
	units => { display => 'cm' },
	params => {
		wall_t => { value => 10, unit => 'cm' },
		double_t => { expr => '2 * wall_t', unit => 'cm' },
		area_a => { expr => 'double_t * 50 cm', unit => 'cm2' },
	},
};
my $pe = subs::design_params_eval($doc);
ok( $pe->{ok}, 'the parameter set evaluates' );
approx( $pe->{params}{double_t}{value}, 20, 1e-9, 'double_t is 20 cm' );
approx( $pe->{params}{area_a}{value}, 1000, 1e-6, 'area_a is 1000 cm2' );
my $cyc = subs::design_params_eval({ params => { a => { expr => 'b' }, b => { expr => 'a' } } });
ok( !$cyc->{ok}, 'a parameter cycle is refused' );
ok( (grep { $_->{error} eq 'cycle_detected' } @{ $cyc->{errors} }), 'the cycle is named' );
my $badset = subs::design_param_set($doc, 'bad_p', value => 5, unit => 'bogus');
ok( !$badset->{ok}, 'setting an unknown unit is refused' );
ok( !exists $doc->{params}{bad_p}, 'a refused parameter leaves the document untouched' );
my $set = subs::design_param_set($doc, 'wall_t', value => 12, unit => 'cm');
ok( $set->{ok}, 'param_set updates wall_t' );
approx( $set->{param}{value}, 12, 1e-9, 'wall_t is 12 cm' );

# The registry pins the general primitive names and the pack contract's list.
my $reg = subs::design_analysis_registry();
is( scalar @{ $reg->{order} }, 10, 'ten general primitives registered' );
is_deeply( [ sort keys %{ $reg->{primitives} } ],
	[ sort qw(mass_cg dc_power dc_circuit beam_deflection lumped_thermal longitudinal_motion route_motion acoustic geometry graph_flow) ],
	'the primitive ids match the pack contract list' );
ok( scalar @{ $reg->{primitives}{mass_cg}{assumptions} } >= 1, 'mass_cg declares assumptions' );

# Golden numbers per primitive.
sub run_one {
	my ($id, $prim, $exprs, $params) = @_;
	my $d = { version => 1, units => { display => 'cm' }, params => $params || {}, derived => {} };
	my $r = subs::design_analysis_record($d, $id, $prim, $exprs);
	die "$prim failed: $r->{message}\n" unless $r->{ok};
	return $r->{record};
}

my $mc = run_one('mc', 'mass_cg', { items => 'motor: 3.2 kg @ 120 mm, 0 mm, 80 mm; battery: 2.8 kg @ 150 mm, 0 mm, 100 mm' });
approx( $mc->{outputs}{mass}{value}, 6, 1e-9, 'mass_cg total mass is 6 kg' );
approx( $mc->{outputs}{cg_x}{value}, 134, 1e-9, 'mass_cg cg_x is 134 mm' );
approx( $mc->{outputs}{cg_z}{value}, 89.333333, 1e-5, 'mass_cg cg_z is 89.333 mm' );
approx( $mc->{outputs}{item_count}{value}, 2, 1e-9, 'mass_cg counts two items' );

my $dp = run_one('dp', 'dc_power', { voltage => '48 V', current => '10 A', duration => '2 h' });
approx( $dp->{outputs}{power}{value}, 480, 1e-9, 'dc_power 48 V * 10 A = 480 W' );
approx( $dp->{outputs}{energy}{value}, 3456000, 1e-3, 'dc_power 480 W for 2 h = 3.456 MJ' );
approx( $dp->{outputs}{energy_wh}{value}, 960, 1e-9, 'dc_power energy is 960 Wh' );
approx( $dp->{outputs}{charge_ah}{value}, 20, 1e-9, 'dc_power charge is 20 Ah' );

my $dc = run_one('wire', 'dc_circuit', { length => '5 m', current => '10 A', voltage => '12 V', wire_area => '2.5 mm2' });
approx( $dc->{outputs}{resistance}{value}, 0.0688, 1e-9, 'dc_circuit 5 m of 2.5 mm2 copper is 0.0688 ohm' );
approx( $dc->{outputs}{voltage_drop}{value}, 0.688, 1e-9, 'dc_circuit drop is 0.688 V' );
approx( $dc->{outputs}{drop_percent}{value}, 5.7333333, 1e-5, 'dc_circuit drop is 5.73 %' );
approx( $dc->{outputs}{power_loss}{value}, 6.88, 1e-9, 'dc_circuit loss is 6.88 W' );
approx( $dc->{outputs}{required_area}{value}, 4.7777778, 1e-5, 'dc_circuit needs 4.78 mm2 for a 3 % drop' );

my $bd = run_one('beam', 'beam_deflection', { load => '1000 N', span => '2 m', second_moment => '1000000 mm4' });
approx( $bd->{outputs}{deflection}{value}, 0.8333333, 1e-5, 'simply supported 1 kN on 2 m is 0.833 mm' );
approx( $bd->{outputs}{max_moment}{value}, 500, 1e-9, 'simply supported moment is 500 N*m' );
approx( $bd->{outputs}{allowable_deflection}{value}, 8.3333333, 1e-5, 'allowable deflection is span/240' );
my $bd2 = run_one('beam2', 'beam_deflection', { load => '1000 N', span => '2 m', second_moment => '1000000 mm4', support => 'cantilever' });
approx( $bd2->{outputs}{deflection}{value}, 13.3333333, 1e-5, 'cantilever 1 kN on 2 m is 13.33 mm' );
approx( $bd2->{outputs}{max_moment}{value}, 2000, 1e-9, 'cantilever moment is 2000 N*m' );

my $lt = run_one('therm', 'lumped_thermal', { power => '50 W', thermal_resistance => '1 K/W' });
approx( $lt->{outputs}{temperature_rise}{value}, 50, 1e-9, 'thermal rise is 50 K' );
approx( $lt->{outputs}{surface_temp}{value}, 75, 1e-9, 'thermal surface is 75 degC' );

my $lm = run_one('motion', 'longitudinal_motion', { motor_power => '250 W', system_mass => '100 kg', grade_percent => '5 %', efficiency => '80 %' });
approx( $lm->{outputs}{tractive_force}{value}, 60.80123, 1e-5, 'motion force on a 5 % grade is 60.80 N' );
approx( $lm->{outputs}{speed}{value}, 3.289409, 1e-4, 'motion speed is 3.289 m/s' );
approx( $lm->{outputs}{speed_kmh}{value}, 11.84187, 1e-3, 'motion speed is 11.84 km/h' );

my $ac = run_one('cab', 'acoustic', { cabinet_volume => '20 L', port_area => '100 cm2', port_length => '15 cm' });
approx( $ac->{outputs}{tuning_hz}{value}, 77.8408, 1e-2, 'acoustic Helmholtz tuning is 77.84 Hz' );
approx( $ac->{outputs}{port_radius}{value}, 56.419, 1e-2, 'acoustic port radius is 56.42 mm' );

my $ge = run_one('rect', 'geometry', { points => '0 mm, 0 mm; 100 mm, 0 mm; 100 mm, 50 mm; 0 mm, 50 mm', height => '20 mm' });
approx( $ge->{outputs}{area}{value}, 5000, 1e-6, 'geometry area is 5000 mm2' );
approx( $ge->{outputs}{perimeter}{value}, 300, 1e-6, 'geometry perimeter is 300 mm' );
approx( $ge->{outputs}{volume}{value}, 100000, 1e-6, 'geometry prism volume is 100000 mm3' );

my $gf = run_one('net', 'graph_flow', { nodes => 'a, b, c, d', edges => 'a -> b: 5 A; b -> c: 2 A; c -> a: 1 A', root => 'a' });
approx( $gf->{outputs}{node_count}{value}, 4, 1e-9, 'graph_flow node count is 4' );
approx( $gf->{outputs}{reachable_count}{value}, 3, 1e-9, 'graph_flow reaches 3 nodes' );
approx( $gf->{outputs}{unreachable_count}{value}, 1, 1e-9, 'graph_flow leaves 1 unreachable' );
approx( $gf->{outputs}{has_cycle}{value}, 1, 1e-9, 'graph_flow finds the cycle' );
approx( $gf->{outputs}{total_capacity}{value}, 8, 1e-9, 'graph_flow sums capacities to 8 A' );

# Derived records: stamped, read-only, stale on a parameter change, recomputed.
my $vdoc = {
	version => 1, name => 'Derived', units => { display => 'cm' },
	params => { supply => { value => 12, unit => 'V' }, load_a => { value => 10, unit => 'A' } },
	derived => {},
};
my $rec = subs::design_analysis_record($vdoc, 'p1', 'dc_power', { voltage => 'supply', current => 'load_a', duration => '1 h' });
ok( $rec->{ok}, 'dc_power records against parameters' );
is( $rec->{record}{primitive}, 'dc_power', 'the record names its primitive' );
ok( defined $rec->{record}{ran_at} && $rec->{record}{version}, 'the record is stamped with time and version' );
ok( scalar @{ $rec->{record}{assumptions} } >= 1, 'the record carries assumptions' );
approx( $rec->{record}{outputs}{power}{value}, 120, 1e-9, 'recorded power is 120 W' );
my $write_try = subs::design_derived_write($vdoc, 'p1', 999);
ok( !$write_try->{ok}, 'writing a derived value is refused' );
is( $write_try->{error}, 'derived_read_only', 'the refusal names derived_read_only' );
my $ps = subs::design_param_set($vdoc, 'supply', value => 24, unit => 'V');
ok( $ps->{ok}, 'supply updated to 24 V' );
is_deeply( $ps->{stale}, [ 'p1' ], 'the analysis reading supply is marked stale' );
ok( $vdoc->{derived}{p1}{stale}, 'the record carries stale => 1' );
my $rules_before = subs::design_rules_run($vdoc);
my ($stale_rule) = grep { $_->{id} eq 'stale_derived' } @{ $rules_before->{results} };
ok( $stale_rule && !$stale_rule->{passed}, 'the stale_derived rule flags the stale record' );
my $re = subs::design_analysis_recompute($vdoc, 'p1');
ok( $re->{ok}, 'recompute succeeds' );
approx( $re->{record}{outputs}{power}{value}, 240, 1e-9, 'recomputed power is 240 W' );
ok( !$re->{record}{stale}, 'recompute clears the stale flag' );

# Rules: pass and fail for each family.
sub rule_of {
	my ($rules, $id) = @_;
	my ($r) = grep { $_->{id} eq $id } @{ $rules->{results} || [] };
	return $r || {};
}
my $rdoc = {
	version => 1, units => { display => 'cm' },
	params => {
		supply => { value => 12, unit => 'V' },
		load_a => { value => 10, unit => 'A' },
		wire_a => { value => 0.75, unit => 'mm2' },
		mass_limit => { value => 5, unit => 'kg' },
		temperature_limit => { value => 60, unit => 'degC' },
	},
	derived => {},
};
subs::design_analysis_record($rdoc, 'wire1', 'dc_circuit', { length => '5 m', current => 'load_a', voltage => 'supply', wire_area => 'wire_a' });
subs::design_analysis_record($rdoc, 'load1', 'mass_cg', { items => 'pack: 6 kg @ 0 mm, 0 mm, 0 mm' });
subs::design_analysis_record($rdoc, 'heat1', 'lumped_thermal', { power => '50 W', thermal_resistance => '1 K/W' });
subs::design_analysis_record($rdoc, 'net1', 'graph_flow', { nodes => 'a, b, c', edges => 'a -> b; a -> b: 2 A; b -> a: 1 A', root => 'a' });
subs::design_analysis_record($rdoc, 'beam1', 'beam_deflection', { load => '1000 N', span => '2 m', second_moment => '1000 mm4' });
my $rr = subs::design_rules_run($rdoc);
ok( $rr->{ok}, 'rules_run answers ok' );
ok( !rule_of($rr, 'voltage_drop')->{passed}, 'voltage_drop fails with a thin wire' );
like( rule_of($rr, 'voltage_drop')->{messages}[0] // '', qr/voltage drop/, 'the voltage_drop finding names the drop' );
ok( !rule_of($rr, 'mass_budget')->{passed}, 'mass_budget fails over mass_limit' );
is( rule_of($rr, 'mass_budget')->{severity}, 'error', 'mass_budget is an error' );
ok( !rule_of($rr, 'thermal_limit')->{passed}, 'thermal_limit fails at 75 degC over 60 degC' );
ok( !rule_of($rr, 'graph_connectivity')->{passed}, 'graph_connectivity fails with an unreachable node' );
ok( !rule_of($rr, 'graph_loops')->{passed}, 'graph_loops fails on a cycle' );
ok( !rule_of($rr, 'deflection_span')->{passed}, 'deflection_span fails on a weak beam' );
is( scalar @{ $rr->{results} }, 7, 'seven rules ran' );
my $clean = {
	version => 1, units => { display => 'cm' },
	params => { mass_limit => { value => 10, unit => 'kg' } },
	derived => {},
};
subs::design_analysis_record($clean, 'load1', 'mass_cg', { items => 'pack: 6 kg @ 0 mm, 0 mm, 0 mm' });
my $rr2 = subs::design_rules_run($clean);
ok( rule_of($rr2, 'mass_budget')->{passed}, 'mass_budget passes under the limit' );
ok( rule_of($rr2, 'voltage_drop')->{skipped}, 'voltage_drop is skipped with no dc_circuit analysis' );

# Variants: clone, change an input, compare deltas, keep and discard.
my $var = {
	version => 1, name => 'Variants', units => { display => 'cm' },
	params => { supply => { value => 12, unit => 'V' }, load_a => { value => 10, unit => 'A' } },
	derived => {},
	variants => [],
};
subs::design_analysis_record($var, 'p1', 'dc_power', { voltage => 'supply', current => 'load_a', duration => '1 h' });
my $cl = subs::design_variant_clone($var, 'high', note => 'double the current');
ok( $cl->{ok}, 'clone a variant' );
is( scalar @{ $var->{variants} }, 1, 'the variant is on the document' );
my $vs = subs::design_variant_set($var, 'high', 'load_a', value => 20, unit => 'A');
ok( $vs->{ok}, 'set a parameter inside the variant' );
my $cmp = subs::design_variant_compare($var, 'base', 'high');
ok( $cmp->{ok}, 'compare base with the variant' );
my ($prod) = grep { $_->{output} eq 'power' } @{ $cmp->{rows} || [] };
ok( $prod, 'the compare table has the power row' );
approx( $prod->{a}{value}, 120, 1e-9, 'base power is 120 W' );
approx( $prod->{b}{value}, 240, 1e-9, 'variant power is 240 W' );
approx( $prod->{delta}{value}, 120, 1e-9, 'delta is +120 W' );
approx( $prod->{percent}, 100, 1e-9, 'delta is +100 %' );
my $cl2 = subs::design_variant_clone($var, 'slow');
subs::design_variant_set($var, 'slow', 'load_a', value => 5, unit => 'A');
my $cmp2 = subs::design_variant_compare($var, 'slow');
ok( $cmp2->{ok}, 'compare with one name compares against base' );
is( $cmp2->{a}, 'base', 'the default comparison side is base' );
is( $cmp2->{b}, 'slow', 'the named variant is the other side' );
my $disc = subs::design_variant_discard($var, 'slow');
ok( $disc->{ok}, 'discard the slow variant' );
is( scalar @{ $var->{variants} }, 1, 'only the high variant remains' );
my $keep = subs::design_variant_keep($var, 'high');
ok( $keep->{ok}, 'keep the high variant' );
approx( $var->{params}{load_a}{value}, 20, 1e-9, 'kept variant params become the design params' );
is( scalar @{ $var->{variants} }, 0, 'the kept variant leaves the list' );
ok( $var->{derived}{p1}{stale}, 'keeping a variant marks derived stale' );

# Summary sheet and packet attachment.
my $sum = subs::design_summary_sheet($rdoc);
ok( $sum->{ok}, 'the summary sheet builds' );
like( $sum->{sheet}{title}, qr/engineering summary sheet/i, 'the sheet is titled an engineering summary sheet' );
ok( scalar @{ $sum->{sheet}{parameters} } >= 5, 'the sheet lists the parameters' );
ok( scalar @{ $sum->{sheet}{analyses} } >= 5, 'the sheet lists the analyses' );
ok( (grep { $_->{id} eq 'load1' && exists $_->{outputs}{mass} } @{ $sum->{sheet}{analyses} }), 'the sheet carries analysis outputs' );
ok( scalar @{ $sum->{sheet}{rules} } == 7, 'the sheet carries the rule results' );
ok( index( join(' ', @{ $sum->{sheet}{disclaimers} }), 'not a permit set' ) >= 0, 'the sheet carries the not-a-permit-set disclaimer' );
my $packet = { contents => [ { kind => 'plan' } ] };
my $att = subs::design_packet_attach_summary($rdoc, $packet);
ok( $att->{ok}, 'the summary attaches to a packet' );
my @s = grep { ($_->{kind} // '') eq 'summary_sheet' } @{ $att->{packet}{contents} };
is( scalar @s, 1, 'one summary_sheet entry in the packet' );
is( scalar @{ $att->{packet}{contents} }, 2, 'the packet keeps its plan and gains the summary' );
is( scalar @{ $rdoc->{exports} }, 1, 'the design exports list records the summary' );
subs::design_packet_attach_summary($rdoc, $packet);
is( scalar( grep { ($_->{kind} // '') eq 'summary_sheet' } @{ $packet->{contents} } ), 1, 'attaching twice keeps one summary entry' );

# The kernel dispatcher (the one POST route's backend).
my $kreg = subs::design_kernel_handle({ op => 'registry' });
ok( $kreg->{ok}, 'kernel op registry answers' );
ok( $kreg->{registry}{primitives}{dc_power}, 'registry lists dc_power' );
ok( $kreg->{rules_registry}{rules}{mass_budget}, 'registry lists the rules' );
my $kw = subs::design_kernel_handle({ op => 'derived_write', id => 'p1', value => 1 });
is( $kw->{error}, 'derived_read_only', 'dispatcher refuses a derived write' );
my $kdoc = { version => 1, name => 'Dispatch', units => { display => 'cm' }, params => {}, derived => {} };
my $krun = subs::design_kernel_handle({ op => 'run', id => 'p1', primitive => 'dc_power',
	input_exprs => { voltage => '48 V', current => '5 A', duration => '1 h' }, document => $kdoc });
ok( $krun->{ok}, 'dispatcher runs an analysis on a document' );
approx( $krun->{record}{outputs}{power}{value}, 240, 1e-9, 'dispatched power is 240 W' );
my $kset = subs::design_kernel_handle({ op => 'param_set', name => 'supply', value => 48, unit => 'V', document => $kdoc });
ok( $kset->{ok}, 'dispatcher sets a parameter' );
my $kvar = subs::design_kernel_handle({ op => 'variant', sub => 'clone', name => 'big', document => $kdoc });
ok( $kvar->{ok}, 'dispatcher clones a variant' );
ok( subs::design_kernel_handle({ op => 'nonsense', document => $kdoc })->{error} eq 'unknown_op', 'an unknown op is refused' );

done_testing();

sub approx {
	my ($got, $want, $tol, $name) = @_;
	$tol = 1e-6 unless defined $tol;
	my $ok = defined $got && abs($got - $want) <= $tol;
	ok( $ok, $name . (defined $got ? " (got $got, want $want)" : ' (got undef)') );
}
