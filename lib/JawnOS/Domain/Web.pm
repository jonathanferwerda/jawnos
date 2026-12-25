package subs;

# Web: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::URL;
use Mojo::UserAgent;
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Socket ();  # resolve a URL host before the house fetches it
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $device;
our $gb;
our $log;
our %m;

# Build the specs a person can choose after clicking a value in the web view:
# a JSON path, a table row, a label/value pair, or - last - the old CSS
# selector + count. Every candidate is run through the extractor, so the list
# only contains shapes that really read this page.
sub web_measure_candidates {
	my ($dom, $json, $selector, $index) = @_;
	return [] unless $dom;
	$index = 0 unless defined $index && $index =~ /^\d+$/;
	my $ctx = { dom => $dom, json => $json, format => (ref $json ? 'json' : 'html') };
	my @out;
	my %seen;
	my $add = sub {
		my ($kind, $spec) = @_;
		return unless ref $spec eq 'HASH';
		my $r = &web_measure_extract($spec, $ctx);
		return unless $r->{'ok'} && defined $r->{'value'} && length $r->{'value'};
		my $key = encode_json($spec);
		return if $seen{$key}++;
		push @out, { kind => $kind, spec => $spec, value => &web_measure_clean_text($r->{'value'}) };
	};

	my @found;
	if (defined $selector && length $selector) {
		my $nodes = eval { $dom->find($selector) };
		@found = $nodes ? $nodes->each : ();
	}
	my $el = $found[$index] || $found[0];

	# 1. the JSON prettyfier puts the concatenated keys in the value span's id
	if (ref $json && $el) {
		my $id = $el->attr('id');
		unless (defined $id && length $id) {
			my $span = $el->ancestors('span[id]')->[0];
			$id = $span->attr('id') if $span;
		}
		if (defined $id && length $id) {
			my $path = &web_measure_json_id_path($json, $id);
			$add->('JSON path', { path => $path }) if defined $path && length $path;
		}
	}

	# 2. the table row and the cell inside it
	my $row = $el ? ($el->tag eq 'tr' ? $el : $el->ancestors('tr')->[0]) : undef;
	my $cell = $el;
	while ($cell && ($cell->tag || '') !~ /^(?:td|th)$/i) { $cell = $cell->parent; }
	if ($row && $cell) {
		my @cells = $row->find('td, th')->each;
		my $cell_index = 0;
		my $s = $cell->previous;
		while ($s) {
			$cell_index++ if $s->type eq 'tag' && ($s->tag || '') =~ /^(?:td|th)$/i;
			$s = $s->previous;
		}
		my $label = @cells ? &web_measure_clean_text($cells[0]->all_text) : '';
		$label = substr($label, 0, 80);
		if (length $label && $label !~ /^[\d.,+\-%\s]+$/) {
			my $row_count = 0;
			foreach my $r ( $dom->find($row->tag)->each ) {
				last if $r->to_string eq $row->to_string;
				$row_count++ if index(lc(&web_measure_clean_text($r->all_text)), lc($label)) >= 0;
			}
			my $tag = $cell->tag;
			my $within = $tag;
			my $count = 0;
			if (my $testid = $cell->attr('data-testid-cell')) {
				$within = $tag . '[data-testid-cell="' . $testid . '"]';
			}
			elsif (my $cid = $cell->attr('id')) {
				$within = $tag . '[id="' . $cid . '"]';
			}
			else {
				$within = 'td, th';
				$count = $cell_index;
			}
			my $spec = { row => $row->tag, match => $label, within => $within, count => $count };
			$spec->{'row_count'} = $row_count if $row_count;
			$add->('table row', $spec);
			$add->('table row', { row => $row->tag, match => $label, within => 'td, th', count => $cell_index }) if $within ne 'td, th';
		}
	}

	# 3. a definition list: <dt>Label:</dt><dd>value</dd>
	if ($el) {
		my $dd = $el;
		while ($dd && ($dd->tag || '') ne 'dd') { $dd = $dd->parent; }
		if ($dd) {
			my $dt = $dd->previous;
			if ($dt && ($dt->tag || '') eq 'dt') {
				my $label = &web_measure_clean_text($dt->all_text);
				$add->('label', { label => $label, value => 'next' }) if length $label;
			}
		}
	}

	# 4. a label written as bare text in a container that has an id
	if ($el && $el->parent) {
		my $parent = $el->parent;
		my $cid = $parent->attr('id');
		if (defined $cid && length $cid) {
			my $html = $parent->to_string;
			my $markup = $el->to_string;
			my $at = index($html, $markup);
			if ($at > 0) {
				my $before = substr($html, 0, $at);
				my ($tail) = $before =~ /([^<>]*)$/;
				$tail = &web_measure_clean_text($tail);
				if ($tail =~ /([A-Za-z][A-Za-z0-9 .\/#%()+_-]{0,40}:?)\s*$/) {
					my $label = $1;
					$add->('label', { container => '#' . $cid, label => $label });
				}
			}
		}
	}

	# 5. the old selector + count, always available as a fallback
	if (defined $selector && length $selector) {
		$add->('selector', { selector => $selector, count => $index });
	}

	return \@out;
}

# app/setting rows, with the local device preferred but a row stored on another
# device still visible. A web measure is an app fact, not a device fact: the
# phone can be the headless browser and still use the selectors configured on
# the computer. Dedupe by $by when a setting has one row per subsetting.
sub setting_rows_for {
	my ($app, $setting, $by) = @_;
	my $dev = &device_setter();
	my $sig = &signatorial_designer();
	my $rows = &db_query(q{
		select * from settings
		where app = ? and setting = ?
		order by case when device = ? or device = ? or device = 'all' or device is null then 0 else 1 end,
		         cast(server_time as integer) desc
	}, $app, $setting, $dev, $sig)->hashes || [];
	if ($by) {
		my %seen;
		@{$rows} = grep { !$seen{ defined $_->{$by} ? $_->{$by} : '' }++ } @{$rows};
	}
	return $rows;
}

sub setting_value_for {
	my ($app, $setting) = @_;
	my $rows = &setting_rows_for($app, $setting);
	return $rows->[0] ? $rows->[0]->{'value'} : undef;
}

# url_public_http_ok lives in lib/JawnOS/Domain/UrlPublic.pm: pure core Perl
# (Socket only), so scripts/agent_write_mcp.pl's jawnos_fetch tool can require
# it without booting the house. The Loader maps the name there.

# Find pages on a public site from its sitemap: robots.txt's Sitemap lines and
# /sitemap.xml, following a sitemap index. Each entry is scored against the
# query using the sitemap's own <video:title>/<news:title> when present, else
# the URL slug. Only public http(s) URLs are fetched, every redirect is
# checked again, and the walk is bounded in sitemaps, bytes and time. A title
# whose key words match the query exactly comes back with exact => 1.
sub web_sitemap_lookup($site, $query, $opts = undef) {
	$opts = {} unless ref $opts eq 'HASH';
	my $clean = sub {
		my ($v, $max) = @_;
		$v = defined $v && !ref $v ? "$v" : '';
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/\s+/ /g;
		$v = substr($v, 0, $max) if defined $max && length($v) > $max;
		return $v;
	};
	my $raw_site = $clean->($site, 500);
	return { ok => 0, error => 'Which site should I look up in its sitemap?', matches => [] }
		unless length $raw_site;
	my $text = $raw_site;
	$text = 'https://' . $text unless $text =~ m{^[A-Za-z][A-Za-z0-9+.-]*:};
	my $base = eval { Mojo::URL->new($text) };
	my $scheme = eval { lc($base->scheme // '') } // '';
	my $host = eval { $base->host // '' } // '';
	return { ok => 0, error => 'That site is not an http or https address.', matches => [] }
		unless $scheme =~ /^https?$/ && length $host;
	my $authority = $host;
	my $port = eval { $base->port };
	$authority .= ':' . $port if defined $port && $port ne ''
		&& !(($scheme eq 'http' && $port == 80) || ($scheme eq 'https' && $port == 443));
	my $origin = $scheme . '://' . $authority;
	my $raw_query = $clean->($query, 300);
	return { ok => 0, error => 'What should I find on the site?', matches => [] }
		unless length $raw_query;
	unless (&url_public_http_ok($origin . '/')) {
		return { ok => 0, error => 'That site is not a public http or https address.', matches => [] };
	}
	# A season or episode qualifier names a part of a title, not part of its
	# name: leave it out so "The Red Green Show season 1 episode 4" still finds
	# the show's own page. The result keeps the person's query.
	my $title_query = $raw_query;
	$title_query =~ s/\b(?:season|series)\s*\d+\b//gi;
	$title_query =~ s/\b(?:episode|ep)\.?\s*\d+\b//gi;
	$title_query =~ s/\bs\d+\s*e\d+\b//gi;
	$title_query = $clean->($title_query, 300);
	$title_query = $raw_query unless length $title_query;
	# A short-lived answer cache: a repeated title lookup (the Guide retrying,
	# or the same film asked twice) skips the sitemap walk entirely. The key is a
	# hash of the site and the title's lowercased words.
	my $cache_context = 'sitemap_' . md5_sum(lc($origin) . "\n" . lc($title_query));
	my $cached = eval { &subs::cache_get({ app => 'web', context => $cache_context }) };
	if (ref $cached eq 'HASH' && $cached->{'ok'}) {
		my %copy = %{$cached};
		$copy{'query'} = $raw_query;
		$copy{'cached'} = 1;
		return \%copy;
	}
	my $MAX_SITEMAPS = 24;
	my $MAX_PER_MAP = 20_000_000;
	my $MAX_TOTAL = 160_000_000;
	my $DEADLINE = 14;
	my $ua = Mojo::UserAgent->new(
		connect_timeout => 4,
		inactivity_timeout => 6,
		request_timeout => 10,
		max_redirects => 0,
	);
	$ua->transactor->name('JawnOS sitemap lookup');
	my $fetch = sub {
		my ($url) = @_;
		my $current = $url;
		my $res;
		for my $hop ( 1 .. 5 ) {
			return (undef, 'the sitemap address is not public')
				unless &url_public_http_ok($current);
			my $tx = eval { $ua->get($current, { 'Accept-Encoding' => 'gzip' }) };
			return (undef, 'the sitemap did not answer') unless $tx;
			# result croaks when the connection fails, it does not return undef.
			$res = eval { $tx->result };
			unless ($res) {
				my $msg = $@ ? "$@" : '';
				$msg = $tx->error->{'message'} // ''
					if !length($msg) && $tx->error;
				$msg =~ s/\s+at\s+\S+\s+line\s+\d+.*//s;
				$msg =~ s/\s+/ /g;
				$msg =~ s/^\s+|\s+$//g;
				return (undef, 'the sitemap did not answer' . (length $msg ? ": $msg" : ''));
			}
			last unless $res->is_redirect;
			my $loc = $res->headers->location // '';
			my $next = eval {
				Mojo::URL->new($loc)->to_abs(Mojo::URL->new($current))->to_string
			};
			return (undef, 'the sitemap redirected somewhere unreadable')
				unless defined $next && $next =~ m{^https?://}i;
			$current = $next;
			$res = undef;
		}
		return (undef, 'the sitemap redirected too many times') unless $res;
		return (undef, 'the sitemap did not answer') unless $res->is_success;
		my $type = lc($res->headers->content_type // '');
		return (undef, 'that is not a sitemap')
			if $type =~ m{^(?:text/html|application/json)};
		my $body = $res->body // '';
		return (undef, 'the sitemap is too large') if length($body) > $MAX_PER_MAP;
		if (substr($body, 0, 2) eq "\x1f\x8b") {
			require IO::Uncompress::Gunzip;
			my $plain = '';
			return (undef, 'the sitemap could not be decompressed')
				unless IO::Uncompress::Gunzip::gunzip(\$body => \$plain);
			$body = $plain;
		}
		return ($body, '');
	};
	my $xml_text = sub {
		my ($v) = @_;
		$v = defined $v ? "$v" : '';
		$v =~ s/<!\[CDATA\[(.*?)\]\]>/ $1 /gs;
		$v =~ s/<[^>]+>/ /g;
		$v = html_unescape($v);
		$v =~ s/\s+/ /g;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $loc_from = sub {
		my ($block) = @_;
		return undef unless defined $block;
		my ($cd, $plain) = $block =~ m{<loc\b[^>]*>\s*(?:<!\[CDATA\[(.*?)\]\]>|([^<]*?))\s*</loc>}is;
		my $raw = defined $cd ? $cd : (defined $plain ? $plain : '');
		$raw = html_unescape($raw);
		$raw =~ s/^\s+|\s+$//g;
		return undef unless $raw =~ m{^https?://}i;
		return $raw;
	};
	my $title_from = sub {
		my ($block) = @_;
		return '' unless defined $block;
		my ($cd, $plain) = $block =~ m{<(?:video:title|news:title|image:title|title)\b[^>]*>\s*(?:<!\[CDATA\[(.*?)\]\]>|([^<]*?))\s*</(?:video:title|news:title|image:title|title)>}is;
		my $raw = defined $cd ? $cd : (defined $plain ? $plain : '');
		return $xml_text->($raw);
	};
	my $tokens = sub {
		my ($v) = @_;
		my $copy = defined $v ? "$v" : '';
		utf8::decode($copy);
		$copy = lc $copy;
		$copy =~ s/[^\p{L}\p{N}]+/ /g;
		return grep { length } split ' ', $copy;
	};
	my $key_tokens = sub {
		my (@tok) = @_;
		my @key = grep { $_ !~ /^(?:the|a|an)$/ && $_ !~ /^(?:19|20)\d\d$/ } @tok;
		return @key ? @key : @tok;
	};
	my $slug_title = sub {
		my ($url) = @_;
		my $path = eval { Mojo::URL->new($url)->path->to_string } // '';
		$path =~ s{/+$}{};
		my ($seg) = $path =~ m{([^/]+)$};
		return '' unless defined $seg && length $seg;
		$seg =~ s/\.(?:html?|php|aspx?)$//i;
		$seg =~ s/[-_]+/ /g;
		$seg =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
		$seg =~ s/\s+/ /g;
		$seg =~ s/^\s+|\s+$//g;
		return ucfirst $seg;
	};
	my @q_tokens = $tokens->($title_query);
	return { ok => 0, error => 'What should I find on the site?', matches => [] }
		unless @q_tokens;
	my @q_key = $key_tokens->(@q_tokens);
	my $q_join = join ' ', @q_key;
	my $score = sub {
		my ($title, $url) = @_;
		my @cands;
		my @title_tok = $tokens->($title);
		push @cands, \@title_tok if @title_tok;
		my @slug_tok = $tokens->($slug_title->($url));
		push @cands, \@slug_tok if @slug_tok;
		my ($best, $exact) = (0, 0);
		foreach my $cand ( @cands ) {
			my @key = $key_tokens->(@{$cand});
			next unless @key;
			if (@key == @q_key && join(' ', @key) eq $q_join) {
				return (100, 1);
			}
			my %have = map { $_ => 1 } @{$cand};
			my $hits = 0;
			$hits++ for grep { $have{$_} } @q_key;
			next unless $hits;
			my $s = int(60 * $hits / scalar(@q_key));
			$s = 70 if $hits == scalar(@q_key);
			$best = $s if $s > $best;
		}
		return ($best, $exact);
	};
	my @initial;
	my $last_err = '';
	my ($robots, $robots_err) = $fetch->($origin . '/robots.txt');
	$last_err ||= $robots_err // '' if !defined $robots && defined $robots_err;
	if (defined $robots) {
		while ($robots =~ m{^\s*Sitemap:\s*(\S+)\s*$}gim) {
			my $u = eval { Mojo::URL->new($1)->to_abs(Mojo::URL->new($origin . '/'))->to_string };
			push @initial, $u if defined $u && $u =~ m{^https?://}i;
		}
	}
	push @initial, $origin . '/sitemap.xml', $origin . '/sitemap_index.xml';
	my %seen_initial;
	@initial = grep { !$seen_initial{$_}++ } @initial;
	@initial = sort {
		my $ai = ($a =~ m{/(?:sitemap(?:_?index)?|sitemap-index)\.xml(?:\.gz)?$}i) ? 0 : 1;
		my $bi = ($b =~ m{/(?:sitemap(?:_?index)?|sitemap-index)\.xml(?:\.gz)?$}i) ? 0 : 1;
		$ai <=> $bi;
	} @initial;
	my @queue = @initial;
	my %seen_map;
	my %matches;
	my $scanned = 0;
	my $bytes = 0;
	my $deadline = time() + $DEADLINE;
	my $exact_found = 0;
	my $truncated = 0;
	while (@queue && $scanned < $MAX_SITEMAPS && time() < $deadline) {
		my $map_url = shift @queue;
		next if $seen_map{$map_url}++;
		my ($body, $err) = $fetch->($map_url);
		unless (defined $body) { $last_err ||= defined $err ? $err : ''; next; }
		$scanned++;
		$bytes += length $body;
		last if $bytes > $MAX_TOTAL;
		if ($body =~ m{<sitemapindex\b}i) {
			my (@children);
			while ($body =~ m{<sitemap\b[^>]*>(.*?)</sitemap>}gis) {
				my $loc = $loc_from->($1);
				push @children, $loc if defined $loc;
			}
			my @content = grep { $_ !~ m{/(?:person|people|actors?|authors?|profiles?|users?|members?)[-_.]?}i } @children;
			my @people = grep { $_ =~ m{/(?:person|people|actors?|authors?|profiles?|users?|members?)[-_.]?}i } @children;
			push @queue, @content, @people;
			next;
		}
		# A sitemap that does not even mention a query word cannot hold a match:
		# skip the entry-by-entry parse for the large unrelated maps.
		my $lc_body = lc $body;
		my @needles = grep { length } map {
			my $t = lc $_;
			$t =~ s/[^\p{L}\p{N}]+//g;
			$t;
		} @q_key;
		if (@needles) {
			my $mentioned = 0;
			foreach my $needle ( @needles ) {
				if (index($lc_body, $needle) >= 0) { $mentioned = 1; last; }
			}
			next unless $mentioned;
		}
		my @entries;
		if ($body =~ m{<url\b}i) {
			while ($body =~ m{<url\b[^>]*>(.*?)</url>}gis) {
				my $block = $1;
				my $loc = $loc_from->($block);
				next unless defined $loc;
				push @entries, { url => $loc, title => $title_from->($block) };
			}
		}
		elsif ($body =~ m{<loc\b}i) {
			while ($body =~ m{<loc\b[^>]*>\s*(?:<!\[CDATA\[(.*?)\]\]>|([^<]*?))\s*</loc>}gis) {
				my $raw = defined $1 ? $1 : (defined $2 ? $2 : '');
				$raw = html_unescape($raw);
				$raw =~ s/^\s+|\s+$//g;
				push @entries, { url => $raw, title => '' } if $raw =~ m{^https?://}i;
			}
		}
		else {
			foreach my $line ( split /\r?\n/, $body ) {
				$line =~ s/^\s+|\s+$//g;
				push @entries, { url => $line, title => '' } if $line =~ m{^https?://}i;
			}
		}
		foreach my $entry ( @entries ) {
			my $url = $entry->{'url'};
			next unless $url =~ m{^https?://}i;
			my $title = length($entry->{'title'} // '') ? $entry->{'title'} : $slug_title->($url);
			my ($score, $exact) = $score->($title, $url);
			next unless $score >= 20;
			my $prev = $matches{$url};
			if (!$prev || $score > ($prev->{'score'} // 0)) {
				$matches{$url} = {
					url => $url, title => $title, score => $score, exact => $exact,
					sitemap => $map_url,
				};
			}
			$exact_found = 1 if $exact;
		}
		last if $exact_found;
	}
	$truncated = 1 if @queue && !$exact_found;
	my @sorted = sort {
		($b->{'score'} // 0) <=> ($a->{'score'} // 0)
			|| length($a->{'title'} // '') <=> length($b->{'title'} // '')
			|| ($a->{'url'} // '') cmp ($b->{'url'} // '')
	} values %matches;
	splice @sorted, 8 if @sorted > 8;
	my @exact = grep { $_->{'exact'} } @sorted;
	my $result = {
		ok => $scanned ? 1 : 0,
		($scanned ? () : (error => 'I could not read a sitemap on ' . $origin
			. (length $last_err ? " ($last_err)" : '') . '.')),
		site => $origin,
		query => $raw_query,
		matches => \@sorted,
		exact => \@exact,
		scanned => $scanned,
		truncated => $truncated,
	};
	if ($result->{'ok'}) {
		eval { &subs::cache_set({ app => 'web', context => $cache_context, warranty => '-10m' }, $result) };
	}
	return $result;
}

sub headless_browser {
	my $changes = 0;
	my $signatorial = &subs::signatorial_designer();
	# A web measure is an app fact, not a device fact. Read the recurrence and
	# URL regardless of the device that configured them; the local row wins when
	# there is more than one. This is what lets the phone be the headless browser
	# while the selectors remain on the computer.
	my $apps = &subs::db_query(q{select distinct app from settings where setting = ? and app is not null and value is not null and value != ?}, 'web_recurring', '')->hashes || [];
	foreach my $a ( @{$apps} ) {
		my $app = $a->{'app'};
		next unless defined $app && length $app;
		# A local source (the moon's arithmetic, NOAA's space weather) needs no
		# scraper: leaving an old moongiant URL configured must not keep fetching
		# a page the house no longer reads.
		next if (&setting_value_for($app, 'local_source') || '') eq 'on';
		my $rw = &subs::setting_rows_for($app, 'web_recurring')->[0] or next;
		# The newest choice wins. A machine keeps its own row and may also see a
		# peer's, so an old row saying "mobile" would keep a phone fetching after
		# the app was moved to the server. Read the newest row, not any row.
		my ($wd) = sort { ($b->{'server_time'} || 0) <=> ($a->{'server_time'} || 0) }
			grep { defined $_->{'value'} && length $_->{'value'} }
			@{ &subs::setting_rows_for($app, 'web_headless_device') };
		next unless $wd;
		my $headless_for = $wd->{'value'};
		next unless $headless_for eq $device || $headless_for eq $signatorial || $headless_for eq 'all';
		# One URL per app, and the newest configuration wins. These rows are per
		# device, so an older machine can still carry a URL the app has moved on
		# from; fetching every row pulled two feeds (a JSON API and its retired
		# HTML page) at once. The history a fetch leaves behind is keyed by URL,
		# so a second URL also kept resetting the first one's last_run.
		my ($w) = sort { ($b->{'server_time'} || 0) <=> ($a->{'server_time'} || 0) }
			grep { defined $_->{'value'} && length $_->{'value'} }
			@{ &subs::setting_rows_for($app, 'web') };
		next unless $w;
		my $url = $w->{'value'};
		my $history = &subs::db_query('select * from websites where app=? and url=? order by timestamp desc', $app, $url)->hashes;
		my $last_run = $history->[0] ? $history->[0]->{'timestamp'} : 0;
		my $recurrence = &time_abbrev_translator($rw->{'value'}) || '1M';
		next unless &subs::rightNow() - $last_run > $recurrence;
		my ($window,$internal_url,$uuid,$timestamp) = &Manager::website_grabber({
			app => $app,
			website => $url,
			timestamp => &subs::rightNow(),
			user_agent => $gb::user_agent,
		});
		$changes = 1;
	}
	if ($changes == 1) {
		my $c = &subs::controller_builder();
		my $update = $c->render_to_string(
			template => 'web',
			app => ''
		);
		&Websocket::send('tab', { type => 'replaceWith', selector => '#web', content => $update });


	}
}

sub telephone_contacts_check {

	return 0 unless $device eq 'mobile';

	my $n = 0;
	my $bridge_contacts = &subs::device_call('contact.list');
	return 0 unless $bridge_contacts && ref $bridge_contacts->{'contacts'} eq 'ARRAY';
	my $contacts = $bridge_contacts->{'contacts'};
	my $norm_phone = sub {
		my $d = &subs::contact_normalizer('phone', $_[0]);
		$d = substr $d, -10 if length $d >= 10;
		return $d;
	};
	my %android_numbers;
	my @android_sig;
	foreach my $c ( @{$contacts} ) {
		next unless ref $c eq 'HASH';
		my $d = $norm_phone->($c->{'number'});
		next unless length $d;
		$android_numbers{$d} = 1;
		push @android_sig, &subs::unformat_name($c->{'name'} // '') . "\x1f" . $d;
	}
	# A cheap checkpoint: the phone contacts and the house's person lines are
	# digested first, so an unchanged tick is only two tiny settings reads and
	# one digest compare - no per-person or per-contact work.
	my $settings_sig = sub {
		my @parts;
		my $phones = &subs::db_query("select app, setting, value, device from settings where setting in ('phone','phones') and value != '' order by app, setting, device, value")->hashes || [];
		foreach my $r ( @{$phones} ) {
			push @parts, join("\x1f", map { defined $_ ? $_ : '' } @{$r}{qw(app setting device value)});
		}
		my $people = &subs::db_query("select app, setting, value from settings where setting in ('pos','mab') and value = 'person' order by app, setting")->hashes || [];
		foreach my $r ( @{$people} ) {
			push @parts, 'p' . "\x1f" . join("\x1f", map { defined $_ ? $_ : '' } @{$r}{qw(app setting value)});
		}
		my $ghosts = &subs::db_query("select count(*) as n from settings where setting = 'phone' and app = value")->hash;
		push @parts, 'g' . "\x1f" . (($ghosts && $ghosts->{'n'}) || 0);
		return sha256_hex(join("\x1e", @parts));
	};
	my $digest_of = sub {
		my ($setup, $asig) = @_;
		return sha256_hex($setup . "\x1d" . sha256_hex(join("\x1e", sort @$asig)));
	};
	my $checkpoint_dev = &subs::device_setter();
	my $ck_row = &subs::db_query("select data from cache where app = ? and context = ? and device = ? order by cast(server_time as integer) desc limit 1", 'phone', 'contact_sync_checkpoint', $checkpoint_dev)->hash;
	my $checkpoint = $ck_row ? ($ck_row->{'data'} // '') : '';
	my $before = $digest_of->($settings_sig->(), \@android_sig);
	return 0 if length $checkpoint && $checkpoint eq $before;
	# Does this number already have a conversation or appointments? A stray
	# address-book entry with no history still never mints an app.
	my $has_history = sub {
		my ($digits) = @_;
		return 1 if &subs::db_query('select 1 from settings where app = ? and setting = ? limit 1', $digits, 'phone')->hashes->[0];
		return 1 if &subs::db_query('select 1 from mailbox where phone = ? limit 1', $digits)->hashes->[0];
		return 1 if &subs::db_query('select 1 from appointments where app = ? limit 1', $digits)->hashes->[0];
		return 0;
	};
	foreach my $contact ( @{$contacts} ) {
		my $name = &subs::unformat_name($contact->{'name'});
		my $number = $contact->{'number'};
		$number =~ s/\D+//gi;

		next unless $number && length $name && $name !~ /^\d+$/;

		my $known = &subs::db_query('select 1 from settings where app = ? limit 1', $name)->hashes->[0];
		my $phones = &subs::settings_grabber({ app => $name, settings => ['phone', 'phones', 'uuid' ], benign => 1 });

		# A contact that names a number the house already holds as its own
		# stranger app becomes a person, so adding the contact in the phone's
		# address book enters them here too. Other address-book entries keep the
		# old rule and never mint an app.
		unless ($phones->{'uuid'}) {
			my $digits = $number;
			$digits =~ s/^1//;
			next unless &$has_history($digits) && !$known;
			my $now = &subs::rightNow();
			my $init = &subs::setting_initializer($name, $now);
			my $app = (ref $init eq 'HASH' && length($init->{'app'} || '')) ? $init->{'app'} : $name;
			&subs::setting_setter({ app => $app, setting => 'pos', value => 'person', timestamp => $now });
			eval { &Manager::people_link_sync() };
			$name = $app;
			$phones = &subs::settings_grabber({ app => $name, settings => ['phone', 'phones', 'uuid' ], benign => 1 });
			next unless $phones->{'uuid'};
		}

		# another number for somebody whose line is already set is another line on
		# them, not a replacement: the phone row keeps what call and text route on,
		# and the typed list holds the rest (mobile, home, work, a custom label).
		my $changed = &contact_phone_add($name, $number);
		my $digits = $number;
		$digits =~ s/^1//;
		# Only a bare-number app still standing, or its sms appointments, or an
		# incoming row still wearing the digits as its sender, asks for a move;
		# the next sync after a reassignment is quiet.
		my $needs_assign = &subs::db_query('select 1 from settings where app = ? and setting = ? limit 1', $digits, 'phone')->hashes->[0]
			|| &subs::db_query('select 1 from appointments where app = ? limit 1', $digits)->hashes->[0]
			|| &subs::db_query("select 1 from mailbox where phone = ? and coalesce(manager_file, '') = ? limit 1", $digits, $digits)->hashes->[0];
		my $assigned = 0;
		if ($changed || $needs_assign) {
			my $res = &phone_number_assign($number, $name, { skip_contact => 1 });
			$assigned = 1 if ref $res eq 'HASH' && $res->{'ok'} && ($res->{'mail'} || $res->{'appointments'} || $res->{'removed'});
		}
		$n++ if $changed || $assigned;
	}

	# Reverse: a person's lines are written into the phone's own address book
	# too, so a number added on another machine shows their name on the phone.
	# A number the phone already holds is left alone; a bare-number app still
	# standing for a line the person owns is folded into them (its messages and
	# sms appointments move, and its settings retire with a tombstone so peers
	# drop the ghost as well).
	my $failed = 0;
	my %person_app;
	my $person_rows = &subs::db_query("select app from settings where setting in ('pos','mab') and value = 'person'")->hashes || [];
	foreach my $r ( @{$person_rows} ) {
		my $app = $r->{'app'} // '';
		next unless length $app && $app !~ /^\d+$/;
		$person_app{$app} = 1;
	}
	my $self = eval { &subs::self_identity() } || {};
	delete $person_app{ $self->{'app'} // '' } if length($self->{'app'} // '');
	delete $person_app{'me'};
	my $lines = &subs::contact_lines('phone');
	foreach my $app ( sort keys %person_app ) {
		next if &subs::app_private_now($app);
		my @lines = @{ $lines->{$app} || [] };
		next unless scalar @lines;
		my $name = &subs::format_name($app);
		foreach my $line ( @lines ) {
			my $number = $line->{'value'} // '';
			my $d = $norm_phone->($number);
			next unless length $d;
			my $bare = &subs::db_query('select 1 from settings where app = ? and setting = ? limit 1', $d, 'phone')->hashes->[0]
				|| &subs::db_query('select 1 from appointments where app = ? limit 1', $d)->hashes->[0];
			if ($bare) {
				my $res = &phone_number_assign($number, $app, { skip_contact => 1 });
				if (ref $res eq 'HASH' && $res->{'ok'}) {
					$n++ if ($res->{'mail'} || $res->{'appointments'} || $res->{'removed'});
				}
				else { $failed = 1; }
			}
			next if $android_numbers{$d};
			my $saved = eval { &subs::device_call('contact.save', { name => $name, number => $number }, 5) };
			if (ref $saved eq 'HASH' && $saved->{'ok'}) {
				$android_numbers{$d} = 1;
				my $action = $saved->{'action'} || '';
				push @android_sig, &subs::unformat_name($name) . "\x1f" . $d if $action eq 'created' || $action eq 'updated';
				$n++ if $action ne 'exists';
			}
			else { $failed = 1; }
		}
	}
	unless ($failed) {
		my $after = $digest_of->($settings_sig->(), \@android_sig);
		if ($after ne $checkpoint) {
			&subs::db_query('delete from cache where app = ? and context = ? and device = ?', 'phone', 'contact_sync_checkpoint', $checkpoint_dev);
			&subs::db_insert('cache', {
				uuid => &subs::random_string_creator(20), app => 'phone', context => 'contact_sync_checkpoint',
				device => $checkpoint_dev, timestamp => &subs::rightNow(), server_time => &subs::rightNow(), data => $after,
			});
		}
	}
	return $n;
}

# Add a number to a person's lines: the plain phone row when it is empty,
# otherwise the typed list (a mobile line) unless the same number is there
# already. Returns 1 when the person gained a line.
sub contact_phone_add {
	my ($app, $number) = @_;
	$app = &subs::unformat_name($app);
	$number = defined $number ? "$number" : '';
	$number =~ s/\D+//g;
	return 0 unless length $app && length $number;
	my $phones = &subs::settings_grabber({ app => $app, settings => [ 'phone', 'phones', 'uuid' ], benign => 1 });
	return 0 unless $phones->{'uuid'};
	return 0 if &subs::contact_matches('phone', $phones->{'phone'}, $number);
	my $list = eval { return decode_json $phones->{'phones'} } || [];
	$list = [ $list ] if ref $list eq 'HASH';
	$list = [] unless ref $list eq 'ARRAY';
	return 0 if grep { ref $_ eq 'HASH' && &subs::contact_matches('phone', $_->{'value'}, $number) } @{$list};
	if (!$phones->{'phone'}) {
		&subs::setting_setter({ app => $app, setting => 'phone', value => $number });
		return 1;
	}
	push @{$list}, {
		uuid => &subs::random_string_creator(20),
		type => 'mobile',
		label => '',
		value => $number
	};
	&subs::setting_setter({ app => $app, setting => 'phones', value => encode_json $list });
	return 1;
}

# The contacts of one kind a person keeps: the plain setting (phone/email) and
# the typed list beside it (phones/emails, rows of {type,label,value}). Comparison
# tidies the way the rest of the code does - a phone to its digits (a leading 1
# dropped) so a country code or spacing never hides a match, an email lowered.
sub contact_normalizer {
	my ($kind, $value) = @_;
	return '' unless defined $value && length $value;
	if ($kind eq 'phone') {
		my $n = $value;
		$n =~ s/\D+//g;
		$n =~ s/^1//;
		return $n;
	}
	my $e = lc $value;
	$e =~ s/^\s+//;
	$e =~ s/\s+$//;
	return $e;
}

sub contact_matches {
	my ($kind, $a, $b) = @_;
	my $x = &subs::contact_normalizer($kind, $a);
	my $y = &subs::contact_normalizer($kind, $b);
	return 0 unless length $x && length $y;
	if ($kind eq 'phone') {
		$x = substr $x, -10 if length $x >= 10;
		$y = substr $y, -10 if length $y >= 10;
	}
	return $x eq $y ? 1 : 0;
}

# Every app whose records hold this phone or email: the plain setting first
# (phone/email), then the typed list (phones/emails). A match is the address, so
# the two are scanned the same way - a number kept as somebody's work line names
# them as surely as the one on the app.
sub contact_apps {
	my ($kind, $value) = @_;
	return () unless defined $value && length $value;
	my (%seen, @apps);
	my $plain = &subs::db_query('select app, value from settings where setting=? and value != ?', $kind, '')->hashes;
	foreach my $r ( @{$plain} ) {
		next unless &subs::contact_matches($kind, $r->{'value'}, $value);
		push @apps, $r->{'app'} unless $seen{ $r->{'app'} }++;
	}
	my $rows = &subs::db_query('select app, value from settings where setting=? and value != ?', $kind . 's', '')->hashes;
	foreach my $r ( @{$rows} ) {
		my $list = eval { return decode_json $r->{'value'} } || [];
		$list = [ $list ] if ref $list eq 'HASH';
		next unless ref $list eq 'ARRAY';
		foreach my $c ( @{$list} ) {
			next unless ref $c eq 'HASH';
			next unless &subs::contact_matches($kind, $c->{'value'}, $value);
			push @apps, $r->{'app'} unless $seen{ $r->{'app'} }++;
		}
	}
	return @apps;
}

# Every line the house holds of one kind, one app's under it: the plain setting
# (phone/email) first and marked primary, then the typed list (phones/emails) with
# its type and label. A person with a home and a work line is one entry with all
# of them, not one per number - which is what the Phone app's directory and
# Chat's friends both want. Pass $only_app to read just one person's lines.
sub contact_lines {
	my ($kind, $only_app) = @_;
	my $mine = (defined $only_app && length $only_app) ? $only_app : undef;
	my %lines;
	my $plain = &subs::db_query('select app, value, server_time from settings where setting=? and value != ? order by server_time desc', $kind, '')->hashes;
	foreach my $r ( @{$plain} ) {
		my $app = $r->{'app'};
		next if $mine && $app ne $mine;
		next if exists $lines{$app};
		my $v = $r->{'value'};
		next unless defined $v && length $v;
		$lines{$app} = [ { value => $v, type => '', label => '', primary => 1 } ];
	}
	my $lists = &subs::db_query('select app, value from settings where setting=? and value != ?', $kind . 's', '')->hashes;
	foreach my $r ( @{$lists} ) {
		my $app = $r->{'app'};
		next if $mine && $app ne $mine;
		my $list = eval { return decode_json $r->{'value'} } || [];
		$list = [ $list ] if ref $list eq 'HASH';
		next unless ref $list eq 'ARRAY';
		$lines{$app} ||= [];
		my %seen = map { &subs::contact_normalizer($kind, $_->{'value'}) => 1 } @{ $lines{$app} };
		foreach my $c ( @{$list} ) {
			next unless ref $c eq 'HASH';
			my $v = $c->{'value'};
			next unless defined $v && length $v;
			my $key = &subs::contact_normalizer($kind, $v);
			next if $key && $seen{$key}++;
			push @{ $lines{$app} }, { value => $v, type => ($c->{'type'} || ''), label => ($c->{'label'} || ''), primary => 0 };
		}
	}
	return \%lines;
}

# The line a person named in words keeps, for voice: resolve the person to
# their app, then read the house's contact settings for that app. A number or
# an address the person already said is left alone by the caller.
sub contact_for_name($name, $kind) {
	$kind = 'phone' unless defined $kind && ($kind eq 'phone' || $kind eq 'email');
	$name = defined $name ? $name : '';
	$name =~ s/^\s+|\s+$//g;
	return '' unless length $name;
	# A contact lookup only reads a name back, so one clear near spelling may
	# resolve (a misheard name on a voice turn); the resolver keeps its stricter
	# rule for actions, which never act on a fuzzy guess.
	my $r = eval { &guide_resolve_target($name, kind => 'person', allow_near => 1) } || {};
	return '' unless ref $r eq 'HASH' && $r->{'ok'} && ref $r->{'target'} eq 'HASH';
	my $app = $r->{'target'}->{'app'} // '';
	return '' unless length $app;
	my $lines = eval { &contact_lines($kind, $app) } || {};
	my $list = $lines->{$app} || [];
	my ($line) = grep { ($_->{'primary'} // 0) } @{$list};
	$line ||= $list->[0];
	return $line ? ($line->{'value'} // '') : '';
}

# How one line reads in a list: the number or address, and - for a line beyond
# the first - its type in front of it (a custom entry wears its own label). A
# blocked line says so.
sub contact_line_label {
	my $l = shift;
	my $text = $l->{'value'};
	my $type = $l->{'type'} || '';
	my $label = $l->{'label'} || '';
	my $name = ($type eq 'custom' && length $label) ? $label : $type;
	$text = $name . ' ' . $text if length $name && !$l->{'primary'};
	$text .= ' (blocked)' if $l->{'blocked'};
	return $text;
}

# The app a number belongs to: the person who saved it, or - when the house
# does not know the number - the number itself, filed as an app of its own so
# a stranger's calls and texts still land somewhere, and naming that app later
# turns the stranger into a person. The phone row is made at the same time, so
# the next call or text from the same number resolves the same way. Matching is
# on the last ten digits of both sides, the way the call-log check learned to,
# and covers the typed list as well as the plain phone row.
sub phone_number_app {
	my $number = shift;
	$number =~ s/\D+//g;
	$number =~ s/^1//;
	return '' unless $number;
	my @known = &subs::contact_apps('phone', $number);
	return $known[0] if scalar @known;
	# unknown: the number becomes the app, and the row makes it known
	&subs::setting_setter({ app => $number, setting => 'phone', value => $number });
	return $number;
}

# Give a phone number - and everything filed under its bare-number app - to a
# person the house keeps. Adding the number to their lines alone leaves the old
# sms history under the digits app; this moves the messages, the sms
# appointments and the phone row across, so the chat shows the person and their
# thread instead of the number. Refuses a private person, a missing person, and a
# number another named person already holds.
sub phone_number_assign {
	my ($number, $person_app, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $digits = defined $number ? "$number" : '';
	$digits =~ s/\D+//g;
	$digits =~ s/^1//;
	$person_app = &subs::unformat_name($person_app);
	return { ok => 0, error => 'no number' } unless length $digits;
	return { ok => 0, error => 'no person' } unless length $person_app;
	return { ok => 0, error => 'not a person' } if $person_app =~ /^\d+$/;
	my $pset = &subs::settings_grabber({ app => $person_app, settings => [ 'uuid', 'phone', 'phones' ], benign => 1 });
	return { ok => 0, error => 'no such person' } unless $pset->{'uuid'};
	return { ok => 0, error => 'private' } if &subs::app_private_now($person_app);
	my @owners = grep { defined $_ && length $_ && $_ !~ /^\d+$/ } &subs::contact_apps('phone', $digits);
	my ($other) = grep { lc($_) ne lc($person_app) } @owners;
	return { ok => 0, error => 'already assigned', app => $other, name => &subs::format_name($other) } if $other;
	my $added = &contact_phone_add($person_app, $digits);
	my $now = $opts->{'now'} || &subs::rightNow();
	my $name = &subs::format_name($person_app);
	# the person's ticket, when one is open in their name
	my $ticket_uuid = '';
	my $tickets = &subs::db_query('select uuid, name, app from tickets order by server_time desc')->hashes || [];
	foreach my $t ( @{$tickets} ) {
		next unless ref $t eq 'HASH';
		my $app_key = lc($t->{'app'} || &subs::unformat_name($t->{'name'} || ''));
		next unless length $app_key;
		if ($app_key eq lc $person_app) { $ticket_uuid = $t->{'uuid'} || ''; last; }
	}
	my ($mail_labeled, $mail_contacted, $moved_appts, $removed) = (0, 0, 0, 0);
	my @phone_keys = ($digits, '1' . $digits);
	my $phone_where = 'phone = ? or phone = ?';
	# incoming rows are labelled with the sender; sent rows keep the house's name
	my $digits_name = &subs::format_name($digits);
	$mail_labeled = eval { &subs::db_query(
		"update mailbox set manager_file = ?, server_time = ? where ($phone_where) and coalesce(status,'') not in ('sent','draft') and (manager_file is null or manager_file = '' or manager_file = ? or manager_file = ?)",
		$name, $now, @phone_keys, $digits, $digits_name)->rows; } || 0;
	if (length $ticket_uuid) {
		$mail_contacted = eval { &subs::db_query(
			"update mailbox set contact = ?, server_time = ? where ($phone_where) and (contact is null or contact = '')",
			$ticket_uuid, $now, @phone_keys)->rows; } || 0;
	}
	# the sms appointments filed under the stranger's own number app
	$moved_appts = eval { &subs::db_query('update appointments set app = ?, server_time = ? where app = ?', $person_app, $now, $digits)->rows; } || 0;
	foreach my $col (qw/account project manufacturer/) {
		eval { &subs::db_query("update appointments set $col = ?, server_time = ? where $col = ?", $person_app, $now, $digits); };
	}
	# the bare-number app is gone once its number names a person; each row is
	# retired through setting_deleter so the deletion rides the sync tombstones
	if ($digits ne $person_app) {
		my $ghost = eval { &subs::db_query('select app, setting, device, subsetting from settings where app = ?', $digits)->hashes } || [];
		foreach my $row ( @{$ghost} ) {
			next unless ref $row eq 'HASH' && defined $row->{'setting'} && length $row->{'setting'};
			my %key = ( app => $digits, setting => $row->{'setting'}, device => $row->{'device'} // '' );
			$key{'subsetting'} = $row->{'subsetting'} if defined $row->{'subsetting'} && length $row->{'subsetting'};
			next unless eval { &subs::setting_deleter(\%key); 1 };
			$removed++;
		}
		eval { &subs::db_query('delete from cache where app = ?', $digits); };
	}
	# The phone that holds the manager can write the person into its own
	# address book; a page in the app does the same through window.JawnContacts
	# when the manager runs on another machine.
	my $contact = '';
	if (($device // '') eq 'mobile' && !$opts->{'skip_contact'}) {
		my $saved = eval { &subs::device_call('contact.save', { name => $name, number => $digits }, 5) };
		if (ref $saved eq 'HASH') {
			$contact = $saved->{'ok'} ? ($saved->{'action'} || 'saved') : ($saved->{'error'} || 'failed');
		}
		else {
			$contact = 'unavailable';
		}
	}
	if ($added || $mail_labeled || $mail_contacted || $moved_appts || $removed || length $contact) {
		eval { &Websocket::send('server', { console => &Websocket::console_command('chatReload') }) };
	}
	return { ok => 1, app => $person_app, name => $name, phone => $digits,
		ticket_uuid => $ticket_uuid, added => $added ? 1 : 0, contact => $contact,
		mail => ($mail_labeled + $mail_contacted), appointments => $moved_appts, removed => $removed };
}

sub telephone_call_log_check {

	return 0 unless $device eq 'mobile';

	my $n = 0;
	my $bridge_calls = &subs::device_call('telephony.call_log', { limit => 30 });
	my $calls = ($bridge_calls && ref $bridge_calls->{'calls'} eq 'ARRAY')
		? $bridge_calls->{'calls'}
		: [];

	foreach my $call ( grep { $_->{'phone_number'} =~ /\d/ } @{$calls} ) {
		my $name = &subs::unformat_name($call->{'name'});
		my $number = $call->{'phone_number'};
		$number =~ s/\D+//gi;
		my $timestamp = &subs::epoch_or_span($call->{'date'},&subs::rightNow());

		my @duration = split /:/, $call->{'duration'};


		my $duration = '';
		if (scalar @duration == 3) {
			$duration .= $duration[0] . 'h ';
			$duration .= $duration[1] . 'm ';
			$duration .= $duration[2] . 's';
		}
		else {
			$duration .= $duration[0] . 'm ';
			$duration .= $duration[1] . 's';
		}
		$duration = &subs::time_abbrev_translator($duration);


		# the log carries the number in whatever shape the carrier sent it (+1…,
		# bare digits, sometimes with the country code) while the house keeps its
		# contacts as they were typed (555-555-0105, 5555550106, the odd +1…).
		# Match on the last ten digits of both: a raw substring test meant a
		# contact stored without the country code (or with dashes) never met its
		# own call - which is why a working termux-call-log still filed nothing.
		# (the matching itself lives in phone_number_app)
		# an unknown caller is still a call: file it on the number's own app
		# (the number becomes the app), rather than dropping it on the floor
		my $app = &subs::phone_number_app($number) || 'phone';

		# the live phone app may already have written this call as it happened
		# (window.JawnPhoneEvent): skip it so a live call and its call-log trail
		# are one appointment, not two
		my $live = &subs::db_query('select uuid from appointments where subtype=? and timestamp between ? and ? limit 1', 'phone', $timestamp - 180000, $timestamp + 180000)->hashes;
		next if scalar @{$live} > 0;

		my $appts = &subs::db_query('select * from appointments where app=? and timestamp = ?', $app, $timestamp)->hashes;
		unless (scalar @{$appts} > 0) {
			my $data = {
				app => $app,
				type => 'start',
				duration => '-' . $duration,
				timestamp => $timestamp,
				stop_timestamp => ($timestamp + $duration),
				seen => 'yes',
				subtype => 'phone'
			};

			my $c = &subs::controller_builder();
			&Manager::appointment_writer($c,$data);
			$n++;
		}
	}
	return $n;
}

# The numbers the house itself answers on. A settings row per line - app is the
# line's own name ('sim1', 'sim2', 'fongo', 'textnow') and the value is the
# number - so a group message that lists one of them as a recipient can tell
# the house from the other people on it. A phone's SIMs are found by asking the
# radio (telephone_own_number_check keeps those rows current); a VoIP line is
# typed in the Phone app, because another app's number is its own private data
# and nothing on the phone may read it.
# The machine a line belongs to, as the house names it. Android answers
# hostname(1) with 'localhost', which every phone and tablet shares, so the name
# is the one the session check derives: the first label of the configured domain
# (phone.jawnos.ca -> Phone), and the kernel name only when that says nothing.
sub own_phone_host {
	my $own = &subs::machine_hostname();
	my $named = &subs::device_hostname_better($own, '', $subs::config->{'domain'});
	return length $named ? $named : $own;
}

sub own_phone_lines {
	my ($only_host) = @_;
	my (@lines, %seen);
	foreach my $r ( @{ &subs::db_query('select app, value, device from settings where setting = ? and value != ?', 'own_phone', '')->hashes } ) {
		next if defined $only_host && length $only_host && ($r->{'device'} || '') ne $only_host;
		my $number = $r->{'value'} || '';
		$number =~ s/\D+//g;
		$number =~ s/^1//;
		next unless length $number;
		next if $seen{$number}++;
		push @lines, { number => $number, label => ($r->{'app'} || 'line'), device => ($r->{'device'} || '') };
	}
	return \@lines;
}

# Is this number one of the house's own? A number arrives from a carrier in
# whatever shape it likes, so both sides are compared as bare digits with the
# leading 1 dropped - the same rule the phone threads are keyed by.
sub own_phone_number {
	my ($digits) = @_;
	my $number = defined $digits ? $digits : '';
	$number =~ s/\D+//g;
	$number =~ s/^1//;
	return 0 unless length $number;
	foreach my $line ( @{ &subs::own_phone_lines(&own_phone_host()) } ) {
		return 1 if $line->{'number'} eq $number;
	}
	return 0;
}

# The radio's own numbers, kept current: one row per inserted SIM, named for
# its slot, so a second SIM that is later inserted simply appears. A carrier
# that does not provision the number on the SIM answers empty and nothing is
# written - a guessed number is worse than an absent one. A line the person
# typed is never touched, and a sim row whose slot has gone is removed, but
# only when the radio did answer, so a missing permission cannot wipe the rows.
sub telephone_own_number_check {
	my $changed = 0;
	return $changed unless $device eq 'mobile';
	my $info = &subs::device_call('telephony.numbers');
	return $changed unless $info && ref $info->{'lines'} eq 'ARRAY';
	my $host = &own_phone_host();
	my %found;
	# A lone line is just 'sim': an eSIM lives in slot 1, and a phone with one
	# SIM should not read as its own second line. Two lines are named for their
	# slots, so the key stays put when the order the radio lists them changes.
	my $alone = (scalar @{$info->{'lines'}} == 1);
	foreach my $line ( @{$info->{'lines'}} ) {
		next unless ref $line eq 'HASH';
		my $number = $line->{'number'} || '';
		$number =~ s/\D+//g;
		$number =~ s/^1//;
		next unless length $number;
		my $slot = (defined $line->{'slot'} && $line->{'slot'} =~ /^\d+$/) ? $line->{'slot'} : 0;
		my $label = $alone ? 'sim' : 'sim' . ($slot + 1);
		$found{$label} = 1;
		my $old = &subs::db_select('settings', undef, { app => $label, setting => 'own_phone', device => $host })->hashes->[0];
		next if $old && ($old->{'value'} || '') eq $number;
		&subs::setting_setter({ app => $label, setting => 'own_phone', value => $number, device => $host });
		$changed++;
	}
	if (scalar @{$info->{'lines'}} > 0) {
		foreach my $row ( @{ &subs::db_query('select app from settings where setting = ? and device = ?', 'own_phone', $host)->hashes } ) {
			my $label = $row->{'app'} || '';
			next unless $label =~ /^sim\d*$/;
			next if $found{$label};
			&subs::setting_setter({ app => $label, setting => 'own_phone', value => '', device => $host });
			$changed++;
		}
	}
	return $changed;
}

sub appt_toggle_checker {
	my $app = shift;
	return unless $app;
	my $server_time = &subs::rightNow();
	my $toggle = 'off';
	# An open row is a running session, however long it has run. The configured
	# duration is only a guess - a real session can be much longer - so elapsed
	# time must never turn an appointment off by itself. Doing that made a place
	# whose session outlived its estimate look stopped: navigation then started a
	# fresh session on every tick while the old one was still open.
	my $open = &subs::db_query('select timestamp, server_time from appointments where app=? and (type=? or type=?) and stop_seen is null and timestamp <= ? order by timestamp desc limit 1', $app, 'start', 'record', $server_time)->hashes->[0];
	$toggle = 'on' if $open;
	# rewriting an unchanged toggle cost two writes and a websocket message on
	# every header render
	my $current = &subs::setting_grabber({ app => $app, setting => 'toggle' });
	if (!(defined $current && $current eq $toggle)) {
		my %tog_write = (app => $app, setting => 'toggle', value => $toggle);
		# The open row's own write moment is when this derived state belongs to:
		# a resumed session carries its new server_time, so a late check after a
		# resume can enable the toggle instead of naming the original start (which
		# is older than the stop that closed it and refused by the newest-event
		# guard), while a late check cannot repaint a newer switch event.
		$tog_write{'timestamp'} = $open->{'server_time'} || $open->{'timestamp'} if $open;
		&subs::setting_setter(\%tog_write);
	}
	return $toggle;
}

# ---- warehouse / inventory helpers -----------------------------------------

# Where are we right now? navigation_automation starts a place when GPS says we
# are in it, which shows up as its 'toggle' being on. A device without GPS
# (laptop/desktop) can't do that, so we fall back to whichever running place is
# flagged with inventory ability.
sub current_place {
	my $q = &db_query('select app from settings where setting=? and value=?', 'toggle', 'on');
	my $toggled = $q ? $q->hashes : [];
	my ($inventory, $fallback);
	foreach my $t ( @{$toggled} ) {
		my $app = $t->{'app'};
		my $pin = &db_query('select app from settings where app=? and (setting=? or setting=?) and value=? limit 1', $app, 'pos', 'mab', 'place');
		next unless ($pin && $pin->hashes->[0]);
		$fallback = $app unless $fallback;
		my $inv = &setting_grabber({ app => $app, setting => 'inventory_ability' });
		$inventory = $app if $inv && $inv eq 'on';
	}
	return $inventory || $fallback || '';
}

# Split a typed quantity from its unit: "355mL" -> (355, mL), "12" ->
# (12, default). A known measure is returned in its canonical spelling (mL, not
# ml); with keep_unknown an unrecognised letter unit is returned as written so a
# caller can refuse it rather than silently count it as a bare number.
sub quantity_unit_split {
	my ($raw, $default_unit, $keep_unknown) = @_;
	$raw = '' unless defined $raw;
	my $unit = '';
	my $letters = $raw;
	$letters =~ s/[^a-zA-Z]//g;
	if (length $letters) {
		my ($match) = grep { lc($_) eq lc($letters) } keys %{$gb::measures};
		$unit = $match || ($keep_unknown ? $letters : '');
		$raw =~ s/[a-zA-Z]//g;
	}
	my $quantity = &numeric_formatter($raw) + 0;
	$unit = $default_unit unless length $unit;
	return ($quantity, $unit);
}

# The sign a transaction quantity carries: goods gained on a purchase are
# positive and goods sold are negative, the reverse of the money; a refund
# follows the direction the ledger signed it (`in` returns goods to the shop,
# `out` brings them back). A value with no digit is returned unchanged.
sub transaction_quantity_signed {
	my ($movement, $raw, $direction) = @_;
	return $raw unless defined $raw && "$raw" =~ /[0-9]/;
	my $s = "$raw";
	$s =~ s/^\s*[-+]?\s*//;
	my $negative = 0;
	if (($movement // '') eq 'income') { $negative = 1; }
	elsif (($movement // '') eq 'refund') {
		return $raw if ($direction // '') eq '';
		$negative = (($direction // '') eq 'in') ? 1 : 0;
	}
	elsif (($movement // '') ne 'expense') { return $raw; }
	my $number = &numeric_formatter($s) + 0;
	return $s if $number == 0;
	return ($negative ? '-' : '') . $s;
}

# The warehouse items an app draws from. An umbrella app names its shelves in
# `stock_items` (JSON array or comma list); `stock_item` is the older single
# name; with neither, the items its transactions bought (or its own name) are
# the shelves. Names are unformatted warehouse keys.
sub warehouse_stock_items_for {
	my ($app) = @_;
	$app = &unformat_name($app) if defined $app;
	return [] unless defined $app && length $app;
	my (@items, %seen);
	my $add = sub {
		foreach my $name ( @_ ) {
			next unless defined $name && length "$name";
			my $u = &unformat_name($name);
			push @items, $u unless $seen{$u}++;
		}
	};
	my $raw = &setting_grabber({ app => $app, setting => 'stock_items' });
	if (defined $raw && $raw =~ /\S/) {
		my $list = eval { decode_json($raw) };
		if (ref $list eq 'ARRAY') { $add->(@{$list}); }
		else { $add->(split /[\s,]+/, $raw); }
	}
	if (!@items) {
		my $one = &setting_grabber({ app => $app, setting => 'stock_item' });
		$add->($one) if defined $one && $one =~ /\S/;
	}
	if (!@items) {
		my $rows = &db_query(
			"select distinct w.item as item from warehouse w"
			. " join appointments a on a.uuid = w.app_uuid"
			. " where a.app = ? and a.type = 'transaction' and w.kind = 'stock'"
			. " and w.item is not null and w.item != '' order by w.item",
			$app
		);
		$add->(map { $_->{'item'} } @{ ($rows ? $rows->hashes : []) });
	}
	if (!@items) {
		my $rows = &db_query(
			"select distinct item from appointments where app = ? and type = 'transaction' and item is not null and item != '' order by item",
			$app
		);
		$add->(map { $_->{'item'} } @{ ($rows ? $rows->hashes : []) });
	}
	$add->($app) unless @items;
	return \@items;
}

# How much of the app's unit is used per hour. A stored `usage_rate` wins; with
# none the rate is read from the last year's supply against the time the app
# ran, so a fresh house still gets a sensible default.
sub usage_rate_for {
	my ($app, $now, $force_auto) = @_;
	$now = &rightNow() unless defined $now && $now > 0;
	$app = &unformat_name($app) if defined $app;
	return { value => 0, unit => 'each', source => 'none' } unless defined $app && length $app;
	my $settings = &settings_grabber({ app => $app }) || {};
	my $unit = $settings->{'unit'} || 'each';
	my $raw = $settings->{'usage_rate'};
	if (!$force_auto && defined $raw && $raw =~ /^\s*([0-9]+(?:\.[0-9]+)?)\s*([A-Za-z]+)?/) {
		my ($value, $named) = ($1 + 0, $2);
		my $u = $unit;
		if (defined $named && length $named) {
			my ($match) = grep { lc($_) eq lc($named) } keys %{$gb::measures};
			$u = $match if $match;
		}
		return { value => $value, unit => $u, source => 'setting' } if $value > 0;
	}
	my $items = &warehouse_stock_items_for($app);
	my $since = $now - 365 * 86400000;
	my $qty = 0;
	if (scalar @{$items}) {
		my $in = join ',', map { '?' } @{$items};
		my $q = &db_query(
			"select coalesce(sum(cast(quantity as real)),0) as q from warehouse"
			. " where kind='stock' and item in ($in) and unit=? and cast(quantity as real)>0"
			. " and coalesce(type,'') != 'inventory'"
			. " and cast(timestamp as integer) >= ?",
			@{$items}, $unit, $since
		);
		my $row = $q ? $q->hashes->[0] : undef;
		$qty = ($row->{'q'} || 0) + 0;
	}
	if ($qty <= 0) {
		# Fall back to the transaction lines when stock-in was never mirrored:
		# the same quantities the purchases carry, read from their data JSON.
		my $rows = &db_query(
			"select quantity, data from appointments where app=? and type='transaction'"
			. " and movement='expense' and cast(timestamp as integer) >= ?",
			$app, $since
		);
		foreach my $r ( @{ ($rows ? $rows->hashes : []) } ) {
			my $doc = eval { decode_json($r->{'data'} || '') } || {};
			my $bucket = ref $doc->{'expense'} eq 'HASH' ? $doc->{'expense'} : {};
			my @lines = grep { ref $_ eq 'HASH' } map { $bucket->{$_} }
				grep { $_ ne 'totals' && $_ ne 'crypto' } keys %{$bucket};
			@lines = ({ quantity => $r->{'quantity'} }) unless @lines;
			foreach my $line ( @lines ) {
				$qty += abs(&numeric_formatter($line->{'quantity'} // '') + 0);
			}
		}
	}
	my $hours = 0;
	my $dur = &db_query(
		"select timestamp, stop_timestamp, duration from appointments"
		. " where app=? and type in ('stop','record') and cast(timestamp as integer) >= ?",
		$app, $since
	);
	foreach my $r ( @{ ($dur ? $dur->hashes : []) } ) {
		my $start = ($r->{'timestamp'} || 0) + 0;
		my $stop = ($r->{'stop_timestamp'} || 0) + 0;
		my $ms = ($stop > $start) ? ($stop - $start) : abs($r->{'duration'} || 0);
		$hours += $ms / 3600000;
	}
	my $value = ($hours > 0 && $qty > 0) ? $qty / $hours : 0;
	return { value => $value, unit => $unit, source => 'auto', quantity => $qty, hours => $hours };
}

# Take quantity out of an app's shelves. A single shelf keeps the older rule:
# resolve its place and take from there. An umbrella app with several stock
# items drains the oldest lots across those items and places, then records any
# remainder as Usage on the first shelf. Writes stock rows (negative) and usage
# rows (positive history), so the levels and the journal stay one ledger.
sub warehouse_app_consume {
	my ($d) = @_;
	my $app = &unformat_name($d->{'app'});
	my $quantity = &numeric_formatter($d->{'quantity'}) + 0;
	my $unit = $d->{'unit'} || 'each';
	return 0 unless defined $app && length $app && $quantity > 0;
	my $timestamp = $d->{'timestamp'} || &rightNow();
	my $uuid = $d->{'app_uuid'};
	my $items = &warehouse_stock_items_for($app);
	$items = [ $app ] unless scalar @{$items};
	my $place_for = sub { my ($item) = @_; return &warehouse_place_for($app, $item); };
	if (scalar @{$items} == 1) {
		my $item = $items->[0];
		my $place = $place_for->($item);
		return 0 unless $place;
		my $on_hand = &warehouse_on_hand_at($item, $unit, $place);
		my $take = $on_hand > 0 ? ($on_hand < $quantity ? $on_hand : $quantity) : 0;
		if ($take > 0) {
			&warehouse_movement({
				item => $item, quantity => $take * -1, unit => $unit,
				place => $place, timestamp => $timestamp, app_uuid => $uuid,
				type => 'stock', reason => ($d->{'reason'} || 'consumed'),
				source => ($d->{'source'} || $app), source_uuid => ($d->{'source_uuid'} || $uuid),
			});
		}
		my $rest = $quantity - $take;
		if ($rest > 0) {
			&warehouse_usage({
				item => $item, quantity => $rest, unit => $unit, place => $place,
				timestamp => $timestamp, app_uuid => $uuid,
				reason => ($d->{'usage_reason'} || 'consumed_unstocked'),
				source => ($d->{'source'} || $app), source_uuid => ($d->{'source_uuid'} || $uuid),
			});
		}
		return $quantity;
	}
	# Umbrella: FIFO across the shelves that actually hold this unit.
	my $in = join ',', map { '?' } @{$items};
	my $lots = &db_query(
		"select item, place, min(cast(timestamp as integer)) as first_ts"
		. " from warehouse where kind='stock' and cast(quantity as real) > 0"
		. " and coalesce(type,'') != 'inventory'"
		. " and item in ($in) and unit = ? and place is not null and place != ''"
		. " group by item, place order by first_ts asc, item asc, place asc",
		@{$items}, $unit
	);
	my $remaining = $quantity;
	my ($first_place, $first_item) = ('', $items->[0]);
	foreach my $lot ( @{ ($lots ? $lots->hashes : []) } ) {
		last if $remaining <= 0.000001;
		my ($item, $place) = ($lot->{'item'}, $lot->{'place'});
		my $on_hand = &warehouse_on_hand_at($item, $unit, $place);
		next if $on_hand <= 0;
		$first_place ||= $place;
		my $take = $on_hand < $remaining ? $on_hand : $remaining;
		$remaining -= $take;
		&warehouse_movement({
			item => $item, quantity => $take * -1, unit => $unit,
			place => $place, timestamp => $timestamp, app_uuid => $uuid,
			type => 'stock', reason => ($d->{'reason'} || 'consumed'),
			source => ($d->{'source'} || $app), source_uuid => ($d->{'source_uuid'} || $uuid),
		});
	}
	if ($remaining > 0.000001) {
		my $place = $first_place || $place_for->($first_item) || '';
		if (length $place) {
			&warehouse_usage({
				item => $first_item, quantity => $remaining, unit => $unit, place => $place,
				timestamp => $timestamp, app_uuid => $uuid,
				reason => ($d->{'usage_reason'} || 'consumed_unstocked'),
				source => ($d->{'source'} || $app), source_uuid => ($d->{'source_uuid'} || $uuid),
			});
		}
	}
	return $quantity;
}

# What an item has on hand at one place and unit: the same signed stock rows the
# Levels view sums, but scoped so a consumption can take only what is on that
# shelf. Usage rows are history, not stock, and are left out.
sub warehouse_on_hand_at {
	my ($item, $unit, $place) = @_;
	return 0 unless defined $item && length $item;
	$unit = 'each' unless defined $unit && length $unit;
	my $q = &db_query("select coalesce(sum(cast(quantity as real)),0) as q from warehouse where item=? and unit=? and place=? and coalesce(nullif(kind,''),'stock')='stock' and (kind='stock' or coalesce(account,'')='')", $item, $unit, $place);
	# hashes drains the result set, so read it once: asking twice made the second
	# read empty and every consumption look like it had no stock to take
	my $rows = $q ? $q->hashes : undef;
	return ($rows && $rows->[0]) ? $rows->[0]->{'q'} + 0 : 0;
}

# What an item has on hand right now: its signed stock rows summed per unit, the
# same figure the warehouse Levels view shows. A money row (it names an account)
# and a balance anchor (kind inventory) are not stock and are left out, the way
# warehouse_grabber reads them.
sub warehouse_stock_for {
	my ($item) = @_;
	return {} unless $item && $item ne '';
	my $rows = &db_query('select quantity, unit, kind, type, account from warehouse where item = ?', $item);
	my %stock;
	foreach my $r ( @{ $rows ? $rows->hashes : [] } ) {
		my $kind = $r->{'kind'};
		$kind = ($r->{'type'} eq 'inventory' ? 'inventory' : (($r->{'account'} && $r->{'account'} ne '') ? 'money' : 'stock')) if !defined $kind || $kind eq '';
		next unless $kind eq 'stock';
		my $unit = $r->{'unit'} || 'each';
		$stock{$unit} += &numeric_formatter($r->{'quantity'}) + 0;
	}
	return \%stock;
}

# What an item has on hand, in the unit its own app names (its `unit` setting),
# else its sole unit - what a fixed-level quantity budget reads. Zero when nothing
# of it is stocked.
sub warehouse_on_hand {
	my ($item, $settings) = @_;
	my $stock = &warehouse_stock_for($item);
	my $unit = $settings && $settings->{'unit'};
	return $stock->{$unit} + 0 if $unit && defined $stock->{$unit};
	my @units = grep { defined $stock->{$_} } keys %{$stock};
	return 0 unless scalar @units == 1;
	return $stock->{$units[0]} + 0;
}

# How to reach a stock target from what is on hand now, in whole packages where
# the item names them: a shortfall of four covered by a six-pack reads "buy one
# six-pack". The smallest pack that covers the shortfall is bought once; when no
# pack covers it the biggest is repeated; with no packaging at all the bare
# shortfall is the answer.
sub warehouse_restock_for {
	my ($item, $target) = @_;
	my $settings = &settings_grabber({ app => $item });
	my $on_hand = &warehouse_on_hand($item, $settings);
	my $short = ($target || 0) - $on_hand;
	my $plan = { item => $item, on_hand => $on_hand, target => ($target || 0), short => ($short > 0 ? $short : 0), buy => undef };
	return $plan unless $short > 0;
	my $packaging = eval { return decode_json &setting_grabber({ app => $item, setting => 'app_packaging' }) }
		|| eval { return decode_json &setting_grabber({ app => $item, setting => 'packaging' }) }
		|| {};
	my @packs = sort { $a->{'quantity'} <=> $b->{'quantity'} }
		map { { name => $packaging->{$_}->{'name'}, quantity => ($packaging->{$_}->{'quantity'} + 0) } }
		grep { ref $packaging->{$_} eq 'HASH' && ($packaging->{$_}->{'quantity'} || '') =~ /[0-9]/ }
		keys %{$packaging};
	my ($covers) = grep { $_->{'quantity'} >= $short } @packs;
	if ($covers) {
		$plan->{'buy'} = { %{$covers}, count => 1, units => $covers->{'quantity'} };
	}
	elsif (scalar @packs) {
		my $pack = $packs[-1];
		my $count = int(( $short + $pack->{'quantity'} - 1 ) / $pack->{'quantity'});
		$plan->{'buy'} = { %{$pack}, count => $count, units => $count * $pack->{'quantity'} };
	}
	else {
		$plan->{'buy'} = { name => 'each', quantity => 1, count => $short, units => $short };
	}
	return $plan;
}

# The shelf's state per unit: what it holds, what it took in and gave out, the
# draw of the last thirty days, and how many days that draw leaves. The
# appointment panel's Days left and the shopping list's due test read the same
# figures; the app's Low stock days and Urgent stock days (seven and two unless
# set) say where the reading turns amber and red. Only stock rows count - a
# usage row is history, not stock.
sub stock_days_for {
	my ($item, $now, $app) = @_;
	$now = &rightNow() unless defined $now;
	$app = $item unless defined $app && length $app;
	my $settings = &settings_grabber({ app => $app }) || {};
	my $low_days = $settings->{'low_stock_days'};
	$low_days = 7 unless defined $low_days && $low_days =~ /^\s*[0-9]+(?:\.[0-9]+)?\s*$/;
	$low_days += 0;
	my $urgent_days = $settings->{'urgent_stock_days'};
	$urgent_days = 2 unless defined $urgent_days && $urgent_days =~ /^\s*[0-9]+(?:\.[0-9]+)?\s*$/;
	$urgent_days += 0;
	$urgent_days = $low_days if $urgent_days > $low_days;
	my $rows = &db_query(
		"select unit,
		        sum(case when cast(quantity as real) > 0 then cast(quantity as real) else 0 end) as in_qty,
		        sum(case when cast(quantity as real) < 0 then -cast(quantity as real) else 0 end) as out_qty,
		        sum(cast(quantity as real)) as level
		   from warehouse
		  where item = ? and coalesce(nullif(kind,''),'stock') = 'stock'
		    and coalesce(type,'') != 'inventory'
		    and (kind = 'stock' or coalesce(account,'') = '')
		  group by unit order by unit",
		$item)->hashes || [];
	my $recent = &db_query(
		"select unit,
		        sum(case when cast(quantity as real) < 0 then -cast(quantity as real) else 0 end) as out_qty
		   from warehouse
		  where item = ? and coalesce(nullif(kind,''),'stock') = 'stock'
		    and coalesce(type,'') != 'inventory'
		    and (kind = 'stock' or coalesce(account,'') = '')
		    and cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ?
		  group by unit",
		$item, $now - 30 * 86400000, $now)->hashes || [];
	# An away month is not a cheap month: the draw is spread over the days the
	# house was lived in, so a shelf that sat untouched does not read as lasting
	# forever and a low-stock alert is not delayed by the trip.
	my $away_days = &subs::vacation_overlap($now - 30 * 86400000, $now) / 86400000;
	my $active_days = 30 - $away_days;
	$active_days = 0 if $active_days < 0;
	my %out_30 = map { ($_->{'unit'} || 'each') => ($_->{'out_qty'} || 0) + 0 } @{$recent};
	my @units = map {
		my $unit = $_->{'unit'} || 'each';
		my $level = ($_->{'level'} || 0) + 0;
		my $drawn = $out_30{$unit} || 0;
		my $daily = $active_days > 0 ? $drawn / $active_days : 0;
		my $days = $level <= 0 ? 0 : ($daily > 0 ? $level / $daily : undef);
		{
			unit => $unit,
			in => ($_->{'in_qty'} || 0) + 0,
			out => ($_->{'out_qty'} || 0) + 0,
			on_hand => $level,
			out_30 => $drawn,
			days_left => $days,
			stock_state => !defined $days ? '' : $days <= $urgent_days ? 'urgent' : $days <= $low_days ? 'low' : '',
		}
	} @{$rows};
	return { item => $item, low_days => $low_days, urgent_days => $urgent_days, away_days => $away_days, units => \@units };
}

# The shelf life (e.g. '3w') declared on an item's packaging, if any.
sub warehouse_item_expires {
	my $item = shift;
	my $packaging = eval { return decode_json &setting_grabber({ app => $item, setting => 'packaging' }) } || {};
	foreach my $p ( values %{$packaging} ) {
		next unless ref $p eq 'HASH';
		my $exp = $p->{'expires'};
		return $exp if $exp && $exp ne '';
	}
	return '';
}

# Where does an item live? Most specific first: a 'stock_place' setting on the
# item (or its app), then the older 'place' setting on either, a 'default_place'
# on the item's packaging, the app itself when it is a place (pos=place), and
# finally wherever we currently are. Returns '' when nothing resolves, and
# callers treat that as "do not touch stock".
sub warehouse_place_for {
	my ($app,$item) = @_;
	foreach my $subject ( $item, $app ) {
		next unless $subject;
		foreach my $key ( qw/stock_place place/ ) {
			my $q = &db_query('select value from settings where app=? and setting=? limit 1', $subject, $key);
			my $s = $q ? $q->hashes->[0] : undef;
			return $s->{'value'} if $s->{'value'} && $s->{'value'} ne '';
		}
	}
	if ($item) {
		my $packaging = eval { return decode_json &setting_grabber({ app => $item, setting => 'packaging' }) } || {};
		foreach my $p ( values %{$packaging} ) {
			next unless ref $p eq 'HASH';
			return $p->{'default_place'} if $p->{'default_place'} && $p->{'default_place'} ne '';
		}
	}
	if ($app) {
		my $q = &db_query('select value from settings where app=? and setting=? and value=? limit 1', $app, 'pos', 'place');
		return $app if ($q && $q->hashes->[0]);
	}
	return &current_place();
}

# The journal metadata stored in a warehouse row's data column: why the stock
# moved, what app it came from, and the uuid of the document that caused it.
sub warehouse_journal_entry {
	my $d = shift;
	return encode_json {
		reason => $d->{'reason'},
		source => $d->{'source'},
		source_uuid => $d->{'source_uuid'}
	};
}

# Record a stock movement. Positive quantity puts stock in, negative takes it
# out. Only called once a place is known, so stock never lands unplaced.
sub warehouse_movement {
	my $d = shift;
	my $item = $d->{'item'};
	my $quantity = &numeric_formatter($d->{'quantity'}) + 0;
	return unless $item && $quantity != 0;
	my $wdata = {
		timestamp => $d->{'timestamp'} || &rightNow(),
		server_time => &rightNow(),
		item => $item,
		model => $d->{'model'},
		options => $d->{'options'},
		uuid => &random_string_creator(40),
		quantity => $quantity,
		unit => $d->{'unit'} || 'each',
		place => $d->{'place'},
		# the warehouse has three faces now; this writer only ever moves stock
		kind => $d->{'kind'} || 'stock',
		type => $d->{'type'} || 'stock',
		account => $d->{'account'},
		project => $d->{'project'},
		warranty => $d->{'warranty'},
		app_uuid => $d->{'app_uuid'},
		data => &warehouse_journal_entry($d)
	};
	&db_insert('warehouse', $wdata);
	return $wdata;
}

# Record consumption that had no stock to take from. It is a history row, not a
# stock row: the Levels view and every balance ignore it, while the moves view
# and the item's journal still show that the amount was used. This is the drink
# that came from outside the warehouse - counted, but not owed to it.
sub warehouse_usage {
	my $d = shift;
	my $item = $d->{'item'};
	my $quantity = &numeric_formatter($d->{'quantity'}) + 0;
	return unless $item && $quantity;
	my $wdata = {
		timestamp => $d->{'timestamp'} || &rightNow(),
		server_time => &rightNow(),
		item => $item,
		model => $d->{'model'},
		options => $d->{'options'},
		uuid => &random_string_creator(40),
		quantity => $quantity,
		unit => $d->{'unit'} || 'each',
		place => $d->{'place'},
		kind => 'usage',
		type => 'usage',
		project => $d->{'project'},
		app_uuid => $d->{'app_uuid'},
		data => &warehouse_journal_entry($d)
	};
	&db_insert('warehouse', $wdata);
	return $wdata;
}

1;
