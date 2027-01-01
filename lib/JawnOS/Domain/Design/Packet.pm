#!/usr/bin/env perl
package subs;

# Design slice 8: the contractor packet builder. A packet is what a maker
# receives: dimensioned plan and elevation PDF sheets (in the design's
# display unit plus mm), room and opening schedules, a study/plate cut list,
# the analysis assumptions, the engineer-review notice and the engineering
# summary sheet from slice 5. The honest footer is kept on every packet: it is
# drawings and a bill of materials, not a permit set.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use Digest::SHA qw(sha256_hex);
use JawnOS::PDF ();

my @NOT_A_PERMIT = (
	'This packet is drawings and a bill of materials, not a permit set.',
	'Structural sizing and stamped drawings need a licensed designer or engineer.',
	'Tier 0-1 numbers guide decisions; they do not replace a prototype or a qualified reviewer.',
);

sub _pkt_now {
	my $t = eval { &subs::rightNow() };
	return $t if defined $t && !ref $t && $t =~ /\A\d+(?:\.\d+)?\z/;
	return int(time() * 1000);
}

sub _pkt_unit {
	my ($doc, $unit) = @_;
	$unit = lc(defined $unit && !ref $unit ? "$unit" : '');
	return $unit if $unit =~ /\A(?:mm|cm|in)\z/;
	if (ref $doc eq 'HASH' && ref $doc->{'units'} eq 'HASH' && defined $doc->{'units'}{'display'}) {
		my $u = lc "$doc->{'units'}{'display'}";
		return $u if $u =~ /\A(?:mm|cm|in)\z/;
	}
	return 'cm';
}

# A simple paginated PDF from text lines: a bold title, then lines in
# Helvetica; the writer is JawnOS::PDF. Returns { ok, format, data, ... }.
sub design_packet_pdf {
	my ($lines, %opt) = @_;
	$lines = [] unless ref $lines eq 'ARRAY';
	my $pdf = JawnOS::PDF->new(size => $opt{'size'} || 'a4', quiet => 1);
	my $margin = [ $pdf->margin ];
	my $left = $margin->[0];
	my $top = $margin->[1];
	my $bottom = $pdf->bottom();
	my $y = $top + 8;
	my $first = 1;
	foreach my $line (@{$lines}) {
		my ($text, $style) = ref $line eq 'ARRAY' ? @{$line} : ($line, undef);
		$text = defined $text ? "$text" : '';
		my $font = ($first || ($style && $style eq 'bold')) ? 'Helvetica-Bold' : 'Helvetica';
		my $size = $first ? 14 : 10;
		my $step = $first ? 22 : 14;
		if ($y + $step > $bottom) {
			$pdf->new_page();
			$y = $top + 8;
		}
		if (length $text) {
			$pdf->text($text, $left, $y, font => $font, size => $size);
		}
		$y += $step;
		$first = 0;
	}
	my $data = $pdf->bytes();
	return {
		ok => 1,
		format => 'pdf',
		data => $data,
		byte_length => length $data,
		page_count => $pdf->page_count,
		sha256 => sha256_hex($data),
	};
}

# The room and opening schedules and the plate/study cut list from the house
# plan. Rows are plain data so the sheet view and the packet share them.
sub design_packet_schedules {
	my ($doc, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $unit = _pkt_unit($doc, $opt{'unit'});
	my $areas = eval { &subs::design_house_areas($doc, unit => $unit) } || { rooms => [], total_m2 => 0, total_text => '0' };
	my @rooms;
	foreach my $r (@{ $areas->{'rooms'} || [] }) {
		next unless ref $r eq 'HASH';
		push @rooms, {
			id => ($r->{'id'} // ''),
			name => ($r->{'name'} // ''),
			area_m2 => ($r->{'area_m2'} // 0),
			area_text => ($r->{'text'} // ''),
			perimeter_mm => ($r->{'perimeter_mm'} // 0),
		};
	}
	my $norm = eval { &subs::design_house_normalise($doc) } || $doc;
	my @entities = ref $norm->{'entities'} eq 'ARRAY' ? @{ $norm->{'entities'} } : ();
	my @walls = grep { ref $_ eq 'HASH' && ($_->{'type'} // '') eq 'wall' } @entities;
	my @openings = grep { ref $_ eq 'HASH' && ($_->{'type'} // '') eq 'opening' } @entities;
	my %wall_by_id = map { (($_->{'id'} // '') => $_) } @walls;
	my @opening_rows;
	my @plates;
	my @headers;
	my $total_wall_len = 0;
	foreach my $w (@walls) {
		my $pr = ref $w->{'props'} eq 'HASH' ? $w->{'props'} : {};
		my $from = ref $pr->{'from'} eq 'HASH' ? $pr->{'from'} : {};
		my $to = ref $pr->{'to'} eq 'HASH' ? $pr->{'to'} : {};
		my $len = sqrt((($to->{'x'} // 0) - ($from->{'x'} // 0)) ** 2 + (($to->{'y'} // 0) - ($from->{'y'} // 0)) ** 2);
		$total_wall_len += $len;
		push @plates, { item => 'stud plate', wall => ($w->{'id'} // ''), length_mm => 0 + sprintf('%.1f', $len), count => 2 };
	}
	foreach my $o (@openings) {
		my $pr = ref $o->{'props'} eq 'HASH' ? $o->{'props'} : {};
		my $wid = defined $pr->{'wall'} ? "$pr->{'wall'}" : '';
		my $wall = $wall_by_id{$wid};
		my $wpr = $wall && ref $wall->{'props'} eq 'HASH' ? $wall->{'props'} : {};
		my $from = ref $wpr->{'from'} eq 'HASH' ? $wpr->{'from'} : {};
		my $to = ref $wpr->{'to'} eq 'HASH' ? $wpr->{'to'} : {};
		my $len = sqrt((($to->{'x'} // 0) - ($from->{'x'} // 0)) ** 2 + (($to->{'y'} // 0) - ($from->{'y'} // 0)) ** 2);
		my $width = $pr->{'width_mm'} // 0;
		push @opening_rows, {
			id => ($o->{'id'} // ''),
			wall => $wid,
			kind => ($pr->{'kind'} // 'door'),
			width_mm => $width,
			height_mm => ($pr->{'height_mm'} // 0),
			sill_mm => ($pr->{'sill_mm'} // 0),
			offset_mm => ($pr->{'offset_mm'} // 0),
			wall_length_mm => 0 + sprintf('%.1f', $len),
		};
		push @headers, { item => 'header', opening => ($o->{'id'} // ''), wall => $wid, kind => ($pr->{'kind'} // 'door'), length_mm => $width, count => 1 };
	}
	return {
		ok => 1,
		unit => $unit,
		rooms => \@rooms,
		openings => \@opening_rows,
		cut_list => [ @plates, @headers ],
		totals => {
			rooms => scalar @rooms,
			openings => scalar @opening_rows,
			walls => scalar @walls,
			wall_length_mm => 0 + sprintf('%.1f', $total_wall_len),
			floor_area_m2 => ($areas->{'total_m2'} // 0),
			floor_area_text => ($areas->{'total_text'} // ''),
		},
	};
}

sub _pkt_plan_lines {
	my ($doc, $sched, $unit) = @_;
	my $name = defined $doc->{'name'} && length "$doc->{'name'}" ? "$doc->{'name'}" : 'Design';
	my @lines;
	push @lines, "$name - Plan (dimensions in $unit, lengths and areas from the house plan)";
	push @lines, 'Generated ' . scalar(gmtime(_pkt_now() / 1000)) . ' UTC';
	push @lines, '';
	push @lines, 'ROOMS (' . $sched->{'totals'}{'rooms'} . '), floor area ' . $sched->{'totals'}{'floor_area_text'};
	foreach my $r (@{ $sched->{'rooms'} }) {
		push @lines, sprintf('  %-8s %-18s %s  (perimeter %.0f mm)', $r->{'id'}, $r->{'name'}, $r->{'area_text'}, $r->{'perimeter_mm'});
	}
	push @lines, '';
	push @lines, 'WALLS (' . $sched->{'totals'}{'walls'} . '), total centreline ' . sprintf('%.0f', $sched->{'totals'}{'wall_length_mm'}) . ' mm';
	my $norm = eval { &subs::design_house_normalise($doc) } || $doc;
	my @walls = grep { ref $_ eq 'HASH' && ($_->{'type'} // '') eq 'wall' } @{ ref $norm->{'entities'} eq 'ARRAY' ? $norm->{'entities'} : [] };
	foreach my $w (@walls) {
		my $pr = ref $w->{'props'} eq 'HASH' ? $w->{'props'} : {};
		my $from = ref $pr->{'from'} eq 'HASH' ? $pr->{'from'} : {};
		my $to = ref $pr->{'to'} eq 'HASH' ? $pr->{'to'} : {};
		my $len = sqrt((($to->{'x'} // 0) - ($from->{'x'} // 0)) ** 2 + (($to->{'y'} // 0) - ($from->{'y'} // 0)) ** 2);
		push @lines, sprintf('  %-6s %-9s from (%.0f, %.0f) to (%.0f, %.0f)  length %.0f mm  thick %.0f mm  height %.0f mm',
			($w->{'id'} // ''), ($pr->{'kind'} // 'interior'), ($from->{'x'} // 0), ($from->{'y'} // 0),
			($to->{'x'} // 0), ($to->{'y'} // 0), $len, ($pr->{'thickness_mm'} // 0), ($pr->{'height_mm'} // 0));
	}
	push @lines, '';
	push @lines, 'OPENINGS (' . $sched->{'totals'}{'openings'} . ')';
	foreach my $o (@{ $sched->{'openings'} }) {
		push @lines, sprintf('  %-6s %-7s on %-6s width %.0f mm  height %.0f mm  sill %.0f mm  offset %.0f mm',
			$o->{'id'}, $o->{'kind'}, $o->{'wall'}, $o->{'width_mm'}, $o->{'height_mm'}, $o->{'sill_mm'}, $o->{'offset_mm'});
	}
	push @lines, '';
	push @lines, @NOT_A_PERMIT;
	return \@lines;
}

sub _pkt_elevation_lines {
	my ($doc, $sched, $unit) = @_;
	my $name = defined $doc->{'name'} && length "$doc->{'name'}" ? "$doc->{'name'}" : 'Design';
	my @lines;
	push @lines, "$name - Elevations and cut list (dimensions in $unit)";
	push @lines, '';
	my $norm = eval { &subs::design_house_normalise($doc) } || $doc;
	my @walls = grep { ref $_ eq 'HASH' && ($_->{'type'} // '') eq 'wall' } @{ ref $norm->{'entities'} eq 'ARRAY' ? $norm->{'entities'} : [] };
	foreach my $w (@walls) {
		my $pr = ref $w->{'props'} eq 'HASH' ? $w->{'props'} : {};
		my $from = ref $pr->{'from'} eq 'HASH' ? $pr->{'from'} : {};
		my $to = ref $pr->{'to'} eq 'HASH' ? $pr->{'to'} : {};
		my $len = sqrt((($to->{'x'} // 0) - ($from->{'x'} // 0)) ** 2 + (($to->{'y'} // 0) - ($from->{'y'} // 0)) ** 2);
		push @lines, sprintf('  Wall %s elevation: %.0f mm long x %.0f mm high, %.0f mm thick (%s)',
			($w->{'id'} // ''), $len, ($pr->{'height_mm'} // 0), ($pr->{'thickness_mm'} // 0), ($pr->{'kind'} // 'interior'));
	}
	foreach my $o (@{ $sched->{'openings'} }) {
		push @lines, sprintf('    Opening %s (%s) on %s: %.0f x %.0f mm at sill %.0f mm',
			$o->{'id'}, $o->{'kind'}, $o->{'wall'}, $o->{'width_mm'}, $o->{'height_mm'}, $o->{'sill_mm'});
	}
	push @lines, '';
	push @lines, 'CUT LIST (studs and headers)';
	foreach my $c (@{ $sched->{'cut_list'} }) {
		push @lines, sprintf('  %-11s %-8s %-6s length %.0f mm  x%d',
			$c->{'item'}, ($c->{'wall'} // ''), ($c->{'opening'} // ''), $c->{'length_mm'}, $c->{'count'});
	}
	push @lines, '';
	push @lines, @NOT_A_PERMIT;
	return \@lines;
}

# Build the whole house packet for a design document: plan/elevation PDFs,
# room and opening schedules, the cut list, the analyses and their assumptions,
# the engineer-review notice and (through design_packet_attach_summary) the
# engineering summary sheet. Returns { ok, packet, documents? } with the PDF
# bytes in files and base64-ready data for the route.
sub design_packet_build {
	my ($doc, %opt) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my $unit = _pkt_unit($doc, $opt{'unit'});
	my $name = defined $doc->{'name'} && length "$doc->{'name'}" ? "$doc->{'name'}" : 'Design';
	my $analyses = eval { &subs::design_house_analyses($doc, unit => $unit) };
	$analyses = { ok => 1, analyses => { values => {}, recorded => [] }, assumptions => [] } unless ref $analyses eq 'HASH' && $analyses->{'ok'};
	my $sched = design_packet_schedules($doc, unit => $unit);
	my $plan = design_packet_pdf(_pkt_plan_lines($doc, $sched, $unit));
	my $elev = design_packet_pdf(_pkt_elevation_lines($doc, $sched, $unit));
	my @files = (
		{ name => 'plan.pdf', kind => 'plan_pdf', format => 'pdf', data => $plan->{'data'}, byte_length => $plan->{'byte_length'}, sha256 => $plan->{'sha256'}, page_count => $plan->{'page_count'} },
		{ name => 'elevations.pdf', kind => 'elevation_pdf', format => 'pdf', data => $elev->{'data'}, byte_length => $elev->{'byte_length'}, sha256 => $elev->{'sha256'}, page_count => $elev->{'page_count'} },
	);
	my @assumptions = @{ $analyses->{'assumptions'} || [] };
	push @assumptions, @NOT_A_PERMIT;
	my $packet = {
		title => "$name - contractor packet",
		project => $name,
		generated_at => _pkt_now(),
		units => $unit,
		contents => [
			{ kind => 'plan_pdf', label => 'Plan PDF', file => 'plan.pdf', byte_length => $plan->{'byte_length'}, sha256 => $plan->{'sha256'} },
			{ kind => 'elevation_pdf', label => 'Elevations and cut list PDF', file => 'elevations.pdf', byte_length => $elev->{'byte_length'}, sha256 => $elev->{'sha256'} },
			{ kind => 'room_schedule', label => 'Room schedule', rows => $sched->{'rooms'} },
			{ kind => 'opening_schedule', label => 'Opening schedule', rows => $sched->{'openings'} },
			{ kind => 'cut_list', label => 'Study and plate cut list', rows => $sched->{'cut_list'} },
			{ kind => 'assumptions', label => 'Assumptions', rows => \@assumptions },
			{ kind => 'review_notice', label => 'Engineer review notice', text => join(' ', @NOT_A_PERMIT) },
		],
		files => [ map { { %$_, data => undef, byte_length => $_->{'byte_length'}, sha256 => $_->{'sha256'} } } @files ],
		analyses => $analyses->{'analyses'} || {},
		assumptions => \@assumptions,
		review_notice => join(' ', @NOT_A_PERMIT),
		disclaimers => [ @NOT_A_PERMIT ],
		totals => $sched->{'totals'},
	};
	my $att = eval { &subs::design_packet_attach_summary($doc, $packet) };
	if (ref $att eq 'HASH' && $att->{'ok'}) {
		$packet = $att->{'packet'};
	}
	$doc->{'exports'} = [] unless ref $doc->{'exports'} eq 'ARRAY';
	my $entry = {
		kind => 'contractor_packet',
		title => $packet->{'title'},
		generated_at => $packet->{'generated_at'},
		files => [ map { { name => $_->{'name'}, byte_length => $_->{'byte_length'}, sha256 => $_->{'sha256'} } } @files ],
	};
	my @kept = grep { !(ref $_ eq 'HASH' && ($_->{'kind'} // '') eq 'contractor_packet') } @{ $doc->{'exports'} };
	push @kept, $entry;
	$doc->{'exports'} = \@kept;
	return { ok => 1, packet => $packet, files => \@files, document => $doc };
}

1;
