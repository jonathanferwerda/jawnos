#!/usr/bin/perl
# utf8_output_audit.pl - find CLI scripts whose text output can warn
# "Wide character in print" or double-encode UTF-8.
#
# A Perl script prints character strings (from `use utf8` literals, JSON
# decoded text, or decode()) to STDOUT/STDERR. Without an encoding layer on
# the handle Perl warns "Wide character in print" on every character above
# U+00FF (the bytes written are already UTF-8, but the warning pollutes MCP
# and terminal output). The house convention:
#
#   * a text CLI script sets binmode(STDOUT/STDERR, ':encoding(UTF-8)') and
#     prints characters - JSON for stdout uses a non-utf8 encoder, while
#     `->utf8` codecs stay for files and bytes;
#   * a binary or JSON-bytes script sets binmode(..., ':raw') and prints
#     only encoded bytes.
#
# Findings:
#   wide-literal   `use utf8` + a non-ASCII code line + print/printf/say,
#                  with no UTF-8 layer anywhere in the script
#   double-encode  STDOUT/STDERR has a UTF-8 encoding layer and the script
#                  prints pre-encoded UTF-8 bytes (JSON::PP->new->utf8's
#                  encode, encode_utf8, encode('UTF-8', ...), or a helper
#                  returning a utf8 codec)
#
#   perl scripts/utf8_output_audit.pl [--json] [--root DIR]
#
# Exit: 0 clean - 1 findings - 2 usage.
#
# tests-for: scripts/utf8_output_audit.pl

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Basename qw(basename);
use FindBin;
use JSON::PP ();

my $opt = { json => 0 };
for my $arg (@ARGV) {
	if ($arg eq '--json') { $opt->{json} = 1 }
	elsif ($arg eq '--no-allowlist') { $opt->{no_allowlist} = 1 }
	elsif ($arg =~ /\A--root=(.+)\z/) { $opt->{root} = $1 }
	elsif ($arg eq '--help' || $arg eq '-h') { usage() }
	else { fail(2, "unknown argument '$arg'") }
}

my $root = abs_path($opt->{root} // "$FindBin::Bin/..");
fail(2, "no scripts/ folder under $root") unless defined $root && -d "$root/scripts";
my %allow;
my $allow_file = "$root/scripts/utf8_output_audit_allowlist.txt";
if (!$opt->{no_allowlist} && -f $allow_file) {
	open(my $af, '<', $allow_file) or fail(2, "cannot read $allow_file: $!");
	while (my $line = <$af>) {
		$line =~ s/#.*//;
		$line =~ s/^\s+|\s+$//g;
		$allow{$line} = 1 if length $line;
	}
	close $af;
}
my @findings;
for my $path (sort glob("$root/scripts/*.pl")) {
	my $rel = 'scripts/' . basename($path);
	next if $rel eq 'scripts/utf8_output_audit.pl';
	my $f = scan_script($path, $rel);
	push @findings, $f if defined $f;
	my $d = scan_decoded($path, $rel);
	push @findings, $d if defined $d && !$allow{$rel};
}

if ($opt->{json}) {
	print JSON::PP->new->utf8->canonical->encode({
		ok       => (@findings ? JSON::PP::false : JSON::PP::true),
		scanned  => scalar(grep { /\Ascripts\// } glob("$root/scripts/*.pl")),
		findings => \@findings,
	}), "\n";
}
else {
	if (!@findings) {
		print "utf8 output audit: clean (scripts/*.pl)\n";
	}
	else {
		print "utf8 output audit: ", scalar(@findings), " finding(s) in scripts/*.pl\n";
		for my $f (@findings) {
			print "  $f->{'path'}:$f->{'line'}: $f->{'kind'} - $f->{'detail'}\n";
		}
	}
}
exit(@findings ? 1 : 0);

sub usage {
	print <<'USAGE';
utf8_output_audit.pl - UTF-8 output convention audit for scripts/*.pl

  --json           print one JSON object ({ ok, scanned, findings })
  --root DIR       audit another checkout's scripts/ (default this tree)
  --no-allowlist   ignore scripts/utf8_output_audit_allowlist.txt (baseline)

Findings: wide-literal (use utf8 wide text printed without a layer),
double-encode (UTF-8 layer plus printed pre-encoded UTF-8 bytes) and
decoded-text (JSON/db/UTF-8 text decoded and printed without a layer; the
allowlist tracks the remaining rollout debt, job 00000754).
USAGE
	exit 0;
}

sub fail {
	my ($code, $msg) = @_;
	print STDERR "utf8_output_audit: $msg\n";
	exit $code;
}

sub scan_decoded {
	my ($path, $rel) = @_;
	open(my $fh, '<', $path) or die "utf8_output_audit: cannot read $path: $!\n";
	local $/;
	my $src = <$fh>;
	close $fh;
	return unless defined $src;
	my $std_layer = ($src =~ /binmode\s*\(?\s*(?:STDOUT|STDERR)[^;\n]*:encoding\s*\(\s*UTF-8/i
		|| $src =~ /use\s+open[^;\n]*:std[^;\n]*:encoding\s*\(\s*UTF-8/i) ? 1 : 0;
	my $std_raw   = ($src =~ /binmode\s*\(?\s*(?:STDOUT|STDERR)[^;\n]*:raw/i) ? 1 : 0;
	return if $std_layer || $std_raw;
	return unless $src =~ /\b(?:print|printf|say)\b/;
	return unless $src =~ /\bdecode(?:_json|_utf8)?\s*\(|->\s*decode\s*\(|\butf8::decode\s*\(|\bdecode_json\b|\bMojo::JSON::decode\b|\bfrom_json\b/;
	my $line = 0;
	my $in_pod = 0;
	for my $l (split /\n/, $src) {
		$line++;
		if ($l =~ /^=\w/) { $in_pod = 1; next }
		if ($l =~ /^=cut\b/) { $in_pod = 0; next }
		next if $in_pod;
		my $code = $l;
		$code =~ s/(?<!\S)#.*$//;
		next unless $code =~ /\b(?:print|printf|say)\b/;
		return { path => $rel, kind => 'decoded-text', line => $line,
			detail => 'decoded text printed without a UTF-8 output layer' };
	}
	return { path => $rel, kind => 'decoded-text', line => 1,
		detail => 'decoded text printed without a UTF-8 output layer' };
}

# Read one script and return at most one finding per kind.
sub scan_script {
	my ($path, $rel) = @_;
	open(my $fh, '<', $path) or die "utf8_output_audit: cannot read $path: $!\n";
	local $/;
	my $src = <$fh>;
	close $fh;
	return unless defined $src;

	my $std_layer   = ($src =~ /binmode\s*\(?\s*(?:STDOUT|STDERR)[^;\n]*:encoding\s*\(\s*UTF-8/i
		|| $src =~ /use\s+open[^;\n]*:std[^;\n]*:encoding\s*\(\s*UTF-8/i) ? 1 : 0;
	my $std_raw     = ($src =~ /binmode\s*\(?\s*(?:STDOUT|STDERR)[^;\n]*:raw/i) ? 1 : 0;
	my $any_layer   = ($src =~ /:encoding\s*\(\s*UTF-8\s*\)|:encoding\s*\(\s*utf-?8\s*\)|:utf8\b/i) ? 1 : 0;
	my $use_utf8    = ($src =~ /^\s*use\s+utf8\b/m) ? 1 : 0;
	my $prints      = ($src =~ /\b(?:print|printf|say)\b/) ? 1 : 0;

	if ($use_utf8 && $prints && !$any_layer && !$std_raw) {
		my $line = 0;
		my $in_pod = 0;
		for my $l (split /\n/, $src) {
			$line++;
			if ($l =~ /^=\w/) { $in_pod = 1; next }
			if ($l =~ /^=cut\b/) { $in_pod = 0; next }
			next if $in_pod;
			my $code = $l;
			$code =~ s/(?<!\S)#.*$//;
			next unless $code =~ /[^\x00-\x7f]/;
			return { path => $rel, kind => 'wide-literal', line => $line,
				detail => 'use utf8 wide text printed without a UTF-8 output layer' };
		}
	}

	if ($std_layer && $prints && !$std_raw) {
		my @byte_vars;
		while ($src =~ /(?:my\s+)?(\$[A-Za-z_]\w*)\s*=\s*JSON::PP->new->[^;\n]*utf8\b/g) {
			push @byte_vars, $1;
		}
		my @byte_subs;
		while ($src =~ /sub\s+([A-Za-z_]\w*)\s*\{([^}]*)\}/g) {
			my ($name, $body) = ($1, $2);
			push @byte_subs, $name if $body =~ /JSON::PP->new->[^;\n]*utf8\b/;
		}
		my $line = 0;
		my $offset = 0;
		for my $stmt (split /;/, $src) {
			$line += () = $stmt =~ /\n/g;
			my $has_print = $stmt =~ /\b(?:print|printf|say)\b/;
			my $s = $stmt;
			next unless $has_print;
			# A print to an explicit file handle prints encoded bytes to that
			# handle (open '>' with a utf8 codec), not to the layered stream.
			next if $s =~ /\b(?:print|printf|say)\s*\{?\s*\$\w+\s*\}?(?!\s*->)\s+[^\s,;)]/;
			my $bad = 0;
			$bad = 1 if $s =~ /JSON::PP->new->[^;\n]*utf8\b[^;]*->encode\s*\(/s;
			$bad = 1 if $s =~ /JSON::PP->new->utf8\b[^;]*->encode\s*\(/s;
			$bad = 1 if $s =~ /\bencode_utf8\s*\(/;
			$bad = 1 if $s =~ /\bencode\s*\(\s*['"]UTF-8['"]/;
			$bad = 1 if $s =~ /\$JSON->encode\s*\(/ && grep { $_ eq '$JSON' } @byte_vars;
			for my $v (@byte_vars) {
				my $q = quotemeta $v;
				$bad = 1 if $s =~ /$q->encode\s*\(/;
			}
			for my $sub (@byte_subs) {
				$bad = 1 if $s =~ /\b\Q$sub\E\s*\(\)\s*->encode\s*\(/;
			}
			# `->utf8` on the same statement, e.g. print JSON::PP->new->utf8->canonical->encode
			$bad = 1 if $s =~ /->utf8\b/ && $s =~ /->encode\s*\(/;
			if ($bad) {
				return { path => $rel, kind => 'double-encode', line => $line,
					detail => 'UTF-8 output layer plus printed UTF-8-encoded bytes' };
			}
		}
	}
	return;
}
