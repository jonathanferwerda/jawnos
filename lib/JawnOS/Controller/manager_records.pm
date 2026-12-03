package Manager;

# manager_records: the Guide's general reads. Both are model-free and bounded:
# the records query answers one structured question over the house's own rows,
# and the brief composes a fixed digest. They live beside the Help controller
# so the routes are one group, but neither reads the Help topic registry.
use strict;
use warnings;
use utf8;

# GET /manager/help/records
# Answer a structured records question. kind/app/person/place/from/to/text/
# aggregate/sort/limit are passed through; no kind is not a records question,
# and an unresolved app, person or place is an error here, never a guess.
sub action_37713 {
	my $c = shift;
	my %filters = map { $_ => ($c->param($_) // '') } qw(kind app person place from to text aggregate sort limit);
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::records_query(\%filters, { chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} // 'I could not read those records.'), speech => ($r->{'speech'} // ''), rows => [] })
		unless $r->{'ok'};
	$c->render(json => {
		ok => 1,
		speech => ($r->{'speech'} // ''),
		rows => (ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : []),
	});
}

# GET /manager/help/brief
# "Anything going on with me": the fixed digest, composed from a handful of
# indexed reads. It is a read only; an empty house still answers with what it
# knows, so the Guide can say so rather than guessing.
sub action_37714 {
	my $c = shift;
	my $device = eval { &media_unlock_device($c) } || '';
	my $r = eval { &subs::records_brief({ chip_id => $device }) } || {};
	return $c->render(json => { ok => 0, error => ($r->{'error'} // 'I could not put a briefing together.'), speech => ($r->{'speech'} // ''), sections => {} })
		unless $r->{'ok'};
	$c->render(json => {
		ok => 1,
		speech => ($r->{'speech'} // ''),
		sections => (ref $r->{'sections'} eq 'HASH' ? $r->{'sections'} : {}),
	});
}

1;
