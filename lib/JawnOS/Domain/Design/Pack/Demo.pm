#!/usr/bin/env perl
package subs;

# Design slice 17: the example pack. This is the smallest complete pack a new
# domain can copy: a declaration the kernel validates (design_pack_validate), an
# entity schema, the kernel primitives it uses, one advisory rule, an exporter
# and the ops that add and compute its items. Nothing here edits the kernel
# (Design.pm, Analysis.pm, Geometry.pm, Sketch.pm): a pack supplies its own
# schema, entities, rules and exporters, and calls the general primitives.
# The authoring guide is docs/design-pack-authoring.md.
use strict;
use warnings;
use utf8;

my $DEMO_PRIVACY = 'A pack keeps the design in this machine\'s own project record; nothing leaves the machine unless a pack asks the configured model role.';

sub _demo_num {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	return 0 + $v if $v =~ /\A\s*[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;
	return undef;
}

sub _demo_trim {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

# The pack declaration: the kernel validates this with subs::design_pack_validate.
sub design_demo_schema {
	return {
		id => 'demo',
		title => 'Demo (example pack)',
		entity_schema => {
			item => {
				required => [ 'id', 'name' ],
				props => { name => 'string', mass_kg => 'number', qty => 'number', x_mm => 'number', y_mm => 'number', z_mm => 'number', length_mm => 'number' },
			},
			note => { props => { text => 'string' } },
		},
		primitives => [ 'mass_cg' ],
		rules => [
			{ id => 'item_no_mass', severity => 'warning', check => 'design_demo_rules', message => 'An item has no mass, so the mass roll-up skips it.' },
			{ id => 'item_no_name', severity => 'error', check => 'design_demo_rules', message => 'An item has no name.' },
		],
		views => [ qw(sketch sheet) ],
		libraries => { fields => 'hash', provenance => 'hash', source => 'string' },
		exporters => [
			{ id => 'items_csv', format => 'csv', label => 'Items CSV', run => 'design_demo_export_csv' },
		],
		js_part => 'public/js/manager/design/packs/demo.js',
	};
}

sub design_demo_normalise {
	my ($doc) = @_;
	$doc = {} unless ref $doc eq 'HASH';
	my %out = %$doc;
	$out{'entities'} = [ grep { ref $_ eq 'HASH' && defined $_->{'id'} && length "$_->{'id'}" } @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] } ];
	return \%out;
}

sub _demo_entities {
	my ($doc) = @_;
	my $clean = design_demo_normalise($doc);
	return grep { ($_->{'type'} // '') eq 'item' } @{ $clean->{'entities'} };
}

sub design_demo_items {
	my ($doc) = @_;
	return { ok => 1, items => [ _demo_entities($doc) ] };
}

sub design_demo_next_id {
	my ($doc) = @_;
	my $next = 1;
	foreach my $e ( @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] } ) {
		next unless ref $e eq 'HASH' && defined $e->{'id'} && !ref $e->{'id'};
		$next = $1 + 1 if $e->{'id'} =~ /^it(\d+)\z/ && $1 + 1 > $next;
	}
	return 'it' . $next;
}

# add_item: name (required), mass_kg, qty (default 1), x_mm/y_mm/z_mm (centroid,
# default 0), length_mm. The item is an ordinary design entity, so the pack
# contract's entity schema (type, id, props, relations, provenance) holds.
sub design_demo_add_item {
	my ($doc, %a) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	my $name = _demo_trim($a{'name'});
	return { ok => 0, error => 'no_name', message => 'an item needs a name (for example "bracket")' } unless length $name;
	my %doc2 = %$doc;
	$doc2{'entities'} = [ @{ ref $doc->{'entities'} eq 'ARRAY' ? $doc->{'entities'} : [] } ];
	my $id = design_demo_next_id(\%doc2);
	my $qty = _demo_num($a{'qty'});
	$qty = 1 unless defined $qty && $qty > 0;
	my $props = {
		name => $name,
		qty => 0 + $qty,
		x_mm => _demo_num($a{'x_mm'}) // 0,
		y_mm => _demo_num($a{'y_mm'}) // 0,
		z_mm => _demo_num($a{'z_mm'}) // 0,
	};
	my $mass = _demo_num($a{'mass_kg'});
	$props->{'mass_kg'} = 0 + $mass if defined $mass && $mass >= 0;
	my $len = _demo_num($a{'length_mm'});
	$props->{'length_mm'} = 0 + $len if defined $len && $len > 0;
	my $item = {
		type => 'item', id => $id, props => $props, relations => [],
		provenance => { kind => 'guessed', source => 'demo pack' },
	};
	push @{ $doc2{'entities'} }, $item;
	return { ok => 1, id => $id, item => $item, document => \%doc2 };
}

# The pack's advisory rule check: the same finding shape as the kernel's rules
# (id, rule, severity, passed, skipped, refs, message), so the rule runner and
# the panel read it without knowing this pack exists.
sub design_demo_rules {
	my ($doc) = @_;
	my @items = _demo_entities($doc);
	my @results;
	my (@no_mass, @no_name);
	foreach my $it (@items) {
		my $name = _demo_trim($it->{'props'}{'name'});
		push @no_name, $it->{'id'} unless length $name;
		my $mass = _demo_num($it->{'props'}{'mass_kg'});
		push @no_mass, $it->{'id'} if !defined $mass || $mass <= 0;
	}
	push @results, {
		id => 'item_no_mass', rule => 'item_no_mass', severity => 'warning',
		passed => @no_mass ? 0 : 1, skipped => 0, refs => \@no_mass,
		message => ( @no_mass ? 'no mass on: ' . join(', ', @no_mass) : '' ),
	};
	push @results, {
		id => 'item_no_name', rule => 'item_no_name', severity => 'error',
		passed => @no_name ? 0 : 1, skipped => 0, refs => \@no_name,
		message => ( @no_name ? 'no name on: ' . join(', ', @no_name) : '' ),
	};
	return { ok => 1, results => \@results, failed => scalar( grep { !$_->{'passed'} } @results ) };
}

# mass: roll the items up through the kernel's general mass_cg primitive. The
# pack passes the input expression string; the kernel computes and stores the
# derived record (read-only, stale-aware) exactly as it does for every pack.
sub design_demo_mass {
	my ($doc, %a) = @_;
	return { ok => 0, error => 'no_document', message => 'no design document' } unless ref $doc eq 'HASH';
	my @items = _demo_entities($doc);
	my @parts;
	foreach my $it (@items) {
		my $mass = _demo_num($it->{'props'}{'mass_kg'});
		next unless defined $mass && $mass > 0;
		my $qty = _demo_num($it->{'props'}{'qty'}) || 1;
		my $label = _demo_trim($it->{'props'}{'name'}) || $it->{'id'};
		$label =~ s/[;:@]/ /g;
		push @parts, sprintf('%s: %s kg @ %s mm, %s mm, %s mm',
			$label, 0 + ($mass * $qty), 0 + ($it->{'props'}{'x_mm'} // 0), 0 + ($it->{'props'}{'y_mm'} // 0), 0 + ($it->{'props'}{'z_mm'} // 0));
	}
	return { ok => 0, error => 'no_mass_items', message => 'no item has a mass; set a mass on an item before rolling up' } unless @parts;
	my $res = eval { &subs::design_analysis_run($doc, $a{'id'} || 'demo_mass', 'mass_cg', { items => join('; ', @parts) }, title => 'Demo items mass and CG') };
	return { ok => 0, error => 'mass_failed', message => ($@ || 'the mass primitive refused the items') } unless ref $res eq 'HASH' && $res->{'ok'};
	return { ok => 1, record => $res->{'record'}, document => $res->{'document'} };
}

sub _demo_csv_cell {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/"/""/g;
	return ($v =~ /[",\n]/) ? qq("$v") : $v;
}

# The exporter: a small CSV of the items (the contract's exporter shape is
# {id, format, label, run}).
sub design_demo_export_csv {
	my ($doc) = @_;
	my @items = _demo_entities($doc);
	my @rows = ('id,name,qty,mass_kg,x_mm,y_mm,z_mm,length_mm');
	foreach my $it (@items) {
		my $p = $it->{'props'} || {};
		push @rows, join(',', map { _demo_csv_cell($_) } (
			$it->{'id'}, $p->{'name'}, $p->{'qty'}, $p->{'mass_kg'}, $p->{'x_mm'}, $p->{'y_mm'}, $p->{'z_mm'}, $p->{'length_mm'},
		));
	}
	return { ok => 1, format => 'csv', filename => 'demo_items.csv', content => join("\n", @rows) . "\n", rows => scalar @items };
}

# The pack dispatcher: schema | normalise | add_item | items | rules | mass |
# export_csv. A pack wires its dispatcher to its own route; it does not edit
# the kernel (compare design_house_handle, design_board_handle, ...).
sub design_demo_handle {
	my ($req) = @_;
	$req = {} unless ref $req eq 'HASH';
	my $op = lc(_demo_trim($req->{'op'} // 'schema'));
	$op = 'schema' unless length $op;
	if ($op eq 'schema') {
		my $decl = design_demo_schema();
		my $val = eval { &subs::design_pack_validate($decl) };
		my $ok = ref $val eq 'HASH' ? ($val->{'ok'} ? 1 : 0) : 1;
		return { ok => $ok, schema => $decl, validate => $val, privacy => $DEMO_PRIVACY };
	}
	my $doc = ref $req->{'document'} eq 'HASH' ? $req->{'document'} : undef;
	if ($op eq 'normalise') {
		return { ok => 1, document => design_demo_normalise($doc || {}) };
	}
	return { ok => 0, error => 'no_document', message => 'a design document is required' } unless ref $doc eq 'HASH';
	if ($op eq 'add_item') {
		my %a = map { $_ => $req->{$_} } qw(name mass_kg qty x_mm y_mm z_mm length_mm);
		my $res = design_demo_add_item($doc, %a);
		$res->{'document'} = design_demo_normalise($res->{'document'}) if $res->{'ok'};
		return $res;
	}
	return design_demo_items($doc) if $op eq 'items';
	return design_demo_rules($doc) if $op eq 'rules';
	if ($op eq 'mass') {
		return design_demo_mass($doc, id => $req->{'id'});
	}
	return design_demo_export_csv($doc) if $op eq 'export_csv' || $op eq 'export';
	return { ok => 0, error => 'unknown_op', message => "unknown demo pack op '$op' (schema, normalise, add_item, items, rules, mass, export_csv)" };
}

1;
