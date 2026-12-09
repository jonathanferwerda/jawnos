package JawnOS::Office::Csv;

# A small CSV/TSV codec for the Spreadsheet surface (docs/office-roadmap.md
# §4.3, §6.1). Pure text in, rows of strings out: quoted fields, doubled
# quotes, embedded newlines and CRLF all round-trip. No types are invented
# here — a cell comes back as the text it was written with, which is the
# fidelity contract's starting point (§6.3); number formats and formula
# recalculation are the formula engine's job, a later slice.

use strict;
use warnings;

sub office_csv_parse {
	my ($text, $delimiter) = @_;
	$delimiter = ',' unless defined $delimiter && !ref $delimiter && length $delimiter;
	return [] unless defined $text && !ref $text && length $text;
	my @rows;
	my @row;
	my $field = '';
	my $in_quotes = 0;
	my $pending = 0;
	my $pos = 0;
	my $len = length $text;
	while ($pos < $len) {
		my $ch = substr($text, $pos, 1);
		if ($in_quotes) {
			if ($ch eq '"') {
				if ($pos + 1 < $len && substr($text, $pos + 1, 1) eq '"') {
					$field .= '"';
					$pos += 2;
				}
				else {
					$in_quotes = 0;
					$pos++;
				}
			}
			else {
				$field .= $ch;
				$pos++;
			}
			next;
		}
		if ($ch eq '"' && $field eq '') {
			$in_quotes = 1;
			$pending = 1;
			$pos++;
		}
		elsif ($ch eq $delimiter) {
			push @row, $field;
			$field = '';
			$pending = 1;
			$pos++;
		}
		elsif ($ch eq "\r" || $ch eq "\n") {
			$pos++ if $ch eq "\r" && $pos + 1 < $len && substr($text, $pos + 1, 1) eq "\n";
			$pos++;
			push @row, $field;
			$field = '';
			push @rows, [@row];
			@row = ();
			$pending = 0;
		}
		else {
			$field .= $ch;
			$pending = 1;
			$pos++;
		}
	}
	if ($pending || @row || length $field) {
		push @row, $field;
		push @rows, [@row];
	}
	return \@rows;
}

# Plain string cells stay strings forever; object cells display their cached
# v (docs/office-roadmap.md §6.3/§6.4 will use schema 2 later).
sub office_csv_cell_text {
	my ($cell) = @_;
	return '' unless defined $cell;
	if (ref $cell eq 'HASH') {
		return (defined $cell->{v} && !ref $cell->{v}) ? "$cell->{v}" : '';
	}
	return '' if ref $cell;
	return "$cell";
}

sub office_csv_generate {
	my ($rows, $delimiter) = @_;
	$delimiter = ',' unless defined $delimiter && !ref $delimiter && length $delimiter;
	return '' unless ref $rows eq 'ARRAY';
	my @lines;
	for my $row (@{ $rows }) {
		my @cells;
		my $cells = ref $row eq 'ARRAY' ? $row : [];
		for my $cell (@{ $cells }) {
			my $value = office_csv_cell_text($cell);
			if ($value =~ /[\Q$delimiter\E"\r\n]/) {
				$value =~ s/"/""/g;
				$value = '"' . $value . '"';
			}
			push @cells, $value;
		}
		push @lines, join($delimiter, @cells);
	}
	return '' unless @lines;
	return join("\n", @lines) . "\n";
}

1;
