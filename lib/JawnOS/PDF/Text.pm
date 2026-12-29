package JawnOS::PDF::Text;

# Home-built read-only text extractor for the PDFs the house prints and keeps:
# receipts/invoices laid out by JawnOS::PDF::Store on the writer JawnOS::PDF
# (standard-14 / WinAnsi content streams; FlateDecode is used for embedded
# fonts and for external publisher streams). Read companion to that writer -
# no external tools and no pdf.js. It inflates FlateDecode streams, scans text
# strings (literal (...) Tj/TJ and hex <...>), honors PDF escapes, decodes
# WinAnsi/CP1252, and reflows the hard-wrapped lines into flowing HTML.
#
# Embedded subset/CID publisher books (Type0 / Identity-H fonts) do not carry
# their Unicode in the byte values; it lives in a ToUnicode CMap. The reader
# finds those CMap streams, parses their bfchar/bfrange mappings, resolves each
# page's font resource (/F1 -> Type0 font -> /ToUnicode), tracks the active font
# with the Tf operator and decodes 2-byte CID show strings through the map
# instead of emitting WinAnsi garbage. Codes absent from the map are dropped,
# never decoded as Latin-1. Stream objects (including ToUnicode CMaps) are
# always top-level indirect objects, so scanning "N G obj ... stream" finds
# them; non-stream font/page dicts stored in a compressed object stream are a
# later pass and simply fall back to the old byte decoding.

use strict;
use warnings;
use utf8;

sub new { my ($class, %o) = @_; bless { %o }, $class; }

sub extract_pages {
	my ($path) = @_;
	return [] unless defined $path && -f $path;
	open(my $fh, '<:raw', $path) or return [];
	local $/;
	my $data = <$fh>;
	close $fh;
	return [] unless defined $data && length $data;

	my $font_ctx = _build_font_context($data);

	my @pages;
	my $cursor = 0;
	while (1) {
		my $s = index($data, 'stream', $cursor);
		last if $s < 0;

		my $dict_start = rindex($data, '<<', $s);
		my $head = $dict_start >= 0 ? substr($data, $dict_start, $s - $dict_start) : '';

		my $objnum;
		if ($dict_start >= 0) {
			my $pre = substr($data, 0, $dict_start);
			$objnum = $1 + 0 if $pre =~ /(\d+)\s+\d+\s+obj\s*\z/;
		}

		my ($bytes, $end, $body) = _stream_payload($data, $s, $dict_start, $head);
		$cursor = ($end >= 0 ? $end + 9 : $body + length($bytes // ''));

		next if $head =~ m{/Length1|/FontFile|/DCTDecode|/Subtype\s*/Image|/Subtype\s*/Form|/XObject}i;

		my $content = $bytes;
		if ($head =~ /FlateDecode/i) {
			my $inflated = _inflate($bytes);
			next unless defined $inflated && length $inflated;
			$content = $inflated;
		}

		next unless defined $content && $content =~ /\bBT\b/ && $content =~ /(Tj|TJ)/;

		my $ctx = (defined $objnum && $font_ctx->{$objnum}) ? $font_ctx->{$objnum} : undef;
		my $text = _content_to_text($content, $ctx);
		$text =~ s/[ \t]+/ /g;
		$text =~ s/\n{3,}/\n\n/g;
		$text =~ s/^\s+|\s+$//gs;
		next unless length $text;

		push @pages, { text => $text, html => text_html($text) };
	}
	return \@pages;
}

# Locate the payload of a stream object whose `stream` keyword starts at $s.
# Skips the EOL between the keyword and the data (the spec allows CRLF, LF or
# just CR; the old code only skipped CRLF, which corrupted LF-framed Flate
# streams by prepending a newline and truncating the tail). Honors a direct
# /Length; an indirect "N G R" length or a missing/over-long length falls back
# to the bytes up to endstream, stripping the EOL before it. Returns
# ($bytes, $endstream_index, $payload_start).
sub _stream_payload {
	my ($data, $s, $dict_start, $head) = @_;
	$head //= '';

	my $body = $s + 6;
	if (substr($data, $body, 2) eq "\r\n") { $body += 2; }
	elsif (substr($data, $body, 1) eq "\n" || substr($data, $body, 1) eq "\r") { $body += 1; }

	my $end = index($data, 'endstream', $body);

	my $len;
	if ($head =~ m{/Length\s+\d+\s+\d+\s+R}) { $len = undef; }
	elsif ($head =~ m{/Length\s+(\d+)}) { $len = $1 + 0; }

	my $bytes;
	if (defined $len && $len > 0 && $end > $body && $len <= ($end - $body)) {
		$bytes = substr($data, $body, $len);
	}
	elsif ($end > $body) {
		my $raw = substr($data, $body, $end - $body);
		$raw =~ s/\r?\n\z//;
		$bytes = $raw;
	}
	return ($bytes, $end, $body);
}

sub _inflate {
	my ($bytes) = @_;
	return undef unless defined $bytes && length $bytes;
	if (eval { require Compress::Zlib; 1 }) {
		my $out = Compress::Zlib::uncompress($bytes);
		return $out if defined $out && length $out;
	}
	if (eval { require Compress::Raw::Zlib; 1 }) {
		my ($inf) = Compress::Raw::Zlib::Inflate->new(-WindowBits => -15);
		if ($inf) {
			my $out = '';
			$inf->inflate($bytes, $out);
			return $out if length $out;
		}
	}
	return undef;
}

# Tokenize one content stream in order. The house writer emits one
# BT ... (run) Tj ... ET block per draw call with literal WinAnsi strings;
# publisher CID books set a Type0 font with "/Fname size Tf" and show 2-byte
# codes as hex <...> strings. When $ctx maps the active font resource name to
# a parsed ToUnicode map, that font's runs decode through it; every other font
# keeps the literal/hex WinAnsi path. Lines break on the same text-object/line
# operators the old segment split used (ET, T*, Td, TD).
sub _content_to_text {
	my ($c, $ctx) = @_;
	return '' unless defined $c;
	$ctx ||= {};

	my @lines;
	my @runs;
	my $font;
	my $cmap;

	my $flush = sub {
		my $line = join('', @runs);
		$line =~ s/\s+/ /g;
		$line =~ s/^\s+|\s+$//g;
		push @lines, $line if length $line;
		@runs = ();
	};

	while ($c =~ m{\G (?:
		/([A-Za-z0-9_]+)\s+[-0-9.]+\s+Tf\b
		| \(((?:\\.|[^\\()])*)\)
		| <([0-9A-Fa-f\s]{2,})>
		| (\bET\b|\bT\*|\bTd\b|\bTD\b)
		| .
	)}xsgc) {
		my ($is_font, $lit, $hex, $brk) = ($1, $2, $3, $4);

		if (defined $is_font) {
			$font = $is_font;
			$cmap = $ctx->{$font};
		}
		elsif (defined $lit) {
			if (defined $cmap) {
				push @runs, _decode_cid_bytes(_literal_bytes($lit), $cmap);
			}
			else {
				push @runs, _decode_literal($lit);
			}
		}
		elsif (defined $hex) {
			if (defined $cmap) {
				push @runs, _decode_cid_hex($hex, $cmap);
			}
			else {
				push @runs, _decode_hex($hex);
			}
		}
		elsif (defined $brk) {
			$flush->();
		}
	}
	$flush->();

	return join("\n", @lines);
}

# Process PDF literal-string escapes and return the raw (still byte-oriented)
# content. WinAnsi decoding happens in _decode_literal; the CID path needs the
# raw code bytes instead.
sub _literal_bytes {
	my ($raw) = @_;
	return '' unless defined $raw;
	my $s = $raw;
	$s =~ s/\\([nrtbf()\\])/ { n => "\n", r => "\r", t => "\t", b => "\b", f => "\f", '(' => '(', ')' => ')', '\\' => '\\' }->{$1} /ge;
	$s =~ s/\\\r?\n//g;
	$s =~ s/\\([0-7]{1,3})/ chr(oct($1)) /ge;
	$s =~ s/\\(.)/$1/gs;
	return $s;
}

sub _decode_literal {
	my ($raw) = @_;
	return _winansi(_literal_bytes($raw));
}

sub _decode_hex {
	my ($hex) = @_;
	return '' unless defined $hex;
	$hex =~ s/\s+//g;
	return '' unless length $hex;
	$hex .= '0' if length($hex) % 2;
	return _winansi(pack('H*', $hex));
}

# Decode a hex show string of fixed-width character codes through a ToUnicode
# map. Identity-H uses 2-byte codes; codes absent from the map are skipped
# rather than emitted as Latin-1 garbage.
sub _decode_cid_hex {
	my ($hex, $cmap) = @_;
	return '' unless defined $hex && defined $cmap;
	$hex =~ s/\s+//g;
	return '' unless length $hex;

	my $width = $cmap->{'width'} || 2;
	my $step = $width * 2;
	my $map = $cmap->{'map'} || {};
	my $out = '';

	while (length($hex) >= $step) {
		my $code = hex(substr($hex, 0, $step));
		$hex = substr($hex, $step);
		$out .= $map->{$code} if exists $map->{$code};
	}
	if (length $hex) {
		my $pad = $hex . ('0' x ($step - length($hex)));
		my $code = hex($pad);
		$out .= $map->{$code} if exists $map->{$code};
	}
	return $out;
}

# Same idea for a literal (...) show string whose bytes are big-endian codes.
sub _decode_cid_bytes {
	my ($bytes, $cmap) = @_;
	return '' unless defined $bytes && defined $cmap;

	my $width = $cmap->{'width'} || 2;
	my $map = $cmap->{'map'} || {};
	my $out = '';
	my $len = length($bytes);
	my $i = 0;
	while ($i + $width <= $len) {
		my $code;
		if ($width == 2) { $code = unpack('n', substr($bytes, $i, 2)); }
		elsif ($width == 1) { $code = ord(substr($bytes, $i, 1)); }
		else { $code = hex(unpack('H*', substr($bytes, $i, $width))); }
		$out .= $map->{$code} if exists $map->{$code};
		$i += $width;
	}
	return $out;
}

sub _winansi {
	my ($bytes) = @_;
	return '' unless defined $bytes;
	my $u = eval { require Encode; Encode::decode('cp1252', $bytes) };
	return defined $u ? $u : $bytes;
}

# ---------------------------------------------------------------- ToUnicode CMap

# Parse a ToUnicode CMap stream into { width => bytes-per-code, map => { code => unicode } }.
# Supports begincodespacerange, beginbfchar and both beginbfrange forms: the
# simple contiguous "<lo> <hi> <dststart>" and the explicit array
# "<lo> <hi> [<d0> <d1> ...>]".
sub _parse_cmap {
	my ($text) = @_;
	return undef unless defined $text && $text =~ /begincmap|beginbfchar|beginbfrange/;

	my %map;
	my $width = 2;

	if ($text =~ /begincodespacerange(.*?)endcodespacerange/s) {
		my $block = $1;
		if ($block =~ /<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>/) {
			my $w = int(length($1) / 2);
			$width = $w if $w > 0;
		}
	}

	while ($text =~ /beginbfchar(.*?)endbfchar/sg) {
		my $block = $1;
		while ($block =~ /<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f\s]+)>/g) {
			my ($src, $dst) = ($1, $2);
			my $code = hex($src);
			my $uni = _cmap_dst_to_utf16($dst);
			if (defined $uni && length $uni) {
				$map{$code} = $uni;
				$width = int(length($src) / 2) if length($src) >= 4;
			}
		}
	}

	while ($text =~ /beginbfrange(.*?)endbfrange/sg) {
		my $block = $1;
		while ($block =~ m{
			<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*
			(?:
				\[([^\]]*)\]
				| <([0-9A-Fa-f\s]+)>
			)
		}xsg) {
			my ($lo, $hi, $array, $dststart) = ($1, $2, $3, $4);
			my $lo_i = hex($lo);
			my $hi_i = hex($hi);

			if (defined $array && length $array) {
				my @dsts = ($array =~ /<([0-9A-Fa-f\s]+)>/g);
				my $code = $lo_i;
				for my $dst_hex (@dsts) {
					last if $code > $hi_i;
					my $u = _cmap_dst_to_utf16($dst_hex);
					$map{$code} = $u if defined $u && length $u;
					$code++;
				}
			}
			elsif (defined $dststart) {
				my $base = _cmap_dst_to_utf16($dststart);
				next unless defined $base && length $base;
				for (my $code = $lo_i; $code <= $hi_i; $code++) {
					my $u = _cmap_increment($base, $code - $lo_i);
					$map{$code} = $u if defined $u && length $u;
				}
			}
		}
	}

	return { map => \%map, width => $width };
}

# A bfchar/bfrange destination is UTF-16BE hex (one BMP unit or a surrogate pair).
sub _cmap_dst_to_utf16 {
	my ($hex) = @_;
	return undef unless defined $hex;
	$hex =~ s/\s+//g;
	return '' unless length $hex;
	my $bytes = pack('H*', $hex);
	my $u = eval { require Encode; Encode::decode('UTF-16BE', $bytes) };
	return $u if defined $u && length $u;
	return join('', map { chr(hex($_)) } ($hex =~ /(.{4})/g));
}

# The simple bfrange form increments the low code unit for each range step.
sub _cmap_increment {
	my ($base, $off) = @_;
	return $base if !$off;
	my @ch = split //, $base;
	$ch[-1] = chr(ord($ch[-1]) + $off);
	return join('', @ch);
}

# ------------------------------------------------------------- document index

# Build { content_object_number => { FontResourceName => cmap_hashref } }.
# Scans indirect objects: Type0 font dicts name their /ToUnicode stream, page
# dicts name their /Contents stream(s) and /Resources /Font dictionaries map
# /Fnames to font objects. Inline and indirect values are followed
# (/Resources N 0 R, /Font N 0 R, /Contents [..]); /Resources is inherited via
# /Parent when a page does not define its own. Returns {} when the document
# has no ToUnicode fonts, leaving the WinAnsi path untouched.
sub _build_font_context {
	my ($data) = @_;
	return {} unless defined $data && length $data;

	my %dict;
	while ($data =~ /(\d+)\s+(\d+)\s+obj(.*?)endobj/sg) {
		my ($n, $body) = ($1 + 0, $3);
		# Stream objects are indexed by the stream scan below, not as dicts.
		next if $body =~ />>\s*(?:\r?\n)?stream\b/;
		$body =~ s/^\s+|\s+$//g;
		$dict{$n} = $body if length $body;
	}

	my %font_to_cmapobj;
	for my $n (keys %dict) {
		while ($dict{$n} =~ m{/ToUnicode\s+(\d+)\s+\d+\s+R}g) {
			$font_to_cmapobj{$n} = $1 + 0;
		}
	}
	return {} unless %font_to_cmapobj;

	# Parse only the ToUnicode streams the Type0 fonts reference.
	my %need = map { $_ => 1 } values %font_to_cmapobj;
	my %cmap_by_obj;
	my $cursor = 0;
	while (1) {
		my $s = index($data, 'stream', $cursor);
		last if $s < 0;

		my $dict_start = rindex($data, '<<', $s);
		my $head = $dict_start >= 0 ? substr($data, $dict_start, $s - $dict_start) : '';
		my $objnum;
		if ($dict_start >= 0) {
			my $pre = substr($data, 0, $dict_start);
			$objnum = $1 + 0 if $pre =~ /(\d+)\s+\d+\s+obj\s*\z/;
		}

		my ($bytes, $end, $body) = _stream_payload($data, $s, $dict_start, $head);
		$cursor = ($end >= 0 ? $end + 9 : $body + length($bytes // ''));

		next unless defined $objnum && $need{$objnum} && defined $bytes;

		my $content = $bytes;
		if ($head =~ /FlateDecode/i) {
			my $inf = _inflate($bytes);
			$content = $inf if defined $inf && length $inf;
		}
		if (defined $content && $content =~ /begincmap|beginbfchar|beginbfrange/) {
			my $cmap = _parse_cmap($content);
			$cmap_by_obj{$objnum} = $cmap if $cmap;
		}
	}

	my %font_cmap;
	for my $f (keys %font_to_cmapobj) {
		my $m = $font_to_cmapobj{$f};
		$font_cmap{$f} = $cmap_by_obj{$m} if $cmap_by_obj{$m};
	}

	my %content_fonts;
	for my $p (values %dict) {
		next unless $p =~ m{/Contents\b};
		my @contents = _contents_refs($p);
		next unless @contents;

		my $res;
		my $cur = $p;
		for (1 .. 10) {
			$res = _resolve_dict_value($cur, 'Resources', \%dict);
			last if defined $res;
			my ($ptype, $ppayload) = _dict_value($cur, 'Parent');
			last unless defined $ptype && $ptype eq 'ref';
			$cur = $dict{$ppayload};
			last unless defined $cur;
		}
		next unless defined $res;

		my $fontdict = _resolve_dict_value($res, 'Font', \%dict);
		next unless defined $fontdict;

		my %name_to_fontobj;
		while ($fontdict =~ m{/([A-Za-z0-9_]+)\s+(\d+)\s+\d+\s+R}g) {
			$name_to_fontobj{$1} = $2 + 0;
		}

		for my $c (@contents) {
			for my $name (keys %name_to_fontobj) {
				my $fobj = $name_to_fontobj{$name};
				$content_fonts{$c}{$name} = $font_cmap{$fobj} if $font_cmap{$fobj};
			}
		}
	}

	return \%content_fonts;
}

# Resolve /Key in a context dict to dict text: an inline <<...>> value or an
# indirect "N 0 R" object looked up in %dict. Arrays/other values are not dicts.
sub _resolve_dict_value {
	my ($context, $key, $dict_by_obj) = @_;
	my ($type, $payload) = _dict_value($context, $key);
	return undef unless defined $type;
	return $payload if $type eq 'dict';
	return $dict_by_obj->{$payload} if $type eq 'ref';
	return undef;
}

# The object numbers a /Contents value names: one "N 0 R" or an array of them.
sub _contents_refs {
	my ($page_dict) = @_;
	my ($type, $payload) = _dict_value($page_dict, 'Contents');
	return () unless defined $type;
	return ($payload) if $type eq 'ref';
	if ($type eq 'array') {
		my @refs = ($payload =~ /(\d+)\s+\d+\s+R/g);
		return @refs;
	}
	return ();
}

# Extract one /Key value from a PDF dict text. Returns (type, payload):
#   ('dict',  inner text of the matching << ... >>)
#   ('array', inner text of the matching [ ... ])
#   ('ref',   object number N from "N G R")
# or an empty list when the key is absent. Balances nested << >> / [ ] so the
# outer value is returned even when it contains nested dicts.
sub _dict_value {
	my ($dict, $key) = @_;
	return undef unless defined $dict;

	if ($dict =~ m{/$key\b\s*}g) {
		my $pos = pos($dict);
		return undef unless defined $pos;

		while ($pos < length($dict) && substr($dict, $pos, 1) =~ /\s/) { $pos++; }
		return undef if $pos >= length($dict);

		my $ch = substr($dict, $pos, 1);

		if ($ch eq '<' && substr($dict, $pos + 1, 1) eq '<') {
			my $depth = 0;
			my $i = $pos;
			while ($i < length($dict)) {
				my $two = substr($dict, $i, 2);
				if ($two eq '<<') { $depth++; $i += 2; next; }
				if ($two eq '>>') {
					$depth--;
					if ($depth == 0) {
						return ('dict', substr($dict, $pos + 2, $i - ($pos + 2)));
					}
					$i += 2;
					next;
				}
				$i++;
			}
		}

		if ($ch eq '[') {
			my $depth = 0;
			my $i = $pos;
			while ($i < length($dict)) {
				my $c = substr($dict, $i, 1);
				if ($c eq '[') { $depth++; }
				elsif ($c eq ']') {
					$depth--;
					if ($depth == 0) {
						return ('array', substr($dict, $pos + 1, $i - ($pos + 1)));
					}
				}
				$i++;
			}
		}

		if (substr($dict, $pos) =~ /^(\d+)\s+\d+\s+R\b/) {
			return ('ref', $1 + 0);
		}
	}
	return undef;
}

# Reflow hard-wrapped PDF lines: de-hyphenate wrapped words, join single
# newlines as spaces, keep blank-line breaks as paragraphs. The reader window
# wraps this HTML itself instead of preserving the fixed printed layout.
sub text_html {
	my ($text) = @_;
	return '' unless defined $text;
	my $t = $text;
	$t =~ s/\r//g;
	$t =~ s/-\n(?=[a-z])//g;
	my @paras;
	for my $block (split /\n{2,}/, $t) {
		$block =~ s/\n+/ /g;
		$block =~ s/\s+/ /g;
		$block =~ s/^\s+|\s+$//g;
		push @paras, $block if length $block;
	}
	return join("\n", map { '<p>' . _esc($_) . '</p>' } @paras);
}

sub _esc {
	my ($s) = @_;
	return '' unless defined $s;
	$s =~ s/&/&amp;/g;
	$s =~ s/</&lt;/g;
	$s =~ s/>/&gt;/g;
	return $s;
}

1;
