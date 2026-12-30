#!/usr/bin/perl
# tests-for: engine/crates/jawnql-types/src/lib.rs engine/crates/jawnql-codec/src/jdoc.rs engine/crates/jawnql-codec/src/jdoc_ops.rs engine/crates/jawnql-codec/Cargo.toml docs/jawnql-format.md t/fixtures/jawnql-jdoc-json1.json
# covers:    the slice 6b JDoc value/codec landing (job 00000719, docs/jawnql.md
#            decisions 22/23, docs/jawnql-format.md section 12): the canonical
#            JDoc v1 codec API in jawnql-codec::jdoc (header/tag constants,
#            encode/decode, offsets and partial path reads, key table and overflow
#            table, JdocLimits with JDOC_MALFORMED/JDOC_LIMIT, canonical SHA-256
#            hash, JSON text edge and the four section 12.6 vectors) and the simple
#            path API in jawnql-types (Decimal/Uuid/Time value variants, path
#            parser, doc_get/doc_exists/doc_keys/doc_array_each/doc_set).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $types = "$root/engine/crates/jawnql-types/src/lib.rs";
my $jdoc = "$root/engine/crates/jawnql-codec/src/jdoc.rs";
my $codec_toml = "$root/engine/crates/jawnql-codec/Cargo.toml";
my $codec_lib = "$root/engine/crates/jawnql-codec/src/lib.rs";
my $format_doc = "$root/docs/jawnql-format.md";
my $vectors_file = "$root/t/fixtures/jawnql-jdoc-vectors.json";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $types_text = slurp($types);
my $jdoc_text = slurp($jdoc);
my $codec_toml_text = slurp($codec_toml);
my $codec_lib_text = slurp($codec_lib);
my $doc_text = slurp($format_doc);

# --- manifest and module wiring ---------------------------------------------

like($codec_toml_text, qr/^sha2 = "0\.10"$/m, 'jawnql-codec depends on sha2 for the canonical document hash');
like($codec_lib_text, qr/^pub mod jdoc;$/m, 'jawnql-codec exposes the jdoc module');

# --- JDoc v1 constants match docs/jawnql-format.md section 12 ----------------

my %constants = (
	'pub const MAGIC: [u8; 2] = *b"JD";'            => 'magic JD',
	'pub const VERSION: u8 = 1;'                          => 'version 1',
	'pub const HEADER_LEN: usize = 36;'                   => '36-byte header',
	'pub const ROOT_OFFSET: u32 = HEADER_LEN as u32;'     => 'root offset',
	'pub const FLAG_CANONICAL: u8 = 0x01;'                => 'canonical flag',
	'pub const FLAG_HAS_OVERFLOW: u8 = 0x02;'             => 'has-overflow flag',
	'pub const TAG_NULL: u8 = 0x00;'                      => 'null tag 0x00',
	'pub const TAG_FALSE: u8 = 0x01;'                     => 'false tag 0x01',
	'pub const TAG_TRUE: u8 = 0x02;'                      => 'true tag 0x02',
	'pub const TAG_INT: u8 = 0x03;'                       => 'int tag 0x03',
	'pub const TAG_FLOAT: u8 = 0x04;'                     => 'float tag 0x04',
	'pub const TAG_DECIMAL: u8 = 0x05;'                   => 'decimal tag 0x05',
	'pub const TAG_STRING: u8 = 0x06;'                    => 'string tag 0x06',
	'pub const TAG_BYTES: u8 = 0x07;'                     => 'bytes tag 0x07',
	'pub const TAG_UUID: u8 = 0x08;'                      => 'uuid tag 0x08',
	'pub const TAG_TIME: u8 = 0x09;'                      => 'time tag 0x09',
	'pub const TAG_ARRAY: u8 = 0x0A;'                     => 'array tag 0x0A',
	'pub const TAG_OBJECT: u8 = 0x0B;'                    => 'object tag 0x0B',
	'pub const TAG_OFFPAGE_STRING: u8 = 0x86;'            => 'off-page string tag 0x86',
	'pub const TAG_OFFPAGE_BYTES: u8 = 0x87;'             => 'off-page bytes tag 0x87',
	'pub const OVERFLOW_ENTRY_LEN: usize = 24;'           => '24-byte overflow entry',
	'pub const MAX_INLINE_LEN: usize = 65_535;'           => '65535-byte inline cap',
	'pub const CONTAINER_HEADER_LEN: usize = 9;'          => '9-byte container header',
);
for my $needle (sort keys %constants) {
	like($jdoc_text, qr/\Q$needle\E/, "jdoc.rs pins $constants{$needle}");
}

# --- codec API surface -------------------------------------------------------

like($jdoc_text, qr/pub fn encode_document\(value: &Value\)/, 'canonical encode_document is exposed');
like($jdoc_text, qr/pub fn encode_document_with<F>/, 'encode_document_with offers off-page placement');
like($jdoc_text, qr/pub fn decode_document\(bytes: &\[u8\]\)/, 'decode_document is exposed');
like($jdoc_text, qr/pub fn decode_document_with\(/, 'decode_document_with takes limits and a resolver');
like($jdoc_text, qr/pub fn canonical_hash\(/, 'canonical_hash over the canonical bytes is exposed');
like($jdoc_text, qr/pub fn to_json_text\(/, 'legacy JSON text edge is exposed');
like($jdoc_text, qr/pub struct JdocLimits \{/, 'JdocLimits is defined');
like($jdoc_text, qr/max_document_bytes: 64 \* 1024 \* 1024,/, 'default document limit is 64 MiB');
like($jdoc_text, qr/max_depth: 64,/, 'default nesting depth limit is 64');
like($jdoc_text, qr/max_keys_per_object: 100_000,/, 'default object key limit is 100000');
like($jdoc_text, qr/max_inline_len: MAX_INLINE_LEN,/, 'default inline limit is 65535');
like($jdoc_text, qr/JDOC_MALFORMED/, 'JDOC_MALFORMED stable error code');
like($jdoc_text, qr/JDOC_LIMIT/, 'JDOC_LIMIT stable error code');
like($jdoc_text, qr/pub struct OverflowRef \{/, 'OverflowRef matches the 24-byte entry');
like($jdoc_text, qr/pub trait OverflowResolver/, 'OverflowResolver resolves off-page values lazily');
like($jdoc_text, qr/pub enum OverflowKind/, 'OverflowKind names string/bytes placement');
like($jdoc_text, qr/pub struct EncodeOptions \{/, 'EncodeOptions carries limits and key_dict_id');
like($jdoc_text, qr/pub key_dict_id: u64,/, 'key_dict_id is carried in the header');
like($jdoc_text, qr/pub fn open\(bytes: &'a \[u8\], limits: &JdocLimits\)/, 'Jdoc::open validates structure');
like($jdoc_text, qr/pub fn get_path\(/, 'Jdoc::get_path performs offset-walking partial reads');
like($jdoc_text, qr/pub fn get\(/, 'Jdoc::get walks parsed path segments');
like($jdoc_text, qr/pub fn to_value\(/, 'Jdoc::to_value decodes the whole document');
like($jdoc_text, qr/pub fn canonical_hash\(&self\) -> \[u8; 32\]/, 'Jdoc::canonical_hash is SHA-256 over the bytes');
like($jdoc_text, qr/fn locate\(/, 'locate walks the entry tables without decoding siblings');
like($jdoc_text, qr/total_len \{total_len\} does not match/, 'total_len is checked against the bytes');
like($jdoc_text, qr/key table is not strictly ascending/, 'key table order is checked');
like($jdoc_text, qr/entries are not contiguous in canonical order/, 'child records are contiguous canonically');
like($jdoc_text, qr/non-canonical varint/, 'canonical varints are enforced');
like($jdoc_text, qr/non-canonical decimal/, 'canonical decimals are enforced');
like($jdoc_text, qr/non-canonical negative zero float/, 'negative zero floats are rejected');
like($jdoc_text, qr/unknown JDoc value tag/, 'unknown tags are malformed');
like($jdoc_text, qr/off-page value requires an overflow resolver/, 'off-page read without a resolver errors');

# --- the section 12.6 vectors are asserted in the codec tests ----------------

my $vectors_text = slurp($vectors_file);
my @hexes = $vectors_text =~ /"hex":\s*"([0-9a-f]+)"/g;
cmp_ok(scalar(@hexes), '>=', 4, 'the vector fixture has at least four JDoc vectors');
for my $hex (@hexes) {
	like($jdoc_text, qr/\Q$hex\E/, "jdoc.rs asserts the canonical vector $hex");
}

# --- simple path API in jawnql-types ----------------------------------------

like($types_text, qr/pub struct Decimal \{/, 'jawnql-types defines Decimal');
like($types_text, qr/pub fn canonical\(mut scale: u8, mut negative: bool, mut magnitude: u128\)/, 'Decimal canonicalization exists');
like($types_text, qr/Decimal\(Decimal\),/, 'Value has the Decimal variant (JDoc 0x05)');
like($types_text, qr/Uuid\(\[u8; 16\]\),/, 'Value has the Uuid variant (JDoc 0x08)');
like($types_text, qr/Time\(i64\),/, 'Value has the Time variant (JDoc 0x09)');
like($types_text, qr/pub fn doc_get\(&self, path: &str\) -> Option<&Value>/, 'doc_get reads a path');
like($types_text, qr/pub fn doc_exists\(&self, path: &str\) -> bool/, 'doc_exists tests a path');
like($types_text, qr/pub fn doc_keys\(&self\) -> Option<Vec<&str>>/, 'doc_keys lists object keys');
like($types_text, qr/pub fn doc_keys_at\(&self, path: &str\)/, 'doc_keys_at lists keys at a path');
like($types_text, qr/pub fn doc_array_each\(&self\)/, 'doc_array_each iterates arrays');
like($types_text, qr/pub fn doc_array_each_at\(&self, path: &str\)/, 'doc_array_each_at iterates the array at a path');
like($types_text, qr/pub fn doc_set\(&mut self, path: &str, value: Value\)/, 'doc_set updates or inserts a path');
like($types_text, qr/pub fn parse_path\(path: &str\) -> Result<Vec<PathSegment>, PathError>/, 'path parser is exposed');
like($types_text, qr/pub enum PathSegment \{/, 'PathSegment names Key and Index');
like($types_text, qr/PathError::NotContainer/, 'non-container path steps error');
like($types_text, qr/PathError::IndexOutOfRange/, 'array index past the end errors');
like($types_text, qr/EMPTY_VALUES\.iter\(\)/, 'non-array iteration returns an empty iterator');

# --- JDoc-side helpers: path-index keys, JSON1 over documents, removal ------

like($types_text, qr/pub fn doc_index_value\(&self, path: &str\) -> Value/, 'doc_index_value extracts a single index key');
like($types_text, qr/pub fn doc_compound_key\(/, 'doc_compound_key builds a compound key');
like($types_text, qr/pub fn doc_multikey_values\(/, 'doc_multikey_values does array multi-key extraction');
like($types_text, qr/pub fn doc_index_entries\(/, 'doc_index_entries builds single/compound/multi-key entries');
like($types_text, qr/pub fn doc_remove\(/, 'doc_remove removes a key or array element');

my $ops_text = slurp("$root/engine/crates/jawnql-codec/src/jdoc_ops.rs");
like($codec_lib_text, qr/^pub mod jdoc_ops;$/m, 'jawnql-codec exposes the jdoc_ops module');
like($ops_text, qr/pub fn from_json_text\(/, 'from_json_text parses the JSON text edge');
like($ops_text, qr/pub fn from_json_text_with\(/, 'from_json_text_with takes limits');
like($ops_text, qr/pub fn encode_index_key\(/, 'encode_index_key encodes typed index keys');
like($ops_text, qr/pub fn compare_values\(/, 'compare_values gives canonical value ordering');
like($ops_text, qr/pub fn compare_index_keys\(/, 'compare_index_keys orders compound keys');
like($ops_text, qr/pub fn index_keys_equal\(/, 'index_keys_equal is canonical key equality');
like($ops_text, qr/pub fn json_extract\(/, 'json_extract over documents');
like($ops_text, qr/pub fn json_extract_many\(/, 'json_extract_many over documents');
like($ops_text, qr/pub fn json_type\(/, 'json_type over documents');
like($ops_text, qr/pub fn json_array_length\(/, 'json_array_length over documents');
like($ops_text, qr/pub fn json_each\(/, 'json_each over documents');
like($ops_text, qr/pub fn json_object\(/, 'json_object returns a canonical object');
like($ops_text, qr/pub fn json_array\(/, 'json_array builds an array');
like($ops_text, qr/pub fn json_valid_text\(/, 'json_valid_text validates legacy JSON text');
like($ops_text, qr/pub fn json_type_name\(/, 'json_type_name names JSON types');
like($ops_text, qr/pub struct JsonEachRow \{/, 'JsonEachRow carries key/value/type/atom/fullkey/path');
like($ops_text, qr/out\.push\(0x0A\);/, 'an array/object index key embeds JDoc bytes under tag 0x0A');
like($ops_text, qr/jawnql-jdoc-json1\.json/, 'the crate tests read the SQLite JSON1 fixture');
my $json1 = slurp("$root/t/fixtures/jawnql-jdoc-json1.json");
like($json1, qr/"schema": "jawnql-jdoc-json1\/1"/, 'JSON1 fixture has the schema tag');
like($json1, qr/"each":/, 'JSON1 fixture records json_each rows');
like($json1, qr/"extract":/, 'JSON1 fixture records json_extract cases');
like($json1, qr/"valid":/, 'JSON1 fixture records json_valid cases');

# --- the format doc records the implementation notes ------------------------

like($doc_text, qr/## 12\.7 JDoc codec implementation \(slice 6b\)/, 'format doc has the slice 6b implementation notes');
like($doc_text, qr/`jawnql_types::Value`/, 'format doc names the value model');
like($doc_text, qr/`jawnql_codec::jdoc`/, 'format doc names the codec module');
like($doc_text, qr/doc_get\(path\)/, 'format doc names the simple path API');
like($doc_text, qr/JdocLimits/, 'format doc names the decode limits');
like($doc_text, qr/key_dict_id/, 'format doc explains key_dict_id');
like($doc_text, qr/Remaining for slice 6b \(job 00000719\)/, 'format doc names the slice 6b remainder');
like($doc_text, qr/JSON text edge \(`from_json_text`\)/, 'format doc records the JSON text edge');
like($doc_text, qr/Path-index keys/, 'format doc records the path-index key helpers');
like($doc_text, qr/JSON1 over documents/, 'format doc records the JSON1 helpers');
like($doc_text, qr/jawnql-jdoc-json1\.json/, 'format doc names the JSON1 fixture');

done_testing();
