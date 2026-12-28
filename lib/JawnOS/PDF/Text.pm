package JawnOS::PDF::Text;

# Home-built read-only text extractor for the PDFs the house prints and keeps:
# receipts/invoices laid out by JawnOS::PDF::Store on the writer JawnOS::PDF
# (standard-14 / WinAnsi content streams; FlateDecode is used for embedded
# fonts). Read companion to that writer - no external tools and no pdf.js.
# It inflates FlateDecode streams, scans text strings (literal (...) Tj/TJ and
# hex <...>), honors PDF escapes, decodes WinAnsi/CP1252, and reflows the hard
# wrapped lines into flowing HTML. Embedded subset/CID ToUnicode streams are a
# later pass and are skipped rather than decoded into garbage.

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

	my @pages;
	my $cursor = 0;
	while (1) {
		my $s = index($data, 'stream', $cursor);
		last if $s < 0;

		my $dict_start = rindex($data, '<<', $s);
		my $head = $dict_start >= 0 ? substr($data, $dict_start, $s - $dict_start) : '';

		my $body = $s + 6;
		$body += 2 if substr($data, $body, 2) eq "\r\n";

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
		else {
			$cursor = $body;
			next;
		}
		$cursor = ($end >= 0 ? $end + 9 : $body + length($bytes));

		next if $head =~ m{/Length1|/FontFile|/DCTDecode|/Subtype\s*/Image|/Subtype\s*/Form|/XObject}i;

		my $content = $bytes;
		if ($head =~ /FlateDecode/i) {
			my $inflated = _inflate($bytes);
			next unless defined $inflated && length $inflated;
			$content = $inflated;
		}

		next unless $content =~ /\bBT\b/ && $content =~ /(Tj|TJ)/;

		my $text = _content_to_text($content);
		$text =~ s/[ \t]+/ /g;
		$text =~ s/\n{3,}/\n\n/g;
		$text =~ s/^\s+|\s+$//gs;
		next unless length $text;

		push @pages, { text => $text, html => text_html($text) };
	}
	return \@pages;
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

# The house writer emits one BT ... (run) Tj ... ET block per draw call, with
# literal WinAnsi strings. Split on the text-object/line operators and pull the
# show strings out of each segment; this also gathers strings inside TJ arrays
# because every parenthesized/hex show string is matched in order.
sub _content_to_text {
	my ($c) = @_;
	return '' unless defined $c;
	my @lines;
	for my $seg (split /\bET\b|\bT\*|\bTd\b|\bTD\b/, $c) {
		my @runs;
		while ($seg =~ /\(((?:\\.|[^\\()])*)\)/gs) {
			push @runs, _decode_literal($1);
		}
		while ($seg =~ /<([0-9A-Fa-f\s]{2,})>/gs) {
			push @runs, _decode_hex($1);
		}
		my $line = join('', @runs);
		$line =~ s/\s+/ /g;
		$line =~ s/^\s+|\s+$//g;
		push @lines, $line if length $line;
	}
	return join("\n", @lines);
}

sub _decode_literal {
	my ($raw) = @_;
	return '' unless defined $raw;
	my $s = $raw;
	$s =~ s/\\([nrtbf()\\])/ { n => "\n", r => "\r", t => "\t", b => "\b", f => "\f", '(' => '(', ')' => ')', '\\' => '\\' }->{$1} /ge;
	$s =~ s/\\\r?\n//g;
	$s =~ s/\\([0-7]{1,3})/ chr(oct($1)) /ge;
	$s =~ s/\\(.)/$1/gs;
	return _winansi($s);
}

sub _decode_hex {
	my ($hex) = @_;
	return '' unless defined $hex;
	$hex =~ s/\s+//g;
	return '' unless length $hex;
	$hex .= '0' if length($hex) % 2;
	return _winansi(pack('H*', $hex));
}

sub _winansi {
	my ($bytes) = @_;
	return '' unless defined $bytes;
	my $u = eval { require Encode; Encode::decode('cp1252', $bytes) };
	return defined $u ? $u : $bytes;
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
