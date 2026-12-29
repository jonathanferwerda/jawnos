#!/usr/bin/perl
# tests-for: docs/jawnql-format.md t/fixtures/jawnql-jdoc-vectors.json t/fixtures/jawnql-compression-policy.json
# covers:    the slice 0 jawnql format specification: the required sections for
#            page layout (8 KiB default), codec registry and the >=12.5% threshold,
#            AEAD/AAD binding, DEK/K_house wrap, encrypted redo WAL, MVCC,
#            recovery, backup/restore, rekey, JDoc (decision 22) and the JSON/JSON1
#            differential baseline; and the canonical JDoc v1 test vectors are
#            encoded by a reference encoder and match both the fixture and the
#            vectors printed in the document.

use strict;
use warnings;
use utf8;

use FindBin;
use JSON::PP ();
use Test::More;

my $root = "$FindBin::Bin/..";
my $doc = "$root/docs/jawnql-format.md";
my $vectors_file = "$root/t/fixtures/jawnql-jdoc-vectors.json";

sub slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $doc_text = slurp($doc);
ok(length($doc_text) > 5000, 'docs/jawnql-format.md exists and is substantial');

my %required = (
	'page layout default 8 KiB'          => qr/8192|8\s*Ki?B/i,
	'page size range/fixed'              => qr/page_size/,
	'page AAD binds file/page/type'      => qr/jawnql-page-v1/,
	'file uuid in AAD'                   => qr/file_uuid/,
	'page number in AAD'                 => qr/page_number/,
	'page type in AAD'                   => qr/page_type/,
	'superblock dual copies'             => qr/superblock/i,
	'AEAD cipher'                        => qr/AEAD/,
	'codec registry'                     => qr/codec registry/i,
	'12.5% savings threshold'            => qr/12\.5\s*%/,
	'threshold permille 125'             => qr/125/,
	'incompressible detection'           => qr/incompressible/i,
	'per-collection policy'              => qr/collection polic/i,
	'K_house HKDF wrap'                  => qr/HKDF-SHA256/,
	'wrapped DEK'                        => qr/wrapped[_ ]DEK/i,
	'key epoch'                          => qr/key_epoch/,
	'rekey'                              => qr/rekey/i,
	'redo WAL'                           => qr/redo WAL/i,
	'fdatasync group commit'             => qr/fdatasync/,
	'recovery'                           => qr/recover/i,
	'MVCC snapshot'                      => qr/MVCC/,
	'serializable option'                => qr/serializable/,
	'conflict retry'                     => qr/CONFLICT_RETRY/,
	'online backup'                      => qr/backup/i,
	'restore'                            => qr/restore/i,
	'compaction'                         => qr/compaction/i,
	'JDoc document type'                 => qr/JDoc/,
	'JDoc decision 22'                   => qr/decision 22/,
	'JDoc off-page tags'                 => qr/0x86.*0x87|0x87/s,
	'Sereal is not the storage format'   => qr/Sereal/,
	'JSON1 compatibility'                => qr/JSON1/,
	'JSON/JSON1 differential fixtures'   => qr/jawnql-sql-corpus\.json/,
	'differential baseline section'      => qr/JSON\/JSON1 differential/i,
	'scorecard consumer'                 => qr/jawnql_scorecard\.pl/,
	'format versioning'                  => qr/format_version|version 1/i,
);

for my $name (sort keys %required) {
	like($doc_text, $required{$name}, "format doc covers: $name");
}

# --- measured compression policy baseline (decision 14, section 5.5) --------

my $policy = JSON::PP->new->decode(slurp("$root/t/fixtures/jawnql-compression-policy.json"));
is($policy->{'schema'}, 'jawnql-compression-policy/1', 'compression policy baseline schema');
is($policy->{'threshold_permille'}, 125, 'compression policy threshold is 12.5%');
is($policy->{'min_savings'}, 0.125, 'compression policy min savings');
for my $profile (qw(house code_index memory_index)) {
	ok(ref $policy->{'profiles'}{$profile}{'collections'} eq 'ARRAY',
		"compression policy has $profile collections");
	ok(scalar @{ $policy->{'profiles'}{$profile}{'collections'} } > 0,
		"$profile has measured collections");
}
my %house_collections = map { $_->{'name'} => $_ }
	@{ $policy->{'profiles'}{'house'}{'collections'} };
ok($house_collections{'appointments'}{'threshold_met'}, 'appointments meets the >=12.5% threshold');
is($house_collections{'appointments'}{'recommended_codec'}, 'zstd:1', 'hot appointments recommends zstd:1');
is($house_collections{'mcp_calls'}{'recommended_codec'}, 'zstd:3', 'cold mcp_calls recommends zstd:3');
my ($vector) = grep { $_->{'column'} eq 'vector' }
	@{ $policy->{'profiles'}{'code_index'}{'overflow_columns'} };
ok(defined $vector, 'code index records the chunk.vector overflow sample');
ok(!$vector->{'threshold_met'}, 'chunk.vector misses the 12.5% threshold');
is($vector->{'recommended_codec'}, 'none', 'chunk.vector recommends none');
like($doc_text, qr/Measured baseline/i, 'format doc records the measured compression baseline');
like($doc_text, qr/0\.925/, 'format doc records the vector ratio');
like($doc_text, qr/zstd:1/, 'format doc records a zstd:1 recommendation');

# --- JDoc v1 reference encoder (implements section 12 of the spec) -----------

sub u16 { pack('v', $_[0]) }
sub u32 { pack('V', $_[0]) }
sub u64 { pack('Q<', $_[0]) }

sub varint {
	my ($n) = @_;
	my $out = '';
	do {
		my $byte = $n & 0x7f;
		$n >>= 7;
		$byte |= 0x80 if $n;
		$out .= chr($byte);
	} while ($n);
	return $out;
}

sub zigzag {
	my ($n) = @_;
	die "zigzag: not an int64: $n" unless $n >= -9223372036854775808 && $n <= 9223372036854775807;
	return ($n >= 0 ? $n * 2 : (-$n * 2) - 1);
}

sub collect_keys {
	my ($value, $keys) = @_;
	if (ref $value eq 'HASH') {
		push @$keys, keys %$value;
		collect_keys($value->{$_}, $keys) for keys %$value;
	}
	elsif (ref $value eq 'ARRAY') {
		collect_keys($_, $keys) for @$value;
	}
}

sub encode_value {
	my ($value, $keys) = @_;
	my %index;
	@index{@$keys} = (0 .. $#$keys);
	if (ref $value eq 'ARRAY') {
		my $count = scalar @$value;
		my $body = '';
		my @offsets;
		for my $item (@$value) {
			push @offsets, 9 + 4 * $count + length($body);
			$body .= encode_value($item, $keys);
		}
		return "\x0A" . u32($count) . u32(9)
			. join('', map { u32($_) } @offsets) . $body;
	}
	if (ref $value eq 'HASH') {
		my @names = sort keys %$value;
		my $count = scalar @names;
		my $body = '';
		my @entries;
		for my $name (@names) {
			my $offset = 9 + 8 * $count + length($body);
			push @entries, u32($index{$name}) . u32($offset);
			$body .= encode_value($value->{$name}, $keys);
		}
		return "\x0B" . u32($count) . u32(9) . join('', @entries) . $body;
	}
	return "\x00" unless defined $value;
	return $value ? "\x02" : "\x01" if JSON::PP::is_bool($value);
	if ($value =~ /\A-?(?:0|[1-9][0-9]*)\z/) {
		return "\x03" . varint(zigzag(0 + $value));
	}
	my $bytes = "$value";
	utf8::encode($bytes);
	return "\x06" . varint(length $bytes) . $bytes;
}

sub encode_jdoc {
	my ($value) = @_;
	my @keys;
	collect_keys($value, \@keys);
	my %seen;
	my @unique = sort grep { !$seen{$_}++ } @keys;
	for my $i (1 .. $#unique) {
		die "keys not unique/sorted" unless $unique[$i - 1] lt $unique[$i];
	}
	my $root = encode_value($value, \@unique);
	my $key_table = '';
	if (@unique) {
		my $entries = '';
		my @offsets;
		my $base = 4 + 4 * scalar @unique;
		for my $key (@unique) {
			push @offsets, $base + length($entries);
			my $kb = $key;
			utf8::encode($kb);
			$entries .= u16(length($kb)) . $kb;
		}
		$key_table = u32(scalar @unique)
			. join('', map { u32($_) } @offsets) . $entries;
	}
	my $total = 36 + length($root) + length($key_table);
	my $keys_offset = @unique ? 36 + length($root) : 0;
	my $flags = 0x01;    # canonical; no overflow table in these vectors
	my $header = 'JD' . chr(1) . chr($flags) . u32($total) . u32(36)
		. u32(scalar @unique) . u32($keys_offset)
		. u32(0) . u32(0) . u64(0);
	return $header . $root . $key_table;
}

my $vectors = JSON::PP->new->decode(slurp($vectors_file));
is($vectors->{'schema'}, 'jawnql-jdoc-v1-vectors/1', 'vector fixture schema');
is(ref $vectors->{'vectors'}, 'ARRAY', 'vector fixture has vectors');
ok(scalar(@{ $vectors->{'vectors'} }) >= 4, 'at least four JDoc vectors');

for my $vector (@{ $vectors->{'vectors'} }) {
	my $name = $vector->{'name'};
	my $value = JSON::PP->new->allow_nonref->decode($vector->{'json'});
	my $bytes = encode_jdoc($value);
	is(unpack('H*', $bytes), $vector->{'hex'}, "JDoc vector $name encodes to the canonical hex");
	is(length($bytes), $vector->{'len'}, "JDoc vector $name length");
	is(substr($bytes, 0, 2), 'JD', "JDoc vector $name magic");
	is(ord(substr($bytes, 2, 1)), 1, "JDoc vector $name version 1");
	is(ord(substr($bytes, 3, 1)) & 0x01, 1, "JDoc vector $name canonical flag");
	is(unpack('V', substr($bytes, 4, 4)), length($bytes), "JDoc vector $name total_len matches bytes");
	is(unpack('V', substr($bytes, 8, 4)), 36, "JDoc vector $name root_offset is 36");
	my $key_count = unpack('V', substr($bytes, 12, 4));
	my $keys_offset = unpack('V', substr($bytes, 16, 4));
	if ($key_count == 0) {
		is($keys_offset, 0, "JDoc vector $name has no key table");
	}
	else {
		cmp_ok($keys_offset, '>', 36, "JDoc vector $name key table follows the root");
		cmp_ok($keys_offset, '<', length($bytes), "JDoc vector $name key table is in bounds");
	}
	like($doc_text, qr/\Q$vector->{'hex'}\E/, "format doc prints the canonical hex for $name");
}

done_testing();
