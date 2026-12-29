#!/usr/bin/perl
package subs;

# Reading app domain: PDF/EPUB shelf, text/chapter extraction, progress and the
# Reading activity appointments. Book files are stored like gallery images: an
# appointments row carries a JSON `file` array of entries ({f,type,label,info});
# the shelf reads those rows and the reader reflows the extracted chapter text
# EPUB is extracted server-side with core IO::Uncompress::Unzip + Mojo::DOM
# (the Android app's bundled Perl has no Archive::Zip). PDF text is read by the
# home JawnOS::PDF::Text reader. The server also keeps the shelf, progress and
# appointment records.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::DOM;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(url_unescape);
use File::Basename qw(dirname basename);

my %READING_EXT = (pdf => 'pdf', epub => 'epub');

sub _reading_ext {
	my ($path) = @_;
	my $p = lc($path // '');
	return $1 if $p =~ /\.([a-z0-9]+)(?:[?#].*)?$/;
	return '';
}

# Like _guide_gallery_kind: the entry's own type wins, then the file extension.
# Returns 'epub', 'pdf', or '' for a non-book entry.
sub reading_book_kind {
	my ($entry, $row) = @_;
	$entry = {} unless ref $entry eq 'HASH';
	my $type = lc($entry->{'type'} // '');
	return 'epub' if $type eq 'epub';
	return 'pdf'  if $type eq 'pdf';
	if ($type =~ /^(?:book|ebook|document|file)$/) {
		my $ext = _reading_ext($entry->{'f'} // $entry->{'path'} // '');
		return $READING_EXT{$ext} // '';
	}
	my $ext = _reading_ext($entry->{'f'} // $entry->{'path'} // '');
	return $READING_EXT{$ext} // '';
}

sub _reading_unescape_xml {
	my ($s) = @_;
	return '' unless defined $s;
	$s =~ s/<!\[CDATA\[(.*?)\]\]>/$1/g;
	$s =~ s/&lt;/</g;
	$s =~ s/&gt;/>/g;
	$s =~ s/&quot;/"/g;
	$s =~ s/&apos;/'/g;
	$s =~ s/&#x([0-9a-fA-F]+);/chr(hex($1))/ge;
	$s =~ s/&#(\d+);/chr($1)/ge;
	$s =~ s/&amp;/&/g;
	return $s;
}

# Pull one namespaced tag's text out of OPF/NCX XML without depending on the
# dc:/opf: prefixes resolving as CSS selectors.
sub _reading_opf_tag {
	my ($content, $tag) = @_;
	return undef unless defined $content && length $tag;
	if ($content =~ /<(?:[\w.-]+:)?\Q$tag\E\b[^>]*>(.*?)<\/(?:[\w.-]+:)?\Q$tag\E>/s) {
		my $v = $1;
		$v =~ s/<[^>]+>//g;
		$v = _reading_unescape_xml($v);
		$v =~ s/^\s+|\s+$//g;
		return length $v ? $v : undef;
	}
	return undef;
}

# Resolve an OPF-relative or nav-relative href against a base directory inside
# the zip, dropping the #fragment and decoding %20-style escapes. Returns a
# canonical zip path with no leading slash.
sub _reading_resolve_path {
	my ($dir, $href) = @_;
	my $path = $href // '';
	$path =~ s/#.*$//s;
	$path = url_unescape($path);
	$path =~ s{^/}{};
	my @parts = split m{/}, ($dir // '');
	for my $seg (split m{/}, $path) {
		next if $seg eq '' || $seg eq '.';
		if ($seg eq '..') { pop @parts; }
		else { push @parts, $seg; }
	}
	return join '/', @parts;
}

sub _reading_zip_member {
	my ($zip, $full) = @_;
	return undef unless ref $zip eq 'HASH' && defined $full && length $full;
	my $c = $zip->{$full};
	return $c if defined $c && length $c;
	return undef;
}

# Read every file member of a zip into memory with core IO::Uncompress::Unzip.
# The Android app's bundled Perl has no Archive::Zip, so the Reading domain must
# not require it at load time or when extracting an EPUB (EPUBs are small).
sub _reading_zip_members {
	my ($path) = @_;
	my %members;
	my $u = eval { require IO::Uncompress::Unzip; IO::Uncompress::Unzip->new($path) };
	return undef unless $u;
	do {
		my $name = eval { my $i = $u->getHeaderInfo; $i && $i->{'Name'} } // '';
		my $data = '';
		while (1) {
			my $buf = '';
			my $n = eval { $u->read($buf, 65536) };
			last if !defined $n || $n <= 0;
			$data .= $buf;
		}
		if (length $name && $name !~ m{/$}) { $members{$name} = $data; }
	} while (eval { $u->nextStream });
	return \%members;
}

# Extract an EPUB: container.xml -> OPF metadata/manifest/spine, chapter titles
# from the EPUB3 nav or EPUB2 NCX, and cleaned reflowable XHTML per spine item.
sub reading_extract_epub {
	my ($path) = @_;
	return { ok => 0, format => 'epub', error => 'no path' } unless defined $path && -e $path;

	my $zip = _reading_zip_members($path);
	return { ok => 0, format => 'epub', error => 'zip read failed' } unless $zip;

	my $container = _reading_zip_member($zip, 'META-INF/container.xml');
	my $opf_path;
	if ($container && $container =~ /full-path\s*=\s*"([^"]+)"/) {
		$opf_path = url_unescape($1);
	}
	return { ok => 0, format => 'epub', error => 'no container rootfile' } unless defined $opf_path && length $opf_path;

	my $opf_dir = dirname($opf_path);
	$opf_dir = '' if !defined $opf_dir || $opf_dir eq '.';
	my $opf = _reading_zip_member($zip, $opf_path);
	return { ok => 0, format => 'epub', error => 'missing OPF' } unless defined $opf;

	my $title      = _reading_opf_tag($opf, 'title');
	my $author     = _reading_opf_tag($opf, 'creator');
	my $publisher  = _reading_opf_tag($opf, 'publisher');
	my $language   = _reading_opf_tag($opf, 'language');
	my $identifier = _reading_opf_tag($opf, 'identifier');

	# manifest: id => {href,type,props}
	my %manifest;
	while ($opf =~ /<item\b([^>]*)>/sg) {
		my $attrs = $1;
		my %a;
		while ($attrs =~ /([\w:.-]+)\s*=\s*"([^"]*)"/sg) { $a{lc $1} = $2; }
		next unless defined $a{'id'} && defined $a{'href'};
		$manifest{ $a{'id'} } = {
			href  => $a{'href'},
			type  => $a{'media-type'} // '',
			props => $a{'properties'} // '',
		};
	}

	# spine reading order + optional NCX toc id
	my @idrefs;
	my $spine_toc;
	if ($opf =~ /<spine\b([^>]*)>(.*?)<\/spine>/s) {
		my ($sattrs, $sbody) = ($1, $2);
		$spine_toc = $1 if $sattrs =~ /\btoc\s*=\s*"([^"]+)"/;
		while ($sbody =~ /<itemref\b([^>]*)>/sg) {
			my $r = $1;
			my $idref = $1 if $r =~ /\bidref\s*=\s*"([^"]+)"/;
			push @idrefs, $idref if defined $idref && length $idref;
		}
	}

	# canonical chapter zip path => nav label
	my %nav_label;

	# EPUB3 nav document (manifest item with properties~=nav)
	my ($nav_id) = grep {
		($manifest{$_}{props} // '') =~ /(?:^|\s)nav(?:\s|$)/
	} keys %manifest;
	if ($nav_id && $manifest{$nav_id}) {
		my $nav_full = _reading_resolve_path($opf_dir, $manifest{$nav_id}{href});
		my $nav_xhtml = _reading_zip_member($zip, $nav_full);
		if (defined $nav_xhtml) {
			my $dom = Mojo::DOM->new($nav_xhtml);
			my $navs = $dom->find('nav');
			my @navs = ref $navs ? @$navs : ();
			my ($nav) = grep {
				my $t = ($_->attr('epub:type') // '') . ' ' . ($_->attr('role') // '');
				$t =~ /\btoc\b|doc-toc/;
			} @navs;
			$nav ||= $navs[0];
			$nav ||= $dom->at('body');
			if ($nav) {
				$nav->find('a[href]')->each(sub {
					my $a = shift;
					my $href = $a->attr('href') // '';
					my $label = $a->all_text // '';
					$label =~ s/^\s+|\s+$//g;
					return unless length $href && length $label;
					my $canon = _reading_resolve_path(dirname($nav_full), $href);
					$nav_label{$canon} = $label unless exists $nav_label{$canon};
				});
			}
		}
	}

	# EPUB2 NCX fallback
	if (!%nav_label) {
		my $ncx_id = $spine_toc;
		if (!$ncx_id || !$manifest{$ncx_id}) {
			($ncx_id) = grep { ($manifest{$_}{type} // '') eq 'application/x-dtbncx+xml' } keys %manifest;
		}
		if ($ncx_id && $manifest{$ncx_id}) {
			my $ncx_full = _reading_resolve_path($opf_dir, $manifest{$ncx_id}{href});
			my $ncx = _reading_zip_member($zip, $ncx_full);
			if (defined $ncx) {
				while ($ncx =~ /<navPoint\b.*?<navLabel>\s*<text[^>]*>(.*?)<\/text>.*?<content\b[^>]*\bsrc\s*=\s*"([^"]+)"/sg) {
					my ($label, $src) = (_reading_unescape_xml($1), $2);
					$label =~ s/^\s+|\s+$//g;
					next unless length $label && length $src;
					my $canon = _reading_resolve_path(dirname($ncx_full), $src);
					$nav_label{$canon} = $label unless exists $nav_label{$canon};
				}
			}
		}
	}

	my @chapters;
	my $idx = 0;
	for my $idref (@idrefs) {
		my $item = $manifest{$idref};
		next unless $item;
		my $href = $item->{href} // '';
		my $mt = $item->{type} // '';
		next unless $mt =~ /xhtml|html/ || $href =~ /\.x?html?$/i;

		my $chapter_full = _reading_resolve_path($opf_dir, $href);
		my $xhtml = _reading_zip_member($zip, $chapter_full);
		next unless defined $xhtml;

		my $dom = Mojo::DOM->new($xhtml);
		my $body_el = $dom->at('body');
		my ($title, $html);
		if ($body_el) {
			my $h = $body_el->at('h1,h2,h3,title');
			$title = $h ? ($h->all_text // '') : '';
			$title =~ s/^\s+|\s+$//g;

			# Drop non-content and book chrome, then strip all attributes so the
			# reader presents uniform reflowed text, not the book's layout/styles.
			$body_el->find('script,style,img,svg,link,meta,audio,video,iframe,object,embed')->each(sub {
				my $el = shift; $el->remove;
			});
			$body_el->find('*')->each(sub {
				my $el = shift;
				my $attrs = $el->attr || {};
				$el->remove_attr($_) for keys %$attrs;
			});
			$html = $body_el->to_string;
			$html =~ s/^\s*<body\b[^>]*>//i;
			$html =~ s/<\/body>\s*$//i;
		}
		else {
			$dom->find('head,script,style,link,meta')->each(sub { my $el = shift; $el->remove; });
			$title = '';
			$html = $dom->to_string;
		}

		if ((!defined $title || !length $title) && defined $chapter_full) {
			$title = $nav_label{$chapter_full};
		}
		$title = "Chapter " . ($idx + 1) if !defined $title || !length $title;

		push @chapters, {
			idx   => $idx,
			title => $title,
			href  => $chapter_full,
			html  => $html,
		};
		$idx++;
	}

	return {
		ok         => 1,
		format     => 'epub',
		title      => $title,
		author     => $author,
		publisher  => $publisher,
		language   => $language,
		identifier => $identifier,
		chapters   => \@chapters,
	};
}

# Dispatch by extension. EPUB is unzipped server-side; PDF text is read by the
# home JawnOS::PDF::Text reader (FlateDecode/WinAnsi content streams), so both
# formats return reflowed server chapters and no pdf.js is shipped to the reader.
sub reading_extract_book {
	my ($path) = @_;
	my $ext = _reading_ext($path);
	if ($ext eq 'epub') {
		return reading_extract_epub($path);
	}
	if ($ext eq 'pdf') {
		my $pages = eval { require JawnOS::PDF::Text; JawnOS::PDF::Text::extract_pages($path) };
		if (!$pages || ref($pages) ne 'ARRAY' || !@$pages) {
			return { ok => 1, format => 'pdf', chapters => [], title => undef, author => undef, unsupported => 1 };
		}
		my $html = join("\n", map { $_->{'html'} // '' } @$pages);
		return {
			ok       => 1,
			format   => 'pdf',
			chapters => [ { idx => 0, title => 'Book', html => $html } ],
			title    => undef,
			author   => undef,
		};
	}
	return { ok => 0, error => "unsupported book format: " . ($ext || 'unknown') };
}

# --- shelf, progress and Reading activity appointments ----------------------
# The shelf reads the same appointments file entries the gallery does (see
# _guide_gallery_tiles): a row with a JSON `file` array, filtered to pdf/epub.
# Progress, bookmarks and notes live in the entry's info.reading blob so they
# sync with the house DB and need no extra table.

sub reading_shelf {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $rows = eval {
		&subs::db_query("select * from appointments where file is not null and file != '' order by cast(timestamp as integer) desc")->hashes;
	} || [];
	my @items;
	foreach my $row (@{$rows}) {
		my $files = eval { decode_json($row->{'file'} // '') };
		$files = [ $files ] if ref $files eq 'HASH';
		next unless ref $files eq 'ARRAY';
		foreach my $entry (@{$files}) {
			next unless ref $entry eq 'HASH' && ($entry->{'f'} // '') ne '';
			my $kind = reading_book_kind($entry, $row);
			next unless $kind;
			my $info = ref $entry->{'info'} eq 'HASH' ? $entry->{'info'} : {};
			my $rd = ref $info->{'reading'} eq 'HASH' ? $info->{'reading'} : {};
			push @items, {
				app        => $row->{'app'} // '',
				appt_uuid  => $row->{'uuid'} // '',
				uuid       => $entry->{'uuid'} // '',
				path       => $entry->{'f'},
				name       => $entry->{'label'} // basename($entry->{'f'}),
				kind       => $kind,
				title      => $info->{'title'} // $entry->{'label'} // '',
				author     => $info->{'author'} // '',
				timestamp  => ($row->{'timestamp'} || 0) + 0,
				updated_at => ($rd->{'updated_at'} || 0) + 0,
				chapter    => ($rd->{'chapter'} || 0) + 0,
				fraction   => ($rd->{'fraction'} || 0) + 0,
				bookmarks  => ref $rd->{'bookmarks'} eq 'ARRAY' ? $rd->{'bookmarks'} : [],
				notes      => ref $rd->{'notes'} eq 'ARRAY' ? $rd->{'notes'} : [],
			};
		}
	}
	@items = sort { ($b->{'updated_at'} || $b->{'timestamp'}) <=> ($a->{'updated_at'} || $a->{'timestamp'}) } @items;
	return \@items;
}

# Find the appointments row + decoded file array + index holding a book path.
sub _reading_find_entry {
	my ($path) = @_;
	return (undef, undef, undef) unless defined $path && length $path;
	my $rows = eval {
		&subs::db_query("select uuid, app, file from appointments where file is not null and file != '' order by cast(timestamp as integer) desc")->hashes;
	} || [];
	foreach my $row (@{$rows}) {
		my $files = eval { decode_json($row->{'file'} // '') };
		$files = [ $files ] if ref $files eq 'HASH';
		next unless ref $files eq 'ARRAY';
		for my $i (0 .. $#$files) {
			my $e = $files->[$i];
			next unless ref $e eq 'HASH';
			return ($row, $files, $i) if ($e->{'f'} // '') eq $path;
		}
	}
	return (undef, undef, undef);
}

# Save reading position and/or bookmarks/notes onto the book's file entry.
sub reading_progress_save {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $path = $args->{'path'};
	my $now = int($args->{'timestamp'} // &subs::rightNow());
	my ($row, $files, $i);
	if (my $appt_uuid = $args->{'appt_uuid'}) {
		$row = eval { &subs::db_query('select uuid, app, file from appointments where uuid = ? limit 1', $appt_uuid)->hash };
		if ($row) {
			$files = eval { decode_json($row->{'file'} // '') };
			$files = [ $files ] if ref $files eq 'HASH';
			if (ref $files eq 'ARRAY') {
				my $eu = $args->{'uuid'};
				for my $j (0 .. $#$files) {
					my $e = $files->[$j];
					next unless ref $e eq 'HASH';
					if ((defined $eu && ($e->{'uuid'} // '') eq $eu)
						|| (!defined $eu && defined $path && ($e->{'f'} // '') eq $path)) { $i = $j; last; }
				}
			}
		}
	}
	if (!defined $i && defined $path) {
		my ($r2, $f2, $i2) = _reading_find_entry($path);
		if ($r2) { ($row, $files, $i) = ($r2, $f2, $i2); }
	}
	return { ok => 0, error => 'book appointment not found' } unless $row && defined $i && ref $files eq 'ARRAY';

	my $entry = $files->[$i];
	my $info = ref $entry->{'info'} eq 'HASH' ? $entry->{'info'} : {};
	my $rd = ref $info->{'reading'} eq 'HASH' ? $info->{'reading'} : {};
	$rd->{'chapter'}    = int($args->{'chapter'} // $rd->{'chapter'} // 0);
	$rd->{'fraction'}   = 0 + ($args->{'fraction'} // $rd->{'fraction'} // 0);
	$rd->{'updated_at'} = $now;
	$rd->{'bookmarks'}  = $args->{'bookmarks'} if ref $args->{'bookmarks'} eq 'ARRAY';
	$rd->{'notes'}      = $args->{'notes'} if ref $args->{'notes'} eq 'ARRAY';
	if (ref $args->{'add_bookmark'} eq 'HASH') {
		$rd->{'bookmarks'} ||= [];
		push @{$rd->{'bookmarks'}}, $args->{'add_bookmark'};
	}
	if (ref $args->{'add_note'} eq 'HASH') {
		$rd->{'notes'} ||= [];
		push @{$rd->{'notes'}}, $args->{'add_note'};
	}
	$info->{'reading'} = $rd;
	$info->{'title'}  = $args->{'title'}  if defined $args->{'title'}  && length $args->{'title'};
	$info->{'author'} = $args->{'author'} if defined $args->{'author'} && length $args->{'author'};
	$info->{'format'} = $args->{'format'} if defined $args->{'format'} && length $args->{'format'};
	$entry->{'info'} = $info;
	$entry->{'label'} = $args->{'title'} if defined $args->{'title'} && length $args->{'title'};
	$entry->{'type'}  = $args->{'format'} if defined $args->{'format'} && length $args->{'format'};
	$files->[$i] = $entry;

	&subs::db_update('appointments',
		{ file => encode_json($files), server_time => $now },
		{ uuid => $row->{'uuid'}, app => $row->{'app'} });
	return { ok => 1, appt_uuid => $row->{'uuid'}, chapter => $rd->{'chapter'}, fraction => $rd->{'fraction'} };
}

# Start (or reuse) the Reading activity appointment for an open book.
sub reading_session_start {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $now = int($args->{'timestamp'} // &subs::rightNow());
	my $app = 'reading';
	my $open = eval { &subs::db_query(q{select * from appointments where app='reading' and subtype='activity' and type in ('start','record') and stop_seen is null order by timestamp desc limit 1})->hash };
	return { ok => 1, uuid => $open->{'uuid'}, reused => 1 } if $open && $open->{'uuid'};

	my $uuid = &subs::random_string_creator(90);
	my $title  = $args->{'title'} // '';
	my $author = $args->{'author'} // '';
	my $path   = $args->{'path'} // '';
	my $notes = join("\n", grep { length } ($author ? "Author: $author" : '', $path));
	my $warranty = $now + 315360000000;    # ~10y, the far-future retention -10y resolves to
	&subs::db_insert('appointments', {
		app => $app, uuid => $uuid, type => 'start', subtype => 'activity', source => 'reading',
		timestamp => $now, server_time => $now, seen => 'yes', project => $title, notes => $notes,
		warranty => "$warranty",
		($args->{'appt_uuid'} ? (source_uuid => $args->{'appt_uuid'}) : ()),
	});
	return { ok => 1, uuid => $uuid, started => 1 };
}

# Close the open Reading activity appointment when the reader exits.
sub reading_session_stop {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $now = int($args->{'timestamp'} // &subs::rightNow());
	my $app = 'reading';
	my $open;
	if (my $uuid = $args->{'uuid'}) {
		$open = eval { &subs::db_query('select * from appointments where uuid = ? and app = ? limit 1', $uuid, $app)->hash };
	}
	$open ||= eval { &subs::db_query(q{select * from appointments where app='reading' and subtype='activity' and type in ('start','record') and stop_seen is null order by timestamp desc limit 1})->hash };
	return { ok => 0, error => 'no open reading session' } unless $open && $open->{'uuid'};
	my $started = int($open->{'timestamp'} || $now);
	my $stop_at = $now >= $started ? $now : $started;
	my $duration = $stop_at - $started;
	&subs::db_update('appointments', {
		type => 'stop', stop_timestamp => $stop_at, stop_seen => 'yes',
		duration => $duration, server_time => $now,
		($args->{'notes'} ? (end_notes => $args->{'notes'}) : ()),
	}, { uuid => $open->{'uuid'}, app => $app });
	return { ok => 1, uuid => $open->{'uuid'}, duration => $duration };
}

# Open a book: extract text/chapters, upsert the gallery-style file appointment
# carrying title/author, and start the Reading activity session.
sub reading_book_open {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $path = $args->{'path'};
	return { ok => 0, error => 'no path' } unless defined $path && length $path;
	my $now = int($args->{'timestamp'} // &subs::rightNow());
	my $ext = _reading_ext($path);
	my $format = $READING_EXT{$ext} // '';
	return { ok => 0, error => 'unsupported book format' } unless $format;

	my $book = reading_extract_book($path);
	my $title  = $book->{'title'}  || $args->{'title'}  || basename($path);
	my $author = $book->{'author'} || $args->{'author'} || '';

	my ($row, $files, $i) = _reading_find_entry($path);
	my $appt_uuid;
	if ($row && defined $i && ref $files eq 'ARRAY') {
		my $entry = $files->[$i];
		my $info = ref $entry->{'info'} eq 'HASH' ? $entry->{'info'} : {};
		$info->{'title'}  = $title;
		$info->{'author'} = $author;
		$info->{'format'} = $format;
		$info->{'reading'} ||= { chapter => 0, fraction => 0, updated_at => $now };
		$entry->{'info'} = $info;
		$entry->{'label'} = $title;
		$entry->{'type'}  = $format;
		$files->[$i] = $entry;
		&subs::db_update('appointments',
			{ file => encode_json($files), server_time => $now },
			{ uuid => $row->{'uuid'}, app => $row->{'app'} });
		$appt_uuid = $row->{'uuid'};
	}
	else {
		my $uuid = &subs::random_string_creator(90);
		my $entry_uuid = &subs::random_string_creator(12);
		my $entry = {
			f => $path, type => $format, label => $title, uuid => $entry_uuid,
			info => { title => $title, author => $author, format => $format,
				reading => { chapter => 0, fraction => 0, updated_at => $now } },
		};
		my $warranty = $now + 315360000000;
		&subs::db_insert('appointments', {
			app => 'reading', uuid => $uuid, type => 'book', source => 'reading',
			timestamp => $now, server_time => $now, seen => 'yes', project => $title,
			notes => ($author ? "Author: $author" : ''), file => encode_json([$entry]),
			warranty => "$warranty",
		});
		$appt_uuid = $uuid;
	}

	my $session = reading_session_start({ path => $path, title => $title, author => $author, timestamp => $now, appt_uuid => $appt_uuid });
	return {
		ok => 1, format => $format, title => $title, author => $author,
		appt_uuid => $appt_uuid, session => $session->{'uuid'},
		chapters => $book->{'chapters'} || [],
	};
}

1;
