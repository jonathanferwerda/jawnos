#!/usr/bin/env perl
package subs;

# Design slice 5: quantities and units, named parameters and expressions,
# derived values (read-only, stamped with inputs/assumptions/version and a
# stale flag), the analysis registry with the general model primitives, the
# advisory rule runner, variants (clone/compare/keep/discard), the engineering
# summary sheet and the packet attachment.
#
# Units: the kernel owns dimensions (L, M, T, I, Th) and exact SI factors.
# The house's unit catalogue ($gb::measures in perl/gb/04_budget_and_calendar.pl,
# plus the units saved in the Measures app, merged by Manager::measures_all)
# stays the single home for a unit's name, plural, symbol and short aliases, so
# a Measures unit resolves here (C, F, kpa, tsp, gal, saved keys) without this
# module keeping a second list of names. Its formula graph is rounded and
# ambiguous (oz is mass and volume) and is not the dimension authority.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

# Dimension vectors: [ length, mass, time, current, temperature ].
my %DIM = (
	RATIO        => [ 0, 0,  0,  0, 0 ],
	LEN          => [ 1, 0,  0,  0, 0 ],
	MASS         => [ 0, 1,  0,  0, 0 ],
	TIME         => [ 0, 0,  1,  0, 0 ],
	CURR         => [ 0, 0,  0,  1, 0 ],
	TEMP         => [ 0, 0,  0,  0, 1 ],
	AREA         => [ 2, 0,  0,  0, 0 ],
	VOLUME       => [ 3, 0,  0,  0, 0 ],
	MOMENT2      => [ 4, 0,  0,  0, 0 ],
	SPEED        => [ 1, 0, -1,  0, 0 ],
	ACCEL        => [ 1, 0, -2,  0, 0 ],
	FORCE        => [ 1, 1, -2,  0, 0 ],
	ENERGY       => [ 2, 1, -2,  0, 0 ],
	POWER        => [ 2, 1, -3,  0, 0 ],
	VOLTAGE      => [ 2, 1, -3, -1, 0 ],
	RESISTANCE   => [ 2, 1, -3, -2, 0 ],
	RESISTIVITY  => [ 3, 1, -3, -2, 0 ],
	CHARGE       => [ 0, 0,  1,  1, 0 ],
	PRESSURE     => [ -1, 1, -2, 0, 0 ],
	FREQ         => [ 0, 0, -1,  0, 0 ],
	CONDUCTIVITY => [ 2, 1, -3,  0, -1 ],
	THERMAL_R    => [ -2, -1, 3, 0, 1 ],
	DENSITY      => [ -3, 1,  0,  0, 0 ],
);

# Kernel units: key, dimension, scale (SI = value * scale + offset), offset,
# name, plural, symbol. The Measures catalogue later adds aliases and the
# measure_key of every unit it names.
my @UNIT_DEFS = (
	[ 'm',     'LEN',  1,            0, 'metre',           'metres',           'm' ],
	[ 'mm',    'LEN',  0.001,        0, 'millimetre',      'millimetres',      'mm' ],
	[ 'cm',    'LEN',  0.01,         0, 'centimetre',      'centimetres',      'cm' ],
	[ 'km',    'LEN',  1000,         0, 'kilometre',       'kilometres',       'km' ],
	[ 'in',    'LEN',  0.0254,       0, 'inch',            'inches',           'in' ],
	[ 'ft',    'LEN',  0.3048,       0, 'foot',            'feet',             'ft' ],
	[ 'yd',    'LEN',  0.9144,       0, 'yard',            'yards',            'yd' ],
	[ 'mi',    'LEN',  1609.344,     0, 'mile',            'miles',            'mi' ],
	[ 'kg',    'MASS', 1,            0, 'kilogram',        'kilograms',        'kg' ],
	[ 'g',     'MASS', 0.001,        0, 'gram',            'grams',            'g' ],
	[ 'mg',    'MASS', 1e-6,         0, 'milligram',       'milligrams',       'mg' ],
	[ 'lb',    'MASS', 0.45359237,   0, 'pound',           'pounds',           'lb' ],
	[ 'oz',    'MASS', 0.028349523125, 0, 'ounce',         'ounces',           'oz' ],
	[ 's',     'TIME', 1,            0, 'second',          'seconds',          's' ],
	[ 'ms',    'TIME', 0.001,        0, 'millisecond',     'milliseconds',     'ms' ],
	[ 'min',   'TIME', 60,           0, 'minute',          'minutes',          'min' ],
	[ 'h',     'TIME', 3600,         0, 'hour',            'hours',            'h' ],
	[ 'day',   'TIME', 86400,        0, 'day',             'days',             'day' ],
	[ 'A',     'CURR', 1,            0, 'ampere',          'amperes',          'A' ],
	[ 'mA',    'CURR', 0.001,        0, 'milliampere',     'milliamperes',     'mA' ],
	[ 'K',     'TEMP', 1,            0, 'kelvin',          'kelvin',           'K' ],
	[ 'degC',  'TEMP', 1,            273.15, 'degree Celsius', 'degrees Celsius', 'degC' ],
	[ 'degF',  'TEMP', 5/9,          459.67 * 5/9, 'degree Fahrenheit', 'degrees Fahrenheit', 'degF' ],
	[ 'N',     'FORCE', 1,           0, 'newton',          'newtons',          'N' ],
	[ 'kN',    'FORCE', 1000,        0, 'kilonewton',      'kilonewtons',      'kN' ],
	[ 'lbf',   'FORCE', 4.4482216152605, 0, 'pound-force', 'pounds-force',     'lbf' ],
	[ 'J',     'ENERGY', 1,          0, 'joule',           'joules',           'J' ],
	[ 'kJ',    'ENERGY', 1000,       0, 'kilojoule',       'kilojoules',       'kJ' ],
	[ 'Wh',    'ENERGY', 3600,       0, 'watt-hour',       'watt-hours',       'Wh' ],
	[ 'kWh',   'ENERGY', 3600000,    0, 'kilowatt-hour',   'kilowatt-hours',   'kWh' ],
	[ 'N*m',   'ENERGY', 1,          0, 'newton-metre',    'newton-metres',    'N*m' ],
	[ 'W',     'POWER', 1,           0, 'watt',            'watts',            'W' ],
	[ 'kW',    'POWER', 1000,        0, 'kilowatt',        'kilowatts',        'kW' ],
	[ 'MW',    'POWER', 1e6,         0, 'megawatt',        'megawatts',        'MW' ],
	[ 'hp',    'POWER', 745.6998715822702, 0, 'horsepower', 'horsepower',      'hp' ],
	[ 'V',     'VOLTAGE', 1,         0, 'volt',            'volts',            'V' ],
	[ 'mV',    'VOLTAGE', 0.001,     0, 'millivolt',       'millivolts',       'mV' ],
	[ 'kV',    'VOLTAGE', 1000,      0, 'kilovolt',        'kilovolts',        'kV' ],
	[ 'ohm',   'RESISTANCE', 1,      0, 'ohm',             'ohms',             'ohm' ],
	[ 'kohm',  'RESISTANCE', 1000,   0, 'kilohm',          'kilohms',          'kohm' ],
	[ 'Mohm',  'RESISTANCE', 1e6,    0, 'megohm',          'megohms',          'Mohm' ],
	[ 'ohm*m', 'RESISTIVITY', 1,     0, 'ohm-metre',       'ohm-metres',       'ohm*m' ],
	[ 'ohm*mm2/m', 'RESISTIVITY', 1e-6, 0, 'ohm square millimetre per metre', 'ohm square millimetre per metre', 'ohm*mm2/m' ],
	[ 'C',     'CHARGE', 1,          0, 'coulomb',         'coulombs',         'C' ],
	[ 'Ah',    'CHARGE', 3600,       0, 'ampere-hour',     'ampere-hours',     'Ah' ],
	[ 'mAh',   'CHARGE', 3.6,        0, 'milliampere-hour', 'milliampere-hours', 'mAh' ],
	[ 'Pa',    'PRESSURE', 1,        0, 'pascal',          'pascals',          'Pa' ],
	[ 'kPa',   'PRESSURE', 1000,     0, 'kilopascal',      'kilopascals',      'kPa' ],
	[ 'MPa',   'PRESSURE', 1e6,      0, 'megapascal',      'megapascals',      'MPa' ],
	[ 'GPa',   'PRESSURE', 1e9,      0, 'gigapascal',      'gigapascals',      'GPa' ],
	[ 'bar',   'PRESSURE', 100000,   0, 'bar',             'bar',              'bar' ],
	[ 'psi',   'PRESSURE', 6894.757293168, 0, 'psi',       'psi',              'psi' ],
	[ 'Hz',    'FREQ', 1,            0, 'hertz',           'hertz',            'Hz' ],
	[ 'kHz',   'FREQ', 1000,         0, 'kilohertz',       'kilohertz',        'kHz' ],
	[ 'MHz',   'FREQ', 1e6,          0, 'megahertz',       'megahertz',        'MHz' ],
	[ 'rpm',   'FREQ', 1/60,         0, 'revolution per minute', 'revolutions per minute', 'rpm' ],
	[ 'm2',    'AREA', 1,            0, 'square metre',    'square metres',    'm2' ],
	[ 'cm2',   'AREA', 0.0001,       0, 'square centimetre', 'square centimetres', 'cm2' ],
	[ 'mm2',   'AREA', 1e-6,         0, 'square millimetre', 'square millimetres', 'mm2' ],
	[ 'ft2',   'AREA', 0.09290304,   0, 'square foot',     'square feet',      'ft2' ],
	[ 'in2',   'AREA', 0.00064516,   0, 'square inch',     'square inches',    'in2' ],
	[ 'm3',    'VOLUME', 1,          0, 'cubic metre',     'cubic metres',     'm3' ],
	[ 'L',     'VOLUME', 0.001,      0, 'litre',           'litres',           'L' ],
	[ 'mL',    'VOLUME', 1e-6,       0, 'millilitre',      'millilitres',      'mL' ],
	[ 'cm3',   'VOLUME', 1e-6,       0, 'cubic centimetre', 'cubic centimetres', 'cm3' ],
	[ 'mm3',   'VOLUME', 1e-9,       0, 'cubic millimetre', 'cubic millimetres', 'mm3' ],
	[ 'in3',   'VOLUME', 1.6387064e-5, 0, 'cubic inch',    'cubic inches',     'in3' ],
	[ 'ft3',   'VOLUME', 0.028316846592, 0, 'cubic foot',  'cubic feet',       'ft3' ],
	[ 'tsp',   'VOLUME', 4.92892159375e-6, 0, 'teaspoon',  'teaspoons',        'tsp' ],
	[ 'tbsp',  'VOLUME', 1.478676478125e-5, 0, 'tablespoon', 'tablespoons',    'tbsp' ],
	[ 'cup',   'VOLUME', 2.365882365e-4, 0, 'cup',         'cups',             'cup' ],
	[ 'pint',  'VOLUME', 4.73176473e-4, 0, 'pint',         'pints',            'pint' ],
	[ 'gal',   'VOLUME', 0.003785411784, 0, 'gallon',      'gallons',          'gal' ],
	[ 'm4',    'MOMENT2', 1,         0, 'metre to the fourth', 'metres to the fourth', 'm4' ],
	[ 'cm4',   'MOMENT2', 1e-8,      0, 'centimetre to the fourth', 'centimetres to the fourth', 'cm4' ],
	[ 'mm4',   'MOMENT2', 1e-12,     0, 'millimetre to the fourth', 'millimetres to the fourth', 'mm4' ],
	[ 'm/s',   'SPEED', 1,           0, 'metre per second', 'metres per second', 'm/s' ],
	[ 'km/h',  'SPEED', 0.27777777777777778, 0, 'kilometre per hour', 'kilometres per hour', 'km/h' ],
	[ 'mph',   'SPEED', 0.44704,     0, 'mile per hour',   'miles per hour',   'mph' ],
	[ 'm/s2',  'ACCEL', 1,           0, 'metre per second squared', 'metres per second squared', 'm/s2' ],
	[ 'W/mK',  'CONDUCTIVITY', 1,    0, 'watt per metre-kelvin', 'watts per metre-kelvin', 'W/mK' ],
	[ 'K/W',   'THERMAL_R', 1,       0, 'kelvin per watt', 'kelvin per watt',  'K/W' ],
	[ 'kg/m3', 'DENSITY', 1,         0, 'kilogram per cubic metre', 'kilograms per cubic metre', 'kg/m3' ],
	[ 'g/cm3', 'DENSITY', 1000,      0, 'gram per cubic centimetre', 'grams per cubic centimetre', 'g/cm3' ],
	[ 'rad',   'RATIO', 1,           0, 'radian',          'radians',          'rad' ],
	[ 'deg',   'RATIO', 3.141592653589793/180, 0, 'degree', 'degrees',        'deg' ],
	[ '1',     'RATIO', 1,           0, 'one',             'one',              '' ],
	[ '%',     'RATIO', 0.01,        0, 'percent',         'percent',          '%' ],
);

# Measures catalogue keys that are not a kernel unit key (or a case variant).
my %MEASURE_ALIAS = (
	'each' => '1',
	'C'    => 'degC',
	'F'    => 'degF',
	'kpa'  => 'kPa',
	'kph'  => 'km/h',
	'time' => '',
	'yo'   => '',
	'deg'  => 'deg',
);

our %_DESIGN_UNITS;      # built once per process: key => unit hash
our %_DESIGN_UNIT_ALIAS; # lowercased alias (key/name/plural/symbol) => kernel key

sub _design_measure_units {
	my $measured = eval { &Manager::measures_all() };
	return {} unless ref $measured eq 'HASH';
	return $measured;
}

sub _design_units_build {
	my %units;
	foreach my $def (@UNIT_DEFS) {
		my ($key, $dimkey, $scale, $offset, $name, $plural, $symbol) = @{$def};
		$units{$key} = {
			key => $key,
			dim => [ @{ $DIM{$dimkey} } ],
			dim_name => $dimkey,
			scale => $scale + 0,
			offset => $offset + 0,
			name => $name,
			plural => $plural,
			symbol => $symbol,
			source => 'kernel',
		};
	}
	my %alias;
	my $measured = _design_measure_units();
	foreach my $mkey (sort keys %{$measured}) {
		my $mdef = $measured->{$mkey};
		next unless ref $mdef eq 'HASH';
		my $target;
		if (exists $MEASURE_ALIAS{$mkey}) { $target = $MEASURE_ALIAS{$mkey}; }
		elsif ($units{$mkey}) { $target = $mkey; }
		else {
			foreach my $k (sort keys %units) {
				if (lc($k) eq lc($mkey)) { $target = $k; last; }
			}
		}
		next unless defined $target && length $target && $units{$target};
		$units{$target}->{'measure_key'} = $mkey;
		$units{$target}->{'source'} = 'measures';
		$alias{$mkey} = $target;
		$alias{lc $mkey} = $target if !$alias{lc $mkey} || $target eq $mkey;
		foreach my $field (qw(name plural symbol)) {
			next unless defined $mdef->{$field} && !ref $mdef->{$field} && length "$mdef->{$field}";
			$alias{lc "$mdef->{$field}"} = $target;
		}
		my $symbol = $units{$target}->{'symbol'};
		$alias{lc $symbol} = $target if defined $symbol && length $symbol;
	}
	foreach my $k (keys %units) {
		next unless $alias{lc $k};
		next if $alias{lc $k} ne $k;
		$alias{lc $k} = $k;
	}
	foreach my $k (keys %units) {
		$alias{lc $k} = $k unless defined $alias{lc $k};
	}
	%_DESIGN_UNITS = %units;
	%_DESIGN_UNIT_ALIAS = %alias;
	return \%_DESIGN_UNITS;
}

sub _design_units {
	return \%_DESIGN_UNITS if %_DESIGN_UNITS;
	return _design_units_build();
}

# Resolve a unit as a person may type it: the key (cm, ohm*m), a Measures key
# or alias (C, kpa, kph), a name/plural (centimetres) or a symbol. Returns
# (unit key, unit hash) or () when it names nothing the kernel knows.
sub design_unit_resolve {
	my ($raw, %opt) = @_;
	return () unless defined $raw && !ref $raw;
	$raw =~ s/^\s+|\s+$//g;
	return () unless length $raw;
	my $units = _design_units();
	if (exists $MEASURE_ALIAS{$raw} && length $MEASURE_ALIAS{$raw}) {
		my $key = $MEASURE_ALIAS{$raw};
		return ($key, $units->{$key}) if $units->{$key};
	}
	return ($raw, $units->{$raw}) if $units->{$raw};
	my $alias = \%_DESIGN_UNIT_ALIAS;
	return ($alias->{$raw}, $units->{ $alias->{$raw} }) if $alias->{$raw};
	my $low = lc $raw;
	if ($alias->{$low}) {
		my $key = $alias->{$low};
		return ($key, $units->{$key});
	}
	foreach my $k (sort keys %{$units}) {
		my $u = $units->{$k};
		foreach my $n ($k, $u->{'name'}, $u->{'plural'}, $u->{'symbol'}) {
			next unless defined $n && length $n;
			return ($k, $u) if lc($n) eq $low;
		}
	}
	if (!$opt{'no_measures'} && eval { \&Manager::measure_unit_resolve }) {
		my ($mkey, $mdef) = eval { &Manager::measure_unit_resolve($raw, _design_measure_units()) };
		if (defined $mkey && length $mkey && $alias->{$mkey}) {
			my $key = $alias->{$mkey};
			return ($key, $units->{$key});
		}
	}
	return ();
}

# Every unit the kernel knows, in a JSON-ready shape for the analysis panel.
# Each row carries the Measures catalogue key when the house already names it.
sub design_units {
	my %opt = @_;
	my $units = _design_units();
	return {
		ok => 1,
		base => [ 'm', 'kg', 's', 'A', 'K' ],
		system => 'si',
		display => [ 'mm', 'cm', 'in' ],
		default_display => 'cm',
		units => { map {
			my $u = $units->{$_};
			$_ => {
				key => $u->{'key'},
				dim => [ @{ $u->{'dim'} } ],
				dim_name => $u->{'dim_name'},
				scale => $u->{'scale'},
				offset => $u->{'offset'},
				name => $u->{'name'},
				plural => $u->{'plural'},
				symbol => $u->{'symbol'},
				source => $u->{'source'},
				( defined $u->{'measure_key'} ? ( measure_key => $u->{'measure_key'} ) : () ),
			};
		} keys %{$units} },
	};
}

sub _design_dim_key {
	my ($dim) = @_;
	return ref $dim eq 'ARRAY' ? join(',', @{$dim}) : '';
}

sub _design_dim_name {
	my ($dim) = @_;
	my $key = _design_dim_key($dim);
	foreach my $name (sort keys %DIM) {
		return $name if _design_dim_key($DIM{$name}) eq $key;
	}
	return $key;
}

sub _design_dim_ok {
	my ($same) = @_;
	return ref $same eq 'ARRAY' && scalar(@{$same}) == 5;
}

# A quantity: { ok, value, unit, si, dim, display }. Value is in `unit`, si is
# the SI base value (m, kg, s, A, K), dim is the five-vector.
sub design_quantity {
	my ($value, $unit) = @_;
	$unit = '1' unless defined $unit;
	my ($key, $def) = design_unit_resolve($unit);
	return { ok => 0, error => 'unknown_unit', unit => "$unit", message => "unknown unit '$unit'" }
		unless defined $key && $def;
	return { ok => 0, error => 'not_a_number', message => 'quantity value must be a number' }
		if !defined $value || ref $value || $value !~ /\A[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/;
	my $v = $value + 0;
	my $si = $v * $def->{'scale'} + $def->{'offset'};
	my $q = {
		ok => 1,
		value => $v,
		unit => $key,
		si => $si,
		dim => [ @{ $def->{'dim'} } ],
		dim_name => $def->{'dim_name'},
	};
	$q->{'display'} = _design_fmt_quantity($q);
	return $q;
}

sub _as_quantity {
	my ($raw) = @_;
	return { ok => 0, error => 'no_quantity', message => 'no quantity given' } unless defined $raw;
	if (ref $raw eq 'HASH') {
		if (_design_dim_ok($raw->{'dim'}) && defined $raw->{'si'} && !ref $raw->{'si'} && $raw->{'si'} =~ /\A[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/) {
			my $unit = defined $raw->{'unit'} ? $raw->{'unit'} : '1';
			my ($key, $def) = design_unit_resolve($unit);
			my $si = $raw->{'si'} + 0;
			my $q = {
				ok => 1,
				unit => (defined $key ? $key : $unit),
				si => $si,
				dim => [ @{ $raw->{'dim'} } ],
				dim_name => _design_dim_name($raw->{'dim'}),
			};
			if (defined $key && $def && _design_dim_key($def->{'dim'}) eq _design_dim_key($raw->{'dim'})) {
				$q->{'value'} = ($si - $def->{'offset'}) / $def->{'scale'};
			}
			else {
				$q->{'value'} = $si;
			}
			$q->{'display'} = _design_fmt_quantity($q);
			return $q;
		}
		if (defined $raw->{'value'} && defined $raw->{'unit'}) {
			return design_quantity($raw->{'value'}, $raw->{'unit'});
		}
		return { ok => 0, error => 'bad_quantity', message => 'not a quantity' };
	}
	if (!ref $raw && $raw =~ /\A[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/) {
		return design_quantity($raw + 0, '1');
	}
	return { ok => 0, error => 'bad_quantity', message => 'not a quantity' };
}

sub _q_with_dim {
	my ($si, $dim, $unit) = @_;
	my ($key, $def) = defined $unit ? design_unit_resolve($unit) : ();
	if (!$key || !$def || _design_dim_key($def->{'dim'}) ne _design_dim_key($dim)) {
		($key, $def) = _design_unit_for_dim($dim);
	}
	my $q = {
		ok => 1,
		unit => $key,
		si => $si + 0,
		dim => [ @{ $dim } ],
		dim_name => _design_dim_name($dim),
	};
	$q->{'value'} = ($si - $def->{'offset'}) / $def->{'scale'};
	$q->{'display'} = _design_fmt_quantity($q);
	return $q;
}

# Pick a display unit for a dimension: the design's display unit for length
# (mm, cm or in; default cm), else the first kernel unit of that dimension.
sub _design_unit_for_dim {
	my ($dim, $display_unit) = @_;
	my $key = _design_dim_key($dim);
	my $units = _design_units();
	if ($key eq _design_dim_key($DIM{'LEN'}) && defined $display_unit) {
		my ($du, $dd) = design_unit_resolve($display_unit);
		return ($du, $dd) if $du && $dd && $key eq _design_dim_key($dd->{'dim'});
	}
	foreach my $def (@UNIT_DEFS) {
		my ($u, $dimkey) = @{$def};
		next unless _design_dim_key($DIM{$dimkey}) eq $key;
		return ($u, $units->{$u});
	}
	return ('1', $units->{'1'});
}

sub design_quantity_convert {
	my ($qty, $to_unit) = @_;
	my $q = _as_quantity($qty);
	return $q unless $q->{'ok'};
	my ($key, $def) = design_unit_resolve($to_unit);
	return { ok => 0, error => 'unknown_unit', message => "unknown unit '$to_unit'" } unless defined $key && $def;
	if (_design_dim_key($def->{'dim'}) ne _design_dim_key($q->{'dim'})) {
		return {
			ok => 0,
			error => 'dimension_mismatch',
			from => _design_dim_name($q->{'dim'}),
			to => _design_dim_name($def->{'dim'}),
			message => 'cannot convert ' . _design_dim_name($q->{'dim'}) . ' to ' . $def->{'dim_name'},
		};
	}
	my $value = ($q->{'si'} - $def->{'offset'}) / $def->{'scale'};
	my $out = {
		ok => 1,
		value => $value + 0,
		unit => $key,
		si => $q->{'si'} + 0,
		dim => [ @{ $q->{'dim'} } ],
		dim_name => $q->{'dim_name'},
	};
	$out->{'display'} = _design_fmt_quantity($out);
	return $out;
}

sub _design_number_text {
	my ($v, $decimals) = @_;
	$decimals = 3 unless defined $decimals;
	$v = 0 if !defined $v || $v == 0;
	return '0' if $v == 0;
	my $abs = abs $v;
	if ($abs >= 1e9 || $abs < 1e-6) {
		my $s = sprintf('%.4e', $v);
		$s =~ s/0+e/ e/;
		$s =~ s/e\+?/e/;
		return $s;
	}
	my $s = sprintf("%.${decimals}f", $v);
	$s =~ s/0+$//;
	$s =~ s/\.$//;
	$s = '0' if $s eq '-0' || $s eq '';
	return $s;
}

sub _design_fmt_quantity {
	my ($q, $decimals) = @_;
	return '' unless ref $q eq 'HASH';
	my $num = _design_number_text($q->{'value'}, $decimals);
	my $unit = defined $q->{'unit'} ? $q->{'unit'} : '1';
	return ($unit eq '1' || $unit eq '') ? $num : "$num $unit";
}

sub design_quantity_format {
	my ($qty, %opt) = @_;
	my $q = _as_quantity($qty);
	return '' unless $q->{'ok'};
	return _design_fmt_quantity($q, $opt{'decimals'});
}

1;

# ---- expressions ----------------------------------------------------------
# Hand-written tokenizer and recursive-descent parser: numbers with a unit
# literal ("12 cm", "2.5 kg/m3", "9.81 m/s2"), named parameters, the usual
# arithmetic with dimension checks on + - * / ^, and a few functions
# (sqrt, abs, min, max, round, floor, ceil, sin, cos, tan, atan, log, exp).
# A formula may never mix dimensions: 1 m + 1 kg is refused.

my %DESIGN_FUNCTIONS = map { $_ => 1 } qw(sqrt abs min max round floor ceil sin cos tan atan log exp);
my %DESIGN_CONSTANTS = (
	pi => 3.141592653589793,
	PI => 3.141592653589793,
	e  => 2.718281828459045,
);

sub _design_arith_ok {
	my ($v) = @_;
	return 0 if !defined $v || ref $v;
	return 0 if $v =~ /nan|inf/i;
	return 1;
}

sub _design_tokenize {
	my ($expr, $units, $aliases) = @_;
	my %seen;
	my @unit_names = sort { length($b) <=> length($a) }
		grep { $_ ne '1' && !$seen{$_}++ } (keys %{$units}, keys %{$aliases});
	my @tokens;
	my $len = length $expr;
	my $pos = 0;
	while ($pos < $len) {
		my $rest = substr($expr, $pos);
		if ($rest =~ /\A(\s+)/) { $pos += length $1; next; }
		if ($rest =~ /\A((?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?)/) {
			my $num = $1;
			$pos += length $num;
			push @tokens, { type => 'num', value => $num + 0 };
			my $p2 = $pos;
			$p2++ while $p2 < $len && substr($expr, $p2, 1) =~ /\s/;
			my $tail = substr($expr, $p2);
			foreach my $uname (@unit_names) {
				next unless substr($tail, 0, length $uname) eq $uname;
				my $after = substr($tail, length $uname, 1);
				next if defined $after && $after =~ /[A-Za-z0-9_]/;
				push @tokens, { type => 'unit', value => $uname };
				$pos = $p2 + length $uname;
				last;
			}
			next;
		}
		if ($rest =~ /\A([A-Za-z_][A-Za-z0-9_]*)/) {
			my $id = $1;
			$pos += length $id;
			push @tokens, { type => 'ident', value => $id };
			next;
		}
		if ($rest =~ /\A(.)/) {
			my $ch = $1;
			if ($ch =~ /[+\-*\/^(),]/) {
				push @tokens, { type => 'op', value => $ch };
				$pos++;
				next;
			}
			return { ok => 0, error => 'bad_token', message => "unexpected character '$ch' in expression" };
		}
	}
	return { ok => 1, tokens => \@tokens };
}

sub _design_read_param_names {
	my ($expr) = @_;
	my $tok = _design_tokenize($expr, _design_units(), \%_DESIGN_UNIT_ALIAS);
	return [] unless $tok->{'ok'};
	my @names;
	my $tokens = $tok->{'tokens'};
	for my $i (0 .. $#{$tokens}) {
		my $t = $tokens->[$i];
		next unless $t->{'type'} eq 'ident';
		my $next = $tokens->[$i + 1];
		next if $next && $next->{'type'} eq 'op' && $next->{'value'} eq '(';
		next if $DESIGN_CONSTANTS{$t->{'value'}};
		push @names, $t->{'value'};
	}
	my %seen;
	return [ grep { !$seen{$_}++ } @names ];
}

# Evaluate an expression against evaluated parameters. ctx is a hash of name
# => quantity (a design_quantity or design_params_eval entry). Returns
# { ok, value, unit, si, dim, dim_name, display } or { ok:0, error, message }.
sub _design_err {
	my ($s, $fallback) = @_;
	$s = $fallback unless defined $s && length "$s";
	if ($s =~ /\A([a-z_]+):\s*(.*)\z/s) {
		return { ok => 0, error => $1, message => $2 };
	}
	return { ok => 0, error => 'bad_expression', message => "$s" };
}

sub design_expression_eval {
	my ($expr, $ctx, %opt) = @_;
	$ctx = {} unless ref $ctx eq 'HASH';
	if (!defined $expr || ref $expr) {
		return { ok => 0, error => 'empty_expression', message => 'expression must be text' };
	}
	$expr =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'empty_expression', message => 'empty expression' } unless length $expr;
	return { ok => 0, error => 'expression_too_long', message => 'expression is too long' } if length $expr > 2000;
	my $units = _design_units();
	my $tok = _design_tokenize($expr, $units, \%_DESIGN_UNIT_ALIAS);
	return $tok unless $tok->{'ok'};
	my $tokens = $tok->{'tokens'};
	return { ok => 0, error => 'empty_expression', message => 'empty expression' } unless scalar @{$tokens};
	return { ok => 0, error => 'expression_too_complex', message => 'too many tokens' } if scalar @{$tokens} > 500;

	my %param_ctx;
	foreach my $name (keys %{$ctx}) {
		my $q = _as_quantity($ctx->{$name});
		next unless $q->{'ok'};
		$param_ctx{$name} = { si => $q->{'si'}, dim => [ @{ $q->{'dim'} } ], unit => $q->{'unit'} };
	}

	my $pos = 0;
	my $depth = 0;
	my $error;
	my $dim_zero = [ 0, 0, 0, 0, 0 ];

	my $dim_eq = sub { _design_dim_key($_[0]) eq _design_dim_key($_[1]) };
	my $dim_add = sub {
		my ($a, $b, $sign) = @_;
		$sign = 1 unless defined $sign;
		return [ map { $a->[$_] + $sign * $b->[$_] } 0 .. 4 ];
	};
	my $mk = sub {
		my ($si, $dim, $unit) = @_;
		$si = 0 if !defined $si;
		return undef unless _design_arith_ok($si);
		return { si => $si, dim => [ @{$dim} ], unit => $unit };
	};

	my $peek = sub { return $tokens->[$pos] };
	my $take = sub { return $tokens->[$pos++] };
	my $is_op = sub {
		my ($ch) = @_;
		my $t = $tokens->[$pos];
		return $t && $t->{'type'} eq 'op' && $t->{'value'} eq $ch;
	};

	my ($parse_expr, $parse_term, $parse_unary, $parse_power, $parse_primary);
	$parse_expr = sub {
		my $left = $parse_term->();
		return undef unless defined $left;
		while (1) {
			my $t = $peek->();
			last unless $t && $t->{'type'} eq 'op' && ($t->{'value'} eq '+' || $t->{'value'} eq '-');
			$take->();
			my $right = $parse_term->();
			return undef unless defined $right;
			if (!$dim_eq->($left->{'dim'}, $right->{'dim'})) {
				$error = 'dimension_mismatch: cannot ' . ($t->{'value'} eq '+' ? 'add' : 'subtract') . ' '
					. _design_dim_name($left->{'dim'}) . ' and ' . _design_dim_name($right->{'dim'});
				return undef;
			}
			my $si = $t->{'value'} eq '+' ? $left->{'si'} + $right->{'si'} : $left->{'si'} - $right->{'si'};
			my $unit = defined $left->{'unit'} ? $left->{'unit'} : $right->{'unit'};
			$left = $mk->($si, $left->{'dim'}, $unit);
			return undef unless defined $left;
		}
		return $left;
	};
	$parse_term = sub {
		my $left = $parse_unary->();
		return undef unless defined $left;
		while (1) {
			my $t = $peek->();
			last unless $t && $t->{'type'} eq 'op' && ($t->{'value'} eq '*' || $t->{'value'} eq '/');
			$take->();
			my $right = $parse_unary->();
			return undef unless defined $right;
			if ($t->{'value'} eq '*') {
				$left = $mk->($left->{'si'} * $right->{'si'}, $dim_add->($left->{'dim'}, $right->{'dim'}), undef);
			}
			else {
				if ($right->{'si'} == 0) {
					$error = 'division_by_zero: a formula cannot divide by zero';
					return undef;
				}
				$left = $mk->($left->{'si'} / $right->{'si'}, $dim_add->($left->{'dim'}, $right->{'dim'}, -1), undef);
			}
			return undef unless defined $left;
		}
		return $left;
	};
	$parse_unary = sub {
		if ($depth++ > 60) { $depth--; $error = 'expression_too_complex: nested too deeply'; return undef; }
		my $t = $peek->();
		my $neg = 0;
		if ($t && $t->{'type'} eq 'op' && ($t->{'value'} eq '-' || $t->{'value'} eq '+')) {
			$neg = 1 if $t->{'value'} eq '-';
			$take->();
		}
		my $v = $parse_power->();
		$depth--;
		return undef unless defined $v;
		if ($neg) {
			$v = $mk->(-$v->{'si'}, $v->{'dim'}, $v->{'unit'});
		}
		return $v;
	};
	$parse_power = sub {
		my $base = $parse_primary->();
		return undef unless defined $base;
		if ($is_op->('^')) {
			$take->();
			my $exp = $parse_unary->();
			return undef unless defined $exp;
			if (_design_dim_key($exp->{'dim'}) ne _design_dim_key($dim_zero)) {
				$error = 'dimension_mismatch: an exponent must be dimensionless';
				return undef;
			}
			my $e = $exp->{'si'};
			my $is_int = abs($e - int($e + ($e < 0 ? -0.5 : 0.5))) < 1e-9;
			my $dim_zero_base = _design_dim_key($base->{'dim'}) eq _design_dim_key($dim_zero);
			if (!$is_int && !$dim_zero_base) {
				$error = 'dimension_mismatch: a dimensioned value may only take an integer power (use sqrt)';
				return undef;
			}
			my $new_dim = $is_int ? [ map { $_ * int($e + ($e < 0 ? -0.5 : 0.5)) } @{ $base->{'dim'} } ] : [ @{ $base->{'dim'} } ];
			if (!$is_int && $base->{'si'} < 0) {
				$error = 'math_domain: negative base with a fractional power';
				return undef;
			}
			my $si = $base->{'si'} ** $e;
			$base = $mk->($si, $new_dim, undef);
			return undef unless defined $base;
		}
		return $base;
	};
	$parse_primary = sub {
		my $t = $take->();
		return undef unless $t;
		if ($t->{'type'} eq 'num') {
			my $next = $peek->();
			if ($next && $next->{'type'} eq 'unit') {
				$take->();
				my ($key, $def) = design_unit_resolve($next->{'value'});
				if (!$key || !$def) {
					$error = "unknown_unit: unknown unit '$next->{'value'}'";
					return undef;
				}
				my $si = $t->{'value'} * $def->{'scale'} + $def->{'offset'};
				return $mk->($si, $def->{'dim'}, $key);
			}
			return $mk->($t->{'value'}, $dim_zero, undef);
		}
		if ($t->{'type'} eq 'ident') {
			my $name = $t->{'value'};
			if ($is_op->('(')) {
				$take->();
				my @args;
				unless ($is_op->(')')) {
					while (1) {
						my $a = $parse_expr->();
						if (!defined $a) { $error ||= "bad_arguments: could not read arguments to $name()"; return undef; }
						push @args, $a;
						if ($is_op->(',')) { $take->(); next; }
						last;
					}
				}
				unless ($is_op->(')')) {
					$error = "bad_arguments: expected ) after $name(...)";
					return undef;
				}
				$take->();
				my $fn = lc $name;
				if (!$DESIGN_FUNCTIONS{$fn}) {
					$error = "unknown_function: unknown function '$name'";
					return undef;
				}
				if ($fn eq 'sqrt') {
					if (scalar @args != 1) { $error = 'bad_arguments: sqrt takes one argument'; return undef; }
					my $a = $args[0];
					my $d = $a->{'dim'};
					my @half;
					foreach my $v (@{$d}) {
						if ($v % 2 != 0) { $error = 'dimension_mismatch: sqrt needs even dimensions'; return undef; }
						push @half, $v / 2;
					}
					if ($a->{'si'} < 0) { $error = 'math_domain: sqrt of a negative value'; return undef; }
					return $mk->(sqrt($a->{'si'}), \@half, undef);
				}
				if ($fn eq 'abs') {
					if (scalar @args != 1) { $error = 'bad_arguments: abs takes one argument'; return undef; }
					return $mk->(abs($args[0]->{'si'}), $args[0]->{'dim'}, $args[0]->{'unit'});
				}
				if ($fn eq 'min' || $fn eq 'max') {
					if (scalar @args != 2) { $error = "bad_arguments: $fn takes two arguments"; return undef; }
					my ($a, $b) = @args;
					if (!$dim_eq->($a->{'dim'}, $b->{'dim'})) {
						$error = "dimension_mismatch: $fn needs matching dimensions";
						return undef;
					}
					my $pick = ($fn eq 'min') ? ($a->{'si'} <= $b->{'si'} ? $a : $b) : ($a->{'si'} >= $b->{'si'} ? $a : $b);
					return $mk->($pick->{'si'}, $pick->{'dim'}, $pick->{'unit'});
				}
				if ($fn eq 'round' || $fn eq 'floor' || $fn eq 'ceil') {
					if (scalar @args < 1 || scalar @args > 2) { $error = "bad_arguments: $fn takes one or two arguments"; return undef; }
					my $a = $args[0];
					my $step = 1;
					if (scalar @args == 2) {
						my $arg = $args[1];
						if (!$dim_eq->($arg->{'dim'}, $a->{'dim'})) {
							$error = "dimension_mismatch: $fn step must match the value's dimension";
							return undef;
						}
						$step = $arg->{'si'};
						$step = 1 unless $step;
					}
					my $x = $a->{'si'} / $step;
					my $r = $fn eq 'floor' ? int($x >= 0 ? $x : $x - 1) : $fn eq 'ceil' ? int($x <= 0 ? $x : $x + 1) : int($x + ($x < 0 ? -0.5 : 0.5));
					return $mk->($r * $step, $a->{'dim'}, $a->{'unit'});
				}
				if ($fn eq 'sin' || $fn eq 'cos' || $fn eq 'tan' || $fn eq 'atan') {
					if (scalar @args != 1) { $error = "bad_arguments: $fn takes one argument"; return undef; }
					my $a = $args[0];
					if (_design_dim_key($a->{'dim'}) ne _design_dim_key($dim_zero)) {
						$error = "dimension_mismatch: $fn needs a dimensionless angle";
						return undef;
					}
					my $r = $fn eq 'sin' ? sin($a->{'si'}) : $fn eq 'cos' ? cos($a->{'si'}) : $fn eq 'tan' ? sin($a->{'si'}) / cos($a->{'si'}) : atan2($a->{'si'}, 1);
					return $mk->($r, $dim_zero, undef);
				}
				if ($fn eq 'log' || $fn eq 'exp') {
					if (scalar @args != 1) { $error = "bad_arguments: $fn takes one argument"; return undef; }
					my $a = $args[0];
					if (_design_dim_key($a->{'dim'}) ne _design_dim_key($dim_zero)) {
						$error = "dimension_mismatch: $fn needs a dimensionless argument";
						return undef;
					}
					my $r;
					if ($fn eq 'log') {
						if ($a->{'si'} <= 0) { $error = 'math_domain: log of a non-positive value'; return undef; }
						$r = log($a->{'si'});
					}
					else { $r = exp($a->{'si'}); }
					return $mk->($r, $dim_zero, undef);
				}
				$error = "unknown_function: unknown function '$name'";
				return undef;
			}
			if (exists $DESIGN_CONSTANTS{$name}) {
				return $mk->($DESIGN_CONSTANTS{$name}, $dim_zero, undef);
			}
			my $q = $param_ctx{$name};
			if (!$q) {
				$error = "unknown_name: '$name' is not a parameter";
				return undef;
			}
			return $mk->($q->{'si'}, $q->{'dim'}, $q->{'unit'});
		}
		if ($t->{'type'} eq 'op' && $t->{'value'} eq '(') {
			my $v = $parse_expr->();
			return undef unless defined $v;
			unless ($is_op->(')')) {
				$error = 'bad_expression: expected )';
				return undef;
			}
			$take->();
			return $v;
		}
		$error = 'bad_expression: unexpected ' . ($t->{'value'} // $t->{'type'});
		return undef;
	};

	my $result = $parse_expr->();
	return _design_err($error, 'could not read the expression') unless defined $result;
	if ($pos < scalar @{$tokens}) {
		my $t = $tokens->[$pos];
		return _design_err('bad_expression: unexpected ' . ($t->{'value'} // $t->{'type'}) . ' after the expression');
	}
	my ($key, $def) = design_unit_resolve($result->{'unit'} // '');
	if (!$key || !$def || _design_dim_key($def->{'dim'}) ne _design_dim_key($result->{'dim'})) {
		($key, $def) = _design_unit_for_dim($result->{'dim'}, $opt{'display_unit'});
	}
	my $q = {
		ok => 1,
		si => $result->{'si'} + 0,
		dim => [ @{ $result->{'dim'} } ],
		dim_name => _design_dim_name($result->{'dim'}),
		unit => $key,
	};
	$q->{'value'} = ($q->{'si'} - $def->{'offset'}) / $def->{'scale'};
	$q->{'display'} = _design_fmt_quantity($q);
	return $q;
}

1;

# ---- named parameters -----------------------------------------------------
# A parameter is { value, unit } or { expr, unit }; an expression may reference
# other parameters. design_params_eval resolves every parameter in dependency
# order (refusing cycles) and answers the quantity of each.

sub _design_params_hash {
	my ($doc) = @_;
	return {} unless ref $doc eq 'HASH';
	return $doc->{'params'} if ref $doc->{'params'} eq 'HASH';
	return $doc;
}

sub _design_param_resolve {
	my ($name, $params, $cache, $visiting, $errors, $display_unit) = @_;
	return $cache->{$name} if defined $cache->{$name};
	if ($visiting->{$name}) {
		push @{$errors}, { name => $name, error => 'cycle_detected', message => "parameter '$name' depends on itself" };
		return undef;
	}
	$visiting->{$name} = 1;
	my $spec = $params->{$name};
	$spec = { value => $spec, unit => '1' } if !ref $spec && defined $spec;
	$spec = {} unless ref $spec eq 'HASH';
	my $q;
	if (defined $spec->{'expr'} && !ref $spec->{'expr'} && length "$spec->{'expr'}") {
		my $deps = _design_read_param_names("$spec->{'expr'}");
		my %ctx;
		foreach my $dep (@{$deps}) {
			next unless exists $params->{$dep};
			_design_param_resolve($dep, $params, $cache, $visiting, $errors, $display_unit);
			$ctx{$dep} = $cache->{$dep} if $cache->{$dep};
		}
		my $ev = design_expression_eval("$spec->{'expr'}", \%ctx, display_unit => $display_unit);
		if (!$ev->{'ok'}) {
			push @{$errors}, { name => $name, error => $ev->{'error'}, message => $ev->{'message'} };
		}
		else {
			$q = $ev;
			if (defined $spec->{'unit'} && !ref $spec->{'unit'} && length "$spec->{'unit'}") {
				my $conv = design_quantity_convert($q, "$spec->{'unit'}");
				if ($conv->{'ok'}) { $q = $conv; }
				else {
					push @{$errors}, { name => $name, error => $conv->{'error'}, message => $conv->{'message'} };
					$q = undef;
				}
			}
		}
	}
	elsif (defined $spec->{'value'}) {
		my $unit = defined $spec->{'unit'} && !ref $spec->{'unit'} ? "$spec->{'unit'}" : '1';
		$q = design_quantity($spec->{'value'}, $unit);
		if (!$q->{'ok'}) {
			push @{$errors}, { name => $name, error => $q->{'error'}, message => $q->{'message'} };
			$q = undef;
		}
	}
	else {
		push @{$errors}, { name => $name, error => 'empty_param', message => "parameter '$name' has neither a value nor an expression" };
	}
	delete $visiting->{$name};
	if ($q) {
		$q->{'name'} = $name;
		$q->{'expr'} = "$spec->{'expr'}" if defined $spec->{'expr'};
		$q->{'display'} = _design_fmt_quantity($q);
		$cache->{$name} = $q;
	}
	return $q;
}

sub design_params_eval {
	my ($doc, %opt) = @_;
	my $params = _design_params_hash($doc);
	my $display_unit = $opt{'display_unit'};
	if (!defined $display_unit && ref $doc eq 'HASH' && ref $doc->{'units'} eq 'HASH') {
		$display_unit = $doc->{'units'}{'display'};
	}
	my (%cache, %visiting, @errors);
	foreach my $name (sort keys %{$params}) {
		_design_param_resolve($name, $params, \%cache, \%visiting, \@errors, $display_unit);
	}
	return {
		ok => (scalar @errors ? 0 : 1),
		params => \%cache,
		errors => \@errors,
	};
}

# Set (or replace) one named parameter. An expression wins over a value when
# both are given. The candidate parameter set is evaluated first: an invalid
# parameter leaves the document untouched. On success, every derived value
# whose input expressions mention the parameter is marked stale.
sub design_param_set {
	my ($doc, $name, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	return { ok => 0, error => 'bad_param_name', message => 'a parameter name is a letter or _ followed by letters, digits or _' }
		unless defined $name && !ref $name && $name =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
	my $params = _design_params_hash($doc);
	my %candidate;
	foreach my $k (keys %{$params}) {
		my $spec = $params->{$k};
		$candidate{$k} = ref $spec eq 'HASH' ? { %{$spec} } : $spec;
	}
	my $spec = {};
	if (defined $opt{'expr'} && !ref $opt{'expr'} && length "$opt{'expr'}") {
		$spec->{'expr'} = "$opt{'expr'}";
		$spec->{'unit'} = "$opt{'unit'}" if defined $opt{'unit'} && !ref $opt{'unit'} && length "$opt{'unit'}";
	}
	else {
		return { ok => 0, error => 'missing_value', message => "parameter '$name' needs a value, a unit or an expression" }
			unless defined $opt{'value'};
		$spec->{'value'} = ref $opt{'value'} ? undef : $opt{'value'};
		my $unit = defined $opt{'unit'} && !ref $opt{'unit'} && length "$opt{'unit'}" ? "$opt{'unit'}"
			: (ref $params->{$name} eq 'HASH' && defined $params->{$name}{'unit'} ? $params->{$name}{'unit'} : '1');
		$spec->{'unit'} = $unit;
	}
	my $display_unit = ref $doc->{'units'} eq 'HASH' ? $doc->{'units'}{'display'} : undef;
	my $probe = { %{$doc}, params => { %candidate, $name => $spec } };
	my $eval = design_params_eval($probe, display_unit => $display_unit);
	my $mine = ref $eval->{'params'} eq 'HASH' ? $eval->{'params'}{$name} : undef;
	if (!$mine) {
		my ($err) = grep { ($_->{'name'} // '') eq $name } @{ $eval->{'errors'} || [] };
		return {
			ok => 0,
			error => ($err ? $err->{'error'} : 'invalid_param'),
			message => ($err ? $err->{'message'} : "parameter '$name' could not be evaluated"),
			errors => $eval->{'errors'},
		};
	}
	$doc->{'params'} = { %candidate, $name => $spec };
	my $stale = [];
	my $derived = ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
	foreach my $id (sort keys %{$derived}) {
		my $rec = $derived->{$id};
		next unless ref $rec eq 'HASH';
		my $hit = 0;
		my $exprs = ref $rec->{'input_exprs'} eq 'HASH' ? $rec->{'input_exprs'} : {};
		foreach my $v (values %{$exprs}) {
			next if ref $v;
			$hit = 1 if defined $v && $v =~ /\b\Q$name\E\b/;
		}
		if ($hit) {
			$rec->{'stale'} = 1;
			$rec->{'stale_reason'} = "parameter '$name' changed";
			push @{$stale}, $id;
		}
	}
	return {
		ok => 1,
		param => $mine,
		params => $eval->{'params'},
		errors => $eval->{'errors'},
		stale => $stale,
		document => $doc,
	};
}

1;

# ---- analysis registry and model primitives -------------------------------
# The general, product-neutral primitives declared in docs/design-roadmap.md
# 4.4 and pinned in lib/JawnOS/Domain/Design.pm (@DESIGN_PRIMITIVES): mass_cg,
# dc_power, dc_circuit, beam_deflection, lumped_thermal, longitudinal_motion,
# acoustic, geometry, graph_flow. A pack maps its parameters to these; adding a
# pack is not a kernel change. Every primitive declares its inputs in set units,
# its outputs in set units and the assumptions its numbers rest on.

my @DESIGN_ANALYSIS_ORDER = qw(
	mass_cg dc_power dc_circuit beam_deflection lumped_thermal
	longitudinal_motion route_motion acoustic geometry graph_flow
);

sub _design_item_trim {
	my ($s) = @_;
	$s = '' unless defined $s && !ref $s;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _design_eval_input {
	my ($spec, $raw, $ctx, %opt) = @_;
	my $kind = $spec->{'kind'} || 'scalar';
	my $name = $spec->{'name'};
	if ($kind ne 'scalar') {
		my $text = ref $raw eq 'ARRAY' ? join('; ', grep { defined && !ref } @{$raw})
			: (defined $raw && !ref $raw ? "$raw" : '');
		return { ok => 1, kind => $kind, text => $text };
	}
	if (!defined $raw) {
		if (defined $spec->{'default'}) { $raw = $spec->{'default'}; }
		else { return { ok => 0, error => 'missing_input', message => "missing input '$name'" }; }
	}
	my $q;
	if (ref $raw eq 'HASH' && defined $raw->{'value'} && defined $raw->{'unit'}) {
		$q = design_quantity($raw->{'value'}, $raw->{'unit'});
	}
	elsif (ref $raw eq 'HASH' && defined $raw->{'si'} && ref $raw->{'dim'} eq 'ARRAY') {
		$q = _as_quantity($raw);
	}
	elsif (!ref $raw && $raw =~ /\A[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/) {
		$q = design_quantity($raw + 0, defined $spec->{'unit'} ? $spec->{'unit'} : '1');
	}
	elsif (!ref $raw) {
		$q = design_expression_eval("$raw", $ctx, display_unit => $opt{'display_unit'});
	}
	else {
		return { ok => 0, error => 'bad_input', message => "input '$name' is not readable" };
	}
	return { ok => 0, error => $q->{'error'}, message => ($q->{'message'} || "input '$name' is not valid") } unless $q->{'ok'};
	if (defined $spec->{'unit'}) {
		my $conv = design_quantity_convert($q, $spec->{'unit'});
		if (!$conv->{'ok'}) {
			return {
				ok => 0,
				error => 'dimension_mismatch',
				message => "input '$name' expects " . $spec->{'unit'} . ', got ' . ($q->{'display'} || $q->{'dim_name'} // 'a value of another dimension'),
			};
		}
		$q = $conv;
	}
	$q->{'expr'} = (!ref $raw ? "$raw" : undef);
	return { ok => 1, kind => 'scalar', qty => $q };
}

# Parse a list of "label: mass @ x, y, z" items for mass_cg.
sub _design_parse_mass_items {
	my ($text, $ctx, %opt) = @_;
	my @items;
	foreach my $part (split /;/, defined $text ? $text : '') {
		$part = _design_item_trim($part);
		next unless length $part;
		my ($mass_expr, $pos_expr) = split /\@/, $part, 2;
		$mass_expr = _design_item_trim($mass_expr);
		my $label = 'item';
		if ($mass_expr =~ /\A([^:]+):(.*)\z/s) {
			$label = _design_item_trim($1);
			$mass_expr = _design_item_trim($2);
		}
		my $mq = design_expression_eval($mass_expr, $ctx, display_unit => $opt{'display_unit'});
		return { ok => 0, error => 'bad_items', message => "item '$label': " . ($mq->{'message'} || 'mass is not valid') } unless $mq->{'ok'};
		my $mk = design_quantity_convert($mq, 'kg');
		return { ok => 0, error => 'dimension_mismatch', message => "item '$label' mass must be a mass (got " . ($mq->{'display'} || $mq->{'dim_name'}) . ')' }
			unless $mk->{'ok'};
		my @pos = (0, 0, 0);
		if (defined $pos_expr) {
			my @coords = split /,/, $pos_expr;
			for my $i (0 .. 2) {
				next unless defined $coords[$i];
				my $c = _design_item_trim($coords[$i]);
				next unless length $c;
				my $cq = design_expression_eval($c, $ctx, display_unit => $opt{'display_unit'});
				return { ok => 0, error => 'bad_items', message => "item '$label' position: " . ($cq->{'message'} || 'not valid') } unless $cq->{'ok'};
				my $cm = design_quantity_convert($cq, 'm');
				return { ok => 0, error => 'dimension_mismatch', message => "item '$label' position must be a length" } unless $cm->{'ok'};
				$pos[$i] = $cm->{'si'};
			}
		}
		push @items, { label => $label, mass => $mk->{'si'}, x => $pos[0], y => $pos[1], z => $pos[2] };
	}
	return { ok => 1, items => \@items };
}

sub _design_parse_points {
	my ($text, $ctx, %opt) = @_;
	my @points;
	foreach my $part (split /;/, defined $text ? $text : '') {
		$part = _design_item_trim($part);
		next unless length $part;
		my @fields = split /,/, $part;
		return { ok => 0, error => 'bad_points', message => 'a point needs x, y' } if scalar @fields < 2;
		my @xy;
		for my $i (0, 1) {
			my $q = design_expression_eval(_design_item_trim($fields[$i]), $ctx, display_unit => $opt{'display_unit'});
			return { ok => 0, error => 'bad_points', message => 'point: ' . ($q->{'message'} || 'not valid') } unless $q->{'ok'};
			my $m = design_quantity_convert($q, 'm');
			return { ok => 0, error => 'dimension_mismatch', message => 'a point coordinate must be a length (got ' . ($q->{'display'} || $q->{'dim_name'}) . ')' }
				unless $m->{'ok'};
			push @xy, $m->{'si'};
		}
		push @points, \@xy;
	}
	return { ok => 1, points => \@points };
}

sub _design_parse_edges {
	my ($text, $ctx, %opt) = @_;
	my @edges;
	foreach my $part (split /;/, defined $text ? $text : '') {
		$part = _design_item_trim($part);
		next unless length $part;
		my $cap_raw;
		my $core = $part;
		if ($core =~ /\A(.*?)\s*:\s*(.+)\z/s) {
			$core = _design_item_trim($1);
			$cap_raw = _design_item_trim($2);
		}
		return { ok => 0, error => 'bad_edges', message => "edge '$part' is not 'from -> to'" }
			unless $core =~ /\A([A-Za-z0-9_.-]+)\s*->\s*([A-Za-z0-9_.-]+)\z/;
		my ($from, $to) = ($1, $2);
		my ($cap_si, $cap_unit, $cap_dim) = (1, '1', $DIM{RATIO});
		if (defined $cap_raw && length $cap_raw) {
			my $cq = design_expression_eval($cap_raw, $ctx, display_unit => $opt{'display_unit'});
			return { ok => 0, error => 'bad_edges', message => "edge '$from -> $to' capacity: " . ($cq->{'message'} || 'not valid') } unless $cq->{'ok'};
			$cap_si = $cq->{'si'};
			$cap_unit = $cq->{'unit'} || '1';
			$cap_dim = $cq->{'dim'};
		}
		push @edges, { from => $from, to => $to, capacity_si => $cap_si, capacity_unit => $cap_unit,
			capacity_dim => $cap_dim, capacity_display => (defined $cap_raw && length $cap_raw ? $cap_raw : '1') };
	}
	return { ok => 1, edges => \@edges };
}

my %DESIGN_ANALYSES;

sub _design_analyses_init {
	return \%DESIGN_ANALYSES if %DESIGN_ANALYSES;
	my $dim0 = sub { _q_with_dim($_[0], $DIM{RATIO}, '1') };
	my $out = sub { my ($si, $dim, $unit) = @_; return _q_with_dim($si, $dim, $unit); };

	%DESIGN_ANALYSES = (
		mass_cg => {
			id => 'mass_cg',
			title => 'Mass and centre of gravity',
			inputs => [
				{ name => 'items', kind => 'items', description => 'Mass items: "label: mass @ x, y, z; ..." (each a quantity or parameter expression)' },
			],
			outputs => [
				{ name => 'mass', unit => 'kg', description => 'Total mass' },
				{ name => 'cg_x', unit => 'mm', description => 'Centre of gravity X' },
				{ name => 'cg_y', unit => 'mm', description => 'Centre of gravity Y' },
				{ name => 'cg_z', unit => 'mm', description => 'Centre of gravity Z' },
				{ name => 'item_count', unit => '1', description => 'Number of mass items' },
			],
			assumptions => [
				'Each item is a point mass at its stated centroid.',
				'Coordinates are in the design frame; the centre of gravity is the mass-weighted mean.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $ctx = $opt{'ctx'} || {};
				my $parsed = _design_parse_mass_items($in->{'items'}{'text'}, $ctx, display_unit => $opt{'display_unit'});
				return $parsed unless $parsed->{'ok'};
				my $items = $parsed->{'items'};
				return { ok => 0, error => 'no_items', message => 'mass_cg needs at least one item' } unless scalar @{$items};
				my ($total, $sx, $sy, $sz) = (0, 0, 0, 0);
				foreach my $it (@{$items}) {
					$total += $it->{'mass'};
					$sx += $it->{'mass'} * $it->{'x'};
					$sy += $it->{'mass'} * $it->{'y'};
					$sz += $it->{'mass'} * $it->{'z'};
				}
				return { ok => 0, error => 'zero_mass', message => 'total mass is zero' } if $total == 0;
				return {
					ok => 1,
					outputs => {
						mass => $out->($total, $DIM{MASS}, 'kg'),
						cg_x => $out->($sx / $total, $DIM{LEN}, 'mm'),
						cg_y => $out->($sy / $total, $DIM{LEN}, 'mm'),
						cg_z => $out->($sz / $total, $DIM{LEN}, 'mm'),
						item_count => $dim0->(scalar @{$items}),
					},
					notes => [ 'Point-mass model: no inertia tensor.' ],
				};
			},
		},

		dc_power => {
			id => 'dc_power',
			title => 'DC power, energy and battery charge',
			inputs => [
				{ name => 'voltage', unit => 'V', description => 'Bus voltage' },
				{ name => 'current', unit => 'A', description => 'Load current' },
				{ name => 'duration', unit => 'h', description => 'Run time' },
			],
			outputs => [
				{ name => 'power', unit => 'W', description => 'Electrical power' },
				{ name => 'energy', unit => 'J', description => 'Energy delivered' },
				{ name => 'energy_wh', unit => 'Wh', description => 'Energy in watt-hours' },
				{ name => 'charge_ah', unit => 'Ah', description => 'Charge drawn in ampere-hours' },
			],
			assumptions => [
				'Constant voltage and current over the run: P = V * I, E = P * t.',
				'No converter loss unless an efficiency input is applied by the pack.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $v = $in->{'voltage'}{'qty'}{'si'};
				my $i = $in->{'current'}{'qty'}{'si'};
				my $t = $in->{'duration'}{'qty'}{'si'};
				my $p = $v * $i;
				my $e = $p * $t;
				return {
					ok => 1,
					outputs => {
						power => $out->($p, $DIM{POWER}, 'W'),
						energy => $out->($e, $DIM{ENERGY}, 'J'),
						energy_wh => $out->($e, $DIM{ENERGY}, 'Wh'),
						charge_ah => $out->($i * $t, $DIM{CHARGE}, 'Ah'),
					},
					notes => [],
				};
			},
		},

		dc_circuit => {
			id => 'dc_circuit',
			title => 'DC wire resistance, voltage drop and size',
			inputs => [
				{ name => 'length', unit => 'm', description => 'One-way wire length' },
				{ name => 'current', unit => 'A', description => 'Circuit current' },
				{ name => 'voltage', unit => 'V', description => 'Supply voltage' },
				{ name => 'wire_area', unit => 'mm2', description => 'Conductor cross-section' },
				{ name => 'resistivity', unit => 'ohm*m', default => '1.72e-8 ohm*m', description => 'Conductor resistivity (default copper)' },
				{ name => 'acceptable_drop_percent', unit => '%', default => '3 %', description => 'Allowed voltage drop as a percentage' },
			],
			outputs => [
				{ name => 'resistance', unit => 'ohm', description => 'Round-trip wire resistance' },
				{ name => 'voltage_drop', unit => 'V', description => 'Voltage drop at the load' },
				{ name => 'drop_percent', unit => '%', description => 'Voltage drop as a percentage of supply' },
				{ name => 'power_loss', unit => 'W', description => 'Power lost in the wire' },
				{ name => 'required_area', unit => 'mm2', description => 'Minimum cross-section to meet the allowed drop' },
			],
			assumptions => [
				'Round-trip wire length is twice the one-way length.',
				'Resistive drop only: no reactance, connector resistance or temperature rise.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $L = $in->{'length'}{'qty'}{'si'};
				my $I = $in->{'current'}{'qty'}{'si'};
				my $V = $in->{'voltage'}{'qty'}{'si'};
				my $A = $in->{'wire_area'}{'qty'}{'si'};
				my $rho = $in->{'resistivity'}{'qty'}{'si'};
				my $frac = $in->{'acceptable_drop_percent'}{'qty'}{'si'};
				return { ok => 0, error => 'bad_input', message => 'supply voltage and wire area must be positive' } if $V <= 0 || $A <= 0;
				return { ok => 0, error => 'bad_input', message => 'acceptable drop must be positive' } if $frac <= 0;
				my $R = $rho * (2 * $L) / $A;
				my $drop = $I * $R;
				my $pct = $drop / $V;
				my $req = $rho * (2 * $L) * $I / ($V * $frac);
				return {
					ok => 1,
					outputs => {
						resistance => $out->($R, $DIM{RESISTANCE}, 'ohm'),
						voltage_drop => $out->($drop, $DIM{VOLTAGE}, 'V'),
						drop_percent => $out->($pct, $DIM{RATIO}, '%'),
						power_loss => $out->($drop * $I, $DIM{POWER}, 'W'),
						required_area => $out->($req, $DIM{AREA}, 'mm2'),
					},
					notes => [],
				};
			},
		},

		beam_deflection => {
			id => 'beam_deflection',
			title => 'Beam deflection and moment (point load)',
			inputs => [
				{ name => 'load', unit => 'N', description => 'Point load' },
				{ name => 'span', unit => 'm', description => 'Beam span or cantilever length' },
				{ name => 'youngs_modulus', unit => 'Pa', default => '200 GPa', description => 'Material modulus (default steel)' },
				{ name => 'second_moment', unit => 'mm4', description => 'Second moment of area I' },
				{ name => 'support', kind => 'text', default => 'simply', description => 'simply (centre point load) or cantilever (end point load)' },
			],
			outputs => [
				{ name => 'deflection', unit => 'mm', description => 'Maximum deflection' },
				{ name => 'max_moment', unit => 'N*m', description => 'Maximum bending moment' },
				{ name => 'allowable_deflection', unit => 'mm', description => 'Advisory limit: span/240 simply, span/180 cantilever' },
			],
			assumptions => [
				'Linear elastic, small deflection, uniform section.',
				'Point load at mid-span (simply supported) or at the free end (cantilever).',
				'The deflection limit is advisory only; a qualified person sizes structural members.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $P = $in->{'load'}{'qty'}{'si'};
				my $L = $in->{'span'}{'qty'}{'si'};
				my $E = $in->{'youngs_modulus'}{'qty'}{'si'};
				my $Isec = $in->{'second_moment'}{'qty'}{'si'};
				my $support = lc _design_item_trim($in->{'support'}{'text'} || 'simply');
				return { ok => 0, error => 'bad_input', message => 'span, modulus and second moment must be positive' } if $L <= 0 || $E <= 0 || $Isec <= 0;
				my ($delta, $moment, $allow);
				if ($support eq 'cantilever') {
					$delta = $P * $L ** 3 / (3 * $E * $Isec);
					$moment = $P * $L;
					$allow = $L / 180;
				}
				elsif ($support eq 'simply' || $support eq 'simple' || $support eq 'simply_supported') {
					$delta = $P * $L ** 3 / (48 * $E * $Isec);
					$moment = $P * $L / 4;
					$allow = $L / 240;
				}
				else {
					return { ok => 0, error => 'bad_input', message => "unknown support '$support' (simply or cantilever)" };
				}
				return {
					ok => 1,
					outputs => {
						deflection => $out->($delta, $DIM{LEN}, 'mm'),
						max_moment => $out->($moment, $DIM{ENERGY}, 'N*m'),
						allowable_deflection => $out->($allow, $DIM{LEN}, 'mm'),
					},
					notes => [],
				};
			},
		},
	);
	_design_analyses_extra();
	return \%DESIGN_ANALYSES;
}

1;

sub _design_analyses_extra {
	my $dim0 = sub { _q_with_dim($_[0], $DIM{RATIO}, '1') };
	my $out = sub { my ($si, $dim, $unit) = @_; return _q_with_dim($si, $dim, $unit); };
	%DESIGN_ANALYSES = (
		%DESIGN_ANALYSES,

		lumped_thermal => {
			id => 'lumped_thermal',
			title => 'Lumped thermal rise',
			inputs => [
				{ name => 'power', unit => 'W', description => 'Heat dissipated' },
				{ name => 'thermal_resistance', unit => 'K/W', description => 'Junction/enclosure to ambient thermal resistance' },
				{ name => 'ambient', unit => 'degC', default => '25 degC', description => 'Ambient temperature' },
			],
			outputs => [
				{ name => 'temperature_rise', unit => 'K', description => 'Temperature rise above ambient' },
				{ name => 'surface_temp', unit => 'degC', description => 'Estimated temperature' },
			],
			assumptions => [
				'One thermal resistance to a constant ambient: steady state, no thermal mass.',
				'No radiation coupling or airflow; add airflow by lowering the resistance.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $P = $in->{'power'}{'qty'}{'si'};
				my $R = $in->{'thermal_resistance'}{'qty'}{'si'};
				my $amb = $in->{'ambient'}{'qty'}{'si'};
				my $rise = $P * $R;
				return {
					ok => 1,
					outputs => {
						temperature_rise => $out->($rise, $DIM{TEMP}, 'K'),
						surface_temp => $out->($amb + $rise, $DIM{TEMP}, 'degC'),
					},
					notes => [],
				};
			},
		},

		longitudinal_motion => {
			id => 'longitudinal_motion',
			title => 'Longitudinal motion: traction force and speed',
			inputs => [
				{ name => 'motor_power', unit => 'W', description => 'Power at the drive' },
				{ name => 'system_mass', unit => 'kg', description => 'Total moving mass' },
				{ name => 'grade_percent', unit => '%', default => '0 %', description => 'Climb grade, rise/run * 100' },
				{ name => 'efficiency', unit => '%', default => '100 %', description => 'Drivetrain efficiency' },
				{ name => 'rolling_coefficient', unit => '1', default => '0.012', description => 'Rolling resistance coefficient' },
			],
			outputs => [
				{ name => 'tractive_force', unit => 'N', description => 'Force at steady speed' },
				{ name => 'speed', unit => 'm/s', description => 'Steady speed on the grade' },
				{ name => 'speed_kmh', unit => 'km/h', description => 'Steady speed in km/h' },
			],
			assumptions => [
				'Steady speed, small slope: F = m * g * (Crr + grade), v = P * efficiency / F.',
				'No aerodynamic drag; g = 9.80665 m/s2.',
				'Tier 0 closed form, not a route simulation.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $P = $in->{'motor_power'}{'qty'}{'si'};
				my $m = $in->{'system_mass'}{'qty'}{'si'};
				my $grade = $in->{'grade_percent'}{'qty'}{'si'};
				my $eff = $in->{'efficiency'}{'qty'}{'si'};
				my $crr = $in->{'rolling_coefficient'}{'qty'}{'si'};
				my $F = $m * 9.80665 * ($crr + $grade);
				return { ok => 0, error => 'no_resistance', message => 'grade and rolling resistance leave no resistive force' } if $F <= 0;
				return { ok => 0, error => 'bad_input', message => 'motor power must be non-negative' } if $P < 0;
				my $v = $P * $eff / $F;
				return {
					ok => 1,
					outputs => {
						tractive_force => $out->($F, $DIM{FORCE}, 'N'),
						speed => $out->($v, $DIM{SPEED}, 'm/s'),
						speed_kmh => $out->($v, $DIM{SPEED}, 'km/h'),
					},
					notes => [],
				};
			},
		},

		route_motion => {
			id => 'route_motion',
			title => 'Longitudinal motion: route/grade profile (Tier 1)',
			inputs => [
				{ name => 'route', kind => 'text', description => 'Route segments: "distance_m, grade_percent; ..."' },
				{ name => 'system_mass', unit => 'kg', description => 'Total moving mass' },
				{ name => 'motor_power', unit => 'W', description => 'Power at the drive (electrical)' },
				{ name => 'efficiency', unit => '%', default => '100 %', description => 'Drivetrain efficiency' },
				{ name => 'rolling_coefficient', unit => '1', default => '0.012', description => 'Rolling resistance coefficient' },
				{ name => 'drag_area', unit => 'm2', default => '0 m2', description => 'Aerodynamic drag area Cd*A (0 = ignored)' },
				{ name => 'air_density', unit => 'kg/m3', default => '1.2 kg/m3', description => 'Air density' },
				{ name => 'speed_limit_kmh', unit => 'km/h', default => '0 km/h', description => 'Advisory speed cap (0 = none)' },
				{ name => 'battery_energy', unit => 'Wh', default => '0 Wh', description => 'Usable battery energy (0 = no range)' },
			],
			outputs => [
				{ name => 'distance_m', unit => 'm', description => 'Total route distance' },
				{ name => 'climb_m', unit => 'm', description => 'Total elevation gain' },
				{ name => 'time_s', unit => 's', description => 'Total travel time' },
				{ name => 'avg_speed_kmh', unit => 'km/h', description => 'Average speed over the route' },
				{ name => 'max_speed_kmh', unit => 'km/h', description => 'Highest segment speed' },
				{ name => 'energy_wh', unit => 'Wh', description => 'Electrical energy used' },
				{ name => 'range_km', unit => 'km', description => 'Range on the given battery energy (0 when none)' },
				{ name => 'segment_count', unit => '1', description => 'Number of route segments' },
			],
			assumptions => [
				'Steady speed on each segment: F = m*g*(Crr + grade) + 0.5*rho*CdA*v^2, v = P*efficiency/F.',
				'Small-slope approximation for grade (rise/run * 100); g = 9.80665 m/s2.',
				'Tier 1 lumped route profile: no acceleration, braking regeneration or thermal derating.',
				'Range = battery_energy / energy per km; 0 when no battery energy is given.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $text = defined $in->{'route'}{'text'} ? "$in->{'route'}{'text'}" : '';
				my $m = $in->{'system_mass'}{'qty'}{'si'};
				my $P = $in->{'motor_power'}{'qty'}{'si'};
				my $eff = $in->{'efficiency'}{'qty'}{'si'};
				my $crr = $in->{'rolling_coefficient'}{'qty'}{'si'};
				my $cda = $in->{'drag_area'}{'qty'}{'si'};
				my $rho = $in->{'air_density'}{'qty'}{'si'};
				my $limit_ms = $in->{'speed_limit_kmh'}{'qty'}{'si'};
				my $battery_wh = $in->{'battery_energy'}{'qty'}{'si'} / 3600;
				return { ok => 0, error => 'bad_input', message => 'system mass and motor power must be positive' } if !defined $m || $m <= 0 || !defined $P || $P <= 0;
				return { ok => 0, error => 'bad_input', message => 'efficiency must be between 0 and 100 percent' } if !defined $eff || $eff <= 0 || $eff > 1;
				my @segments;
				foreach my $part (split /[;\n]+/, $text) {
					$part = _design_item_trim($part);
					next unless length $part;
					my @fields = split /,/, $part;
					return { ok => 0, error => 'bad_route', message => "route segment '$part' needs distance_m, grade_percent" } if scalar @fields < 1 || scalar @fields > 2;
					my $dtxt = _design_item_trim($fields[0]);
					return { ok => 0, error => 'bad_route', message => "route distance '$dtxt' is not a number of metres" } unless $dtxt =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
					my $dist = 0 + $dtxt;
					return { ok => 0, error => 'bad_route', message => 'route segment distance must be positive' } unless $dist > 0;
					my $grade = 0;
					if (defined $fields[1]) {
						my $gtxt = _design_item_trim($fields[1]);
						$gtxt =~ s/%\s*\z//;
						$gtxt = _design_item_trim($gtxt);
						return { ok => 0, error => 'bad_route', message => "route grade '$fields[1]' is not a percentage" } unless $gtxt =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
						$grade = ( 0 + $gtxt ) / 100;
					}
					push @segments, [ $dist, $grade ];
				}
				return { ok => 0, error => 'bad_route', message => 'route has no segments' } unless scalar @segments;
				my $mech = $P * $eff;
				my ($dist_total, $time_total, $climb, $energy_j, $vmax) = ( 0, 0, 0, 0, 0 );
				foreach my $seg (@segments) {
					my ($dist, $grade) = @{$seg};
					my $F0 = $m * 9.80665 * ( $crr + $grade );
					return { ok => 0, error => 'no_resistance', message => 'a grade has no resistive force; add a speed limit or a positive grade' } if $F0 <= 0;
					my $a3 = ( $cda > 0 && $rho > 0 ) ? 0.5 * $rho * $cda : 0;
					my $v;
					if ( $a3 > 0 ) {
						my ( $lo, $hi ) = ( 0, 1 );
						$hi *= 2 while ( $a3 * $hi ** 3 + $F0 * $hi < $mech && $hi < 1e6 );
						for ( 1 .. 80 ) {
							my $mid = ( $lo + $hi ) / 2;
							if ( $a3 * $mid ** 3 + $F0 * $mid < $mech ) { $lo = $mid; } else { $hi = $mid; }
						}
						$v = ( $lo + $hi ) / 2;
					}
					else {
						$v = $mech / $F0;
					}
					$v = $limit_ms if $limit_ms > 0 && $v > $limit_ms;
					return { ok => 0, error => 'no_speed', message => 'the route segment has no steady speed' } if $v <= 0;
					my $t = $dist / $v;
					my $F = $F0 + $a3 * $v * $v;
					$dist_total += $dist;
					$time_total += $t;
					$climb += $dist * $grade;
					$energy_j += $F * $dist / $eff;
					$vmax = $v if $v > $vmax;
				}
				my $energy_wh = $energy_j / 3600;
				my $range_m = ( $battery_wh > 0 && $energy_j > 0 ) ? ( $battery_wh / $energy_wh ) * ( $dist_total / 1000 ) * 1000 : 0;
				my $avg_ms = $time_total > 0 ? $dist_total / $time_total : 0;
				return {
					ok => 1,
					outputs => {
						distance_m => $out->( $dist_total, $DIM{LEN}, 'm' ),
						climb_m => $out->( $climb, $DIM{LEN}, 'm' ),
						time_s => $out->( $time_total, $DIM{TIME}, 's' ),
						avg_speed_kmh => $out->( $avg_ms, $DIM{SPEED}, 'km/h' ),
						max_speed_kmh => $out->( $vmax, $DIM{SPEED}, 'km/h' ),
						energy_wh => $out->( $energy_j, $DIM{ENERGY}, 'Wh' ),
						range_km => $out->( $range_m, $DIM{LEN}, 'km' ),
						segment_count => $dim0->( scalar @segments ),
					},
					notes => [],
				};
			},
		},

		acoustic => {
			id => 'acoustic',
			title => 'Acoustic: Helmholtz port tuning',
			inputs => [
				{ name => 'cabinet_volume', unit => 'L', description => 'Enclosure internal volume' },
				{ name => 'port_area', unit => 'cm2', description => 'Port opening area' },
				{ name => 'port_length', unit => 'cm', description => 'Port physical length' },
				{ name => 'speed_of_sound', unit => 'm/s', default => '343 m/s', description => 'Speed of sound in air' },
				{ name => 'end_correction', unit => '1', default => '1.7', description => 'End correction as a multiple of the port radius' },
			],
			outputs => [
				{ name => 'tuning_hz', unit => 'Hz', description => 'Helmholtz resonance frequency' },
				{ name => 'port_radius', unit => 'mm', description => 'Equivalent circular port radius' },
				{ name => 'effective_length', unit => 'mm', description => 'Port length with the end correction' },
			],
			assumptions => [
				'Helmholtz resonator: f = (c / 2pi) * sqrt(A / (V * Leff)).',
				'Effective port length adds end_correction * radius.',
				'Volume excludes drivers and bracing; no port compression or damping.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $V = $in->{'cabinet_volume'}{'qty'}{'si'};
				my $A = $in->{'port_area'}{'qty'}{'si'};
				my $Lp = $in->{'port_length'}{'qty'}{'si'};
				my $c = $in->{'speed_of_sound'}{'qty'}{'si'};
				my $ec = $in->{'end_correction'}{'qty'}{'si'};
				return { ok => 0, error => 'bad_input', message => 'cabinet volume, port area and port length must be positive' } if $V <= 0 || $A <= 0 || $Lp <= 0;
				my $r = sqrt($A / 3.141592653589793);
				my $leff = $Lp + $ec * $r;
				my $f = ($c / (2 * 3.141592653589793)) * sqrt($A / ($V * $leff));
				return {
					ok => 1,
					outputs => {
						tuning_hz => $out->($f, $DIM{FREQ}, 'Hz'),
						port_radius => $out->($r, $DIM{LEN}, 'mm'),
						effective_length => $out->($leff, $DIM{LEN}, 'mm'),
					},
					notes => [],
				};
			},
		},

		geometry => {
			id => 'geometry',
			title => 'Geometry: polygon area, perimeter and prism volume',
			inputs => [
				{ name => 'points', kind => 'points', description => 'Polygon vertices: "x, y; x, y; ..." (each a length)' },
				{ name => 'height', unit => 'mm', default => '0 mm', description => 'Extrusion height for volume (0 = none)' },
			],
			outputs => [
				{ name => 'area', unit => 'mm2', description => 'Polygon area (shoelace)' },
				{ name => 'perimeter', unit => 'mm', description => 'Closed outline length' },
				{ name => 'volume', unit => 'mm3', description => 'Area * height' },
			],
			assumptions => [
				'Planar polygon, vertices in order; the shoelace formula gives the area.',
				'Extrusion is a straight prism of the given height.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $ctx = $opt{'ctx'} || {};
				my $parsed = _design_parse_points($in->{'points'}{'text'}, $ctx, display_unit => $opt{'display_unit'});
				return $parsed unless $parsed->{'ok'};
				my $pts = $parsed->{'points'};
				return { ok => 0, error => 'bad_points', message => 'a polygon needs at least three points' } if scalar @{$pts} < 3;
				my ($area2, $perim) = (0, 0);
				for my $i (0 .. $#{$pts}) {
					my $a = $pts->[$i];
					my $b = $pts->[($i + 1) % scalar @{$pts}];
					$area2 += $a->[0] * $b->[1] - $b->[0] * $a->[1];
					$perim += sqrt(($b->[0] - $a->[0]) ** 2 + ($b->[1] - $a->[1]) ** 2);
				}
				my $area = abs($area2) / 2;
				my $h = $in->{'height'}{'qty'}{'si'};
				$h = 0 if $h < 0;
				return {
					ok => 1,
					outputs => {
						area => $out->($area, $DIM{AREA}, 'mm2'),
						perimeter => $out->($perim, $DIM{LEN}, 'mm'),
						volume => $out->($area * $h, $DIM{VOLUME}, 'mm3'),
					},
					notes => [],
				};
			},
		},

		graph_flow => {
			id => 'graph_flow',
			title => 'Graph/flow: connectivity, loops and capacity',
			inputs => [
				{ name => 'nodes', kind => 'text', default => '', description => 'Node labels, comma separated (edge endpoints are added)' },
				{ name => 'edges', kind => 'edges', description => 'Directed edges: "a -> b: capacity; ..." (capacity optional)' },
				{ name => 'root', kind => 'text', default => '', description => 'Reachability root (default: first node)' },
			],
			outputs => [
				{ name => 'node_count', unit => '1', description => 'Nodes in the graph' },
				{ name => 'edge_count', unit => '1', description => 'Directed edges' },
				{ name => 'reachable_count', unit => '1', description => 'Nodes reachable from the root' },
				{ name => 'unreachable_count', unit => '1', description => 'Nodes not reachable from the root' },
				{ name => 'has_cycle', unit => '1', description => '1 when the directed graph contains a cycle' },
				{ name => 'total_capacity', description => 'Sum of edge capacities (first capacity unit)' },
			],
			assumptions => [
				'Directed graph; edges follow arrows for reachability and cycle checks.',
				'A self-loop counts as a cycle.',
				'Capacity is summed as a simple check, not a flow solve.',
			],
			version => 1,
			run => sub {
				my ($in, %opt) = @_;
				my $ctx = $opt{'ctx'} || {};
				my $parsed = _design_parse_edges($in->{'edges'}{'text'}, $ctx, display_unit => $opt{'display_unit'});
				return $parsed unless $parsed->{'ok'};
				my $edges = $parsed->{'edges'};
				my %vertices;
				foreach my $n (split /[,\s]+/, defined $in->{'nodes'}{'text'} ? $in->{'nodes'}{'text'} : '') {
					$n = _design_item_trim($n);
					$vertices{$n} = 1 if length $n;
				}
				my %adj;
				foreach my $e (@{$edges}) {
					$vertices{$e->{'from'}} = 1;
					$vertices{$e->{'to'}} = 1;
					push @{ $adj{$e->{'from'}} }, $e->{'to'};
				}
				my @names = sort keys %vertices;
				my $root = _design_item_trim($in->{'root'}{'text'});
				$root = $names[0] unless length $root;
				if (length $root && scalar @names && !$vertices{$root}) {
					return { ok => 0, error => 'unknown_node', message => "root '$root' is not in the graph" };
				}
				my %seen;
				my @queue = length $root ? ($root) : ();
				$seen{$root} = 1 if length $root;
				while (scalar @queue) {
					my $u = shift @queue;
					foreach my $v (@{ $adj{$u} || [] }) {
						next if $seen{$v};
						$seen{$v} = 1;
						push @queue, $v;
					}
				}
				my $reachable = scalar keys %seen;
				my $unreachable = scalar(@names) - $reachable;
				$unreachable = 0 if $unreachable < 0;
				my %color;
				my $has_cycle = 0;
				my $dfs;
				$dfs = sub {
					my ($u) = @_;
					$color{$u} = 1;
					foreach my $v (@{ $adj{$u} || [] }) {
						if (!$color{$v}) { $dfs->($v); }
						elsif ($color{$v} == 1) { $has_cycle = 1; }
					}
					$color{$u} = 2;
				};
				foreach my $n (@names) { $dfs->($n) unless $color{$n}; }
				my $cap_si = 0;
				my $cap_unit = '1';
				my $cap_dim = $DIM{RATIO};
				if (scalar @{$edges}) {
					$cap_unit = $edges->[0]{'capacity_unit'} || '1';
					$cap_dim = $edges->[0]{'capacity_dim'} || $DIM{RATIO};
					foreach my $e (@{$edges}) {
						$cap_si += $e->{'capacity_si'} if _design_dim_key($e->{'capacity_dim'}) eq _design_dim_key($cap_dim);
					}
				}
				return {
					ok => 1,
					outputs => {
						node_count => $dim0->(scalar @names),
						edge_count => $dim0->(scalar @{$edges}),
						reachable_count => $dim0->($reachable),
						unreachable_count => $dim0->($unreachable),
						has_cycle => $dim0->($has_cycle),
						total_capacity => $out->($cap_si, $cap_dim, $cap_unit),
					},
					notes => [],
				};
			},
		},
	);
	return 1;
}

1;

# ---- analysis registry, derived records and staleness ---------------------

sub _design_now {
	my $t = eval { &subs::rightNow() };
	return $t if defined $t && !ref $t && $t =~ /\A\d+(?:\.\d+)?\z/;
	return int(time() * 1000);
}

sub _design_display_unit {
	my ($doc, %opt) = @_;
	return $opt{'display_unit'} if defined $opt{'display_unit'} && !ref $opt{'display_unit'};
	return $doc->{'units'}{'display'} if ref $doc eq 'HASH' && ref $doc->{'units'} eq 'HASH' && defined $doc->{'units'}{'display'};
	return 'cm';
}

# The registry as the analysis panel reads it: every primitive with its
# declared inputs (name, unit, kind, description, default), outputs and
# assumptions, and every advisory rule. No code references leave here.
sub design_analysis_registry {
	my $all = _design_analyses_init();
	my %primitives;
	foreach my $id (@DESIGN_ANALYSIS_ORDER) {
		my $p = $all->{$id};
		next unless ref $p eq 'HASH';
		$primitives{$id} = {
			id => $p->{'id'},
			title => $p->{'title'},
			version => $p->{'version'},
			inputs => [ map {
				my $in = $_;
				{
					name => $in->{'name'},
					kind => ($in->{'kind'} || 'scalar'),
					( defined $in->{'unit'} ? ( unit => $in->{'unit'} ) : () ),
					( defined $in->{'default'} ? ( default => $in->{'default'} ) : () ),
					description => ($in->{'description'} || ''),
				};
			} @{ $p->{'inputs'} } ],
			outputs => [ map {
				my $o = $_;
				{
					name => $o->{'name'},
					( defined $o->{'unit'} ? ( unit => $o->{'unit'} ) : () ),
					description => ($o->{'description'} || ''),
				};
			} @{ $p->{'outputs'} } ],
			assumptions => [ @{ $p->{'assumptions'} || [] } ],
		};
	}
	return {
		ok => 1,
		version => 1,
		order => [ @DESIGN_ANALYSIS_ORDER ],
		primitives => \%primitives,
		rules => design_rules_registry()->{'rules'},
	};
}

sub _design_eval_primitive {
	my ($doc, $primitive, $input_exprs, %opt) = @_;
	my $all = _design_analyses_init();
	my $p = $all->{$primitive};
	return { ok => 0, error => 'unknown_primitive', message => "unknown primitive '$primitive'" } unless ref $p eq 'HASH';
	my $display_unit = _design_display_unit($doc, %opt);
	my $pe = design_params_eval($doc, display_unit => $display_unit);
	my $ctx = ref $pe->{'params'} eq 'HASH' ? $pe->{'params'} : {};
	my %in;
	foreach my $spec (@{ $p->{'inputs'} }) {
		my $name = $spec->{'name'};
		my $raw = ref $input_exprs eq 'HASH' ? $input_exprs->{$name} : undef;
		my $ev = _design_eval_input($spec, $raw, $ctx, display_unit => $display_unit);
		return $ev unless $ev->{'ok'};
		$in{$name} = $ev;
	}
	my $res = eval { $p->{'run'}->(\%in, ctx => $ctx, display_unit => $display_unit) };
	if ($@ || ref $res ne 'HASH') {
		return { ok => 0, error => 'analysis_failed', message => ($@ || 'the primitive did not answer') };
	}
	return $res unless $res->{'ok'};
	my %inputs;
	foreach my $name (sort keys %in) {
		my $ev = $in{$name};
		my $kind = $ev->{'kind'} || 'scalar';
		if ($kind eq 'scalar' && ref $ev->{'qty'} eq 'HASH') {
			my $q = $ev->{'qty'};
			$inputs{$name} = {
				kind => 'scalar',
				si => $q->{'si'},
				value => $q->{'value'},
				unit => $q->{'unit'},
				dim => [ @{ $q->{'dim'} } ],
				dim_name => $q->{'dim_name'},
				display => $q->{'display'},
			};
			$inputs{$name}->{'expr'} = $ev->{'qty'}{'expr'} if defined $ev->{'qty'}{'expr'};
		}
		else {
			$inputs{$name} = { kind => $kind, raw => $ev->{'text'} };
		}
	}
	return {
		ok => 1,
		primitive => $p,
		outputs => $res->{'outputs'},
		inputs => \%inputs,
		notes => (ref $res->{'notes'} eq 'ARRAY' ? $res->{'notes'} : []),
		assumptions => [ @{ $p->{'assumptions'} || [] } ],
		version => $p->{'version'},
		title => $p->{'title'},
	};
}

# Record (create or replace) a derived value: evaluate the input expressions
# with the design's parameters, run the primitive and stamp the record with
# the primitive id/version, evaluated inputs, output quantities, assumptions
# and the run time. Derived values are only ever written here or by a
# recompute; design_derived_write always refuses a hand edit.
sub design_analysis_record {
	my ($doc, $id, $primitive, $input_exprs, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	return { ok => 0, error => 'bad_analysis_id', message => 'analysis id must be 1-60 letters, digits, dot, underscore or dash' }
		unless defined $id && !ref $id && $id =~ /\A[A-Za-z0-9_.-]{1,60}\z/;
	$input_exprs = {} unless ref $input_exprs eq 'HASH';
	my $res = _design_eval_primitive($doc, $primitive, $input_exprs, %opt);
	return $res unless $res->{'ok'};
	my %exprs;
	foreach my $k (sort keys %{$input_exprs}) {
		my $v = $input_exprs->{$k};
		$exprs{$k} = ref $v eq 'ARRAY' ? [ map { "$_" } @{$v} ] : (defined $v && !ref $v ? "$v" : $v);
	}
	my $record = {
		id => $id,
		primitive => $primitive,
		title => (defined $opt{'title'} && !ref $opt{'title'} && length "$opt{'title'}" ? "$opt{'title'}" : $res->{'title'}),
		input_exprs => \%exprs,
		inputs => $res->{'inputs'},
		outputs => $res->{'outputs'},
		assumptions => $res->{'assumptions'},
		version => $res->{'version'},
		primitive_version => $res->{'version'},
		ran_at => _design_now(),
		stale => 0,
		notes => $res->{'notes'},
	};
	$doc->{'derived'} = {} unless ref $doc->{'derived'} eq 'HASH';
	$doc->{'derived'}{$id} = $record;
	return { ok => 1, record => $record, document => $doc };
}

sub design_analysis_recompute {
	my ($doc, $id, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	my $derived = ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
	my $rec = $derived->{$id};
	return { ok => 0, error => 'no_such_analysis', message => "no derived value '$id' to recompute" } unless ref $rec eq 'HASH';
	my $primitive = $rec->{'primitive'};
	my $input_exprs = ref $rec->{'input_exprs'} eq 'HASH' ? $rec->{'input_exprs'} : {};
	my $res = _design_eval_primitive($doc, $primitive, $input_exprs, %opt);
	return $res unless $res->{'ok'};
	$rec->{'inputs'} = $res->{'inputs'};
	$rec->{'outputs'} = $res->{'outputs'};
	$rec->{'assumptions'} = $res->{'assumptions'};
	$rec->{'version'} = $res->{'version'};
	$rec->{'primitive_version'} = $res->{'version'};
	$rec->{'notes'} = $res->{'notes'};
	$rec->{'title'} = $res->{'title'} unless defined $rec->{'title'} && length "$rec->{'title'}";
	$rec->{'ran_at'} = _design_now();
	$rec->{'stale'} = 0;
	delete $rec->{'stale_reason'};
	return { ok => 1, record => $rec, document => $doc };
}

# Run a stored analysis again, or record one: with no primitive, recompute the
# existing analysis id; with a primitive, record (or replace) it.
sub design_analysis_run {
	my ($doc, $id, $primitive, $input_exprs, %opt) = @_;
	if (!defined $primitive || ref $primitive) {
		return design_analysis_recompute($doc, $id, %opt);
	}
	if (!defined $input_exprs && ref $doc eq 'HASH' && ref $doc->{'derived'} eq 'HASH' && ref $doc->{'derived'}{$id} eq 'HASH') {
		$input_exprs = $doc->{'derived'}{$id}{'input_exprs'};
	}
	return design_analysis_record($doc, $id, $primitive, $input_exprs, %opt);
}

# Mark derived values stale (an input changed). With an id, mark that one;
# without, mark every stored derived value. Refuses an unknown id.
sub design_analysis_stale {
	my ($doc, $id, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	my $derived = ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
	my $reason = defined $opt{'reason'} && !ref $opt{'reason'} && length "$opt{'reason'}" ? "$opt{'reason'}" : 'an input changed';
	my @ids;
	if (defined $id && !ref $id && length $id) {
		return { ok => 0, error => 'no_such_analysis', message => "no derived value '$id'" } unless ref $derived->{$id} eq 'HASH';
		@ids = ($id);
	}
	else {
		@ids = grep { ref $derived->{$_} eq 'HASH' } sort keys %{$derived};
	}
	foreach my $k (@ids) {
		$derived->{$k}{'stale'} = 1;
		$derived->{$k}{'stale_reason'} = $reason;
	}
	return { ok => 1, stale => \@ids, document => $doc };
}

# A derived value is read-only: a person, a pack or the AI consultant may not
# write it. Running or recomputing the analysis is the only writer.
sub design_derived_write {
	my ($doc, $id, $value) = @_;
	return {
		ok => 0,
		error => 'derived_read_only',
		id => (defined $id ? "$id" : ''),
		message => 'derived values are read-only; run or recompute the analysis that computes them',
	};
}

1;

# ---- advisory rule runner -------------------------------------------------
# Rules read the stored derived values and the design's parameters and report
# pass/fail findings with a severity. They are advisory: a failing rule never
# blocks a save or an export.

my @DESIGN_RULE_ORDER = qw(
	voltage_drop mass_budget deflection_span thermal_limit
	graph_connectivity graph_loops stale_derived
);

sub _design_derived_fresh {
	my ($doc, $primitive) = @_;
	my $derived = ref $doc eq 'HASH' && ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
	my @out;
	foreach my $id (sort keys %{$derived}) {
		my $rec = $derived->{$id};
		next unless ref $rec eq 'HASH';
		next if $rec->{'stale'};
		next if defined $primitive && ($rec->{'primitive'} // '') ne $primitive;
		push @out, $rec;
	}
	return @out;
}

sub _design_fmt_num {
	my ($v) = @_;
	return design_quantity_format(design_quantity($v, '1'));
}

my %DESIGN_RULES = (
	voltage_drop => {
		title => 'Voltage drop within the allowed percentage',
		severity => 'warning',
		description => 'Every fresh dc_circuit analysis keeps its voltage drop at or under its acceptable_drop_percent.',
		run => sub {
			my ($doc, $ctx) = @_;
			my @recs = _design_derived_fresh($doc, 'dc_circuit');
			return { passed => 1, skipped => 1, messages => [] } unless @recs;
			my @msgs;
			my $ok = 1;
			foreach my $rec (@recs) {
				my $drop = $rec->{'outputs'}{'drop_percent'}{'value'};
				my $allowed = $rec->{'inputs'}{'acceptable_drop_percent'}{'value'};
				$allowed = 3 unless defined $allowed;
				next unless defined $drop;
				if ($drop > $allowed + 1e-9) {
					$ok = 0;
					push @msgs, "analysis '$rec->{'id'}': voltage drop " . _design_fmt_num($drop) . '% exceeds the ' . _design_fmt_num($allowed) . '% allowance';
				}
			}
			return { passed => $ok, skipped => 0, messages => \@msgs };
		},
	},
	mass_budget => {
		title => 'Mass within the mass_limit parameter',
		severity => 'error',
		description => 'A mass_cg analysis over the design parameter mass_limit fails; within 90% of it warns.',
		run => sub {
			my ($doc, $ctx) = @_;
			my $limit = $ctx->{'params'}{'mass_limit'};
			return { passed => 1, skipped => 1, messages => [] } unless ref $limit eq 'HASH';
			my @recs = _design_derived_fresh($doc, 'mass_cg');
			return { passed => 1, skipped => 1, messages => [] } unless @recs;
			my @msgs;
			my $ok = 1;
			foreach my $rec (@recs) {
				my $mass = $rec->{'outputs'}{'mass'}{'si'};
				next unless defined $mass;
				if ($mass > $limit->{'si'} + 1e-12) {
					$ok = 0;
					push @msgs, "analysis '$rec->{'id'}': mass " . design_quantity_format($rec->{'outputs'}{'mass'})
						. ' exceeds mass_limit ' . design_quantity_format($limit);
				}
				elsif ($mass > 0.9 * $limit->{'si'}) {
					push @msgs, "analysis '$rec->{'id'}': mass " . design_quantity_format($rec->{'outputs'}{'mass'})
						. ' is within 10% of mass_limit ' . design_quantity_format($limit);
				}
			}
			return { passed => $ok, skipped => 0, messages => \@msgs };
		},
	},
	deflection_span => {
		title => 'Beam deflection within the advisory span limit',
		severity => 'warning',
		description => 'A beam_deflection analysis over its allowable_deflection (span/240 or span/180) warns.',
		run => sub {
			my ($doc, $ctx) = @_;
			my @recs = _design_derived_fresh($doc, 'beam_deflection');
			return { passed => 1, skipped => 1, messages => [] } unless @recs;
			my @msgs;
			my $ok = 1;
			foreach my $rec (@recs) {
				my $d = $rec->{'outputs'}{'deflection'}{'si'};
				my $allow = $rec->{'outputs'}{'allowable_deflection'}{'si'};
				next unless defined $d && defined $allow;
				if ($d > $allow + 1e-12) {
					$ok = 0;
					push @msgs, "analysis '$rec->{'id'}': deflection " . design_quantity_format($rec->{'outputs'}{'deflection'})
						. ' exceeds the advisory limit ' . design_quantity_format($rec->{'outputs'}{'allowable_deflection'});
				}
			}
			return { passed => $ok, skipped => 0, messages => \@msgs };
		},
	},
	thermal_limit => {
		title => 'Temperature within the temperature_limit parameter',
		severity => 'warning',
		description => 'A lumped_thermal analysis over the design parameter temperature_limit warns.',
		run => sub {
			my ($doc, $ctx) = @_;
			my $limit = $ctx->{'params'}{'temperature_limit'};
			return { passed => 1, skipped => 1, messages => [] } unless ref $limit eq 'HASH';
			my @recs = _design_derived_fresh($doc, 'lumped_thermal');
			return { passed => 1, skipped => 1, messages => [] } unless @recs;
			my @msgs;
			my $ok = 1;
			foreach my $rec (@recs) {
				my $t = $rec->{'outputs'}{'surface_temp'}{'si'};
				next unless defined $t;
				if ($t > $limit->{'si'} + 1e-9) {
					$ok = 0;
					push @msgs, "analysis '$rec->{'id'}': temperature " . design_quantity_format($rec->{'outputs'}{'surface_temp'})
						. ' exceeds temperature_limit ' . design_quantity_format($limit);
				}
			}
			return { passed => $ok, skipped => 0, messages => \@msgs };
		},
	},
	graph_connectivity => {
		title => 'Graph is fully reachable from its root',
		severity => 'error',
		description => 'A graph_flow analysis with unreachable nodes fails.',
		run => sub {
			my ($doc, $ctx) = @_;
			my @recs = _design_derived_fresh($doc, 'graph_flow');
			return { passed => 1, skipped => 1, messages => [] } unless @recs;
			my @msgs;
			my $ok = 1;
			foreach my $rec (@recs) {
				my $n = $rec->{'outputs'}{'unreachable_count'}{'value'};
				next unless defined $n;
				if ($n > 0) {
					$ok = 0;
					push @msgs, "analysis '$rec->{'id'}': " . _design_fmt_num($n) . ' node(s) are not reachable from the root';
				}
			}
			return { passed => $ok, skipped => 0, messages => \@msgs };
		},
	},
	graph_loops => {
		title => 'Graph has no cycle',
		severity => 'warning',
		description => 'A graph_flow analysis whose directed graph contains a cycle warns.',
		run => sub {
			my ($doc, $ctx) = @_;
			my @recs = _design_derived_fresh($doc, 'graph_flow');
			return { passed => 1, skipped => 1, messages => [] } unless @recs;
			my @msgs;
			my $ok = 1;
			foreach my $rec (@recs) {
				my $c = $rec->{'outputs'}{'has_cycle'}{'value'};
				next unless defined $c;
				if ($c >= 1) {
					$ok = 0;
					push @msgs, "analysis '$rec->{'id'}': the graph contains a cycle";
				}
			}
			return { passed => $ok, skipped => 0, messages => \@msgs };
		},
	},
	stale_derived => {
		title => 'Every derived value is current',
		severity => 'warning',
		description => 'A derived value marked stale by an input change warns until it is recomputed.',
		run => sub {
			my ($doc, $ctx) = @_;
			my $derived = ref $doc eq 'HASH' && ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
			my @ids = sort grep { ref $derived->{$_} eq 'HASH' } keys %{$derived};
			return { passed => 1, skipped => 1, messages => [] } unless @ids;
			my @msgs;
			my $ok = 1;
			foreach my $id (@ids) {
				my $rec = $derived->{$id};
				next unless $rec->{'stale'};
				$ok = 0;
				my $why = defined $rec->{'stale_reason'} ? "$rec->{'stale_reason'}" : 'an input changed';
				push @msgs, "analysis '$id' is stale ($why); recompute it";
			}
			return { passed => $ok, skipped => 0, messages => \@msgs };
		},
	},
);

sub design_rules_registry {
	my %rules;
	foreach my $id (@DESIGN_RULE_ORDER) {
		my $r = $DESIGN_RULES{$id};
		next unless ref $r eq 'HASH';
		$rules{$id} = {
			id => $id,
			title => $r->{'title'},
			severity => $r->{'severity'},
			description => $r->{'description'},
		};
	}
	return { ok => 1, order => [ @DESIGN_RULE_ORDER ], rules => \%rules };
}

sub design_rules_run {
	my ($doc, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $display_unit = _design_display_unit($doc, %opt);
	my $pe = design_params_eval($doc, display_unit => $display_unit);
	my $ctx = { params => (ref $pe->{'params'} eq 'HASH' ? $pe->{'params'} : {}) };
	my @results;
	my ($failed, $errors, $warnings, $passed, $skipped) = (0, 0, 0, 0, 0);
	foreach my $id (@DESIGN_RULE_ORDER) {
		my $r = $DESIGN_RULES{$id};
		next unless ref $r eq 'HASH';
		my $out = eval { $r->{'run'}->($doc, $ctx) };
		$out = { passed => 0, messages => [ 'rule failed to run: ' . ($@ || 'unknown error') ] } if $@ || ref $out ne 'HASH';
		my $is_skipped = $out->{'skipped'} ? 1 : 0;
		my $ok = $out->{'passed'} ? 1 : 0;
		my $msgs = ref $out->{'messages'} eq 'ARRAY' ? $out->{'messages'} : [];
		my $result = {
			id => $id,
			title => $r->{'title'},
			severity => $r->{'severity'},
			passed => $ok,
			skipped => $is_skipped,
			messages => [ @{$msgs} ],
		};
		if ($is_skipped) { $skipped++; }
		elsif ($ok) { $passed++; }
		else {
			$failed++;
			if ($r->{'severity'} eq 'error') { $errors++; } else { $warnings++; }
		}
		push @results, $result;
	}
	my $summary = {
		total => scalar @results,
		failed => $failed,
		errors => $errors,
		warnings => $warnings,
		passed => $passed,
		skipped => $skipped,
	};
	my $ran_at = _design_now();
	unless ($opt{'no_store'}) {
		$doc->{'rules_run'} = { ran_at => $ran_at, results => \@results, summary => $summary };
	}
	return {
		ok => 1,
		ran_at => $ran_at,
		results => \@results,
		summary => $summary,
		document => $doc,
	};
}

1;

# ---- variants / scenarios -------------------------------------------------
# A variant is a named snapshot of the design's parameter set (doc.variants
# carries { name, note, created_at, params }). Clone it, change its inputs,
# compare its results against the base or another variant as a delta table,
# then keep it (its parameters become the design's) or discard it.

sub _design_deep_copy {
	my ($v) = @_;
	return $v unless ref $v;
	if (ref $v eq 'HASH') {
		return { map { $_ => _design_deep_copy($v->{$_}) } keys %{$v} };
	}
	if (ref $v eq 'ARRAY') {
		return [ map { _design_deep_copy($_) } @{$v} ];
	}
	return $v;
}

sub _design_variant_index {
	my ($doc, $name) = @_;
	my $variants = ref $doc eq 'HASH' && ref $doc->{'variants'} eq 'ARRAY' ? $doc->{'variants'} : [];
	for my $i (0 .. $#{$variants}) {
		my $v = $variants->[$i];
		next unless ref $v eq 'HASH';
		return $i if defined $v->{'name'} && "$v->{'name'}" eq "$name";
	}
	return -1;
}

sub design_variant_clone {
	my ($doc, $name, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	$name = _design_item_trim($name);
	return { ok => 0, error => 'bad_variant_name', message => 'a variant needs a short name' } unless length $name;
	return { ok => 0, error => 'variant_exists', message => "a variant named '$name' already exists" }
		if _design_variant_index($doc, $name) >= 0;
	$doc->{'variants'} = [] unless ref $doc->{'variants'} eq 'ARRAY';
	my $variant = {
		name => $name,
		note => (defined $opt{'note'} && !ref $opt{'note'} ? "$opt{'note'}" : ''),
		created_at => _design_now(),
		params => _design_deep_copy(_design_params_hash($doc)),
	};
	push @{ $doc->{'variants'} }, $variant;
	return { ok => 1, variant => $variant, document => $doc };
}

sub _design_variant_side {
	my ($doc, $side, %opt) = @_;
	$side = 'base' unless defined $side && length "$side";
	my $base = _design_deep_copy(_design_params_hash($doc));
	if ("$side" eq 'base') {
		return { ok => 1, label => 'base', params => $base };
	}
	my $idx = _design_variant_index($doc, "$side");
	return { ok => 0, error => 'no_such_variant', message => "no variant named '$side'" } if $idx < 0;
	my $v = $doc->{'variants'}[$idx];
	my $vp = ref $v->{'params'} eq 'HASH' ? $v->{'params'} : {};
	foreach my $k (keys %{$vp}) {
		$base->{$k} = _design_deep_copy($vp->{$k});
	}
	return { ok => 1, label => "$side", params => $base };
}

sub design_variant_set {
	my ($doc, $variant_name, $param, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	my $idx = _design_variant_index($doc, $variant_name);
	return { ok => 0, error => 'no_such_variant', message => "no variant named '$variant_name'" } if $idx < 0;
	return { ok => 0, error => 'bad_param_name', message => 'a parameter name is a letter or _ followed by letters, digits or _' }
		unless defined $param && !ref $param && $param =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
	my $variant = $doc->{'variants'}[$idx];
	$variant->{'params'} = {} unless ref $variant->{'params'} eq 'HASH';
	my $spec = {};
	if (defined $opt{'expr'} && !ref $opt{'expr'} && length "$opt{'expr'}") {
		$spec->{'expr'} = "$opt{'expr'}";
		$spec->{'unit'} = "$opt{'unit'}" if defined $opt{'unit'} && !ref $opt{'unit'} && length "$opt{'unit'}";
	}
	else {
		return { ok => 0, error => 'missing_value', message => "variant parameter '$param' needs a value, a unit or an expression" }
			unless defined $opt{'value'};
		$spec->{'value'} = ref $opt{'value'} ? undef : $opt{'value'};
		$spec->{'unit'} = defined $opt{'unit'} && !ref $opt{'unit'} && length "$opt{'unit'}" ? "$opt{'unit'}" : '1';
	}
	my $probe = _design_variant_side($doc, $variant_name);
	return $probe unless $probe->{'ok'};
	$variant->{'params'}{$param} = $spec;
	my $after = _design_variant_side($doc, $variant_name);
	my $pe = design_params_eval({ %{$doc}, params => $after->{'params'} });
	my $mine = ref $pe->{'params'} eq 'HASH' ? $pe->{'params'}{$param} : undef;
	if (!$mine) {
		delete $variant->{'params'}{$param};
		my ($err) = grep { ($_->{'name'} // '') eq $param } @{ $pe->{'errors'} || [] };
		return { ok => 0, error => ($err ? $err->{'error'} : 'invalid_param'), message => ($err ? $err->{'message'} : "variant parameter '$param' could not be evaluated") };
	}
	return { ok => 1, variant => $variant, param => $mine, params => $pe->{'params'}, document => $doc };
}

sub design_variant_compare {
	my ($doc, $a, $b, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	if (!defined $b && defined $a && "$a" ne 'base') { $b = $a; $a = 'base'; }
	$a = 'base' unless defined $a && length "$a";
	$b = 'base' unless defined $b && length "$b";
	my $sa = _design_variant_side($doc, $a, %opt);
	return $sa unless $sa->{'ok'};
	my $sb = _design_variant_side($doc, $b, %opt);
	return $sb unless $sb->{'ok'};
	my $display_unit = _design_display_unit($doc, %opt);
	my $pa = design_params_eval({ %{$doc}, params => $sa->{'params'} }, display_unit => $display_unit);
	my $pb = design_params_eval({ %{$doc}, params => $sb->{'params'} }, display_unit => $display_unit);
	my @errors;
	if (!$pa->{'ok'}) {
		foreach my $e (@{ $pa->{'errors'} || [] }) {
			push @errors, { side => $sa->{'label'}, name => $e->{'name'}, error => $e->{'error'}, message => $e->{'message'} };
		}
	}
	if (!$pb->{'ok'}) {
		foreach my $e (@{ $pb->{'errors'} || [] }) {
			push @errors, { side => $sb->{'label'}, name => $e->{'name'}, error => $e->{'error'}, message => $e->{'message'} };
		}
	}
	my $all = _design_analyses_init();
	my $derived = ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
	my @rows;
	my @pairs;
	foreach my $id (sort keys %{$derived}) {
		my $rec = $derived->{$id};
		next unless ref $rec eq 'HASH';
		my $primitive = $rec->{'primitive'};
		my $spec = $all->{$primitive};
		unless (ref $spec eq 'HASH') {
			push @errors, { id => $id, error => 'unknown_primitive', message => "analysis '$id' names unknown primitive '$primitive'" };
			next;
		}
		my $input_exprs = ref $rec->{'input_exprs'} eq 'HASH' ? $rec->{'input_exprs'} : {};
		my $ra = _design_eval_primitive({ %{$doc}, params => $sa->{'params'} }, $primitive, $input_exprs, display_unit => $display_unit);
		my $rb = _design_eval_primitive({ %{$doc}, params => $sb->{'params'} }, $primitive, $input_exprs, display_unit => $display_unit);
		unless ($ra->{'ok'}) {
			push @errors, { id => $id, side => $sa->{'label'}, error => $ra->{'error'}, message => $ra->{'message'} };
			next;
		}
		unless ($rb->{'ok'}) {
			push @errors, { id => $id, side => $sb->{'label'}, error => $rb->{'error'}, message => $rb->{'message'} };
			next;
		}
		foreach my $ospec (@{ $spec->{'outputs'} }) {
			my $name = $ospec->{'name'};
			my $qa = $ra->{'outputs'}{$name};
			my $qb = $rb->{'outputs'}{$name};
			next unless ref $qa eq 'HASH' && ref $qb eq 'HASH';
			my $av = defined $qa->{'value'} ? $qa->{'value'} + 0 : 0;
			my $bv = defined $qb->{'value'} ? $qb->{'value'} + 0 : 0;
			my $delta = $bv - $av;
			my $dunit = defined $qb->{'unit'} ? $qb->{'unit'} : '1';
			my $delta_q = _q_with_dim($qb->{'si'} - $qa->{'si'}, $qb->{'dim'}, $dunit);
			push @rows, {
				id => $id,
				primitive => $primitive,
				primitive_title => $spec->{'title'},
				output => $name,
				unit => $qa->{'unit'},
				a => $qa,
				b => $qb,
				delta => {
					value => $delta,
					unit => $qa->{'unit'},
					display => $delta_q->{'display'},
				},
				percent => ($av != 0 ? ($delta / $av) * 100 : undef),
			};
		}
	}
	return {
		ok => (scalar @errors ? 0 : 1),
		a => $sa->{'label'},
		b => $sb->{'label'},
		rows => \@rows,
		errors => \@errors,
		params => { a => $pa->{'params'}, b => $pb->{'params'} },
	};
}

sub design_variant_keep {
	my ($doc, $name, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	my $idx = _design_variant_index($doc, $name);
	return { ok => 0, error => 'no_such_variant', message => "no variant named '$name'" } if $idx < 0;
	my $variant = $doc->{'variants'}[$idx];
	$doc->{'params'} = _design_deep_copy(ref $variant->{'params'} eq 'HASH' ? $variant->{'params'} : {});
	splice @{ $doc->{'variants'} }, $idx, 1;
	my $stale = design_analysis_stale($doc, undef, reason => "variant '$name' kept");
	return { ok => 1, kept => "$name", stale => $stale->{'stale'}, document => $doc };
}

sub design_variant_discard {
	my ($doc, $name, %opt) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	my $idx = _design_variant_index($doc, $name);
	return { ok => 0, error => 'no_such_variant', message => "no variant named '$name'" } if $idx < 0;
	splice @{ $doc->{'variants'} }, $idx, 1;
	return { ok => 1, removed => "$name", document => $doc };
}

# ---- engineering summary sheet and packet attachment ----------------------

sub design_summary_sheet {
	my ($doc, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $display_unit = _design_display_unit($doc, %opt);
	my $pe = design_params_eval($doc, display_unit => $display_unit);
	my @parameters;
	foreach my $name (sort keys %{ $pe->{'params'} || {} }) {
		my $q = $pe->{'params'}{$name};
		next unless ref $q eq 'HASH';
		push @parameters, {
			name => $name,
			value => $q->{'value'},
			unit => $q->{'unit'},
			display => $q->{'display'},
			si => $q->{'si'},
			dim_name => $q->{'dim_name'},
			( defined $q->{'expr'} ? ( expr => $q->{'expr'} ) : () ),
			( defined $q->{'unit'} ? ( unit_name => $q->{'unit'} ) : () ),
		};
	}
	my $derived = ref $doc->{'derived'} eq 'HASH' ? $doc->{'derived'} : {};
	my @analyses;
	foreach my $id (sort keys %{$derived}) {
		my $rec = $derived->{$id};
		next unless ref $rec eq 'HASH';
		my %inputs;
		foreach my $k (sort keys %{ $rec->{'inputs'} || {} }) {
			my $in = $rec->{'inputs'}{$k};
			next unless ref $in eq 'HASH';
			$inputs{$k} = ($in->{'kind'} || 'scalar') eq 'scalar'
				? ($in->{'display'} // _design_fmt_num($in->{'value'}))
				: ($in->{'raw'} // '');
		}
		my %outputs;
		foreach my $k (sort keys %{ $rec->{'outputs'} || {} }) {
			my $o = $rec->{'outputs'}{$k};
			next unless ref $o eq 'HASH';
			$outputs{$k} = $o->{'display'} // _design_fmt_num($o->{'value'});
		}
		push @analyses, {
			id => $id,
			title => ($rec->{'title'} // $rec->{'primitive'} // $id),
			primitive => ($rec->{'primitive'} // ''),
			version => ($rec->{'version'} // 0),
			stale => ($rec->{'stale'} ? 1 : 0),
			( defined $rec->{'stale_reason'} ? ( stale_reason => $rec->{'stale_reason'} ) : () ),
			ran_at => ($rec->{'ran_at'} // 0),
			inputs => \%inputs,
			outputs => \%outputs,
			assumptions => [ @{ $rec->{'assumptions'} || [] } ],
		};
	}
	my $rr = design_rules_run($doc, no_store => 1, display_unit => $display_unit);
	my @rules = map {
		{ id => $_->{'id'}, title => $_->{'title'}, severity => $_->{'severity'},
		  passed => $_->{'passed'}, skipped => $_->{'skipped'}, messages => [ @{ $_->{'messages'} || [] } ] };
	} @{ $rr->{'results'} || [] };
	my $variants = ref $doc->{'variants'} eq 'ARRAY' ? $doc->{'variants'} : [];
	my @variant_rows = map {
		{ name => (defined $_->{'name'} ? "$_->{'name'}" : ''), note => (defined $_->{'note'} ? "$_->{'note'}" : '') };
	} grep { ref $_ eq 'HASH' } @{$variants};
	my $name = defined $doc->{'name'} && length "$doc->{'name'}" ? "$doc->{'name'}" : 'Design';
	my $sheet = {
		title => "$name - engineering summary sheet",
		generated_at => _design_now(),
		units => $display_unit,
		pack => (defined $doc->{'pack'} ? "$doc->{'pack'}" : ''),
		parameters => \@parameters,
		analyses => \@analyses,
		rules => \@rules,
		rules_summary => $rr->{'summary'},
		variants => \@variant_rows,
		disclaimers => [
			'Estimates only: these calculations guide decisions; they do not replace a prototype or a qualified reviewer.',
			'Contractor packets are drawings and a bill of materials, not a permit set; structural sizing and stamped drawings need a licensed designer or engineer.',
		],
	};
	return { ok => 1, sheet => $sheet };
}

# Join the sheet to a packet the packet builder will carry: the packet's
# contents get one summary_sheet entry (kept current, not duplicated) and the
# design's exports list records that the sheet was generated.
sub design_packet_attach_summary {
	my ($doc, $packet, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	$packet = {} unless ref $packet eq 'HASH';
	my $built = design_summary_sheet($doc, %opt);
	return $built unless $built->{'ok'};
	my $sheet = $built->{'sheet'};
	$packet->{'contents'} = [] unless ref $packet->{'contents'} eq 'ARRAY';
	my $entry = {
		kind => 'summary_sheet',
		label => 'Engineering summary sheet',
		title => $sheet->{'title'},
		generated_at => $sheet->{'generated_at'},
		sheet => $sheet,
	};
	my @kept = grep { !(ref $_ eq 'HASH' && ($_->{'kind'} // '') eq 'summary_sheet') } @{ $packet->{'contents'} };
	push @kept, $entry;
	$packet->{'contents'} = \@kept;
	$doc->{'exports'} = [] unless ref $doc->{'exports'} eq 'ARRAY';
	my $export = {
		kind => 'summary_sheet',
		title => $sheet->{'title'},
		generated_at => $sheet->{'generated_at'},
	};
	my @exports = grep { !(ref $_ eq 'HASH' && ($_->{'kind'} // '') eq 'summary_sheet') } @{ $doc->{'exports'} };
	push @exports, $export;
	$doc->{'exports'} = \@exports;
	$doc->{'summary_sheet'} = $sheet;
	return { ok => 1, sheet => $sheet, packet => $packet, document => $doc };
}

1;

# ---- the one POST route's dispatcher --------------------------------------
# POST /manager/design/kernel carries { op, session, ... }; every op answers
# JSON-ready. A document passed in the request operates in memory; otherwise
# the shared project record for the session is loaded and mutated ops save it.

sub _design_req_hash {
	my ($v) = @_;
	return $v if ref $v eq 'HASH';
	return {} unless defined $v && !ref $v && length "$v";
	my $decoded = defined &decode_json ? eval { decode_json("$v") } : undef;
	return ref $decoded eq 'HASH' ? $decoded : {};
}

sub design_kernel_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc(_design_item_trim($req->{'op'}));
	$op = 'registry' unless length $op;
	my $session = defined $req->{'session'} && !ref $req->{'session'} ? "$req->{'session'}" : '';
	$session = '' unless $session =~ /\A[A-Za-z0-9_.-]{1,80}\z/;
	my $has_doc = ref $req->{'document'} eq 'HASH' ? 1 : 0;

	if ($op eq 'registry') {
		return {
			ok => 1,
			registry => design_analysis_registry(),
			rules_registry => design_rules_registry(),
			units => design_units(),
		};
	}
	if ($op eq 'derived_write') {
		return design_derived_write(undef, $req->{'id'}, $req->{'value'});
	}

	my $load_doc = sub {
		if ($has_doc) {
			my $d = $req->{'document'};
			if (eval { \&subs::design_document_normalise }) {
				my $n = eval { &subs::design_document_normalise($d) };
				$d = $n if ref $n eq 'HASH';
			}
			return { ok => 1, document => $d, save => 0 };
		}
		return { ok => 0, error => 'no_session', message => 'a session uuid or a design document is required' } unless length $session;
		my $loaded = eval { &subs::design_load($session) };
		my $err = $@;
		my $doc = ref $loaded eq 'HASH' && ref $loaded->{'document'} eq 'HASH' ? $loaded->{'document'} : undef;
		return { ok => 0, error => 'load_failed', message => ($err || "could not load the design for session '$session'") } unless $doc;
		return { ok => 1, document => $doc, save => 1 };
	};
	my $save_doc = sub {
		my ($ctx, $doc) = @_;
		return $doc unless $ctx->{'save'} && length $session;
		my $saved = eval { &subs::design_save($session, $doc) };
		return ref $saved eq 'HASH' && ref $saved->{'document'} eq 'HASH' ? $saved->{'document'} : $doc;
	};

	my $ctx = $load_doc->();
	return { ok => 0, error => $ctx->{'error'}, message => $ctx->{'message'} } unless $ctx->{'ok'};
	my $doc = $ctx->{'document'};

	if ($op eq 'params') {
		my $pe = design_params_eval($doc);
		return { ok => (scalar @{ $pe->{'errors'} || [] } ? 0 : 1), params => $pe->{'params'}, errors => $pe->{'errors'}, document => $doc };
	}
	if ($op eq 'param_set') {
		my %opt;
		$opt{'value'} = $req->{'value'} if exists $req->{'value'};
		$opt{'unit'} = $req->{'unit'} if defined $req->{'unit'} && !ref $req->{'unit'} && length "$req->{'unit'}";
		$opt{'expr'} = $req->{'expr'} if defined $req->{'expr'} && !ref $req->{'expr'} && length "$req->{'expr'}";
		my $res = design_param_set($doc, $req->{'name'}, %opt);
		return $res unless $res->{'ok'};
		$res->{'document'} = $save_doc->($ctx, $doc);
		return $res;
	}
	if ($op eq 'run') {
		my $input_exprs = _design_req_hash($req->{'input_exprs'});
		my %opt;
		$opt{'title'} = $req->{'title'} if defined $req->{'title'} && !ref $req->{'title'} && length "$req->{'title'}";
		my $res = design_analysis_run($doc, $req->{'id'}, $req->{'primitive'}, $input_exprs, %opt);
		return $res unless $res->{'ok'};
		$res->{'document'} = $save_doc->($ctx, $doc);
		return $res;
	}
	if ($op eq 'recompute') {
		my $res = design_analysis_recompute($doc, $req->{'id'});
		return $res unless $res->{'ok'};
		$res->{'document'} = $save_doc->($ctx, $doc);
		return $res;
	}
	if ($op eq 'stale') {
		my %opt;
		$opt{'reason'} = $req->{'reason'} if defined $req->{'reason'} && !ref $req->{'reason'} && length "$req->{'reason'}";
		my $res = design_analysis_stale($doc, $req->{'id'}, %opt);
		return $res unless $res->{'ok'};
		$res->{'document'} = $save_doc->($ctx, $doc);
		return $res;
	}
	if ($op eq 'rules') {
		my $res = design_rules_run($doc);
		$res->{'document'} = $save_doc->($ctx, $doc);
		return $res;
	}
	if ($op eq 'variant') {
		my $sub = lc(_design_item_trim($req->{'sub'} // $req->{'variant_op'} // ''));
		if ($sub eq 'clone') {
			my %opt;
			$opt{'note'} = $req->{'note'} if defined $req->{'note'} && !ref $req->{'note'};
			my $res = design_variant_clone($doc, $req->{'name'}, %opt);
			return $res unless $res->{'ok'};
			$res->{'document'} = $save_doc->($ctx, $doc);
			return $res;
		}
		if ($sub eq 'set_param' || $sub eq 'set') {
			my %opt;
			$opt{'value'} = $req->{'value'} if exists $req->{'value'};
			$opt{'unit'} = $req->{'unit'} if defined $req->{'unit'} && !ref $req->{'unit'} && length "$req->{'unit'}";
			$opt{'expr'} = $req->{'expr'} if defined $req->{'expr'} && !ref $req->{'expr'} && length "$req->{'expr'}";
			my $vname = defined $req->{'variant'} ? $req->{'variant'} : $req->{'name'};
			my $pname = defined $req->{'param'} ? $req->{'param'} : $req->{'param_name'};
			my $res = design_variant_set($doc, $vname, $pname, %opt);
			return $res unless $res->{'ok'};
			$res->{'document'} = $save_doc->($ctx, $doc);
			return $res;
		}
		if ($sub eq 'compare') {
			my $a = defined $req->{'a'} ? $req->{'a'} : 'base';
			my $b = defined $req->{'b'} ? $req->{'b'} : $req->{'name'};
			my $res = design_variant_compare($doc, $a, $b);
			$res->{'document'} = $doc;
			return $res;
		}
		if ($sub eq 'keep') {
			my $res = design_variant_keep($doc, $req->{'name'});
			return $res unless $res->{'ok'};
			$res->{'document'} = $save_doc->($ctx, $doc);
			return $res;
		}
		if ($sub eq 'discard') {
			my $res = design_variant_discard($doc, $req->{'name'});
			return $res unless $res->{'ok'};
			$res->{'document'} = $save_doc->($ctx, $doc);
			return $res;
		}
		return { ok => 0, error => 'unknown_variant_op', message => "unknown variant sub '$sub' (clone, compare, keep, discard)" };
	}
	if ($op eq 'summary') {
		my $res = design_summary_sheet($doc);
		$res->{'document'} = $doc;
		return $res;
	}
	if ($op eq 'packet') {
		my $packet = _design_req_hash($req->{'packet'});
		my $res = design_packet_attach_summary($doc, $packet);
		return $res unless $res->{'ok'};
		$res->{'document'} = $save_doc->($ctx, $doc);
		return $res;
	}
	return { ok => 0, error => 'unknown_op', message => "unknown kernel op '$op'" };
}

1;
