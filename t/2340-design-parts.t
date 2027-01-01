# tests-for: lib/JawnOS/Domain/Design/Parts.pm lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm lib/JawnOS/Domain/Loader.pm public/js/manager/design/05_library.js database/schema.sql docs/design-roadmap.md
# covers:    Slice 6: the Design part library (provenance per field, unknown is not zero),
#            the starter packs, spec capture from a URL/text/photo into a quote-carrying
#            candidate, review acceptance, the parts table, a changed part marking the
#            design's analyses stale, and the thin library panel.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Design/Parts.pm";

package FakeResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
package FakeController;
sub new {
	my ($class, %params) = @_;
	return bless { params => \%params, rendered => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{params}{$name};
}
sub render {
	my ($self, %args) = @_;
	$self->{rendered} = \%args;
	return;
}
package main;

# --- the parts table in memory ------------------------------------------------
my @COLS = qw(uuid category manufacturer mpn description photo parameters interfaces footprint cost provenance source revision source_date data server_time device ost);
my %PARTS;
my %CACHE;
my $UUID_N = 0;
my @STALE_CALLS;
my $stale_doc;

$subs::device = 'dev';
local *subs::rightNow = sub { return 5000 };
local *subs::random_string_creator = sub { $UUID_N++; return 'part-uuid-' . $UUID_N };
local *subs::url_public_http_ok = sub { my ($url) = @_; return ($url =~ m{\Ahttps://example\.com/}) ? 1 : 0 };
local *subs::cache_get = sub {
	my ($p) = @_;
	my $key = $p->{'app'} . '|' . $p->{'context'} . '|' . $p->{'subcontext'};
	return $CACHE{$key};
};
local *subs::cache_set = sub {
	my ($p, $value) = @_;
	my $key = $p->{'app'} . '|' . $p->{'context'} . '|' . $p->{'subcontext'};
	$CACHE{$key} = $value;
	return 1;
};
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /^\s*insert or replace into parts/) {
		my %row;
		@row{@COLS} = @args;
		$PARTS{$row{'uuid'}} = \%row;
		return FakeResult->new([]);
	}
	if ($sql =~ /^\s*select \* from parts where uuid = \?/) {
		my $row = $PARTS{$args[0]};
		return FakeResult->new($row ? [ { %{$row} } ] : []);
	}
	if ($sql =~ /^\s*select \* from parts where category = \?/) {
		return FakeResult->new([ map { { %{$PARTS{$_}} } } grep { ($PARTS{$_}{'category'} // '') eq $args[0] } sort keys %PARTS ]);
	}
	if ($sql =~ /^\s*select \* from parts where mpn like \?/) {
		my $q = lc($args[0] // '');
		$q =~ s/%//g;
		return FakeResult->new([ map { { %{$PARTS{$_}} } } grep {
			index(lc($PARTS{$_}{'mpn'} // ''), $q) >= 0 || index(lc($PARTS{$_}{'description'} // ''), $q) >= 0 || index(lc($PARTS{$_}{'manufacturer'} // ''), $q) >= 0
		} sort keys %PARTS ]);
	}
	if ($sql =~ /^\s*select \* from parts order by/) {
		return FakeResult->new([ map { { %{$PARTS{$_}} } } sort keys %PARTS ]);
	}
	return FakeResult->new([]);
};

# --- a blank part and the field list ------------------------------------------
my $blank = subs::design_part_blank();
ok($blank->{'uuid'}, 'a blank part has a uuid');
is($blank->{'parameters'} && ref $blank->{'parameters'}, 'HASH', 'with an empty parameters hash');
is_deeply($blank->{'provenance'}, {}, 'and no provenance until something is stated');
my $unknown = subs::design_part_fields_unknown({ mpn => 1, voltage => 1 });
is($unknown->{'mpn'}{'provenance'}, 'unknown', 'an unstated field is unknown');
is($unknown->{'mpn'}{'value'}, undef, 'unknown is not zero or an empty value');

# --- starter packs ------------------------------------------------------------
my $packs = subs::design_parts_starter_packs();
my @pack_ids = map { $_->{'id'} } @{$packs};
is_deeply(\@pack_ids, [qw(passives connectors beams fabric ebike)], 'small starter packs ship');
my $starter_parts = 0;
my $datasheet_starter = 0;
for my $pack (@{$packs}) {
	for my $part (@{ $pack->{'parts'} || [] }) {
		$starter_parts++;
		for my $prov (values %{ $part->{'provenance'} || {} }) {
			$datasheet_starter++ if ($prov->{'kind'} // '') eq 'datasheet';
		}
		my $check = subs::design_part_provenance_validate($part);
		ok($check->{'ok'}, "starter part " . ($part->{'mpn'} || '') . " validates") or diag join('; ', @{ $check->{'errors'} });
	}
}
ok($starter_parts >= 10, 'the starter packs carry parts');
is($datasheet_starter, 0, 'no shipped starter pretends to be a datasheet');

# --- provenance validation ----------------------------------------------------
my $no_quote = {
	mpn => 'AB-1', parameters => { voltage => { value => 12, unit => 'V' } },
	provenance => { mpn => { kind => 'datasheet', source => 'https://example.com/p.pdf' }, voltage => { kind => 'datasheet', source => 'https://example.com/p.pdf', quote => 'Voltage: 12 V', page => 2 } }
};
my $nq = subs::design_part_provenance_validate($no_quote);
ok(!$nq->{'ok'}, 'a datasheet value without a quote is refused');
like(join(' ', @{ $nq->{'errors'} }), qr/mpn.*quote/, 'and the error names the field and the quote');

my $guess_as_data = {
	mpn => 'AB-2',
	provenance => { mpn => { kind => 'datasheet', quote => 'MPN: AB-2', source => 'x', guessed => 1 } }
};
ok(!subs::design_part_provenance_validate($guess_as_data)->{'ok'}, 'a guessed value may not claim datasheet');

my $unknown_with_value = {
	mpn => 'AB-3',
	provenance => { mpn => { kind => 'unknown' } }
};
ok(!subs::design_part_provenance_validate($unknown_with_value)->{'ok'}, 'an unknown field carrying a value is refused');

my $measured_no_source = { mpn => 'AB-4', provenance => { mpn => { kind => 'measured' } } };
ok(!subs::design_part_provenance_validate($measured_no_source)->{'ok'}, 'a measured value needs its source');

my $no_prov = { mpn => 'AB-5' };
ok(!subs::design_part_provenance_validate($no_prov)->{'ok'}, 'a field with no provenance is refused');

my $good_part = {
	mpn => 'AB-6', parameters => { length => { value => 20, unit => 'mm' } },
	provenance => {
		mpn => { kind => 'datasheet', quote => 'MPN: AB-6', source => 'https://example.com/a.pdf', page => 1 },
		length => { kind => 'datasheet', quote => 'Length: 20 mm', source => 'https://example.com/a.pdf', page => 1 }
	}
};
ok(subs::design_part_provenance_validate($good_part)->{'ok'}, 'a quoted datasheet part validates');

# --- text capture into a candidate --------------------------------------------
my $text = "Manufacturer: Acme\nMPN: WB-100\nDescription: 10k resistor\nVoltage: 12 V\nResistance: 10k ohm\n";
my $capture = subs::design_part_spec_text($text, source => 'datasheet.txt', revision => 'rev B', date => 4000);
ok($capture->{'ok'}, 'text capture builds a candidate');
my $cand = $capture->{'candidate'};
is($cand->{'fields'}{'mpn'}, 'WB-100', 'the MPN is read from its line');
is($cand->{'parameters'}{'voltage'}{'value'}, '12 V', 'a parameter value is kept');
is($cand->{'provenance'}{'mpn'}{'kind'}, 'datasheet', 'a stated field is a datasheet value');
is($cand->{'provenance'}{'mpn'}{'quote'}, 'MPN: WB-100', 'with the whole line as its quote');
is($cand->{'provenance'}{'mpn'}{'page'}, 1, 'and a page');
is($cand->{'provenance'}{'weight'}{'kind'}, 'unknown', 'an unstated field stays unknown');
ok(!exists $cand->{'fields'}{'weight'}, 'and carries no value');
ok($capture->{'candidate_ok'}{'ok'}, 'the candidate validates') or diag join('; ', @{ $capture->{'candidate_ok'}{'errors'} });

my $no_quote_cand = subs::design_part_candidate(fields => { mpn => { value => 'X', kind => 'datasheet', source => 'x' } });
ok(!subs::design_part_candidate_validate($no_quote_cand)->{'ok'}, 'a candidate field without a quote is refused');
my $guessed_cand = subs::design_part_candidate(fields => { mpn => { value => 'X', kind => 'guessed', source => 'x' } });
ok(!subs::design_part_candidate_validate($guessed_cand)->{'ok'}, 'a guessed candidate field needs review');

# --- guarded URL capture and the cache ----------------------------------------
ok(!subs::design_part_spec_url('http://127.0.0.1/spec.pdf')->{'ok'}, 'a loopback URL is refused');
ok(!subs::design_part_spec_url('file:///etc/passwd')->{'ok'}, 'a file URL is refused');
is(subs::design_part_spec_url('http://127.0.0.1/spec.pdf')->{'error'}, 'url_not_public', 'the refusal names the public-address rule');

my $fetches = 0;
my $url_ok = subs::design_part_spec_url('https://example.com/spec.pdf', fetch => sub {
	$fetches++;
	return { text => "Manufacturer: Example Co\nMPN: EX-9\nVoltage: 24 V\n" };
});
ok($url_ok->{'ok'}, 'a public URL is fetched');
is($url_ok->{'cached'}, 0, 'the first read is a fetch');
is($fetches, 1, 'it fetched once');
my $url_cached = subs::design_part_spec_url('https://example.com/spec.pdf', fetch => sub { die "must not fetch again\n" });
ok($url_cached->{'ok'}, 'a second read answers from the cache');
is($url_cached->{'cached'}, 1, 'and says it came from the cache');
is($fetches, 1, 'no second fetch happened');
my $url_cand = subs::design_part_spec_text($url_ok->{'text'}, source => $url_ok->{'url'});
is($url_cand->{'candidate'}{'provenance'}{'manufacturer'}{'source'}, 'https://example.com/spec.pdf', 'the candidate source is the URL');

# --- photo capture through the vision role ------------------------------------
my $no_vision = subs::design_part_spec_photo('data:image/png;base64,AAAA');
ok(!$no_vision->{'ok'}, 'a label photo without a vision role is refused');
is($no_vision->{'error'}, 'vision_unavailable', 'and says the vision role is not configured');
my $photo = subs::design_part_spec_photo('data:image/png;base64,AAAA', vision => sub {
	return { mpn => { value => 'PH-7', quote => 'MPN PH-7', page => 1 }, voltage => { value => '5 V', quote => '5V', page => 1 } };
});
ok($photo->{'ok'}, 'a vision read returns a candidate');
is($photo->{'candidate'}{'fields'}{'mpn'}, 'PH-7', 'with the read value');
is($photo->{'candidate_ok'}{'ok'}, 1, 'and the candidate carries the quotes the review needs');

# --- the library dispatcher's candidate_photo op (the panel's label photo) ----
my $h_photo_ok = subs::design_parts_handle({
	op => 'candidate_photo', photo => 'data:image/png;base64,AAAA',
	mock_reply => '{"mpn":{"value":"PH-9","quote":"MPN PH-9","page":1},"voltage":{"value":"9 V","quote":"9V","page":1}}'
});
ok($h_photo_ok->{'ok'}, 'the library dispatcher captures a label photo through the vision role');
is($h_photo_ok->{'candidate'}{'fields'}{'mpn'}, 'PH-9', 'the photo candidate carries the read MPN');
like($h_photo_ok->{'candidate'}{'provenance'}{'mpn'}{'quote'} // '', qr/MPN PH-9/, 'with its quote');
is($h_photo_ok->{'candidate_ok'}{'ok'}, 1, 'and validates for review');
my $h_photo_none = subs::design_parts_handle({ op => 'candidate_photo', photo => '' });
ok(!$h_photo_none->{'ok'}, 'a photo capture without a photo is refused');
is($h_photo_none->{'error'}, 'no_photo', 'and says a photo is needed');
my $h_photo_bad = subs::design_parts_handle({ op => 'candidate_photo', photo => 'data:image/png;base64,AAAA', mock_reply => 'not json at all' });
ok(!$h_photo_bad->{'ok'}, 'an unreadable vision reply is refused');
is($h_photo_bad->{'error'}, 'vision_failed', 'as vision_failed');
my $h_photo_caller = subs::design_parts_handle({
	op => 'candidate_photo', photo => 'data:image/png;base64,AAAA',
	caller => sub {
		my ($role, $messages, $extra) = @_;
		is(ref $messages eq 'ARRAY' ? scalar(@$messages) : 0, 2, 'the caller sees the system and user messages');
		return "```json\n{\"mpn\":{\"value\":\"PH-10\",\"quote\":\"PH-10\",\"page\":1}}\n```";
	}
});
ok($h_photo_caller->{'ok'}, 'a caller sub answers the photo capture');
is($h_photo_caller->{'candidate'}{'fields'}{'mpn'}, 'PH-10', 'and a fenced Python-style reply is still read');

# --- accept the candidate into the saved library -------------------------------
my $accepted = subs::design_part_candidate_accept($cand, review => {
	description => { value => '10k resistor 1/4W', provenance => { kind => 'guessed', source => 'person review' } },
	weight => { discard => 1 }
});
ok($accepted->{'ok'}, 'a reviewed candidate is accepted and saved') or diag join('; ', @{ $accepted->{'errors'} || [] });
my $saved = $accepted->{'part'};
ok($saved->{'uuid'}, 'the saved part has a uuid');
is($saved->{'mpn'}, 'WB-100', 'the library holds its MPN');
is($saved->{'source'}{'url'}, 'datasheet.txt', 'the source is saved with the part');
is($saved->{'revision'}, 'rev B', 'the revision is saved with the part');
is($saved->{'source_date'}, 4000, 'the source date is saved');
is($saved->{'provenance'}{'mpn'}{'quote'}, 'MPN: WB-100', 'the provenance quote rides the saved part');

my $bad_accept = subs::design_part_candidate_accept($no_quote_cand);
ok(!$bad_accept->{'ok'}, 'an unquoted candidate is refused at accept');

my $fetched_part = subs::design_part_get($saved->{'uuid'});
is($fetched_part->{'mpn'}, 'WB-100', 'design_part_get reads the saved part');
is($fetched_part->{'parameters'}{'voltage'}{'unit'}, 'V', 'the parameters decode from the row');
my $listed = subs::design_part_list();
is(scalar @{$listed}, 1, 'design_part_list lists the saved part');
my $searched = subs::design_part_list(query => 'wb-100');
is(scalar @{$searched}, 1, 'a query finds the part by MPN');
is(scalar @{ subs::design_part_list(category => 'nope') }, 0, 'a category filter excludes it');

my $refused_save = subs::design_part_save($no_quote);
ok(!$refused_save->{'ok'}, 'design_part_save refuses a datasheet without a quote');
is($refused_save->{'error'}, 'provenance', 'with a provenance error');
is(scalar @{ subs::design_part_list() }, 1, 'and the refused part is not stored');

# --- the BOM reads library parts ----------------------------------------------
my $bom_doc = { entities => [
	{ type => 'component', id => 'c1', props => { part_uuid => $saved->{'uuid'}, qty => 2 } },
	{ type => 'component', id => 'c2', props => { part_uuid => $saved->{'uuid'}, qty => 1 } },
	{ type => 'component', id => 'c3', props => { part_uuid => 'missing-part' } }
] };
my $bom = subs::design_part_bom($bom_doc);
is(scalar @{ $bom->{'rows'} }, 2, 'the BOM rolls up each referenced part once');
my ($row) = grep { $_->{'part_uuid'} eq $saved->{'uuid'} } @{ $bom->{'rows'} };
is($row->{'quantity'}, 3, 'and sums the entity quantities');
is($row->{'mpn'}, 'WB-100', 'with the library MPN');
is($row->{'found'}, 1, 'and marks the part found');
my ($missing) = grep { $_->{'part_uuid'} eq 'missing-part' } @{ $bom->{'rows'} };
is($missing->{'found'}, 0, 'a missing part is listed as not found');

# --- a changed part marks analyses stale ---------------------------------------
$stale_doc = { version => 1, params => {}, derived => { a1 => { outputs => { mass => { value => 1, unit => 'kg' } } } } };
local *subs::design_load = sub { my ($uuid) = @_; return { session => { uuid => $uuid }, document => $stale_doc } };
local *subs::design_save = sub { my ($uuid, $doc) = @_; $stale_doc = $doc; return { session => { uuid => $uuid, design => $doc }, document => $doc } };
local *subs::design_analysis_stale = sub {
	my ($doc, $id, %opt) = @_;
	push @STALE_CALLS, { id => $id, reason => $opt{'reason'} };
	$doc->{'derived'}{'a1'}{'stale'} = 1;
	return { ok => 1, stale => [ 'a1' ], document => $doc };
};
my $marked = subs::design_part_analyses_stale($saved->{'uuid'}, 'sess-1');
ok($marked->{'ok'}, 'a changed part marks the design analyses stale');
is_deeply($marked->{'stale'}, [ 'a1' ], 'and names the stale analyses');
like($STALE_CALLS[-1]{'reason'}, qr/WB-100/, 'the stale reason names the changed part');
is($marked->{'document'}{'derived'}{'a1'}{'stale'}, 1, 'the design document keeps the stale flag');

# --- the library dispatcher ---------------------------------------------------
my $h_starters = subs::design_parts_handle({ op => 'starters' });
ok($h_starters->{'ok'} && scalar @{ $h_starters->{'packs'} } == 5, 'the handler lists the starter packs');
my $h_list = subs::design_parts_handle({ op => 'list' });
is(scalar @{ $h_list->{'parts'} }, 1, 'the handler lists the library');
my $h_get = subs::design_parts_handle({ op => 'get', uuid => $saved->{'uuid'} });
is($h_get->{'part'}{'mpn'}, 'WB-100', 'the handler gets a part');
my $h_cand = subs::design_parts_handle({ op => 'candidate_text', text => "MPN: H-1\n", source => 'note' });
ok($h_cand->{'ok'} && $h_cand->{'candidate'}{'fields'}{'mpn'} eq 'H-1', 'the handler reads candidate text');
my $h_bad = subs::design_parts_handle({ op => 'nonsense' });
ok(!$h_bad->{'ok'}, 'an unknown library op is refused');

# --- the schema, the loader map and the roadmap -------------------------------
my $schema = read_file("$root/database/schema.sql");
like($schema, qr/CREATE TABLE IF NOT EXISTS "parts" \(/, 'the parts table is in schema.sql');
like($schema, qr/"parts" \([^;]*provenance DOCUMENT/s, 'with a provenance column');
like($schema, qr/"parts" \([^;]*server_time VARCHAR\(500\)/s, 'and server_time so it is a synced table');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Design::Parts' for qw\([^)]*\bdesign_parts_handle\b/, 'the loader maps the parts helpers');
my $parts_src = read_file("$root/lib/JawnOS/Domain/Design/Parts.pm");
my @subs_in_file = ($parts_src =~ /^\s*sub\s+([A-Za-z_]\w*)/mg);
my @unmapped = grep { $loader !~ /\b\Q$_\E\b.*\);\s*$/m || $loader !~ /\b\Q$_\E\b/s } @subs_in_file;
my ($parts_names) = ($loader =~ /'JawnOS::Domain::Design::Parts' for qw\(([^)]*)\)/);
my %mapped = map { $_ => 1 } split ' ', ($parts_names // '');
my @missing = grep { !$mapped{$_} } @subs_in_file;
is_deeply(\@missing, [], 'every Design::Parts sub (including private helpers) is in the loader row');

my $roadmap = read_file("$root/docs/design-roadmap.md");
like($roadmap, qr/Part library and spec capture/, 'the roadmap names the part library slice');

# --- the library panel JS -----------------------------------------------------
my $js = read_file("$root/public/js/manager/design/05_library.js");
like($js, qr{url: '/manager/design/library'}, 'the panel posts to the library route');
like($js, qr/data: \{ request: JSON\.stringify\(req\) \}/, 'the request is JSON in the form param request');
for my $op (qw(list starters candidate_text candidate_url candidate_photo candidate_accept get provenance_validate bom)) {
	like($js, qr/designLibraryPost\('\Q$op\E'/, "the panel uses the $op op");
}
like($js, qr/function designLibraryRenderCandidate/, 'it renders the candidate review sheet');
like($js, qr/designLibraryProvenanceText/, 'every candidate field shows its provenance and quote');
like($js, qr/designT\('Unknown'\)/, 'an unstated field is shown as Unknown');
like($js, qr/class="button design_library_accept hover"/, 'the review offers Accept part');
like($js, qr/\.on\('click', '\.design_library_accept'/, 'with a click handler');
like($js, qr/function designLibraryRenderBom/, 'it renders the bill of materials');
for my $control (qw(
	design_library_refresh design_library_capture_url design_library_capture_text design_library_capture_photo
	design_library_accept design_library_discard design_library_get design_library_provenance_check design_library_bom
)) {
	like($js, qr/\.on\('click',\s*'\.\Q$control\E'/, "the $control control has a click handler");
}

# --- the library route and controller action (live smoke fix) -----------------
require "$root/lib/JawnOS/Controller/manager_design.pm";
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
like($routes, qr/\[44907, 'post', '\/manager\/design\/library', 'action_44907'\]/, 'the library route is registered as POST /manager/design/library action_44907');
like($controller, qr/\bsub\s+action_44907\b/, 'the controller defines action_44907');
my ($library_action) = $controller =~ /(sub\s+action_44907\b.*?\n\})/s;
ok(defined $library_action, 'the library action body is readable');
like($library_action // '', qr/&subs::design_parts_handle\(\$req\)/, 'action_44907 calls &subs::design_parts_handle($req) directly (AUTOLOAD loads it)');
unlike($library_action // '', qr/defined\s*\(\s*&subs::design_parts_handle\s*\)/, 'action_44907 has no dead defined-& guard');
unlike($library_action // '', qr/library_unavailable/, 'action_44907 does not answer library_unavailable');

my $fc_starters = FakeController->new(request => { op => 'starters' });
Manager::action_44907($fc_starters);
my $starters_out = $fc_starters->{rendered} ? $fc_starters->{rendered}{json} : undef;
ok(ref $starters_out eq 'HASH', 'POST /manager/design/library starters renders JSON');
ok($starters_out->{ok}, 'the library route answers ok => 1 for starters');
is($starters_out->{error}, undef, 'the library route does not answer a dead-route error');
is(scalar @{ $starters_out->{packs} || [] }, 5, 'the library route returns the five starter packs');

my $fc_list = FakeController->new(request => { op => 'list' });
Manager::action_44907($fc_list);
my $list_out = $fc_list->{rendered} ? $fc_list->{rendered}{json} : undef;
ok(ref $list_out eq 'HASH' && $list_out->{ok}, 'the library route answers ok => 1 for list');
is(scalar @{ $list_out->{parts} || [] }, 1, 'the library route returns the saved library list');

my $fc_get = FakeController->new(request => { op => 'get', uuid => $saved->{'uuid'} });
Manager::action_44907($fc_get);
my $get_out = $fc_get->{rendered} ? $fc_get->{rendered}{json} : undef;
ok(ref $get_out eq 'HASH' && $get_out->{ok}, 'the library route answers ok => 1 for get');
is($get_out->{part}{mpn}, 'WB-100', 'the library route returns the handler part for get');

my $fc_text = FakeController->new(op => 'candidate_text', text => "MPN: P-9\n", source => 'note');
Manager::action_44907($fc_text);
my $text_out = $fc_text->{rendered} ? $fc_text->{rendered}{json} : undef;
ok(ref $text_out eq 'HASH' && $text_out->{ok}, 'the library route accepts individual params as well as the request JSON');
is($text_out->{candidate}{fields}{mpn}, 'P-9', 'and reaches the handler candidate_text op');

my $fc_bom = FakeController->new(op => 'bom', document => JSON::PP::encode_json({ entities => [] }));
Manager::action_44907($fc_bom);
my $bom_out = $fc_bom->{rendered} ? $fc_bom->{rendered}{json} : undef;
ok(ref $bom_out eq 'HASH' && $bom_out->{ok}, 'the library route decodes a JSON-string document param for bom');
is_deeply($bom_out->{rows}, [], 'and the empty document answers an empty BOM');

done_testing();
