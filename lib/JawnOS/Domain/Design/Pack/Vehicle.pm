package subs;

# Vehicle pack (slice 15): tube/beam sweeps, the made/purchased assembly tree,
# envelope clearance and interference checks, the fastener and drill roll-up,
# mass and centre-of-gravity roll-up, and the product-neutral motion, power,
# wire and thermal analyses.
#
# The pack lives in the Design document's `entities` graph:
#   tube     { id, props: name, profile (round|square|rect|flat), diameter_mm,
#              width_mm, height_mm, wall_mm, hollow, path [{x,y,z}], material,
#              density_kg_m3 }
#   assembly { id, props: name, parent }
#   part     { id, props: name, kind (made|purchased), assembly,
#              position {x,y,z}, envelope {x,y,z,w,h,d}, mass_kg, material,
#              density_kg_m3, volume_mm3, tube, library_ref,
#              electrical { voltage_v, current_a, power_w, capacity_ah, ... } }
#   fastener { id, props: name, kind, size, length_mm, qty, material, part }
#   drill    { id, props: name, part, diameter_mm, depth_mm, qty, through }
# All lengths are millimetres and mass is kilograms. An envelope's x,y,z is the
# minimum corner and w,h,d its extents. Loaded on demand by
# lib/JawnOS/Domain/Loader.pm; public/js/manager/design/packs/vehicle.js
# registers the pack in jawnosDesignPacks.
use strict;
use warnings;
use utf8;

my $VEH_PI = 3.141592653589793;

my @VEH_MATERIAL_ORDER = qw(steel aluminium carbon titanium plastic wood copper);
my %VEH_MATERIAL = (
	steel     => { id => 'steel',     title => 'Steel',     density_kg_m3 => 7850 },
	aluminium => { id => 'aluminium', title => 'Aluminium', density_kg_m3 => 2700 },
	carbon    => { id => 'carbon',    title => 'Carbon',    density_kg_m3 => 1600 },
	titanium  => { id => 'titanium',  title => 'Titanium',  density_kg_m3 => 4500 },
	plastic   => { id => 'plastic',   title => 'Plastic',   density_kg_m3 => 1240 },
	wood      => { id => 'wood',      title => 'Wood',      density_kg_m3 => 700 },
	copper    => { id => 'copper',    title => 'Copper',    density_kg_m3 => 8960 },
);

my @VEH_PROFILES = qw(round square rect flat);
my %VEH_PROFILE = map { $_ => 1 } @VEH_PROFILES;
my @VEH_PART_KINDS = qw(made purchased);
my %VEH_PART_KIND = map { $_ => 1 } @VEH_PART_KINDS;

sub _veh_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	$v =~ s/^\s+|\s+$//g;
	return undef unless $v =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
	return 0 + $v;
}

sub _veh_id {
	my ($v) = @_;
	return '' if !defined $v || ref $v;
	$v = "$v";
	$v =~ s/[^A-Za-z0-9_.-]//g;
	return substr( $v, 0, 40 );
}

sub _veh_bool {
	my ($v) = @_;
	return 0 if !defined $v;
	return 1 if !ref $v && $v =~ /\A(?:1|true|yes|on)\z/i;
	return 0;
}

sub _veh_pt {
	my ($p) = @_;
	return undef unless ref $p eq 'HASH';
	my $x = _veh_num( $p->{'x'} );
	my $y = _veh_num( $p->{'y'} );
	return undef unless defined $x && defined $y;
	my $z = _veh_num( $p->{'z'} );
	$z = 0 unless defined $z;
	return { x => $x, y => $y, z => $z };
}

sub _veh_pts {
	my ($list) = @_;
	return [] unless ref $list eq 'ARRAY';
	my @out = grep { defined } map { _veh_pt($_) } @{$list};
	return \@out;
}

sub _veh_box {
	my ($b) = @_;
	return undef unless ref $b eq 'HASH';
	my $x = _veh_num( $b->{'x'} );
	my $y = _veh_num( $b->{'y'} );
	my $z = _veh_num( $b->{'z'} );
	my $w = _veh_num( $b->{'w'} );
	my $h = _veh_num( $b->{'h'} );
	my $d = _veh_num( $b->{'d'} );
	if ( ref $b->{'min'} eq 'HASH' && ref $b->{'max'} eq 'HASH' ) {
		my $mn = _veh_pt( $b->{'min'} );
		my $mx = _veh_pt( $b->{'max'} );
		if ( $mn && $mx ) {
			$x = $mn->{'x'}; $y = $mn->{'y'}; $z = $mn->{'z'};
			$w = $mx->{'x'} - $mn->{'x'};
			$h = $mx->{'y'} - $mn->{'y'};
			$d = $mx->{'z'} - $mn->{'z'};
		}
	}
	return undef unless defined $w && defined $h && defined $d && $w > 0 && $h > 0 && $d > 0;
	$x = 0 unless defined $x;
	$y = 0 unless defined $y;
	$z = 0 unless defined $z;
	return { x => $x, y => $y, z => $z, w => $w, h => $h, d => $d };
}

sub _veh_material_density {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	my $n = _veh_num($v);
	return $n if defined $n && $n > 0;
	my $key = lc "$v";
	$key =~ s/^\s+|\s+$//g;
	return $VEH_MATERIAL{$key}{'density_kg_m3'} if $VEH_MATERIAL{$key};
	return undef;
}

sub _veh_fmt_num {
	my ($v) = @_;
	my $s = sprintf( '%.6f', ( _veh_num($v) // 0 ) );
	$s =~ s/0+$//;
	$s =~ s/\.$//;
	$s = '0' if $s eq '' || $s eq '-0';
	return $s;
}

# Cross-sectional area and half-extent of a swept profile (mm and mm).
sub _veh_profile_area {
	my ($props) = @_;
	$props = {} unless ref $props eq 'HASH';
	my $profile = lc( defined $props->{'profile'} && !ref $props->{'profile'} ? "$props->{'profile'}" : 'round' );
	$profile = 'round' unless $VEH_PROFILE{$profile};
	my $diam = _veh_num( $props->{'diameter_mm'} );
	my $w = _veh_num( $props->{'width_mm'} );
	my $h = _veh_num( $props->{'height_mm'} );
	my $wall = _veh_num( $props->{'wall_mm'} );
	my $hollow = defined $wall && $wall > 0 ? 1 : 0;
	if ( $profile eq 'round' ) {
		my $d = defined $diam ? $diam : $w;
		return undef unless defined $d && $d > 0;
		my $inner = $hollow && $d > 2 * $wall ? $d - 2 * $wall : 0;
		return { area_mm2 => $VEH_PI / 4 * ( $d * $d - $inner * $inner ), half_extent_mm => $d / 2, profile => 'round' };
	}
	if ( $profile eq 'square' ) {
		my $s = defined $w ? $w : $diam;
		return undef unless defined $s && $s > 0;
		my $inner = $hollow && $s > 2 * $wall ? $s - 2 * $wall : 0;
		return { area_mm2 => $s * $s - $inner * $inner, half_extent_mm => $s / 2, profile => 'square' };
	}
	if ( $profile eq 'rect' ) {
		return undef unless defined $w && defined $h && $w > 0 && $h > 0;
		my $area = $w * $h;
		if ($hollow) {
			my $iw = $w > 2 * $wall ? $w - 2 * $wall : 0;
			my $ih = $h > 2 * $wall ? $h - 2 * $wall : 0;
			$area -= $iw * $ih;
		}
		my $half = $w > $h ? $w / 2 : $h / 2;
		return { area_mm2 => $area, half_extent_mm => $half, profile => 'rect' };
	}
	# flat: a rectangular strip (width x thickness)
	my $t = defined $h ? $h : ( defined $wall ? $wall : $diam );
	my $sw = defined $w ? $w : $diam;
	return undef unless defined $sw && defined $t && $sw > 0 && $t > 0;
	my $half = $sw > $t ? $sw / 2 : $t / 2;
	return { area_mm2 => $sw * $t, half_extent_mm => $half, profile => 'flat' };
}

# Sweep a profile along a 3D path: polyline length, swept volume, mass from the
# material density, the length-weighted centroid and the enclosing envelope.
sub _veh_sweep_props {
	my ($props) = @_;
	$props = {} unless ref $props eq 'HASH';
	my $path = _veh_pts( $props->{'path'} );
	return { ok => 0, error => 'bad_path', message => 'a tube needs a path of at least two points' } unless scalar @{$path} >= 2;
	my $prof = _veh_profile_area($props);
	return { ok => 0, error => 'bad_profile', message => 'the tube profile needs positive dimensions' } unless $prof;
	my ($len, $sx, $sy, $sz) = ( 0, 0, 0, 0 );
	my $p0 = $path->[0];
	my ( $minx, $miny, $minz, $maxx, $maxy, $maxz ) = ( $p0->{'x'}, $p0->{'y'}, $p0->{'z'}, $p0->{'x'}, $p0->{'y'}, $p0->{'z'} );
	for my $i ( 0 .. $#{$path} - 1 ) {
		my $a = $path->[$i];
		my $b = $path->[$i + 1];
		my $dx = $b->{'x'} - $a->{'x'};
		my $dy = $b->{'y'} - $a->{'y'};
		my $dz = $b->{'z'} - $a->{'z'};
		my $seg = sqrt( $dx * $dx + $dy * $dy + $dz * $dz );
		$len += $seg;
		$sx += $seg * ( $a->{'x'} + $b->{'x'} ) / 2;
		$sy += $seg * ( $a->{'y'} + $b->{'y'} ) / 2;
		$sz += $seg * ( $a->{'z'} + $b->{'z'} ) / 2;
		for my $p ( $a, $b ) {
			$minx = $p->{'x'} if $p->{'x'} < $minx;
			$miny = $p->{'y'} if $p->{'y'} < $miny;
			$minz = $p->{'z'} if $p->{'z'} < $minz;
			$maxx = $p->{'x'} if $p->{'x'} > $maxx;
			$maxy = $p->{'y'} if $p->{'y'} > $maxy;
			$maxz = $p->{'z'} if $p->{'z'} > $maxz;
		}
	}
	return { ok => 0, error => 'zero_length', message => 'the tube path has no length' } unless $len > 0;
	my $dens = _veh_material_density( $props->{'density_kg_m3'} );
	$dens = _veh_material_density( $props->{'material'} ) unless defined $dens;
	$dens = 0 unless defined $dens;
	my $vol = $prof->{'area_mm2'} * $len;
	my $mass = $vol * 1e-9 * $dens;
	my $half = $prof->{'half_extent_mm'};
	my $env = {
		x => $minx - $half, y => $miny - $half, z => $minz - $half,
		w => ( $maxx - $minx ) + 2 * $half,
		h => ( $maxy - $miny ) + 2 * $half,
		d => ( $maxz - $minz ) + 2 * $half,
	};
	return {
		ok => 1,
		profile => $prof->{'profile'},
		length_mm => $len,
		area_mm2 => $prof->{'area_mm2'},
		volume_mm3 => $vol,
		mass_kg => $mass,
		density_kg_m3 => $dens,
		centroid => { x => $sx / $len, y => $sy / $len, z => $sz / $len },
		envelope => $env,
		segment_count => scalar( @{$path} ) - 1,
		path => $path,
	};
}

sub _veh_clean_tube {
	my ($e) = @_;
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $profile = lc( defined $props->{'profile'} && !ref $props->{'profile'} ? "$props->{'profile'}" : 'round' );
	$profile = 'round' unless $VEH_PROFILE{$profile};
	my %out = (
		name => defined $props->{'name'} && !ref $props->{'name'} ? "$props->{'name'}" : 'tube',
		profile => $profile,
		path => _veh_pts( $props->{'path'} ),
		hollow => _veh_bool( $props->{'hollow'} ),
	);
	for my $k (qw(diameter_mm width_mm height_mm wall_mm density_kg_m3)) {
		my $v = _veh_num( $props->{$k} );
		$out{$k} = $v if defined $v;
	}
	$out{'material'} = defined $props->{'material'} && !ref $props->{'material'} ? "$props->{'material'}" : '';
	$out{'hollow'} = 1 if defined $out{'wall_mm'} && $out{'wall_mm'} > 0;
	return {
		type => 'tube',
		id => _veh_id( $e->{'id'} ),
		props => \%out,
		relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [],
	};
}

sub _veh_clean_assembly {
	my ($e) = @_;
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $id = _veh_id( $e->{'id'} );
	return {
		type => 'assembly',
		id => $id,
		props => {
			name => defined $props->{'name'} && !ref $props->{'name'} && length "$props->{'name'}" ? "$props->{'name'}" : $id,
			parent => _veh_id( $props->{'parent'} // '' ),
		},
		relations => ref $e->{'relations'} eq 'ARRAY' ? [ @{ $e->{'relations'} } ] : [],
	};
}

sub _veh_clean_electrical {
	my ($v) = @_;
	return {} unless ref $v eq 'HASH';
	my %out;
	for my $k ( keys %{$v} ) {
		next unless defined $k && !ref $k && $k =~ /\A[A-Za-z0-9_.-]{1,40}\z/;
		my $val = $v->{$k};
		next unless defined $val && !ref $val;
		my $num = _veh_num($val);
		$out{$k} = defined $num ? $num : "$val";
	}
	return \%out;
}

sub _veh_clean_part {
	my ($e) = @_;
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $id = _veh_id( $e->{'id'} );
	my $lib = _veh_id( $props->{'library_ref'} // '' );
	my $kind = lc( defined $props->{'kind'} && !ref $props->{'kind'} ? "$props->{'kind'}" : ( length $lib ? 'purchased' : 'made' ) );
	$kind = 'made' unless $VEH_PART_KIND{$kind};
	my $pos = _veh_pt( $props->{'position'} ) || { x => 0, y => 0, z => 0 };
	my $box = _veh_box( $props->{'envelope'} );
	my $assembly = _veh_id( $props->{'assembly'} // '' );
	my $tube = _veh_id( $props->{'tube'} // '' );
	my %out = (
		name => defined $props->{'name'} && !ref $props->{'name'} && length "$props->{'name'}" ? "$props->{'name'}" : $id,
		kind => $kind,
		assembly => $assembly,
		position => $pos,
		envelope => $box,
		tube => $tube,
		library_ref => $lib,
		electrical => _veh_clean_electrical( $props->{'electrical'} ),
	);
	for my $k (qw(mass_kg density_kg_m3 volume_mm3)) {
		my $v = _veh_num( $props->{$k} );
		$out{$k} = $v if defined $v && $v >= 0;
	}
	$out{'material'} = defined $props->{'material'} && !ref $props->{'material'} ? "$props->{'material'}" : '';
	my @rel = ref $e->{'relations'} eq 'ARRAY' ? @{ $e->{'relations'} } : ();
	push @rel, { type => 'in', to => $assembly } if length $assembly;
	push @rel, { type => 'uses', to => $tube } if length $tube;
	push @rel, { type => 'library', to => $lib } if length $lib;
	return { type => 'part', id => $id, props => \%out, relations => \@rel };
}

sub _veh_clean_fastener {
	my ($e) = @_;
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $id = _veh_id( $e->{'id'} );
	my $qty = _veh_num( $props->{'qty'} );
	$qty = 1 unless defined $qty && $qty >= 1;
	$qty = int( $qty + 0.5 );
	$qty = 9999 if $qty > 9999;
	my $kind = lc( defined $props->{'kind'} && !ref $props->{'kind'} && length "$props->{'kind'}" ? "$props->{'kind'}" : 'bolt' );
	my %out = (
		name => defined $props->{'name'} && !ref $props->{'name'} && length "$props->{'name'}" ? "$props->{'name'}" : $id,
		kind => $kind,
		size => defined $props->{'size'} && !ref $props->{'size'} ? "$props->{'size'}" : '',
		qty => $qty,
		material => defined $props->{'material'} && !ref $props->{'material'} ? "$props->{'material'}" : '',
		part => _veh_id( $props->{'part'} // '' ),
	);
	my $len = _veh_num( $props->{'length_mm'} );
	$out{'length_mm'} = $len if defined $len && $len >= 0;
	return {
		type => 'fastener',
		id => $id,
		props => \%out,
		relations => ( length $out{'part'} ? [ { type => 'on', to => $out{'part'} } ] : [] ),
	};
}

sub _veh_clean_drill {
	my ($e) = @_;
	my $props = ref $e->{'props'} eq 'HASH' ? $e->{'props'} : {};
	my $id = _veh_id( $e->{'id'} );
	my $qty = _veh_num( $props->{'qty'} );
	$qty = 1 unless defined $qty && $qty >= 1;
	$qty = int( $qty + 0.5 );
	$qty = 9999 if $qty > 9999;
	my $diam = _veh_num( $props->{'diameter_mm'} );
	$diam = 0 unless defined $diam && $diam > 0;
	my $depth = _veh_num( $props->{'depth_mm'} );
	$depth = 0 unless defined $depth && $depth > 0;
	my %out = (
		name => defined $props->{'name'} && !ref $props->{'name'} && length "$props->{'name'}" ? "$props->{'name'}" : $id,
		part => _veh_id( $props->{'part'} // '' ),
		diameter_mm => $diam,
		depth_mm => $depth,
		qty => $qty,
		through => ( _veh_bool( $props->{'through'} ) ? 1 : 0 ),
	);
	return {
		type => 'drill',
		id => $id,
		props => \%out,
		relations => ( length $out{'part'} ? [ { type => 'on', to => $out{'part'} } ] : [] ),
	};
}

sub _veh_entities {
	my ( $doc, $type ) = @_;
	$doc = design_vehicle_normalise($doc);
	my @e = @{ $doc->{'entities'} };
	return defined $type ? grep { ( $_->{'type'} // '' ) eq $type } @e : @e;
}

sub _veh_next_id {
	my ( $doc, $prefix ) = @_;
	my $n = 1;
	foreach my $e ( _veh_entities($doc) ) {
		my $id = $e->{'id'} // '';
		$n = $1 + 1 if $id =~ /\A\Q$prefix\E(\d+)\z/ && $1 + 1 > $n;
	}
	return $prefix . $n;
}

sub _veh_part_position {
	my ($part) = @_;
	my $p = ref $part->{'props'} eq 'HASH' ? $part->{'props'} : {};
	return _veh_pt( $p->{'position'} ) || { x => 0, y => 0, z => 0 };
}

sub _veh_part_envelope {
	my ( $doc, $part ) = @_;
	my $p = ref $part->{'props'} eq 'HASH' ? $part->{'props'} : {};
	my $box = _veh_box( $p->{'envelope'} );
	return $box if $box;
	my $tid = _veh_id( $p->{'tube'} // '' );
	if ( length $tid ) {
		my ($tube) = grep { ( $_->{'id'} // '' ) eq $tid } _veh_entities( $doc, 'tube' );
		if ($tube) {
			my $sw = _veh_sweep_props( $tube->{'props'} );
			return $sw->{'envelope'} if $sw->{'ok'};
		}
	}
	return undef;
}

sub _veh_part_mass {
	my ( $doc, $part ) = @_;
	my $p = ref $part->{'props'} eq 'HASH' ? $part->{'props'} : {};
	my $m = _veh_num( $p->{'mass_kg'} );
	return $m if defined $m && $m > 0;
	my $tid = _veh_id( $p->{'tube'} // '' );
	if ( length $tid ) {
		my ($tube) = grep { ( $_->{'id'} // '' ) eq $tid } _veh_entities( $doc, 'tube' );
		if ($tube) {
			my $sw = _veh_sweep_props( $tube->{'props'} );
			return $sw->{'mass_kg'} if $sw->{'ok'};
		}
	}
	my $vol = _veh_num( $p->{'volume_mm3'} );
	my $dens = _veh_material_density( $p->{'density_kg_m3'} );
	$dens = _veh_material_density( $p->{'material'} ) unless defined $dens;
	if ( defined $vol && $vol > 0 && defined $dens && $dens > 0 ) {
		return $vol * 1e-9 * $dens;
	}
	return 0;
}

sub _veh_box_pair {
	my ( $a, $b ) = @_;
	my @ox = ( ( $a->{'x'} + $a->{'w'} ) - $b->{'x'}, ( $b->{'x'} + $b->{'w'} ) - $a->{'x'} );
	my @oy = ( ( $a->{'y'} + $a->{'h'} ) - $b->{'y'}, ( $b->{'y'} + $b->{'h'} ) - $a->{'y'} );
	my @oz = ( ( $a->{'z'} + $a->{'d'} ) - $b->{'z'}, ( $b->{'z'} + $b->{'d'} ) - $a->{'z'} );
	my $minx = $ox[0] < $ox[1] ? $ox[0] : $ox[1];
	my $miny = $oy[0] < $oy[1] ? $oy[0] : $oy[1];
	my $minz = $oz[0] < $oz[1] ? $oz[0] : $oz[1];
	if ( $minx > 0 && $miny > 0 && $minz > 0 ) {
		my $depth = $minx;
		$depth = $miny if $miny < $depth;
		$depth = $minz if $minz < $depth;
		return { interference => 1, overlap_mm => $depth, overlap_volume_mm3 => $minx * $miny * $minz, clearance_mm => 0 };
	}
	my $gx = 0;
	$gx = $a->{'x'} - ( $b->{'x'} + $b->{'w'} ) if $a->{'x'} > ( $b->{'x'} + $b->{'w'} );
	$gx = $b->{'x'} - ( $a->{'x'} + $a->{'w'} ) if $b->{'x'} > ( $a->{'x'} + $a->{'w'} );
	my $gy = 0;
	$gy = $a->{'y'} - ( $b->{'y'} + $b->{'h'} ) if $a->{'y'} > ( $b->{'y'} + $b->{'h'} );
	$gy = $b->{'y'} - ( $a->{'y'} + $a->{'h'} ) if $b->{'y'} > ( $a->{'y'} + $a->{'h'} );
	my $gz = 0;
	$gz = $a->{'z'} - ( $b->{'z'} + $b->{'d'} ) if $a->{'z'} > ( $b->{'z'} + $b->{'d'} );
	$gz = $b->{'z'} - ( $a->{'z'} + $a->{'d'} ) if $b->{'z'} > ( $a->{'z'} + $a->{'d'} );
	$gx = 0 if $gx < 0;
	$gy = 0 if $gy < 0;
	$gz = 0 if $gz < 0;
	return { interference => 0, overlap_mm => 0, overlap_volume_mm3 => 0, clearance_mm => sqrt( $gx * $gx + $gy * $gy + $gz * $gz ) };
}

sub design_vehicle_materials {
	return [ map { { %{ $VEH_MATERIAL{$_} } } } @VEH_MATERIAL_ORDER ];
}

sub design_vehicle_profiles {
	return [ @VEH_PROFILES ];
}

sub design_vehicle_library {
	return [
		{ id => 'hub-motor-500w', title => '500 W hub motor', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 120, h => 120, d => 100 }, mass_kg => 3.2, electrical => { voltage_v => 48, current_a => 12, power_w => 500 } },
		{ id => 'controller-48v-18a', title => '48 V 18 A controller', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 110, h => 60, d => 40 }, mass_kg => 0.45, electrical => { voltage_v => 48, current_a => 18, fuse_a => 20 } },
		{ id => 'battery-48v-13ah', title => '48 V 13 Ah battery', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 360, h => 90, d => 140 }, mass_kg => 3.8, electrical => { voltage_v => 48, capacity_ah => 13, capacity_wh => 624, continuous_a => 18, fuse_a => 20 } },
		{ id => 'throttle', title => 'Thumb throttle', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 50, h => 30, d => 30 }, mass_kg => 0.05, electrical => { voltage_v => 5, current_a => 0.02 } },
		{ id => 'display', title => 'Handlebar display', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 85, h => 55, d => 25 }, mass_kg => 0.12, electrical => { voltage_v => 48, current_a => 0.05 } },
		{ id => 'wheel-26in', title => '26 in wheel', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 660, h => 660, d => 45 }, mass_kg => 1.6 },
		{ id => 'tyre-26x195', title => '26 x 1.95 tyre', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 660, h => 660, d => 50 }, mass_kg => 0.9 },
		{ id => 'sprocket-kit', title => 'Sprocket kit', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 140, h => 140, d => 20 }, mass_kg => 0.6 },
		{ id => 'headlight-48v', title => '48 V headlight', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 70, h => 50, d => 50 }, mass_kg => 0.15, electrical => { voltage_v => 48, power_w => 10, current_a => 0.21 } },
		{ id => 'tail-light-48v', title => '48 V tail light', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 40, h => 25, d => 15 }, mass_kg => 0.05, electrical => { voltage_v => 48, power_w => 3, current_a => 0.06 } },
		{ id => 'switch-20a', title => '20 A switch', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 20, h => 20, d => 15 }, mass_kg => 0.02, electrical => { voltage_v => 48, current_a => 20 } },
		{ id => 'fuse-20a', title => '20 A blade fuse', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 20, h => 10, d => 5 }, mass_kg => 0.01, electrical => { fuse_a => 20 } },
		{ id => 'wire-16awg', title => '16 AWG wire (per m)', kind => 'purchased', envelope => { x => 0, y => 0, z => 0, w => 1, h => 1, d => 1000 }, mass_kg => 0.03, electrical => { current_a => 10, resistance_ohm_per_m => 0.0137 } },
		{ id => 'bolt-m6x30', title => 'M6 x 30 bolt', kind => 'fastener', mass_kg => 0.012, fastener => { kind => 'bolt', size => 'M6', length_mm => 30 } },
		{ id => 'bolt-m8x40', title => 'M8 x 40 bolt', kind => 'fastener', mass_kg => 0.025, fastener => { kind => 'bolt', size => 'M8', length_mm => 40 } },
		{ id => 'rivet-32', title => '3.2 mm rivet', kind => 'fastener', mass_kg => 0.002, fastener => { kind => 'rivet', size => '3.2', length_mm => 8 } },
	];
}

sub design_vehicle_library_part {
	my ($id) = @_;
	$id = _veh_id($id);
	for my $item ( @{ design_vehicle_library() } ) {
		return $item if $item->{'id'} eq $id;
	}
	return undef;
}

sub design_vehicle_schema {
	return {
		id => 'vehicle',
		title => 'Vehicle',
		entity_schema => {
			tube => { required => [ 'id', 'path' ], props => { name => 'string', profile => [@VEH_PROFILES], diameter_mm => 'number', width_mm => 'number', height_mm => 'number', wall_mm => 'number', hollow => 'boolean', path => 'array', material => 'string', density_kg_m3 => 'number' } },
			assembly => { required => [ 'id' ], props => { name => 'string', parent => 'string' } },
			part => { required => [ 'id' ], props => { name => 'string', kind => [@VEH_PART_KINDS], assembly => 'string', position => 'hash', envelope => 'hash', mass_kg => 'number', material => 'string', density_kg_m3 => 'number', volume_mm3 => 'number', tube => 'string', library_ref => 'string', electrical => 'hash' } },
			fastener => { required => [ 'id' ], props => { name => 'string', kind => 'string', size => 'string', length_mm => 'number', qty => 'number', material => 'string', part => 'string' } },
			drill => { required => [ 'id' ], props => { name => 'string', part => 'string', diameter_mm => 'number', depth_mm => 'number', qty => 'number', through => 'boolean' } },
		},
		primitives => [qw(mass_cg route_motion dc_power dc_circuit lumped_thermal beam_deflection geometry)],
		rules => [
			{ id => 'envelope_interference', severity => 'error', check => 'design_vehicle_rules', message => 'Two part envelopes overlap.' },
			{ id => 'part_mass_missing', severity => 'warning', check => 'design_vehicle_rules', message => 'A part has no mass.' },
			{ id => 'tube_zero_length', severity => 'warning', check => 'design_vehicle_rules', message => 'A tube path has no length.' },
			{ id => 'battery_voltage_mismatch', severity => 'warning', check => 'design_vehicle_rules', message => 'An electrical part voltage differs from the battery bus.' },
			{ id => 'fuse_missing', severity => 'warning', check => 'design_vehicle_rules', message => 'A load has no fuse.' },
		],
		views => [qw(sketch view3d sheet)],
		libraries => {
			fields => { id => 'string', title => 'string', kind => 'string', envelope => 'hash', mass_kg => 'number', electrical => 'hash', fastener => 'hash' },
			provenance => 'hash',
			source => 'design_vehicle_library',
		},
		exporters => [
			{ id => 'vehicle_bom', format => 'csv', label => 'Vehicle BOM', run => 'bom' },
			{ id => 'vehicle_assembly_packet', format => 'pdf', label => 'Assembly packet', run => 'packet' },
		],
	};
}

sub design_vehicle_normalise {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my %out = %{$doc};
	my @entities;
	foreach my $e ( @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] } ) {
		next unless ref $e eq 'HASH';
		my $type = defined $e->{'type'} && !ref $e->{'type'} ? lc $e->{'type'} : '';
		if ( $type eq 'tube' ) {
			next unless length _veh_id( $e->{'id'} );
			push @entities, _veh_clean_tube($e);
		}
		elsif ( $type eq 'assembly' ) {
			next unless length _veh_id( $e->{'id'} );
			push @entities, _veh_clean_assembly($e);
		}
		elsif ( $type eq 'part' ) {
			next unless length _veh_id( $e->{'id'} );
			push @entities, _veh_clean_part($e);
		}
		elsif ( $type eq 'fastener' ) {
			next unless length _veh_id( $e->{'id'} );
			push @entities, _veh_clean_fastener($e);
		}
		elsif ( $type eq 'drill' ) {
			next unless length _veh_id( $e->{'id'} );
			push @entities, _veh_clean_drill($e);
		}
		else {
			push @entities, $e;
		}
	}
	$out{'entities'} = \@entities;
	return \%out;
}

sub design_vehicle_add_tube {
	my ( $doc, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	my $id = _veh_id( $a{'id'} // '' );
	$id = _veh_next_id( $doc, 't' ) unless length $id;
	return { ok => 0, error => 'duplicate_id', message => "a tube '$id' already exists" } if grep { ( $_->{'type'} // '' ) eq 'tube' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	my %props = %a;
	delete $props{'document'};
	delete $props{'op'};
	my $tube = _veh_clean_tube( { id => $id, props => \%props } );
	my $sw = _veh_sweep_props( $tube->{'props'} );
	my @entities = ( @{ $doc->{'entities'} }, $tube );
	return { ok => 0, error => $sw->{'error'}, message => $sw->{'message'}, entities => \@entities } unless $sw->{'ok'};
	return { ok => 1, id => $id, tube => $tube, sweep => $sw, entities => \@entities };
}

sub design_vehicle_set_tube {
	my ( $doc, $id, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	$id = _veh_id($id);
	my @entities = @{ $doc->{'entities'} };
	my ($idx) = grep { ( $entities[$_]{'type'} // '' ) eq 'tube' && ( $entities[$_]{'id'} // '' ) eq $id } 0 .. $#entities;
	return { ok => 0, error => 'not_found', message => "no tube '$id'", entities => \@entities } unless defined $idx;
	my %props = ( %{ $entities[$idx]{'props'} }, %a );
	delete $props{'document'};
	delete $props{'op'};
	my $tube = _veh_clean_tube( { id => $id, props => \%props } );
	my $sw = _veh_sweep_props( $tube->{'props'} );
	return { ok => 0, error => $sw->{'error'}, message => $sw->{'message'}, entities => \@entities } unless $sw->{'ok'};
	$entities[$idx] = $tube;
	return { ok => 1, id => $id, tube => $tube, sweep => $sw, entities => \@entities };
}

sub design_vehicle_tube_sweep {
	my ( $doc, $id ) = @_;
	if ( ref $doc eq 'HASH' && ( $doc->{'type'} // '' ) eq 'tube' && !defined $id ) {
		my $sw = _veh_sweep_props( $doc->{'props'} );
		$sw->{'id'} = $doc->{'id'} if $sw->{'ok'};
		return $sw;
	}
	$doc = design_vehicle_normalise($doc);
	$id = _veh_id($id);
	my ($tube) = grep { ( $_->{'type'} // '' ) eq 'tube' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	return { ok => 0, error => 'not_found', message => "no tube '$id'" } unless $tube;
	my $sw = _veh_sweep_props( $tube->{'props'} );
	$sw->{'id'} = $id if $sw->{'ok'};
	return $sw;
}

sub design_vehicle_add_assembly {
	my ( $doc, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	my $id = _veh_id( $a{'id'} // '' );
	$id = _veh_next_id( $doc, 'a' ) unless length $id;
	return { ok => 0, error => 'duplicate_id', message => "an assembly '$id' already exists" } if grep { ( $_->{'type'} // '' ) eq 'assembly' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	my $parent = _veh_id( $a{'parent'} // '' );
	if ( length $parent && !grep { ( $_->{'type'} // '' ) eq 'assembly' && ( $_->{'id'} // '' ) eq $parent } @{ $doc->{'entities'} } ) {
		return { ok => 0, error => 'unknown_parent', message => "no assembly '$parent'" };
	}
	my $assembly = _veh_clean_assembly( { id => $id, props => { name => $a{'name'}, parent => $parent } } );
	my @entities = ( @{ $doc->{'entities'} }, $assembly );
	return { ok => 1, id => $id, assembly => $assembly, entities => \@entities };
}

sub design_vehicle_set_assembly {
	my ( $doc, $id, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	$id = _veh_id($id);
	my @entities = @{ $doc->{'entities'} };
	my ($idx) = grep { ( $entities[$_]{'type'} // '' ) eq 'assembly' && ( $entities[$_]{'id'} // '' ) eq $id } 0 .. $#entities;
	return { ok => 0, error => 'not_found', message => "no assembly '$id'", entities => \@entities } unless defined $idx;
	my %props = ( %{ $entities[$idx]{'props'} }, %a );
	delete $props{'document'};
	delete $props{'op'};
	my $parent = _veh_id( $props{'parent'} // '' );
	if ( length $parent && $parent eq $id ) {
		return { ok => 0, error => 'cycle', message => 'an assembly cannot be its own parent', entities => \@entities };
	}
	$entities[$idx] = _veh_clean_assembly( { id => $id, props => \%props } );
	return { ok => 1, id => $id, assembly => $entities[$idx], entities => \@entities };
}

sub design_vehicle_add_part {
	my ( $doc, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	my $id = _veh_id( $a{'id'} // '' );
	$id = _veh_next_id( $doc, 'p' ) unless length $id;
	return { ok => 0, error => 'duplicate_id', message => "a part '$id' already exists" } if grep { ( $_->{'type'} // '' ) eq 'part' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	my %props = %a;
	delete $props{'document'};
	delete $props{'op'};
	my $lib_id = _veh_id( $props{'library_ref'} // $props{'from_library'} // '' );
	delete $props{'from_library'};
	if ( length $lib_id ) {
		my $lib = design_vehicle_library_part($lib_id);
		return { ok => 0, error => 'unknown_library_part', message => "no library part '$lib_id'" } unless $lib;
		$props{'library_ref'} = $lib_id;
		$props{'name'} = $lib->{'title'} if !defined $props{'name'} || ref $props{'name'} || !length "$props{'name'}" || $props{'name'} eq $id;
		$props{'kind'} = 'purchased' unless defined $props{'kind'} && $VEH_PART_KIND{ lc "$props{'kind'}" };
		if ( ref $props{'envelope'} ne 'HASH' && ref $lib->{'envelope'} eq 'HASH' ) {
			my %env = %{ $lib->{'envelope'} };
			my $pos = _veh_pt( $props{'position'} );
			if ($pos) {
				$env{'x'} = $pos->{'x'} - ( $env{'w'} // 0 ) / 2;
				$env{'y'} = $pos->{'y'} - ( $env{'h'} // 0 ) / 2;
				$env{'z'} = $pos->{'z'} - ( $env{'d'} // 0 ) / 2;
			}
			$props{'envelope'} = \%env;
		}
		$props{'mass_kg'} = $lib->{'mass_kg'} unless defined $props{'mass_kg'} && !ref $props{'mass_kg'};
		$props{'electrical'} = $lib->{'electrical'} if ref $lib->{'electrical'} eq 'HASH' && ref $props{'electrical'} ne 'HASH';
	}
	my $assembly = _veh_id( $props{'assembly'} // '' );
	if ( length $assembly && !grep { ( $_->{'type'} // '' ) eq 'assembly' && ( $_->{'id'} // '' ) eq $assembly } @{ $doc->{'entities'} } ) {
		return { ok => 0, error => 'unknown_assembly', message => "no assembly '$assembly'" };
	}
	my $tube = _veh_id( $props{'tube'} // '' );
	if ( length $tube && !grep { ( $_->{'type'} // '' ) eq 'tube' && ( $_->{'id'} // '' ) eq $tube } @{ $doc->{'entities'} } ) {
		return { ok => 0, error => 'unknown_tube', message => "no tube '$tube'" };
	}
	my $part = _veh_clean_part( { id => $id, props => \%props, relations => [] } );
	my @entities = ( @{ $doc->{'entities'} }, $part );
	return { ok => 1, id => $id, part => $part, mass_kg => _veh_part_mass( $doc, $part ), entities => \@entities };
}

sub design_vehicle_set_part {
	my ( $doc, $id, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	$id = _veh_id($id);
	my @entities = @{ $doc->{'entities'} };
	my ($idx) = grep { ( $entities[$_]{'type'} // '' ) eq 'part' && ( $entities[$_]{'id'} // '' ) eq $id } 0 .. $#entities;
	return { ok => 0, error => 'not_found', message => "no part '$id'", entities => \@entities } unless defined $idx;
	my %props = ( %{ $entities[$idx]{'props'} }, %a );
	delete $props{'document'};
	delete $props{'op'};
	my $part = _veh_clean_part( { id => $id, props => \%props, relations => $entities[$idx]{'relations'} } );
	$entities[$idx] = $part;
	return { ok => 1, id => $id, part => $part, mass_kg => _veh_part_mass( $doc, $part ), entities => \@entities };
}

sub design_vehicle_add_fastener {
	my ( $doc, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	my $id = _veh_id( $a{'id'} // '' );
	$id = _veh_next_id( $doc, 'f' ) unless length $id;
	return { ok => 0, error => 'duplicate_id', message => "a fastener '$id' already exists" } if grep { ( $_->{'type'} // '' ) eq 'fastener' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	my %props = %a;
	delete $props{'document'};
	delete $props{'op'};
	my $f = _veh_clean_fastener( { id => $id, props => \%props } );
	my @entities = ( @{ $doc->{'entities'} }, $f );
	return { ok => 1, id => $id, fastener => $f, entities => \@entities };
}

sub design_vehicle_add_drill {
	my ( $doc, %a ) = @_;
	$doc = design_vehicle_normalise($doc);
	my $id = _veh_id( $a{'id'} // '' );
	$id = _veh_next_id( $doc, 'd' ) unless length $id;
	return { ok => 0, error => 'duplicate_id', message => "a drill '$id' already exists" } if grep { ( $_->{'type'} // '' ) eq 'drill' && ( $_->{'id'} // '' ) eq $id } @{ $doc->{'entities'} };
	my %props = %a;
	delete $props{'document'};
	delete $props{'op'};
	my $d = _veh_clean_drill( { id => $id, props => \%props } );
	my @entities = ( @{ $doc->{'entities'} }, $d );
	return { ok => 1, id => $id, drill => $d, entities => \@entities };
}

sub design_vehicle_delete {
	my ( $doc, $id ) = @_;
	$doc = design_vehicle_normalise($doc);
	$id = _veh_id($id);
	my @entities = @{ $doc->{'entities'} };
	my @kept = grep { ( $_->{'id'} // '' ) ne $id } @entities;
	return { ok => 0, error => 'not_found', message => "no entity '$id'", entities => \@entities } if scalar( @kept ) == scalar( @entities );
	return { ok => 1, id => $id, entities => \@kept };
}

sub design_vehicle_assembly_tree {
	my ($doc) = @_;
	$doc = design_vehicle_normalise($doc);
	my @assemblies = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'assembly' );
	my @parts = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'part' );
	my %asm = map { ( $_->{'id'} => $_ ) } @assemblies;
	my %children_of;
	my @roots;
	for my $a (@assemblies) {
		my $parent = $a->{'props'}{'parent'} // '';
		if ( length $parent && $asm{$parent} ) { push @{ $children_of{$parent} }, $a->{'id'}; }
		else { push @roots, $a->{'id'}; }
	}
	my %parts_of;
	my @loose;
	for my $p (@parts) {
		my $as = $p->{'props'}{'assembly'} // '';
		if ( length $as && $asm{$as} ) { push @{ $parts_of{$as} }, $p; }
		else { push @loose, $p; }
	}
	my $build;
	$build = sub {
		my ( $aid, $seen ) = @_;
		$seen ||= {};
		return undef if $seen->{$aid};
		$seen->{$aid} = 1;
		my $a = $asm{$aid};
		my $mass = 0;
		my ( $sx, $sy, $sz ) = ( 0, 0, 0 );
		my @children;
		for my $cid ( @{ $children_of{$aid} || [] } ) {
			my $c = $build->( $cid, $seen );
			next unless $c;
			push @children, $c;
			$mass += $c->{'mass_kg'};
			$sx += ( $c->{'mass_kg'} * $c->{'cg'}{'x'} );
			$sy += ( $c->{'mass_kg'} * $c->{'cg'}{'y'} );
			$sz += ( $c->{'mass_kg'} * $c->{'cg'}{'z'} );
		}
		my @pnodes;
		for my $p ( @{ $parts_of{$aid} || [] } ) {
			my $m = _veh_part_mass( $doc, $p );
			my $pos = _veh_part_position($p);
			$mass += $m;
			$sx += $m * $pos->{'x'};
			$sy += $m * $pos->{'y'};
			$sz += $m * $pos->{'z'};
			push @pnodes, { id => $p->{'id'}, name => $p->{'props'}{'name'}, kind => 'part', part_kind => $p->{'props'}{'kind'}, mass_kg => $m, position => $pos };
		}
		my $cg = $mass > 0 ? { x => $sx / $mass, y => $sy / $mass, z => $sz / $mass } : { x => 0, y => 0, z => 0 };
		return { id => $aid, name => $a->{'props'}{'name'}, kind => 'assembly', mass_kg => $mass, cg => $cg, assemblies => \@children, parts => \@pnodes };
	};
	my @tree;
	my ( $total, $tx, $ty, $tz ) = ( 0, 0, 0, 0 );
	for my $rid (@roots) {
		my $node = $build->($rid);
		next unless $node;
		push @tree, $node;
		$total += $node->{'mass_kg'};
		$tx += $node->{'mass_kg'} * $node->{'cg'}{'x'};
		$ty += $node->{'mass_kg'} * $node->{'cg'}{'y'};
		$tz += $node->{'mass_kg'} * $node->{'cg'}{'z'};
	}
	my @pnode;
	for my $p (@loose) {
		my $m = _veh_part_mass( $doc, $p );
		my $pos = _veh_part_position($p);
		$total += $m;
		$tx += $m * $pos->{'x'};
		$ty += $m * $pos->{'y'};
		$tz += $m * $pos->{'z'};
		push @pnode, { id => $p->{'id'}, name => $p->{'props'}{'name'}, kind => 'part', part_kind => $p->{'props'}{'kind'}, mass_kg => $m, position => $pos };
	}
	my $cg = $total > 0 ? { x => $tx / $total, y => $ty / $total, z => $tz / $total } : { x => 0, y => 0, z => 0 };
	return { ok => 1, assemblies => \@tree, parts => \@pnode, assembly_count => scalar @assemblies, part_count => scalar @parts, mass_kg => $total, cg => $cg };
}

sub design_vehicle_interference {
	my ( $doc, %opt ) = @_;
	$doc = design_vehicle_normalise($doc);
	my @parts = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'part' );
	my @boxed;
	for my $p (@parts) {
		my $box = _veh_part_envelope( $doc, $p );
		next unless $box;
		push @boxed, [ $p, $box ];
	}
	my @pairs;
	my @interferences;
	my @near;
	my $min_clear;
	my $threshold = _veh_num( $opt{'clearance_mm'} );
	$threshold = 0 unless defined $threshold && $threshold >= 0;
	for my $i ( 0 .. $#boxed ) {
		for my $j ( $i + 1 .. $#boxed ) {
			my ( $pa, $ba ) = @{ $boxed[$i] };
			my ( $pb, $bb ) = @{ $boxed[$j] };
			my $r = _veh_box_pair( $ba, $bb );
			my $row = { a => $pa->{'id'}, b => $pb->{'id'}, a_name => $pa->{'props'}{'name'}, b_name => $pb->{'props'}{'name'}, %{$r} };
			push @pairs, $row;
			if ( $r->{'interference'} ) {
				push @interferences, $row;
			}
			else {
				$min_clear = $r->{'clearance_mm'} if !defined $min_clear || $r->{'clearance_mm'} < $min_clear;
				push @near, $row if $threshold > 0 && $r->{'clearance_mm'} <= $threshold;
			}
		}
	}
	return {
		ok => 1,
		checked => scalar @boxed,
		pairs => \@pairs,
		interferences => \@interferences,
		interference_count => scalar @interferences,
		near => \@near,
		min_clearance_mm => ( defined $min_clear ? $min_clear : undef ),
	};
}

sub design_vehicle_fastener_list {
	my ($doc) = @_;
	$doc = design_vehicle_normalise($doc);
	my @fasteners = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'fastener' );
	my @drills = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'drill' );
	my %fagg;
	my $fcount = 0;
	for my $f (@fasteners) {
		my $p = $f->{'props'};
		my $key = join( '|', $p->{'kind'} // '', $p->{'size'} // '', ( defined $p->{'length_mm'} ? _veh_fmt_num( $p->{'length_mm'} ) : '' ) );
		$fagg{$key} ||= { kind => $p->{'kind'}, size => $p->{'size'}, length_mm => $p->{'length_mm'}, material => $p->{'material'}, qty => 0, ids => [] };
		$fagg{$key}{'qty'} += $p->{'qty'} // 1;
		push @{ $fagg{$key}{'ids'} }, $f->{'id'};
		$fcount += $p->{'qty'} // 1;
	}
	my @frows = sort { $a->{'kind'} cmp $b->{'kind'} || $a->{'size'} cmp $b->{'size'} || ( $a->{'length_mm'} // 0 ) <=> ( $b->{'length_mm'} // 0 ) } values %fagg;
	my %dagg;
	my $dcount = 0;
	for my $d (@drills) {
		my $p = $d->{'props'};
		my $key = join( '|', _veh_fmt_num( $p->{'diameter_mm'} ), _veh_fmt_num( $p->{'depth_mm'} ), ( $p->{'through'} ? 'through' : 'blind' ) );
		$dagg{$key} ||= { diameter_mm => $p->{'diameter_mm'}, depth_mm => $p->{'depth_mm'}, through => $p->{'through'}, qty => 0, ids => [], parts => {} };
		$dagg{$key}{'qty'} += $p->{'qty'} // 1;
		push @{ $dagg{$key}{'ids'} }, $d->{'id'};
		$dagg{$key}{'parts'}{ $p->{'part'} // '' } += $p->{'qty'} // 1 if length( $p->{'part'} // '' );
		$dcount += $p->{'qty'} // 1;
	}
	my @drows = sort { $a->{'diameter_mm'} <=> $b->{'diameter_mm'} || $a->{'depth_mm'} <=> $b->{'depth_mm'} } values %dagg;
	return { ok => 1, fasteners => \@frows, drills => \@drows, fastener_count => $fcount, drill_count => $dcount };
}

sub design_vehicle_bom {
	my ($doc) = @_;
	$doc = design_vehicle_normalise($doc);
	my @parts = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'part' );
	my @rows;
	my ( $made, $purchased, $made_mass, $purchased_mass ) = ( 0, 0, 0, 0 );
	for my $p (@parts) {
		my $m = _veh_part_mass( $doc, $p );
		my $kind = $p->{'props'}{'kind'} || 'made';
		if ( $kind eq 'purchased' ) { $purchased++; $purchased_mass += $m; }
		else { $made++; $made_mass += $m; }
		push @rows, {
			id => $p->{'id'}, name => $p->{'props'}{'name'}, kind => $kind,
			mass_kg => $m, material => $p->{'props'}{'material'},
			library_ref => $p->{'props'}{'library_ref'}, tube => $p->{'props'}{'tube'},
		};
	}
	return {
		ok => 1, rows => \@rows, made_count => $made, purchased_count => $purchased,
		made_mass_kg => $made_mass, purchased_mass_kg => $purchased_mass,
		total_mass_kg => $made_mass + $purchased_mass,
	};
}

sub design_vehicle_mass_rollup {
	my ($doc) = @_;
	$doc = design_vehicle_normalise($doc);
	my @parts = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'part' );
	my ( $total, $sx, $sy, $sz ) = ( 0, 0, 0, 0 );
	my @items;
	for my $p (@parts) {
		my $m = _veh_part_mass( $doc, $p );
		my $pos = _veh_part_position($p);
		my $label = $p->{'props'}{'name'} // $p->{'id'};
		push @items, { id => $p->{'id'}, label => $label, mass_kg => $m, position => $pos };
		$total += $m;
		$sx += $m * $pos->{'x'};
		$sy += $m * $pos->{'y'};
		$sz += $m * $pos->{'z'};
	}
	my $cg = $total > 0 ? { x => $sx / $total, y => $sy / $total, z => $sz / $total } : { x => 0, y => 0, z => 0 };
	my @expr;
	for my $it (@items) {
		next unless $it->{'mass_kg'} > 0;
		my $label = $it->{'label'};
		$label =~ s/[;:@]//g;
		$label =~ s/^\s+|\s+$//g;
		$label = 'item' unless length $label;
		push @expr, sprintf(
			'%s: %s kg @ %s mm, %s mm, %s mm', $label,
			_veh_fmt_num( $it->{'mass_kg'} ),
			_veh_fmt_num( $it->{'position'}{'x'} ),
			_veh_fmt_num( $it->{'position'}{'y'} ),
			_veh_fmt_num( $it->{'position'}{'z'} )
		);
	}
	return {
		ok => 1, mass_kg => $total, cg => $cg, items => \@items,
		count => scalar @items, items_expr => join( '; ', @expr ),
	};
}

sub design_vehicle_analyses {
	my ( $doc, %opt ) = @_;
	my $norm = design_vehicle_normalise($doc);
	my $rollup = design_vehicle_mass_rollup($norm);
	my $num = sub {
		my ( $key, $default ) = @_;
		my $v = _veh_num( $opt{$key} );
		return defined $v ? $v : $default;
	};
	my $motor_power = $num->( 'motor_power', 250 );
	my $efficiency = $num->( 'efficiency', 80 );
	my $crr = $num->( 'rolling_coefficient', 0.012 );
	my $drag_area = $num->( 'drag_area', 0 );
	my $speed_limit = $num->( 'speed_limit_kmh', 0 );
	my $route = defined $opt{'route'} && !ref $opt{'route'} && length "$opt{'route'}" ? "$opt{'route'}" : '1000, 0';
	my $voltage = $num->( 'voltage', 48 );
	my $current = $num->( 'current', 15 );
	my $duration = $num->( 'duration', 1 );
	my $wire_length = $num->( 'wire_length', 2 );
	my $wire_area = $num->( 'wire_area', 1.5 );
	my $drop_pct = $num->( 'acceptable_drop_percent', 3 );
	my $thermal_power = $num->( 'thermal_power', 10 );
	my $thermal_r = $num->( 'thermal_resistance', 1.5 );
	my $ambient = $num->( 'ambient', 25 );
	my $battery_energy = $num->( 'battery_energy', 0 );
	my @records;
	my $target = ref $doc eq 'HASH' ? $doc : {};
	$target->{'derived'} = {} unless ref $target->{'derived'} eq 'HASH';
	my $run = sub {
		my ( $id, $primitive, $exprs ) = @_;
		my $res = eval { design_analysis_record( $target, $id, $primitive, $exprs ) };
		my $err = $@;
		$res = { ok => 0, error => 'analysis_failed', message => "$err" } if ref $res ne 'HASH' || $err;
		push @records, { id => $id, primitive => $primitive, ok => ( $res->{'ok'} ? 1 : 0 ), record => $res->{'record'}, error => $res->{'error'}, message => $res->{'message'} };
		return $res;
	};
	if ( scalar @{ $rollup->{'items'} } && length $rollup->{'items_expr'} ) {
		$run->( 'vehicle_mass', 'mass_cg', { items => $rollup->{'items_expr'} } );
	}
	if ( $rollup->{'mass_kg'} > 0 ) {
		$run->( 'vehicle_route', 'route_motion', {
			route => $route,
			system_mass => _veh_fmt_num( $rollup->{'mass_kg'} ) . ' kg',
			motor_power => _veh_fmt_num($motor_power) . ' W',
			efficiency => _veh_fmt_num($efficiency) . ' %',
			rolling_coefficient => _veh_fmt_num($crr),
			drag_area => _veh_fmt_num($drag_area) . ' m2',
			speed_limit_kmh => _veh_fmt_num($speed_limit) . ' km/h',
			battery_energy => _veh_fmt_num($battery_energy) . ' Wh',
		} );
	}
	$run->( 'vehicle_power', 'dc_power', {
		voltage => _veh_fmt_num($voltage) . ' V',
		current => _veh_fmt_num($current) . ' A',
		duration => _veh_fmt_num($duration) . ' h',
	} );
	$run->( 'vehicle_wire', 'dc_circuit', {
		length => _veh_fmt_num($wire_length) . ' m',
		current => _veh_fmt_num($current) . ' A',
		voltage => _veh_fmt_num($voltage) . ' V',
		wire_area => _veh_fmt_num($wire_area) . ' mm2',
		acceptable_drop_percent => _veh_fmt_num($drop_pct) . ' %',
	} );
	$run->( 'vehicle_thermal', 'lumped_thermal', {
		power => _veh_fmt_num($thermal_power) . ' W',
		thermal_resistance => _veh_fmt_num($thermal_r) . ' K/W',
		ambient => _veh_fmt_num($ambient) . ' degC',
	} );
	my %outputs;
	for my $r (@records) {
		next unless $r->{'ok'} && ref $r->{'record'} eq 'HASH';
		$outputs{ $r->{'id'} } = {
			primitive => $r->{'primitive'},
			outputs => $r->{'record'}{'outputs'},
			inputs => $r->{'record'}{'inputs'},
			assumptions => $r->{'record'}{'assumptions'},
		};
	}
	return {
		ok => 1, records => \@records, outputs => \%outputs,
		derived => $target->{'derived'}, mass_rollup => $rollup,
		params => {
			motor_power => $motor_power, efficiency => $efficiency, rolling_coefficient => $crr,
			route => $route, voltage => $voltage, current => $current,
			wire_length => $wire_length, wire_area => $wire_area,
		},
	};
}

sub design_vehicle_rules {
	my ( $doc, %opt ) = @_;
	$doc = design_vehicle_normalise($doc);
	my @results;
	my $push = sub {
		my ( $id, $sev, $passed, $msg, $refs ) = @_;
		push @results, { id => $id, severity => $sev, passed => ( $passed ? 1 : 0 ), message => $msg, refs => ( ref $refs eq 'ARRAY' ? $refs : [] ) };
	};
	my @parts = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'part' );
	my @tubes = sort { ( $a->{'id'} // '' ) cmp ( $b->{'id'} // '' ) } _veh_entities( $doc, 'tube' );

	# envelope_interference
	{
		my $inter = design_vehicle_interference($doc);
		my @fails = map { "$_->{'a'} and $_->{'b'} overlap by " . sprintf( '%.1f mm', $_->{'overlap_mm'} ) } @{ $inter->{'interferences'} };
		$push->( 'envelope_interference', 'error', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'no part envelopes overlap', [ map { ( $_->{'a'}, $_->{'b'} ) } @{ $inter->{'interferences'} } ] );
	}

	# part_mass_missing
	{
		my @fails;
		for my $p (@parts) {
			my $m = _veh_part_mass( $doc, $p );
			push @fails, "part $p->{'id'} has no mass" unless $m > 0;
		}
		$push->( 'part_mass_missing', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'every part has a mass', [] );
	}

	# tube_zero_length
	{
		my @fails;
		for my $t (@tubes) {
			my $sw = _veh_sweep_props( $t->{'props'} );
			push @fails, "tube $t->{'id'} has no swept length" unless $sw->{'ok'};
		}
		$push->( 'tube_zero_length', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'every tube has a swept length', [] );
	}

	# battery_voltage_mismatch
	{
		my @fails;
		my $bus;
		for my $p (@parts) {
			my $e = $p->{'props'}{'electrical'} || {};
			my $v = _veh_num( $e->{'voltage_v'} );
			next unless defined $v && $v > 0;
			my $ref = $p->{'props'}{'library_ref'} // '';
			$bus = $v if !defined $bus && ( $ref =~ /battery/i || defined $e->{'capacity_ah'} || defined $e->{'capacity_wh'} );
		}
		if ( defined $bus ) {
			for my $p (@parts) {
				my $e = $p->{'props'}{'electrical'} || {};
				my $v = _veh_num( $e->{'voltage_v'} );
				next unless defined $v && $v > 0 && $v != $bus;
				my $ref = $p->{'props'}{'library_ref'} // '';
				next unless $ref =~ /(motor|controller|throttle|display)/i;
				push @fails, "part $p->{'id'} is $v V but the battery bus is $bus V";
			}
		}
		$push->( 'battery_voltage_mismatch', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'electrical parts match the battery bus voltage', [] );
	}

	# fuse_missing
	{
		my @fails;
		my $has_fuse = 0;
		for my $p (@parts) {
			my $e = $p->{'props'}{'electrical'} || {};
			my $f = _veh_num( $e->{'fuse_a'} );
			$has_fuse = 1 if defined $f && $f > 0;
		}
		if ( !$has_fuse ) {
			for my $p (@parts) {
				my $e = $p->{'props'}{'electrical'} || {};
				my $i = _veh_num( $e->{'current_a'} );
				my $pw = _veh_num( $e->{'power_w'} );
				next unless ( defined $i && $i >= 5 ) || ( defined $pw && $pw > 0 );
				push @fails, "part $p->{'id'} draws current with no fuse declared";
			}
		}
		$push->( 'fuse_missing', 'warning', scalar(@fails) ? 0 : 1, scalar(@fails) ? join( '; ', @fails ) : 'a fuse is declared for the electrical load', [] );
	}

	my %count = ( total => scalar @results, passed => 0, failed => 0, warnings => 0, errors => 0 );
	for my $r (@results) {
		if ( $r->{'passed'} ) { $count{'passed'}++; next; }
		$count{'failed'}++;
		if ( $r->{'severity'} eq 'warning' ) { $count{'warnings'}++; }
		else { $count{'errors'}++; }
	}
	return { ok => 1, results => \@results, counts => \%count };
}

sub design_vehicle_packet {
	my ( $doc, %opt ) = @_;
	$doc = design_vehicle_normalise($doc);
	my $bom = design_vehicle_bom($doc);
	my $rollup = design_vehicle_mass_rollup($doc);
	my $fast = design_vehicle_fastener_list($doc);
	my @lines = ( 'Vehicle assembly sheet', '' );
	push @lines, 'Mass roll-up', sprintf( 'total %.3f kg  cg %.1f, %.1f, %.1f mm', $rollup->{'mass_kg'}, $rollup->{'cg'}{'x'}, $rollup->{'cg'}{'y'}, $rollup->{'cg'}{'z'} ), '';
	push @lines, 'Bill of materials', 'id name kind mass_kg material library';
	for my $r ( @{ $bom->{'rows'} } ) {
		push @lines, join( ' ', $r->{'id'}, $r->{'name'}, $r->{'kind'}, sprintf( '%.3f', $r->{'mass_kg'} ), ( $r->{'material'} // '' ), ( $r->{'library_ref'} // '' ) );
	}
	push @lines, '', 'Tube lengths';
	for my $t ( _veh_entities( $doc, 'tube' ) ) {
		my $sw = design_vehicle_tube_sweep( $doc, $t->{'id'} );
		push @lines, sprintf( 'tube %s %s length %.1f mm mass %.3f kg', $t->{'id'}, ( $t->{'props'}{'name'} // '' ), ( $sw->{'length_mm'} // 0 ), ( $sw->{'mass_kg'} // 0 ) ) if $sw->{'ok'};
	}
	push @lines, '', 'Fasteners';
	for my $f ( @{ $fast->{'fasteners'} } ) {
		push @lines, join( ' ', $f->{'kind'}, $f->{'size'}, ( defined $f->{'length_mm'} ? sprintf( 'x%.0f', $f->{'length_mm'} ) : '' ), sprintf( 'qty %d', $f->{'qty'} ) );
	}
	push @lines, '', 'Holes';
	for my $d ( @{ $fast->{'drills'} } ) {
		push @lines, sprintf( 'dia %.1f mm %s qty %d', $d->{'diameter_mm'}, ( $d->{'through'} ? 'through' : 'blind' ), $d->{'qty'} );
	}
	my $pdf = design_packet_pdf( \@lines, size => ( $opt{'size'} || 'a4' ) );
	require MIME::Base64;
	my @files;
	push @files, { name => 'vehicle_assembly.pdf', mime => 'application/pdf', encoding => 'base64', data => MIME::Base64::encode_base64( $pdf->{'data'} // '', '' ) } if ref $pdf eq 'HASH' && defined $pdf->{'data'};
	return {
		ok => 1,
		bom => { rows => $bom->{'rows'}, made_count => $bom->{'made_count'}, purchased_count => $bom->{'purchased_count'}, total_mass_kg => $bom->{'total_mass_kg'} },
		mass => { mass_kg => $rollup->{'mass_kg'}, cg => $rollup->{'cg'} },
		fasteners => $fast->{'fasteners'},
		drills => $fast->{'drills'},
		files => \@files,
		pdf_bytes => ( ref $pdf eq 'HASH' ? $pdf->{'byte_length'} : 0 ),
		pdf_sha256 => ( ref $pdf eq 'HASH' ? $pdf->{'sha256'} : '' ),
		pages => ( ref $pdf eq 'HASH' ? $pdf->{'page_count'} : 0 ),
		assumptions => [
			'Envelope checks are axis-aligned bounding boxes: a clearance check, not a collision mesh.',
			'Swept lengths come from the tube centreline polyline; corner bend allowance is not modelled.',
			'Tier 1 motion, power, wire and thermal numbers guide decisions; they do not replace a prototype or a qualified reviewer.',
		],
	};
}

sub design_vehicle_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc( defined $req->{'op'} ? "$req->{'op'}" : 'schema' );
	my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : { entities => [] };
	my %args = %{$req};
	my $finish = sub {
		my ($res) = @_;
		my $norm = design_vehicle_normalise($doc);
		if ( ref $res eq 'HASH' ) {
			$res->{'entities'} = $norm->{'entities'} unless ref $res->{'entities'} eq 'ARRAY';
			$res->{'ok'} = 1 unless defined $res->{'ok'};
			return $res;
		}
		return { ok => 0, error => 'vehicle_failed', entities => $norm->{'entities'} };
	};
	return { ok => 1, schema => design_vehicle_schema(), profiles => design_vehicle_profiles(), materials => design_vehicle_materials() } if $op eq 'schema';
	return $finish->( { ok => 1, library => design_vehicle_library(), materials => design_vehicle_materials(), profiles => design_vehicle_profiles() } ) if $op eq 'library';
	return $finish->( { ok => 1 } ) if $op eq 'normalise';
	return $finish->( design_vehicle_add_tube( $doc, %args ) ) if $op eq 'add_tube';
	return $finish->( design_vehicle_set_tube( $doc, $req->{'id'}, %args ) ) if $op eq 'set_tube';
	return $finish->( design_vehicle_tube_sweep( $doc, $req->{'id'} ) ) if $op eq 'tube_sweep';
	return $finish->( design_vehicle_add_assembly( $doc, %args ) ) if $op eq 'add_assembly';
	return $finish->( design_vehicle_set_assembly( $doc, $req->{'id'}, %args ) ) if $op eq 'set_assembly';
	return $finish->( design_vehicle_add_part( $doc, %args ) ) if $op eq 'add_part';
	return $finish->( design_vehicle_set_part( $doc, $req->{'id'}, %args ) ) if $op eq 'set_part';
	return $finish->( design_vehicle_add_fastener( $doc, %args ) ) if $op eq 'add_fastener';
	return $finish->( design_vehicle_add_drill( $doc, %args ) ) if $op eq 'add_drill';
	return $finish->( design_vehicle_delete( $doc, $req->{'id'} ) ) if $op eq 'delete';
	return $finish->( design_vehicle_mass_rollup($doc) ) if $op eq 'mass';
	return $finish->( design_vehicle_assembly_tree($doc) ) if $op eq 'tree';
	return $finish->( design_vehicle_interference( $doc, clearance_mm => $req->{'clearance_mm'} ) ) if $op eq 'interference';
	return $finish->( design_vehicle_fastener_list($doc) ) if $op eq 'fasteners';
	return $finish->( design_vehicle_bom($doc) ) if $op eq 'bom';
	return $finish->( design_vehicle_analyses( $doc, %args ) ) if $op eq 'analyses';
	return $finish->( design_vehicle_rules($doc) ) if $op eq 'rules';
	return $finish->( design_vehicle_packet( $doc, size => ( $req->{'size'} || 'a4' ) ) ) if $op eq 'packet';
	return { ok => 0, error => 'unknown vehicle op', reason => "unknown vehicle op '$op'", entities => design_vehicle_normalise($doc)->{'entities'} };
}

1;
