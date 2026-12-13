package subs;

# The Guide's news answers: what the magazine holds and when it runs out -
# published articles in their window (the homepage's own rule), by
# category, searched by their words, expiring soon, and the drafts and
# reviews waiting in the Editor. Article bodies are markup; spoken
# excerpts are the cleaned text. Read-only: writing and laying out an
# article stays the Editor's own.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub _guide_news_text {
	my ($html) = @_;
	my $text = defined $html ? "$html" : '';
	$text =~ s/<script\b[^>]*>.*?<\/script>//gis;
	$text =~ s/<style\b[^>]*>.*?<\/style>//gis;
	$text =~ s/<[^>]+>/ /g;
	$text =~ s/&nbsp;/ /g;
	$text =~ s/&amp;/&/g;
	$text =~ s/&lt;/</g;
	$text =~ s/&gt;/>/g;
	$text =~ s/&quot;/"/g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _guide_news_title {
	my ($row) = @_;
	my $title = $row->{'title'} // '';
	if (!length $title) {
		$title = $row->{'teaser'} // '';
	}
	if (!length $title) {
		$title = _guide_news_text($row->{'content'} // '');
		$title = substr($title, 0, 80);
	}
	return length $title ? $title : '(untitled)';
}

sub _guide_news_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && $ms =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%b %d, %Y');
}

sub _guide_news_rows {
	my ($anchor) = @_;
	my $rows = eval {
		&subs::db_query('select * from magazine order by cast(timestamp as integer) desc')->hashes;
	} || [];
	return $rows;
}

sub _guide_news_published {
	my ($rows, $anchor) = @_;
	return [ grep {
		($_->{'status'} // '') eq 'publish'
			&& (($_->{'timestamp'} || 0) + 0) <= $anchor
			&& (((($_->{'warranty'} || 0) + 0) == 0) || ((($_->{'warranty'} || 0) + 0) >= $anchor))
	} @{$rows} ];
}

sub _guide_news_line {
	my ($row) = @_;
	my $text = _guide_news_when($row->{'timestamp'}) . ' ' . _guide_news_title($row);
	$text .= ' (' . ($row->{'category'} || 'promo') . ')' if ($row->{'category'} // '') ne '';
	return $text;
}

# Answer one news question. $args: mode (latest, list, search, categories,
# article, counts, expiring, drafts, review), category, q, uuid, period,
# count, timestamp. Returns {ok, speech} or {ok => 0, error}.
sub guide_news_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $anchor = _guide_accounting_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'latest' unless length $mode;
	$mode = 'search' if $mode eq 'find';
	my %known = map { $_ => 1 } qw(latest list search categories article counts expiring drafts review);
	return { ok => 0, error => 'I could not read that news question.' } unless $known{$mode};

	my $count = _guide_accounting_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;

	my $rows = _guide_news_rows($anchor);
	my $published = _guide_news_published($rows, $anchor);

	if ($mode eq 'categories') {
		my %by_cat;
		$by_cat{ $_->{'category'} || 'promo' }++ foreach @{$published};
		return { ok => 1, speech => 'No published articles right now.' } unless keys %by_cat;
		my @spoken = map { $_ . ' (' . $by_cat{$_} . ')' } sort keys %by_cat;
		return { ok => 1, speech => 'Categories: ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'counts') {
		my %by_status;
		$by_status{ $_->{'status'} || '' }++ foreach @{$rows};
		my $expiring = grep { (($_->{'warranty'} || 0) + 0) > $anchor && (($_->{'warranty'} || 0) + 0) <= $anchor + 7 * 86400000 } @{$published};
		my $speech = scalar(@{$published}) . ' published article' . (@{$published} == 1 ? '' : 's')
			. ', ' . ($by_status{'draft'} || 0) . ' draft' . (($by_status{'draft'} || 0) == 1 ? '' : 's')
			. ', ' . ($by_status{'review'} || 0) . ' in review'
			. ', ' . ($by_status{'recanted'} || 0) . ' recanted'
			. ', ' . $expiring . ' expiring within a week.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'drafts' || $mode eq 'review') {
		my $status = $mode eq 'drafts' ? 'draft' : 'review';
		my @list = grep { ($_->{'status'} // '') eq $status } @{$rows};
		return { ok => 1, speech => 'No articles are ' . ($status eq 'draft' ? 'drafts' : 'in review') . '.' } unless @list;
		my @spoken = map { _guide_news_line($_) } @list[0 .. (@list < $count ? $#list : $count - 1)];
		return { ok => 1, speech => ucfirst($status) . 's (' . scalar(@list) . '): ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'expiring') {
		my $period = $clean->($args->{'period'});
		my $until = $anchor + 7 * 86400000;
		my $label = 'within a week';
		if (length $period) {
			my $w = _guide_accounting_period($period, $anchor);
			$until = $w->[1];
			$label = $w->[2];
		}
		my @list = sort { (($a->{'warranty'} || 0) + 0) <=> (($b->{'warranty'} || 0) + 0) }
			grep { (($_->{'warranty'} || 0) + 0) > $anchor && (($_->{'warranty'} || 0) + 0) <= $until } @{$published};
		return { ok => 1, speech => 'Nothing published expires ' . $label . '.' } unless @list;
		my @spoken = map { _guide_news_title($_) . ' (expires ' . _guide_news_when($_->{'warranty'}) . ')' } @list[0 .. (@list < $count ? $#list : $count - 1)];
		return { ok => 1, speech => 'Expiring ' . $label . ': ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'article') {
		my $uuid = $clean->($args->{'uuid'});
		my $q = $clean->($args->{'q'} // $args->{'search'});
		my $row;
		if (length $uuid) {
			my ($hit) = grep { ($_->{'uuid'} // '') eq $uuid } @{$rows};
			$row = $hit;
		}
		elsif (length $q) {
			my $needle = lc $q;
			my ($hit) = grep {
				index(lc(join ' ', _guide_news_title($_), $_->{'teaser'} // '', _guide_news_text($_->{'content'} // '')), $needle) >= 0
			} @{$published};
			$row = $hit;
			if (!$row) {
				my ($any) = grep {
					index(lc(join ' ', _guide_news_title($_), $_->{'teaser'} // '', _guide_news_text($_->{'content'} // '')), $needle) >= 0
				} @{$rows};
				$row = $any;
			}
		}
		else {
			$row = $published->[0];
		}
		return { ok => 1, speech => 'No article matches that.' } unless $row;
		my $status = $row->{'status'} // '';
		my $in_window = $status eq 'publish'
			&& (($row->{'timestamp'} || 0) + 0) <= $anchor
			&& (((($row->{'warranty'} || 0) + 0) == 0) || ((($row->{'warranty'} || 0) + 0) >= $anchor));
		if (!$in_window) {
			my $state = $status eq 'publish' ? 'published but out of its window' : ($status ne '' ? $status : 'unpublished');
			return { ok => 1, speech => _guide_news_title($row) . ' is ' . $state . ' (' . _guide_news_when($row->{'timestamp'}) . ').' };
		}
		my $body = _guide_news_text($row->{'content'} // '');
		$body = substr($body, 0, 400) . '...' if length $body > 400;
		my $speech = _guide_news_title($row) . ' (' . ($row->{'category'} || 'promo') . ', ' . _guide_news_when($row->{'timestamp'}) . ')';
		$speech .= ': ' . $body if length $body;
		return { ok => 1, speech => $speech };
	}

	# latest, list, search over the published set.
	my @list = @{$published};
	my $category = lc($clean->($args->{'category'}));
	if (length $category) {
		my $slug = eval { &subs::unformat_name($category) } || $category;
		@list = grep { lc($_->{'category'} // 'promo') eq $slug } @list;
	}
	if ($mode eq 'search') {
		my $q = $clean->($args->{'q'} // $args->{'search'});
		return { ok => 0, error => 'Name the words to search the news for.' } unless length $q;
		my $needle = lc $q;
		@list = grep {
			index(lc(join ' ', _guide_news_title($_), $_->{'teaser'} // '', _guide_news_text($_->{'content'} // '')), $needle) >= 0
		} @list;
		return { ok => 1, speech => 'No articles match ' . $q . '.' } unless @list;
		my @spoken = map { _guide_news_line($_) } @list[0 .. (@list < $count ? $#list : $count - 1)];
		my $speech = scalar(@list) . ' match' . (@list == 1 ? '' : 'es') . ' for ' . $q . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@list - $count) . ' more' if @list > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	return { ok => 1, speech => 'No articles are published right now.' } unless @list;
	my @spoken = map { _guide_news_line($_) } @list[0 .. (@list < $count ? $#list : $count - 1)];
	my $prefix = $mode eq 'latest' ? 'Latest articles' : 'Articles';
	my $speech = $prefix . ' (' . scalar(@list) . '): ' . join('; ', @spoken);
	$speech .= '; and ' . (@list - $count) . ' more' if @list > $count;
	return { ok => 1, speech => $speech . '.' };
}

1;
