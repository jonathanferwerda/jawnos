package subs;

# The Guide's office answers: what the house Office documents hold - the
# document list the panel shows (JawnOS::Office::Store's own list, newest
# modified first), one document read from its model (Writer runs, sheet
# cells, slide shapes and notes cleaned to text), its revision history
# (office_revision, the store's append-only history), its embedded assets,
# and the variables its text can resolve in its own context (the variables
# route's helpers). A private document whose grant is closed is sealed:
# its text and variables are never guessed at, exactly as a sealed letter
# is named in the mail answer. Read-only: creating, importing, exporting
# and editing stay with the office_app actions, staged for confirmation.
# Notes and tasks are not office documents and never answer here.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_office_num {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value + 0 if $value =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return undef;
}

sub _guide_office_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%b %d, %Y');
}

sub _guide_office_store {
	return 1 if eval { require JawnOS::Office::Store; 1 };
	return 0;
}

# The panel's own reading rules: a private document is sealed while the
# private grant is closed (the variables and asset routes' guard).
sub _guide_office_sealed {
	my ($doc) = @_;
	return 0 unless ref $doc eq 'HASH' && (($doc->{'visibility'} // '') eq 'private');
	return 0 if eval { &subs::private_revealed() } && eval { &subs::private_reachable_now() };
	return 1;
}

sub _guide_office_kind_label {
	my ($kind) = @_;
	return 'writer document' if ($kind // '') eq 'writer';
	return 'spreadsheet' if ($kind // '') eq 'sheet';
	return 'presentation' if ($kind // '') eq 'slides';
	return 'document';
}

sub _guide_office_title {
	my ($doc) = @_;
	my $title = (ref $doc eq 'HASH' && defined $doc->{'title'} && !ref $doc->{'title'}) ? $doc->{'title'} : '';
	$title =~ s/^\s+|\s+$//g;
	return length $title ? $title : '(untitled)';
}

# The spoken text of a model, per kind: Writer runs (blocks, list items,
# table cells), sheet cell values, slide shape text and speaker notes.
# Anything else falls back to a depth-capped walk for run/shape text.
sub _guide_office_text {
	my ($doc, $model) = @_;
	$model = {} unless ref $model eq 'HASH';
	my @parts;
	my $push = sub {
		my ($v) = @_;
		return unless defined $v && !ref $v && length "$v";
		push @parts, "$v";
	};
	my $kind = (ref $doc eq 'HASH' ? ($doc->{'kind'} // '') : '');
	my $walk_runs;
	$walk_runs = sub {
		my ($value, $depth) = @_;
		return if $depth > 12;
		if (ref $value eq 'ARRAY') {
			$walk_runs->($_, $depth + 1) for @{$value};
			return;
		}
		return unless ref $value eq 'HASH';
		if (defined $value->{'t'} && !ref $value->{'t'}) {
			$push->($value->{'t'});
			return;
		}
		$walk_runs->($value->{$_}, $depth + 1) for keys %{$value};
	};
	if ($kind eq 'writer' && ref $model->{'blocks'} eq 'ARRAY') {
		$walk_runs->($model->{'blocks'}, 0);
		$walk_runs->($model->{'header'}, 0) if exists $model->{'header'};
		$walk_runs->($model->{'footer'}, 0) if exists $model->{'footer'};
	}
	elsif ($kind eq 'sheet' && ref $model->{'sheets'} eq 'ARRAY') {
		foreach my $sheet (@{ $model->{'sheets'} }) {
			next unless ref $sheet eq 'HASH' && ref $sheet->{'rows'} eq 'ARRAY';
			foreach my $row (@{ $sheet->{'rows'} }) {
				next unless ref $row eq 'ARRAY';
				foreach my $cell (@{$row}) {
					if (!ref $cell) {
						$push->($cell);
					}
					elsif (ref $cell eq 'HASH') {
						$push->($cell->{'v'}) if defined $cell->{'v'} && !ref $cell->{'v'};
						$push->($cell->{'f'}) if !(defined $cell->{'v'} && !ref $cell->{'v'}) && defined $cell->{'f'} && !ref $cell->{'f'};
					}
				}
			}
		}
	}
	elsif ($kind eq 'slides' && ref $model->{'slides'} eq 'ARRAY') {
		foreach my $slide (@{ $model->{'slides'} }) {
			next unless ref $slide eq 'HASH';
			if (ref $slide->{'shapes'} eq 'ARRAY') {
				foreach my $shape (@{ $slide->{'shapes'} }) {
					next unless ref $shape eq 'HASH';
					$push->($shape->{'text'}) if defined $shape->{'text'} && !ref $shape->{'text'};
				}
			}
			$push->($slide->{'notes'}) if defined $slide->{'notes'} && !ref $slide->{'notes'};
		}
	}
	else {
		# Unknown or missing kind: collect run and shape text anywhere.
		my $walk;
		$walk = sub {
			my ($value, $depth) = @_;
			return if $depth > 12;
			if (ref $value eq 'ARRAY') {
				$walk->($_, $depth + 1) for @{$value};
				return;
			}
			return unless ref $value eq 'HASH';
			foreach my $key (qw(t text notes)) {
				$push->($value->{$key}) if defined $value->{$key} && !ref $value->{$key};
			}
			$walk->($value->{$_}, $depth + 1) for keys %{$value};
		};
		$walk->($model, 0);
	}
	my $text = join ' ', @parts;
	$text =~ s/<[^>]+>/ /g;
	$text =~ s/&nbsp;/ /g;
	$text =~ s/&amp;/&/g;
	$text =~ s/&lt;/</g;
	$text =~ s/&gt;/</g;
	$text =~ s/&quot;/"/g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub _guide_office_excerpt {
	my ($doc, $cap) = @_;
	return '(sealed)' if _guide_office_sealed($doc);
	my $body = _guide_office_text($doc, ($doc->{'model'} // {}));
	$cap = 400 unless defined $cap && $cap > 0;
	$body = substr($body, 0, $cap) . '...' if length $body > $cap;
	return $body;
}

sub _guide_office_documents {
	my ($filter) = @_;
	return [] unless _guide_office_store();
	my $docs = eval { JawnOS::Office::Store::office_document_list($filter) } || [];
	return (ref $docs eq 'ARRAY') ? $docs : [];
}

sub _guide_office_get {
	my ($uuid) = @_;
	return undef unless _guide_office_store();
	return eval { JawnOS::Office::Store::office_document_get($uuid) };
}

# One document by uuid, else by title words (newest modified first, the
# store list's own order), else the newest document overall.
sub _guide_office_find {
	my ($uuid, $q, $kind) = @_;
	if (defined $uuid && !ref $uuid && "$uuid" =~ /\S/) {
		my $doc = _guide_office_get("$uuid");
		return $doc if $doc;
		return undef;
	}
	my @docs = @{ _guide_office_documents(length($kind // '') ? { kind => $kind } : {}) };
	if (defined $q && !ref $q && "$q" =~ /\S/) {
		my $needle = lc "$q";
		my ($hit) = grep { index(lc(_guide_office_title($_)), $needle) >= 0 } @docs;
		return _guide_office_get($hit->{'uuid'}) || $hit if $hit;
		return undef;
	}
	my $first = $docs[0];
	return _guide_office_get($first->{'uuid'}) || $first if $first;
	return undef;
}

sub _guide_office_line {
	my ($doc) = @_;
	my $text = _guide_office_when($doc->{'modified'} // $doc->{'timestamp'}) . ' ' . _guide_office_title($doc);
	$text .= ' (' . _guide_office_kind_label($doc->{'kind'} // '') . ')';
	if (_guide_office_sealed($doc)) {
		$text .= ' [sealed]';
	}
	elsif (($doc->{'visibility'} // '') eq 'private') {
		$text .= ' [private]';
	}
	return $text;
}

sub _guide_office_kind_key {
	my ($words) = @_;
	$words = lc(defined $words && !ref $words ? "$words" : '');
	$words =~ s/^\s+|\s+$//g;
	return 'sheet' if $words =~ /^sheet|spreadsheet|spreadsheets$/;
	return 'slides' if $words =~ /^slides?|deck|decks|presentation|presentations$/;
	return 'writer' if $words =~ /^writer|word|writers$/;
	return '';
}

# The variables a document's text can resolve, the variables route's own
# helpers in the document's context. Returns (\@names, \%values, \@tokens)
# or undef when the helpers are unavailable in this process.
sub _guide_office_variables {
	my ($doc) = @_;
	my $kind = ($doc->{'kind'} // '');
	$kind = 'sheet' unless $kind =~ /^(?:writer|sheet|slides)$/;
	my $appt = $doc->{'appointment_uuid'} // '';
	my $context_string = (defined $appt && !ref $appt && length $appt)
		? 'document:' . $appt
		: 'template:' . $kind;
	my $parsed = eval { &Manager::text_area_context($context_string) };
	return undef if $@ || !defined $parsed;
	my $rows = eval { &Manager::text_editor_variables($parsed) };
	return undef if $@ || ref $rows ne 'ARRAY';
	my (@names, %values);
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH' && defined $row->{'name'} && !ref $row->{'name'};
		push @names, "$row->{'name'}";
		$values{"$row->{'name'}"} = "$row->{'value'}" if defined $row->{'value'} && !ref $row->{'value'} && length "$row->{'value'}";
	}
	# The $app->setting tokens the document's own text carries, resolved
	# the variables route's way when the magic helper is at hand.
	my %tokens;
	my $text = _guide_office_text($doc, ($doc->{'model'} // {}));
	while ($text =~ /(\$\{[^}&\n]+\}|\$?[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*)->([A-Za-z0-9_]+);?/g) {
		my ($raw_app, $setting) = ($1, $2);
		my $app = $raw_app;
		$app =~ s/^\$\{//;
		$app =~ s/\}$//;
		$app =~ s/^\$//;
		my $canonical_app = eval { &subs::unformat_name($app) } || $app;
		my $canonical = '$' . $canonical_app . '->' . $setting;
		next if exists $tokens{$canonical};
		$tokens{$canonical} = undef;
		my ($resolved, $found) = eval { &Manager::text_area_magic($canonical . ';', $parsed, { plain => 1 }) };
		$tokens{$canonical} = defined $resolved ? "$resolved" : '' if !$@ && $found;
	}
	return [\@names, \%values, [sort keys %tokens], \%tokens];
}

# Answer one office question. $args: mode (list, latest, recent, search,
# document, counts, variables, revisions, assets), kind, status,
# visibility, owner, q, search, uuid, version, variable, count, timestamp.
# Returns {ok, speech} or {ok => 0, error}.
sub guide_office_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $anchor = _guide_office_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'list' unless length $mode;
	$mode = 'search' if $mode eq 'find';
	$mode = 'document' if $mode eq 'read' || $mode eq 'open';
	$mode = 'revisions' if $mode eq 'history';
	my %known = map { $_ => 1 } qw(list latest recent search document counts variables revisions assets);
	return { ok => 0, error => 'I could not read that office question.' } unless $known{$mode};

	my $count = _guide_office_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;

	my $kind = _guide_office_kind_key($clean->($args->{'kind'}));
	my $status = lc($clean->($args->{'status'}));
	my $visibility = lc($clean->($args->{'visibility'}));
	my $owner = $clean->($args->{'owner'});
	$owner = eval { &subs::unformat_name($owner) } || $owner if length $owner;

	my %filter;
	$filter{'kind'} = $kind if length $kind;
	$filter{'status'} = $status if length $status;
	$filter{'owner'} = $owner if length $owner;
	my @docs = @{ _guide_office_documents(\%filter) };
	if (length $visibility) {
		if ($visibility eq 'private') {
			@docs = grep { ($_->{'visibility'} // '') eq 'private' } @docs;
		}
		elsif ($visibility eq 'public') {
			@docs = grep { ($_->{'visibility'} // '') ne 'private' } @docs;
		}
	}

	my $kind_phrase = length $kind
		? ($kind eq 'writer' ? 'writer documents' : $kind eq 'sheet' ? 'spreadsheets' : 'presentations')
		: 'documents';

	if ($mode eq 'counts') {
		my %by_kind;
		my %by_status;
		my $private = 0;
		foreach my $doc (@docs) {
			$by_kind{ $doc->{'kind'} // '' }++;
			$by_status{ $doc->{'status'} || 'active' }++;
			$private++ if ($doc->{'visibility'} // '') eq 'private';
		}
		my @spoken_kind = map {
			($_ eq 'writer' ? 'writer documents' : $_ eq 'sheet' ? 'spreadsheets' : $_ eq 'slides' ? 'presentations' : 'documents')
				. ' (' . $by_kind{$_} . ')'
		} grep { $by_kind{$_} } qw(writer sheet slides);
		my @spoken_status = map { $_ . ' (' . $by_status{$_} . ')' } sort keys %by_status;
		my $speech = scalar(@docs) . ' ' . $kind_phrase;
		$speech .= ': ' . join(', ', @spoken_kind) if @spoken_kind;
		$speech .= '; ' . join(', ', @spoken_status) . ' by status' if @spoken_status;
		$speech .= '; ' . $private . ' private' if $private;
		$speech .= '.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'variables') {
		my $doc = _guide_office_find($clean->($args->{'uuid'}), $clean->($args->{'q'} // $args->{'search'} // $args->{'title'}), $kind);
		return { ok => 1, speech => 'No document matches that.' } unless $doc;
		my $title = _guide_office_title($doc);
		return { ok => 1, speech => $title . ' is sealed (private): its variables are not read.' }
			if _guide_office_sealed($doc);
		my $variable = $clean->($args->{'variable'});
		my $found = _guide_office_variables($doc);
		if ($variable =~ /\S/) {
			my $want = $variable;
			$want = '$' . $want unless $want =~ /^\$/ || $want =~ /->/;
			if ($found) {
				my ($names, $values, $tokens, $token_values) = @{$found};
				return { ok => 1, speech => $title . ': ' . $want . ' is ' . $values->{$want} . '.' }
					if defined $values->{$want} && length $values->{$want};
				return { ok => 1, speech => $title . ': ' . $want . ' resolves to ' . $token_values->{$want} . '.' }
					if $token_values && defined $token_values->{$want} && length $token_values->{$want};
				my %known_var = map { $_ => 1 } @{$names}, @{$tokens};
				$want =~ s/->.*$//;
				return { ok => 1, speech => $title . ': ' . $variable . ' has no value in its context right now.' }
					if $known_var{$want} || $known_var{'$' . $variable};
			}
			return { ok => 1, speech => $title . ': ' . $variable . ' has no value I can read.' };
		}
		return { ok => 1, speech => $title . ' has no variables I can read right now.' } unless $found;
		my ($names, $values, $tokens) = @{$found};
		my @spoken = @{$names};
		push @spoken, 'in its text: ' . join(', ', @{$tokens}) if @{$tokens};
		return { ok => 1, speech => $title . ' variables: ' . join(', ', @spoken) . '.' } if @spoken;
		return { ok => 1, speech => $title . ' has no variables in its context.' };
	}

	if ($mode eq 'revisions') {
		my $doc = _guide_office_find($clean->($args->{'uuid'}), $clean->($args->{'q'} // $args->{'search'} // $args->{'title'}), $kind);
		return { ok => 1, speech => 'No document matches that.' } unless $doc;
		my $title = _guide_office_title($doc);
		return { ok => 1, speech => $title . ' is sealed (private): its history is not read.' }
			if _guide_office_sealed($doc) && !length($clean->($args->{'version'}));
		return { ok => 0, error => 'The document store is unavailable.' } unless _guide_office_store();
		my $revs = eval { JawnOS::Office::Store::office_revision_list($doc->{'uuid'}) } || [];
		$revs = [] unless ref $revs eq 'ARRAY';
		my $version = $clean->($args->{'version'});
		if ($version =~ /^\d+$/) {
			my ($rev) = grep { (0 + ($_->{'version'} // 0)) == (0 + $version) } @{$revs};
			return { ok => 1, speech => $title . ' has no version ' . (0 + $version) . '.' } unless $rev;
			my $full = eval { JawnOS::Office::Store::office_revision_get($doc->{'uuid'}, 0 + $version) };
			my $body = '';
			if ($full && ref $full eq 'HASH') {
				$body = _guide_office_text($doc, ($full->{'model'} // {}));
				$body = substr($body, 0, 400) . '...' if length $body > 400;
			}
			my $speech = $title . ' version ' . (0 + $version) . ' (' . _guide_office_when($rev->{'timestamp'})
				. ($rev->{'summary'} && length $rev->{'summary'} ? ', ' . $rev->{'summary'} : '') . ')';
			$speech .= ': ' . $body if length $body;
			return { ok => 1, speech => $speech . '.' };
		}
		return { ok => 1, speech => $title . ' has no revisions yet.' } unless @{$revs};
		my @spoken = map {
			'v' . (0 + ($_->{'version'} // 0)) . ' ' . (($_->{'summary'} && length $_->{'summary'}) ? $_->{'summary'} . ' ' : '')
				. '(' . _guide_office_when($_->{'timestamp'}) . ')'
		} @{$revs}[0 .. (@{$revs} < $count ? $#{$revs} : $count - 1)];
		my $speech = 'History of ' . $title . ' (' . scalar(@{$revs}) . (@{$revs} == 1 ? ' revision' : ' revisions') . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$revs} - $count) . ' more' if @{$revs} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'assets') {
		my $doc = _guide_office_find($clean->($args->{'uuid'}), $clean->($args->{'q'} // $args->{'search'} // $args->{'title'}), $kind);
		return { ok => 1, speech => 'No document matches that.' } unless $doc;
		my $title = _guide_office_title($doc);
		return { ok => 1, speech => $title . ' is sealed (private): its assets are not listed.' }
			if _guide_office_sealed($doc);
		return { ok => 0, error => 'The document store is unavailable.' } unless _guide_office_store();
		my $assets = eval { JawnOS::Office::Store::office_asset_list($doc->{'uuid'}) } || [];
		# The store hands back a Mojo collection here, not a plain array.
		$assets = [@{ $assets }] if ref $assets;
		$assets = [] unless ref $assets eq 'ARRAY';
		return { ok => 1, speech => $title . ' has no assets.' } unless @{$assets};
		my @spoken = map {
			my $file = $_->{'file'} // '';
			my $name = $file =~ /\.enc$/i ? '(sealed asset)'
				: (length $file ? (split('/', $file))[-1] : '(asset)');
			$name . ' (' . (($_->{'mime'} // '') ne '' ? $_->{'mime'} : 'unknown type')
				. ', ' . (0 + ($_->{'size'} // 0)) . ' bytes)';
		} @{$assets}[0 .. (@{$assets} < $count ? $#{$assets} : $count - 1)];
		my $speech = $title . ' has ' . scalar(@{$assets}) . ' asset' . (@{$assets} == 1 ? '' : 's') . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$assets} - $count) . ' more' if @{$assets} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'document') {
		my $doc = _guide_office_find($clean->($args->{'uuid'}), $clean->($args->{'q'} // $args->{'search'} // $args->{'title'}), $kind);
		return { ok => 1, speech => 'No document matches that.' } unless $doc;
		my $title = _guide_office_title($doc);
		my $state = _guide_office_kind_label($doc->{'kind'} // '')
			. ', ' . ($doc->{'status'} || 'active')
			. ', version ' . (0 + ($doc->{'version'} // 1))
			. ', modified ' . _guide_office_when($doc->{'modified'} // $doc->{'timestamp'});
		$state .= ', private' if ($doc->{'visibility'} // '') eq 'private';
		my $excerpt = _guide_office_excerpt($doc, 400);
		if ($excerpt eq '(sealed)') {
			return { ok => 1, speech => $title . ' (' . $state . ') is sealed (private): its text is not read.' };
		}
		my $speech = $title . ' (' . $state . ')';
		$speech .= ': ' . $excerpt if length $excerpt;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'search') {
		my $q = $clean->($args->{'q'} // $args->{'search'});
		return { ok => 0, error => 'Name the words to search the documents for.' } unless length $q;
		my $needle = lc $q;
		my @matched;
		foreach my $doc (@docs) {
			my $full = _guide_office_get($doc->{'uuid'}) || $doc;
			my $hay = lc join ' ', _guide_office_title($full),
				_guide_office_sealed($full) ? '' : _guide_office_text($full, ($full->{'model'} // {}));
			push @matched, $full if index($hay, $needle) >= 0;
		}
		return { ok => 1, speech => 'No ' . $kind_phrase . ' match ' . $q . '.' } unless @matched;
		my @spoken = map { _guide_office_line($_) } @matched[0 .. (@matched < $count ? $#matched : $count - 1)];
		my $speech = scalar(@matched) . ' match' . (@matched == 1 ? '' : 'es') . ' for ' . $q . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@matched - $count) . ' more' if @matched > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'latest') {
		return { ok => 1, speech => 'No ' . $kind_phrase . ' yet.' } unless @docs;
		my $doc = _guide_office_get($docs[0]->{'uuid'}) || $docs[0];
		my $excerpt = _guide_office_excerpt($doc, 280);
		my $speech = 'Most recent ' . $kind_phrase . ': ' . _guide_office_title($doc)
			. ' (' . _guide_office_kind_label($doc->{'kind'} // '') . ', ' . _guide_office_when($doc->{'modified'} // $doc->{'timestamp'}) . ')';
		$speech .= ': ' . $excerpt if length $excerpt && $excerpt ne '(sealed)';
		$speech .= ' (sealed)' if $excerpt eq '(sealed)';
		return { ok => 1, speech => $speech . '.' };
	}

	# list and recent share the store's newest-modified-first reading.
	return { ok => 1, speech => 'No ' . $kind_phrase . ' yet.' } unless @docs;
	my @spoken = map { _guide_office_line($_) } @docs[0 .. (@docs < $count ? $#docs : $count - 1)];
	my $prefix = $mode eq 'recent' ? 'Recent documents' : 'Documents';
	$prefix = 'Spreadsheets' if $kind eq 'sheet' && $mode eq 'list';
	$prefix = 'Presentations' if $kind eq 'slides' && $mode eq 'list';
	$prefix = 'Writer documents' if $kind eq 'writer' && $mode eq 'list';
	my $speech = $prefix . ' (' . scalar(@docs) . '): ' . join('; ', @spoken);
	$speech .= '; and ' . (@docs - $count) . ' more' if @docs > $count;
	return { ok => 1, speech => $speech . '.' };
}

1;
