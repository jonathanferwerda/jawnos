package subs;

# HealthLinks: the links the Relational board keeps between a feeling
# (pos=feel) and an action (pos=action). The board writes them as sc_action on
# the feeling and sc_feel on the action; this module reads them back through
# the same people_index() the board uses, so the Guide, the voice and the
# Health window see one graph. It never writes.
use strict;
use warnings;
use utf8;

# The index once per call; a missing database or an unloaded Guide is empty,
# never fatal.
sub _health_links_index {
	return eval { &subs::people_index() } || {};
}

sub _health_links_clean {
	my ($text) = @_;
	return '' if !defined $text || ref $text;
	my $app = eval { &subs::unformat_name($text) } || '';
	$app =~ s/^\s+|\s+$//g;
	return $app;
}

sub _health_links_named {
	my ($index, $uuid) = @_;
	my $app = $index->{'uuid_app'}->{$uuid} // '';
	return undef unless length $app;
	return { app => $app, name => eval { &subs::format_name($app) } || $app };
}

# The actions linked to a feeling, sorted by name. Empty when the app is not a
# feeling or has no action links.
sub health_feeling_actions {
	my ($feeling) = @_;
	my $app = _health_links_clean($feeling);
	return [] unless length $app;
	my $index = _health_links_index();
	my $entry = $index->{'apps'}->{$app};
	return [] unless ref $entry eq 'HASH';
	my $pos = $entry->{'pos'} // '';
	my $mab = $entry->{'mab'} // '';
	return [] unless $pos eq 'feel' || $mab eq 'feel';
	my @out;
	foreach my $uuid ( keys %{ $entry->{'sc'}->{'action'} || {} } ) {
		my $row = _health_links_named($index, $uuid);
		push @out, $row if $row;
	}
	@out = sort { lc($a->{'name'}) cmp lc($b->{'name'}) || $a->{'app'} cmp $b->{'app'} } @out;
	return \@out;
}

# The feelings linked to an action, the other direction.
sub health_action_feelings {
	my ($action) = @_;
	my $app = _health_links_clean($action);
	return [] unless length $app;
	my $index = _health_links_index();
	my $entry = $index->{'apps'}->{$app};
	return [] unless ref $entry eq 'HASH';
	my $pos = $entry->{'pos'} // '';
	my $mab = $entry->{'mab'} // '';
	return [] unless $pos eq 'action' || $mab eq 'action';
	my @out;
	foreach my $uuid ( keys %{ $entry->{'sc'}->{'feel'} || {} } ) {
		my $row = _health_links_named($index, $uuid);
		push @out, $row if $row;
	}
	@out = sort { lc($a->{'name'}) cmp lc($b->{'name'}) || $a->{'app'} cmp $b->{'app'} } @out;
	return \@out;
}

# Every feeling that has at least one action link, as feeling => [ {app,name} ].
# The Health window reads this once and names the actions beside a recent
# feeling.
sub health_feeling_action_map {
	my $index = _health_links_index();
	my %out;
	foreach my $app ( keys %{ $index->{'apps'} || {} } ) {
		my $entry = $index->{'apps'}->{$app};
		next unless ref $entry eq 'HASH';
		my $pos = $entry->{'pos'} // '';
		my $mab = $entry->{'mab'} // '';
		next unless $pos eq 'feel' || $mab eq 'feel';
		my @actions;
		foreach my $uuid ( keys %{ $entry->{'sc'}->{'action'} || {} } ) {
			my $row = _health_links_named($index, $uuid);
			push @actions, $row if $row;
		}
		next unless @actions;
		@actions = sort { lc($a->{'name'}) cmp lc($b->{'name'}) || $a->{'app'} cmp $b->{'app'} } @actions;
		$out{$app} = \@actions;
	}
	return \%out;
}

# The Guide tool's read: name a feeling or an action and get the other side,
# with one short sentence to speak. A read with no links is still ok; the
# sentence says so rather than inventing one.
sub health_feeling_links {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $feeling = _health_links_clean($opts->{'feeling'});
	my $doing = _health_links_clean($opts->{'doing'});
	if (length $feeling) {
		my $actions = health_feeling_actions($feeling);
		my @names = map { $_->{'name'} } @{$actions};
		my $name = eval { &subs::format_name($feeling) } || $feeling;
		my $speech = @names
			? 'When you feel ' . $name . ', the actions linked are ' . join(', ', @names) . '.'
			: 'There are no actions linked to ' . $name . '.';
		return { ok => 1, feeling => $feeling, actions => $actions, speech => $speech };
	}
	if (length $doing) {
		my $feelings = health_action_feelings($doing);
		my @names = map { $_->{'name'} } @{$feelings};
		my $name = eval { &subs::format_name($doing) } || $doing;
		my $speech = @names
			? 'The feelings linked to ' . $name . ' are ' . join(', ', @names) . '.'
			: 'There are no feelings linked to ' . $name . '.';
		return { ok => 1, action => $doing, feelings => $feelings, speech => $speech };
	}
	return { ok => 0, speech => 'Name a feeling or an action and I will read its links.' };
}

1;
