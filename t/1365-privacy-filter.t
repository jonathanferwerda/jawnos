# tests-for: lib/JawnOS/Domain/PrivacyFilter.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Manager/Part29.pm scripts/privacy_filter.pl docs/privacy-filter.md docs/AGENTS-agents.md docs/AGENTS-facts.md
# covers:    The outbound privacy filter: secrets, personal data, profanity and
#            anatomy placeholders; provider/local policy; reversible tokens and
#            streaming restore; ai_chat_raw filtering the wire payload before a
#            remote provider sees it; the Coding sql tool redacting values; and
#            the scripts/privacy_filter.pl CLI for the outside/Zed agent.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP qw(encode_json decode_json);
use MIME::Base64 qw(encode_base64 decode_base64);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use DBI;
use JawnOSTest;

my $root = root();
local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	privacy_filter_defaults privacy_filter_config privacy_filter_settings
	privacy_filter_policy privacy_filter_start privacy_filter_apply
	privacy_filter_restore privacy_filter_report privacy_filter_outbound
	privacy_filter_text privacy_filter_stream_push privacy_filter_stream_finish
	privacy_filter_stream_reset privacy_filter_column_secret privacy_filter_flush
	privacy_vault_scope_new privacy_vault_scope_valid privacy_vault_status
	privacy_vault_purge privacy_scope_for_thread _pv_file _pv_open _pv_scope_secret
	ai_chat_raw ai_response_text ai_response_reasoning ai_response_parts
	ai_wire_message ai_wire_cache_mark ai_chat_output_budget ai_thinking_level
	ai_provider_slot_acquire ai_model_bucket
);

sub policy {
	my ($provider, $opt) = @_;
	return subs::privacy_filter_policy($provider, 'test', $opt || {});
}

# ---------------------------------------------------------------- defaults
my $def = subs::privacy_filter_defaults();
ok($def->{'enabled'}, 'the filter is on by default');
is($def->{'mode'}, 'remote', 'and applies to remote providers by default');
for my $cat (qw(secret personal profanity anatomy custom sensitive)) {
	ok($def->{'categories'}{$cat}, "default category $cat is on");
}
ok($def->{'restore'}{personal}, 'personal placeholders are restored by default');
ok($def->{'restore'}{anatomy}, 'anatomy placeholders are restored by default');
ok(!$def->{'restore'}{secret}, 'secret placeholders are never restored');
ok(!$def->{'restore'}{profanity}, 'profanity is replaced with a fixed label');

is(subs::privacy_filter_policy('alibaba', '', {})->{'enabled'}, 1,
	'a remote provider is filtered by default');
is(subs::privacy_filter_policy('ollama', '', {})->{'enabled'}, 0,
	'local Ollama is left alone by default');
is(subs::privacy_filter_policy('@Table/qwen', '', {})->{'enabled'}, 1,
	'a peer Ollama is filtered by default');
is(subs::privacy_filter_policy('ollama_remote', '', {})->{'enabled'}, 1,
	'a named peer Ollama provider is filtered by default');
is(subs::privacy_filter_policy('alibaba', '', { privacy_filter => 0 })->{'enabled'}, 0,
	'a call can turn the filter off');
is(subs::privacy_filter_policy('alibaba', '', { privacy_filter => { mode => 'all' } })->{'enabled'}, 1,
	'and a call can override the mode');
is(subs::privacy_filter_policy('ollama', '', { privacy_filter => { mode => 'all' } })->{'enabled'}, 1,
	'mode all filters local providers too');
is(subs::privacy_filter_policy('alibaba', '', { privacy_filter => { categories => { anatomy => 0 } } })->{'categories'}{'anatomy'}, 0,
	'a category can be turned off for one call');
is(subs::privacy_filter_policy('alibaba', '', { privacy_filter => { enabled => 0 } })->{'enabled'}, 0,
	'a call config can disable it');
is(subs::privacy_filter_policy('alibaba', '', { privacy_filter => { providers => { alibaba => { enabled => 0 } } } })->{'enabled'}, 0,
	'a provider override can disable it for that provider');
is(subs::privacy_filter_config('off')->{'enabled'}, 0, 'the string off disables the filter');
is(subs::privacy_filter_config('{"mode":"all"}')->{'mode'}, 'all', 'a JSON setting merges over defaults');
is(subs::privacy_filter_config('{"categories":{"profanity":0}}')->{'categories'}{'profanity'}, 0,
	'a JSON setting can turn one category off');

# ---------------------------------------------------------------- text filter
{
	my $p = policy('alibaba');
	my $state = subs::privacy_filter_start($p);
	my $key = 'api_key=' . 'sk-' . 'abcdefghijklmnopqrstuvwx';
	my $in = 'Email jane@example.com, phone 555-123-4567, 123 Main Street, '
		. 'vagina and fuck, password=hunter2, ' . $key . ', class ass.';
	my $out = subs::privacy_filter_apply($state, $in);
	like($out, qr/\[\[EMAIL_1\]\]/, 'an email becomes a numbered placeholder');
	like($out, qr/\[\[PHONE_1\]\]/, 'a phone number becomes a numeric placeholder');
	like($out, qr/\[\[ADDRESS_1\]\]/, 'a street address becomes an address placeholder');
	like($out, qr/\[\[ANATOMY_1\]\]/, 'an anatomical word becomes an anatomy placeholder');
	like($out, qr/\[expletive\]/, 'profanity becomes a fixed expletive label');
	like($out, qr/password=\[redacted credential\]/, 'a credential assignment is redacted');
	like($out, qr/api_key=\[redacted credential\]/, 'and a known key shape under a label is not doubled');
	unlike($out, qr/jane\@example\.com|555-123-4567|Main Street|vagina|fuck|hunter2|sk-abc/,
		'none of the hidden values survive in the filtered text');
	like($out, qr/class \[\[ANATOMY_2\]\]/, 'a word boundary protects class from ass');

	my $report = subs::privacy_filter_report($state);
	ok($report->{'replaced'} >= 7, 'the report counts replaced values');
	ok($report->{'counts'}{'secret'} >= 2, 'secret count');
	ok($report->{'counts'}{'personal'} >= 3, 'personal count');
	ok($report->{'counts'}{'anatomy'} >= 2, 'anatomy count');
	ok($report->{'counts'}{'profanity'} >= 1, 'profanity count');
	unlike(encode_json($report), qr/jane\@example|hunter2|vagina/, 'the report carries counts, not the hidden values');

	my $restored = subs::privacy_filter_restore($out, $state);
	like($restored, qr/jane\@example\.com/, 'personal placeholders restore locally');
	like($restored, qr/555-123-4567/, 'phones restore too');
	like($restored, qr/vagina/, 'anatomy restores too');
	like($restored, qr/class ass/, 'and the original anatomy words return');
	unlike($restored, qr/hunter2|sk-abc/, 'secrets are not restored');
	like(subs::privacy_filter_restore('x [[ email_1 ]]', $state), qr/jane\@example\.com/,
		'a lowercase, spaced placeholder is still restored');

	my $again = subs::privacy_filter_apply($state, 'second mail jane@example.com');
	like($again, qr/\[\[EMAIL_1\]\]/, 'the same value keeps the same placeholder');
	unlike($again, qr/\[\[EMAIL_2\]\]/, 'and does not allocate a new number');
}

# underscores are boundaries too: a snake_case identifier still carries the term
{
	my $state = subs::privacy_filter_start(policy('alibaba'));
	my $out = subs::privacy_filter_apply($state, 'vagina_left is a field');
	like($out, qr/^\[\[ANATOMY_\d+\]\]_left is a field$/, 'a snake_case identifier is filtered');
	is(subs::privacy_filter_restore($out, $state), 'vagina_left is a field',
		'and restores to the original identifier');
}

# restore off gives fixed readable labels, not reversible tokens
{
	my $state = subs::privacy_filter_start(policy('alibaba', {
		privacy_filter => { restore => { personal => 0, anatomy => 0 } },
	}));
	my $out = subs::privacy_filter_apply($state, 'mail jane@example.com about vagina');
	like($out, qr/\[redacted email\]/, 'restore off personal uses a fixed email label');
	like($out, qr/\[redacted body part\]/, 'restore off anatomy uses a fixed body-part label');
	unlike($out, qr/\[\[EMAIL_1\]\]|\[\[ANATOMY_1\]\]/, 'and no numbered tokens are allocated');
}

# custom terms
{
	my $state = subs::privacy_filter_start(policy('alibaba', {
		privacy_filter => { extra_terms => ['Project X'] },
	}));
	my $out = subs::privacy_filter_apply($state, 'The Project X notes are ready');
	like($out, qr/The \[\[CUSTOM_1\]\] notes/, 'an extra term becomes a custom placeholder');
	is(subs::privacy_filter_restore($out, $state), 'The Project X notes are ready',
		'and restores locally');
}

# a threads::shared state cannot carry compiled term regexes; the apply path
# rebuilds the matchers from the policy's term lists
{
	local $ENV{'JAWNOS_PRIVACY_NAMES'} = 'Will,Jordan';
	local $ENV{'JAWNOS_PRIVACY_SENSITIVE'} = 'secret condition';
	require threads;
	require threads::shared;
	my $state = subs::privacy_filter_start(policy('alibaba'));
	ok(ref($state->{'extra_case_re'}) eq 'Regexp', 'the normal state caches the case-sensitive name matcher');
	delete $state->{$_} for grep { ref($state->{$_}) eq 'Regexp' } keys %$state;
	my $shared = threads::shared::shared_clone($state);
	my $out = subs::privacy_filter_apply($shared, 'will meet Will, Jordan and secret condition');
	unlike($out, qr/Will|Jordan|secret condition/, 'a shared state still hides names and sensitive terms');
	like($out, qr/\bwill meet\b/, 'and keeps the common lowercase word');
	like($out, qr/\[\[CUSTOM_\d+\]\]/, 'with a custom placeholder');
	like($out, qr/\[\[SENSITIVE_\d+\]\]/, 'and a sensitive placeholder');
}

# secrets shapes and cards
{
	my $state = subs::privacy_filter_start(policy('alibaba'));
	my $aws = 'AKIA' . 'ABCDEFGHIJKLMNOP';
	my $out = subs::privacy_filter_apply($state,
		'token ' . $aws . ' and card 4111 1111 1111 1111 and ssn 123-45-6789');
	unlike($out, qr/AKIA|4111|123-45-6789/, 'token shapes, a Luhn-valid card and an SSN are hidden');
	like($out, qr/\[redacted credential\]/, 'the token uses the fixed credential label');
	like($out, qr/\[redacted id\]/, 'the card and SSN use the fixed id label');
	my $not_card = subs::privacy_filter_apply($state, 'order 1234 5678 9012 3456?');
	like($not_card, qr/1234 5678 9012 3456/, 'a Luhn-invalid 16-digit group is not treated as a card');
}

# tightened secrets, personal patterns, names and column tokens
{
	my $state = subs::privacy_filter_start(policy('alibaba', { privacy_filter => { known_names => 0 } }));
	my $out = subs::privacy_filter_apply($state,
		'OPENAI_API_KEY=plainvalue123 CLIENT_SECRET=plainvalue456 "password": "hunter two" '
		. 'Authorization: Bearer opaque-token-abcdef Authorization: Basic dXNlcjpwYXNz');
	unlike($out, qr/plainvalue|hunter|opaque-token|dXNlcjpwYXNz/,
		'env, JSON and Authorization scheme secrets are hidden');
	like($out, qr/\[redacted credential\]/, 'and use the fixed credential label');

	my $uri = subs::privacy_filter_apply($state, 'postgres://tester:hunter2\@db.example');
	unlike($uri, qr/hunter2/, 'URI credentials are hidden');
	like($uri, qr{postgres://.*\@db\.example}, 'and the scheme and host remain');

	my $obf = subs::privacy_filter_apply($state, 'mail jane at example dot com now');
	unlike($obf, qr/jane at example/, 'an obfuscated email is hidden');

	my $phones = subs::privacy_filter_apply($state, 'call 555-1234 x99 or 020 7946 0958 or 555-555-0100 ext. 12');
	unlike($phones, qr/555-1234|020 7946|555-555-0100|ext\. 12/,
		'local, UK and extension phones are hidden');

	my $addr = subs::privacy_filter_apply($state, 'lives at 221B Baker Street and PO Box 123');
	unlike($addr, qr/221B Baker Street|PO Box 123/, 'lettered and PO Box addresses are hidden');

	my $geo = subs::privacy_filter_apply($state,
		'zip 12345 near 37.7749, -122.4194 at 192.168.1.10, 2001:db8::5 and 00:11:22:33:44:55');
	unlike($geo, qr/12345|37\.7749|192\.168\.1\.10|2001:db8::5|00:11:22:33:44:55/,
		'ZIP, coordinates, IP and MAC are hidden');
	like($geo, qr/\[\[ADDRESS_\d+\]\]/, 'the IPv6 address gets an address placeholder');

	# Perl package and method names are code, not IPv6: '::ac' inside
	# Manager::action_7408 must survive the address filter.
	my $code = subs::privacy_filter_apply($state,
		'Manager::action_7408 calls JawnOS::Domain::PrivacyFilter and Foo::ac and ::1 done');
	like($code, qr/Manager::action_7408/, 'a Manager action name is not redacted');
	like($code, qr/JawnOS::Domain::PrivacyFilter/, 'a package name is not redacted');
	like($code, qr/Foo::ac/, 'a short hex-looking package suffix is not redacted');
	unlike($code, qr/ ::1 /, 'a bare IPv6 loopback is still redacted');

	my $paths = subs::privacy_filter_apply($state, 'path /home/tester/file and C:\\Users\\tester\\file');
	unlike($paths, qr/tester/, 'home-directory usernames are hidden');
	my $embedded = subs::privacy_filter_apply($state,
		'/tmp/V1dw7dPkc_/home/.cargo/bin/cargo and /opt/-/home/app/bin');
	like($embedded, qr{/tmp/V1dw7dPkc_/home/\.cargo/bin/cargo},
		'a /home/ path component inside a temp path is not a home directory');
	like($embedded, qr{/opt/-/home/app/bin}, 'a dash-prefixed /home/ component is not a home directory');
	my $realhome = subs::privacy_filter_apply($state, 'see /home/alice/.ssh and file:///home/bob/x');
	unlike($realhome, qr/alice|bob/, 'real /home/<user> paths and file URLs are still hidden');

	my $iban = subs::privacy_filter_apply($state, 'pay DE89 3704 0044 0532 0130 00 now');
	unlike($iban, qr/DE89|3704/, 'a spaced IBAN is hidden');
	my $bad_iban = subs::privacy_filter_apply($state, 'code DE00 0000 0000 0000 0000 00 now');
	like($bad_iban, qr/DE00/, 'an invalid IBAN is left alone');

	my $cards = subs::privacy_filter_apply($state, 'card 4222222222222 and 4111111111111111 and 3782 822463 10005');
	unlike($cards, qr/4222222222222|4111111111111111|3782 822463/,
		'13-digit and grouped Amex cards are hidden');

	my $dob = subs::privacy_filter_apply($state, 'dob: 1980-03-14 and VIN: 1HGCM82633A004352');
	unlike($dob, qr/1980-03-14|1HGCM82633A004352/, 'labelled DOB and VIN are hidden');

	ok(subs::privacy_filter_column_secret('name'), 'a name column is secret');
	ok(subs::privacy_filter_column_secret('city'), 'a city column is secret');
	ok(subs::privacy_filter_column_secret('hostname'), 'a hostname column is secret');
	ok(!subs::privacy_filter_column_secret('title'), 'a title is still value-filtered');

	local $ENV{'JAWNOS_PRIVACY_NAMES'} = 'Jordan,Alexandria';
	my $ns = subs::privacy_filter_start(subs::privacy_filter_policy('alibaba', 'test', {}));
	my $named = subs::privacy_filter_apply($ns, 'Jordan told Alexandria');
	unlike($named, qr/Jordan|Alexandria/, 'known names from the environment are hidden');
	my $os = subs::privacy_filter_start(subs::privacy_filter_policy('alibaba', 'test', { privacy_filter => { known_names => 0 } }));
	like(subs::privacy_filter_apply($os, 'Jordan told Alexandria'), qr/Jordan/, 'known_names can be turned off');
}

# location, sensitive, name-case and pattern additions
{
	my $state = subs::privacy_filter_start(policy('alibaba', { privacy_filter => { known_names => 0 } }));
	my $spaced = subs::privacy_filter_apply($state, 'mail john @ example . com now');
	unlike($spaced, qr/john @ example/, 'a spaced email is hidden');
	my $local = subs::privacy_filter_apply($state, 'call 555 1234 or 5551234');
	unlike($local, qr/555 1234|5551234/, 'space and bare 7-digit local phones are hidden');
	my $intl = subs::privacy_filter_apply($state, 'lives at 12 Rue de la Paix');
	unlike($intl, qr/12 Rue de la Paix/, 'a non-English street address is hidden');
	my $dms = subs::privacy_filter_apply($state, 'place 37°46\'29.6"N 122°25\'9.8"W');
	unlike($dms, qr/37°46|122°25/, 'DMS coordinates are hidden');
	my $host = subs::privacy_filter_apply($state, 'visit https://internal.house/page');
	unlike($host, qr/internal\.house/, 'a private hostname is hidden');
	my $sens = subs::privacy_filter_apply($state, 'diagnosed with diabetes');
	unlike($sens, qr/diabetes/, 'a built-in health term is hidden');
	like($sens, qr/\[\[SENSITIVE_\d+\]\]/, 'as a sensitive placeholder');
	my $more = subs::privacy_filter_apply($state, 'postcode 90210 and diagnosis diabetes');
	unlike($more, qr/90210|diabetes/, 'postcode and diagnosis values are hidden');
	ok(subs::privacy_filter_column_secret('postcode'), 'a postcode column is secret');
	ok(subs::privacy_filter_column_secret('username'), 'a username column is secret');
	ok(subs::privacy_filter_column_secret('diagnosis'), 'a diagnosis column is secret');
	ok(subs::privacy_filter_column_secret('url'), 'a url column is secret');

	local $ENV{'JAWNOS_PRIVACY_PLACES'} = 'Springfield';
	local $ENV{'JAWNOS_PRIVACY_SENSITIVE'} = 'secret condition';
	local $ENV{'JAWNOS_PRIVACY_NAMES'} = 'Will,Jordan';
	my $cfg_state = subs::privacy_filter_start(subs::privacy_filter_policy('alibaba', 'test', {}));
	my $place = subs::privacy_filter_apply($cfg_state, 'lives in Springfield and has secret condition with Jordan');
	unlike($place, qr/Springfield|secret condition|Jordan/, 'known places, sensitive terms and names are hidden');
	my $case = subs::privacy_filter_apply($cfg_state, 'will send it to Will; Jordan agrees');
	unlike($case, qr/Will/, 'an ambiguous proper name is hidden');
	like($case, qr/\bwill send\b/, 'while the common lowercase word stays');
}

# secret forms and code preservation
{
	my $state = subs::privacy_filter_start(policy('alibaba', { privacy_filter => { known_names => 0 } }));
	my $out = subs::privacy_filter_apply($state,
		'SECRET_KEY=abc123 PRIVATE_KEY=abc123 aws_secret_access_key=abc123 auth=abc123 sig=abc123 '
		. 'password => "hunter2"');
	unlike($out, qr/abc123|hunter2/, 'key-suffix, auth/sig and fat-comma secrets are hidden');
	like($out, qr/\[redacted credential\]/, 'and use the fixed credential label');
	my $code = 'my $secret = sub { 1 }; my $token = $secret->($x);';
	is(subs::privacy_filter_apply($state, $code), $code, 'source expressions are not mistaken for secrets');
	my $auth_code = "my \$auth = 'required';";
	is(subs::privacy_filter_apply($state, $auth_code), $auth_code, 'a variable assignment is not treated as a secret');
	my $pkg = 'Manager::action_7408';
	is(subs::privacy_filter_apply($state, $pkg), $pkg, 'a package separator is not mistaken for IPv6');
}

# media policy and image metadata stripping
{
	my $png = "\x89PNG\r\n\x1a\n"
		. pack('N', 13) . 'IHDR' . ("\0" x 13) . ("\0" x 4)
		. pack('N', length('secret-location')) . 'tEXt' . 'secret-location' . ("\0" x 4)
		. pack('N', 0) . 'IEND' . ("\0" x 4);
	my $b64 = encode_base64($png, '');
	my $system = 'Rules';
	my $msgs = [ { role => 'user', content => 'look',
		images => [ { data => $b64, mime => 'image/png' } ] } ];
	my ($state, undef, $out) = subs::privacy_filter_outbound('openai', 'visual_assistant',
		{ privacy_filter => { known_names => 0 } }, \$system, $msgs);
	my $clean = decode_base64($out->[0]{'images'}[0]{'data'});
	like($clean, qr/^\x89PNG/s, 'the image bytes survive');
	unlike($clean, qr/secret-location/, 'image metadata is stripped before a remote model');
	is($msgs->[0]{'images'}[0]{'data'}, $b64, 'the caller image is not mutated');

	my $jpeg = "\xFF\xD8" . "\xFF\xE1" . pack('n', 8) . "Exif\0\0"
		. "\xFF\xDA" . pack('n', 4) . "\0\0" . "\x11\x22\xFF\xD9";
	my $jmsgs = [ { role => 'user', content => 'look',
		images => [ { data => encode_base64($jpeg, ''), mime => 'image/jpeg' } ] } ];
	my (undef, undef, $jout) = subs::privacy_filter_outbound('openai', 'visual_assistant',
		{ privacy_filter => { known_names => 0 } }, \$system, $jmsgs);
	my $jclean = decode_base64($jout->[0]{'images'}[0]{'data'});
	like($jclean, qr/^\xFF\xD8/s, 'the JPEG bytes survive');
	unlike($jclean, qr/Exif/, 'JPEG EXIF segments are stripped too');

	my (undef, undef, $noimg) = subs::privacy_filter_outbound('openai', 'visual_assistant',
		{ privacy_filter => { known_names => 0, media => { image => 0 } } }, \$system, $msgs);
	ok(!exists $noimg->[0]{'images'}, 'media.image=0 drops images');

	my $amsgs = [ { role => 'user', content => 'listen',
		audio => [ { data => 'QUJD', mime => 'audio/wav' } ] } ];
	my (undef, undef, $audio_off) = subs::privacy_filter_outbound('openai', 'test',
		{ privacy_filter => { known_names => 0 } }, \$system, $amsgs);
	ok(!exists $audio_off->[0]{'audio'}, 'media.audio=0 drops audio by default');
	my (undef, undef, $audio_on) = subs::privacy_filter_outbound('openai', 'test',
		{ privacy_filter => { known_names => 0, media => { audio => 1 } } }, \$system, $amsgs);
	ok(exists $audio_on->[0]{'audio'}, 'media.audio=1 keeps audio');
}

# fixture people rows are not known names: "test" must stay readable in test
# output and code while a real person's name is still hidden.
{
	my $dir = tempdir(CLEANUP => 1);
	my $db = "$dir/people.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do('create table people (uuid text, name text, app text)');
	my @names = ('test', 'testing', 'Email Tester', 'phase1-test', 'Jordan');
	my $ins = $dbh->prepare('insert into people (uuid, name, app) values (?,?,?)');
	for my $i (0 .. $#names) {
		$ins->execute("id$i", $names[$i], '');
	}
	$dbh->disconnect;
	my $script = "$dir/check.pl";
	open(my $sfh, '>', $script) or die "open $script: $!";
	print $sfh "use strict; use warnings;\n";
	print $sfh "use lib q{$root/lib};\n";
	print $sfh "require 'JawnOS/Domain/PrivacyFilter.pm';\n";
	print $sfh "my \$p = subs::privacy_filter_policy('alibaba', 'test', {});\n";
	print $sfh "my \$s = subs::privacy_filter_start(\$p);\n";
	print $sfh "print subs::privacy_filter_apply(\$s, 'a test of Test::More for Jordan and Email Tester and phase1-test'), \"\\n\";\n";
	close $sfh;
	local $ENV{'JAWNOS_DB_FILE'} = $db;
	local $ENV{'JAWNOS_PRIVACY_NAMES'};
	open(my $cfh, '-|', $^X, $script) or die "run $script: $!";
	my $out = do { local $/; <$cfh> } // '';
	close $cfh;
	like($out, qr/\btest\b/, 'a fixture person named test is not treated as a known name');
	like($out, qr/Test::More/, 'so test names and TAP words survive');
	like($out, qr/Email Tester/, 'a fixture person name is not hidden');
	like($out, qr/phase1-test/, 'a phase fixture name is not hidden');
	unlike($out, qr/Jordan/, 'a real known person name is still hidden');
}

# array message content is filtered in its text parts
{
	my $system = 'Rules';
	my $msgs = [ { role => 'user', content => [
		{ type => 'text', text => 'mail jane at example dot com' },
		{ type => 'image_url', image_url => { url => 'x' } },
	] } ];
	my ($state, undef, $out) = subs::privacy_filter_outbound('alibaba', 'test',
		{ privacy_filter => { known_names => 0 } }, \$system, $msgs);
	unlike($out->[0]{'content'}[0]{'text'}, qr/jane at example/, 'array content text parts are filtered');
	is($out->[0]{'content'}[1]{'image_url'}{'url'}, 'x', 'media parts are left intact');
}

# ---------------------------------------------------------------- outbound
{
	my $system = 'System rules';
	my $msgs = [
		{ role => 'user', content => 'Check jane@example.com about vagina' },
		{ role => 'assistant', content => 'I will look' },
	];
	my ($state, $sys, $out) = subs::privacy_filter_outbound('alibaba', 'coding_assistant', {}, \$system, $msgs);
	ok($state, 'outbound returns the filter state');
	is($sys, 'System rules', 'an unchanged system prompt is left as is');
	like($out->[0]{'content'}, qr/\[\[EMAIL_1\]\].*\[\[ANATOMY_1\]\]/, 'the message is filtered');
	is($msgs->[0]{'content'}, 'Check jane@example.com about vagina', 'the caller\'s message list is not mutated');
	is($out->[1]{'content'}, 'I will look', 'a harmless message is unchanged');
	my ($none, $osys, $omsgs) = subs::privacy_filter_outbound('ollama', 'coding_assistant', {}, \$system, $msgs);
	is($none, undef, 'local Ollama returns no state');
	is($omsgs->[0]{'content'}, 'Check jane@example.com about vagina', 'and leaves the message alone');
}

# ---------------------------------------------------------------- streaming restore
{
	my $state = subs::privacy_filter_start(policy('alibaba'));
	subs::privacy_filter_apply($state, 'look at vagina now');
	my @emitted;
	my $sink = sub { my ($kind, $piece) = @_; push @emitted, [ $kind, $piece ]; };
	my $chunks = [ 'see ', '[', '[', 'ANAT', 'OMY_1', ']', ']', ' here' ];
	for my $chunk (@$chunks) {
		subs::privacy_filter_stream_push($state, 'text', $chunk, $sink);
	}
	subs::privacy_filter_stream_finish($state, $sink);
	my $joined = join '', map { $_->[1] } grep { $_->[0] eq 'text' } @emitted;
	is($joined, 'see vagina here', 'a placeholder split across deltas is restored as one word');
	my $saw_partial = grep { $_->[1] =~ /\[\[/ } @emitted;
	ok(!$saw_partial, 'no partial placeholder was emitted to the live sink');
}

# ---------------------------------------------------------------- response restore
{
	my $state = subs::privacy_filter_start(policy('alibaba'));
	my $filtered = subs::privacy_filter_apply($state, 'jane@example.com and vagina');
	like($filtered, qr/\[\[EMAIL_1\]\]/, 'built a response map');
	my $body = {
		'choices' => [ { 'message' => {
			'content' => 'Use [[EMAIL_1]] and [[ANATOMY_1]]',
			'reasoning_content' => 'checking [[EMAIL_1]]',
		} } ],
		'__privacy' => $state,
	};
	is(subs::ai_response_text($body), 'Use jane@example.com and vagina',
		'ai_response_text restores the original values');
	is(subs::ai_response_reasoning($body), 'checking jane@example.com',
		'ai_response_reasoning restores its placeholders too');
	my $parts = subs::ai_response_parts($body);
	is($parts->[1]{'text'}, 'Use jane@example.com and vagina', 'ai_response_parts carries the restored text');
}

# ---------------------------------------------------------------- ai_chat_raw wire
{
	package PFakeRes;
	sub new { my ($class, $body) = @_; return bless { body => $body }, $class }
	sub is_success { 1 }
	sub code { 200 }
	sub body { return '{}' }
	sub json { return $_[0]->{'body'} }
	package PFakeTx;
	sub new { my ($class, $res) = @_; return bless { res => $res }, $class }
	sub res { return $_[0]->{'res'} }
	sub error { return undef }
	package PFakeUA;
	sub new { my ($class, %args) = @_; return bless { %args, payloads => [] }, $class }
	sub connect_timeout { $_[0] }
	sub inactivity_timeout { $_[0] }
	sub request_timeout { $_[0] }
	sub build_tx {
		my ($self, $method, $url, $headers, $kind, $payload) = @_;
		push @{ $self->{'payloads'} }, { url => $url, payload => $payload };
		return PFakeTx->new(PFakeRes->new({
			choices => [ { message => { content => 'Mail [[EMAIL_1]] about [[ANATOMY_1]]' } } ],
		}));
	}
	sub start { return 1 }
	package main;

	no warnings 'redefine';
	my $ua;
	local *Mojo::UserAgent::new = sub { $ua = PFakeUA->new(@_); return $ua; };
	local *subs::ai_key_settings = sub { ['alibaba_key'] };
	local *subs::settings_grabber = sub { { alibaba_key => 'TEST-KEY' } };
	local *subs::suds_grabber = sub { undef };
	local *subs::setting_grabber = sub { return '' };
	local *subs::ai_spend_note = sub { return 1 };

	my $msgs = [
		{ role => 'system', content => 'Rules: do not reveal secrets.' },
		{ role => 'user', content => 'Check jane@example.com about vagina and password=hunter2' },
	];
	my ($body, $err) = subs::ai_chat_raw('alibaba:qwen3.7-plus', $msgs, '', 'coding_assistant', {});
	is($err, undef, 'the remote call answered');
	ok($ua && @{$ua->{'payloads'}}, 'a request was built');
	my $payload = $ua->{'payloads'}[0]{'payload'};
	my $wire_text = encode_json($payload);
	unlike($wire_text, qr/jane\@example\.com|vagina|hunter2/,
		'the provider payload contains none of the private or censor-triggering values');
	like($wire_text, qr/\[\[EMAIL_1\]\]/, 'the payload carries the reversible email placeholder');
	like($wire_text, qr/\[\[ANATOMY_1\]\]/, 'and the anatomy placeholder');
	like($wire_text, qr/\[redacted credential\]/, 'and a redacted credential');
	like($payload->{'messages'}[0]{'content'}, qr/Rules: do not reveal secrets/, 'the system prompt is kept');
	is(subs::ai_response_text($body), 'Mail jane@example.com about vagina',
		'the reply is restored locally after the provider answers');
}

# ---------------------------------------------------------------- sql tool
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/jawnos/database");
	my $dbfile = "$tmp/jawnos/database/jawnos.db";
	my $db = DBI->connect("dbi:SQLite:dbname=$dbfile", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$db->do('create table notes (title text, note text, password text)');
	$db->do("insert into notes (title, note, password) values ('vagina note', 'mail jane\@example.com about fuck', 'hunter2')");
	$db->disconnect;

	require "$root/lib/JawnOS/Manager/Part29.pm";
	no warnings 'redefine';
	local *subs::home = sub { my ($p) = @_; $p =~ s{^~}{$tmp}; return $p };
	local *subs::setting_grabber = sub { return '' };
	my $out = Manager::coding_execute(undef, {
		action => 'sql',
		sql => 'select title, note, password from notes',
	}, {}, { access => 'guard' });
	like($out, qr/\[\[ANATOMY_1\]\] note \| mail \[\[EMAIL_1\]\] about \[expletive\] \| \[redacted\]/,
		'the Coding sql tool filters body parts, email and profanity, and redacts the secret column');
	like($out, qr/privacy filter: 3 value\(s\) replaced/, 'and reports how many values were filtered');
	unlike($out, qr/vagina|jane\@example|hunter2|fuck/, 'none of the values leak through the tool');
}

# ---------------------------------------------------------------- column names
ok(subs::privacy_filter_column_secret('password'), 'password column is secret');
ok(subs::privacy_filter_column_secret('email_address'), 'email column is secret');
ok(subs::privacy_filter_column_secret('api_key'), 'api_key is secret');
ok(subs::privacy_filter_column_secret('phone'), 'phone is secret');
ok(!subs::privacy_filter_column_secret('title'), 'a title is value-filtered, not whole-column redacted');
ok(!subs::privacy_filter_column_secret('uuid'), 'uuid is not secret');
ok(!subs::privacy_filter_column_secret('foreign_key'), 'foreign_key is not mistaken for a secret key');

# ---------------------------------------------------------------- CLI
sub run_script {
	my (@args) = @_;
	my $pid = open(my $fh, '-|', $^X, "$root/scripts/privacy_filter.pl", @args);
	die "cannot run privacy_filter.pl: $!" unless $pid;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	my $code = $? >> 8;
	return ($code, $out);
}

{
	my $tmp = tempdir(CLEANUP => 1);
	my $file = "$tmp/note.txt";
	open(my $fh, '>', $file) or die $!;
	print {$fh} "Mail jane\@example.com about vagina and fuck.\n";
	close $fh;
	my ($code, $out) = run_script('--file', $file, '--json');
	is($code, 0, 'the CLI exits 0 on a text file');
	my $json = eval { decode_json($out) };
	ok(ref $json eq 'HASH' && $json->{'ok'}, 'the CLI emits JSON');
	unlike($json->{'text'}, qr/jane\@example\.com|vagina|fuck/, 'the CLI output hides all three');
	like($json->{'text'}, qr/\[redacted email\]/, 'with a readable email label');
	like($json->{'text'}, qr/\[redacted body part\]/, 'and a body-part label');
	like($json->{'text'}, qr/\[expletive\]/, 'and an expletive label');
	ok($json->{'privacy'}{'replaced'} >= 3, 'the CLI reports how many values were hidden');

	my ($rcode, $rout) = run_script('--file', $file, '--restore');
	is($rcode, 0, '--restore exits 0');
	like($rout, qr/jane\@example\.com.*vagina/, '--restore maps numbered tokens back for local inspection');

	# SQL mode on a scratch database
	my $db_file = "$tmp/scratch.db";
	my $db = DBI->connect("dbi:SQLite:dbname=$db_file", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$db->do('create table notes (title text, note text, password text)');
	$db->do("insert into notes (title, note, password) values ('vagina note', 'mail jane\@example.com', 'hunter2')");
	$db->disconnect;
	my ($scode, $sout) = run_script('--sql', 'select title, note, password from notes', '--db', $db_file, '--json');
	is($scode, 0, 'the CLI SQL mode exits 0');
	my $sjson = eval { decode_json($sout) };
	ok(ref $sjson eq 'HASH' && $sjson->{'ok'}, 'SQL JSON result');
	is($sjson->{'row_count'}, 1, 'one row returned');
	my $row = $sjson->{'rows'}[0];
	like($row->[0], qr/\[redacted body part\]/, 'a body part in a value is filtered');
	like($row->[1], qr/\[redacted email\]/, 'an email in a non-secret column is filtered');
	is($row->[2], '[redacted]', 'a secret column is redacted whole');

	my ($bcode, $bout) = run_script('--sql', 'delete from notes', '--db', $db_file, '--json');
	is($bcode, 1, 'the CLI SQL mode refuses a write');
	my $berr = eval { decode_json($bout) };
	like(($berr ? $berr->{'error'} : $bout), qr/only SELECT or WITH/, 'and says why');
}

# ---------------------------------------------------------------- scoped vault
{
	my $vdir = tempdir(CLEANUP => 1);
	local $ENV{JAWNOS_PRIVACY_VAULT_DIR} = "$vdir/vault";
	local $ENV{JAWNOS_HOUSE_KEY_FILE} = "$vdir/house.key";
	my $p = policy('alibaba', { privacy_filter => { vault => { enabled => 1, ttl => 120, refresh => 30 } } });
	my $scope = subs::privacy_vault_scope_new();
	ok(length($scope) >= 16, 'a private scope id can be minted');
	is(subs::privacy_vault_scope_valid($scope), $scope, 'and validates as a scope');
	is(subs::privacy_vault_scope_valid('no'), '', 'a too-short scope is refused');
	my $s1 = subs::privacy_filter_start($p, $scope);
	is($s1->{'scope'}, $scope, 'the filter state carries its scope');
	my $out = subs::privacy_filter_apply($s1, 'mail jane@example.com now');
	like($out, qr/\[\[EMAIL_[0-9A-F]{8}\]\]/, 'a scoped value gets a stable hex placeholder');
	unlike($out, qr/jane\@example\.com/, 'the scoped filter hides the value');
	subs::privacy_filter_flush($s1);
	my $file = subs::_pv_file($scope);
	ok(-f $file, 'the vault file exists under the state dir');
	is(sprintf('%o', (stat($file))[2] & 07777), '600', 'the vault file is owner-only');
	my $blob = '';
	{ open(my $fh, '<', $file) or die "open vault: $!"; local $/; $blob = <$fh>; close $fh; }
	like($blob, qr/^PV1:/, 'the vault is a sealed blob');
	unlike($blob, qr/jane\@example\.com/, 'the raw value is not stored in the clear');
	my ($tok) = $out =~ /(\[\[EMAIL_[0-9A-F]+\]\])/;
	my $s2 = subs::privacy_filter_start($p, $scope);
	is(subs::privacy_filter_restore("about $tok", $s2), 'about jane@example.com',
		'a fresh state with the same scope restores the placeholder from the vault');
	is($s2->{'restore_map'}{$tok}, 'jane@example.com', 'the vault loads into a fresh state map');
	is(subs::privacy_filter_apply($s2, 'mail jane@example.com now'), $out,
		'the same value keeps the same token across calls and processes');
	my $other = subs::privacy_vault_scope_new();
	my $s3 = subs::privacy_filter_start($p, $other);
	my $out3 = subs::privacy_filter_apply($s3, 'mail jane@example.com now');
	my ($tok3) = $out3 =~ /(\[\[EMAIL_[0-9A-F]+\]\])/;
	isnt($tok3, $tok, 'another scope gives the same value a different token');
	my $status = subs::privacy_vault_status($scope, $p);
	ok($status->{'ok'}, 'the vault status opens the scope');
	is($status->{'entries'}, 1, 'and counts one stored value');
	ok($status->{'expires'} > time(), 'the expiry is in the future');
	my $stolen = subs::_pv_open(subs::_pv_scope_secret($other), $other, $blob);
	is($stolen, undef, 'a different scope key cannot open the vault');
	# a corrupt/unreadable vault is dropped and replaced, never stuck
	my $cscope = subs::privacy_vault_scope_new();
	my $cs1 = subs::privacy_filter_start($p, $cscope);
	subs::privacy_filter_apply($cs1, 'mail jane@example.com now');
	subs::privacy_filter_flush($cs1);
	my $cfile = subs::_pv_file($cscope);
	{ open(my $cfh, '>', $cfile) or die "open corrupt vault: $!"; print $cfh 'PV1:not-a-real-blob'; close $cfh; }
	my $cs2 = subs::privacy_filter_start($p, $cscope);
	is(scalar(keys %{ $cs2->{'restore_map'} || {} }), 0, 'an unreadable vault starts fresh');
	ok(!-e $cfile, 'and the bad file is dropped');
	subs::privacy_filter_apply($cs2, 'mail jane@example.com now');
	subs::privacy_filter_flush($cs2);
	ok(-f $cfile, 'a new vault is written on the next activity');
	ok(subs::privacy_vault_purge($cscope), 'the replacement vault purges cleanly');
	ok(subs::privacy_vault_purge($scope), 'purging the scope removes its vault');
	ok(!-e $file, 'and the file is gone');
	is(subs::privacy_scope_for_thread('coding', 'thread-a'), subs::privacy_scope_for_thread('coding', 'thread-a'),
		'a thread scope is stable');
	isnt(subs::privacy_scope_for_thread('coding', 'thread-a'), subs::privacy_scope_for_thread('coding', 'thread-b'),
		'and unique per thread');

	# activity slides the expiry forward after the refresh interval
	my $rp = policy('alibaba');
	$rp->{'vault'} = { enabled => 1, ttl => 5, refresh => 1 };
	my $rscope = subs::privacy_vault_scope_new();
	my $r1 = subs::privacy_filter_start($rp, $rscope);
	subs::privacy_filter_apply($r1, 'mail jane@example.com now');
	subs::privacy_filter_flush($r1);
	my $e1 = subs::privacy_vault_status($rscope, $rp)->{'expires'};
	select(undef, undef, undef, 1.2);
	my $r2 = subs::privacy_filter_start($rp, $rscope);
	subs::privacy_filter_apply($r2, 'still talking');
	subs::privacy_filter_flush($r2);
	my $e2 = subs::privacy_vault_status($rscope, $rp)->{'expires'};
	ok($e2 > $e1, 'thread activity refreshes the vault expiry after the refresh interval');

	# an idle scope past its TTL is dropped rather than resurrected
	my $sp = policy('alibaba');
	$sp->{'vault'} = { enabled => 1, ttl => 1, refresh => 1 };
	my $escope = subs::privacy_vault_scope_new();
	my $es1 = subs::privacy_filter_start($sp, $escope);
	subs::privacy_filter_apply($es1, 'mail jane@example.com now');
	subs::privacy_filter_flush($es1);
	select(undef, undef, undef, 1.2);
	my $es2 = subs::privacy_filter_start($sp, $escope);
	is(scalar(keys %{ $es2->{'restore_map'} || {} }), 0, 'an expired vault is dropped, not resurrected');
	ok(!-e subs::_pv_file($escope), 'and its file is removed');
}

# code outlines are not street addresses
{
	my $state = subs::privacy_filter_start(policy('alibaba'));
	my $out = subs::privacy_filter_apply($state, "224\tsub path_name\n221B Baker Street");
	like($out, qr/224\tsub path_name/, 'a line number, tab and code word do not look like a street address');
	like($out, qr/\[\[ADDRESS_1\]\]/, 'a real street address is still hidden');
}

# ---------------------------------------------------------------- settings cache
{
	my $tmp2 = tempdir(CLEANUP => 1);
	my $db_file = "$tmp2/settings.db";
	my $db = DBI->connect("dbi:SQLite:dbname=$db_file", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$db->do('create table settings (id integer primary key, app text, setting text, value text, device text, timestamp text)');
	my $set = sub {
		my ($term) = @_;
		$db->do('delete from settings');
		$db->do('insert into settings (app, setting, value, device, timestamp) values (?,?,?,?,?)',
			undef, '__president', 'privacy_filter',
			encode_json({ extra_terms => [$term] }), 'all', '2026-01-01');
	};
	$set->('FirstTerm');
	{
		no warnings 'redefine';
		local *subs::setting_grabber;
		local $ENV{JAWNOS_DB_FILE} = $db_file;
		local $ENV{JAWNOS_PRIVACY_SETTINGS_TTL} = 30;
		my $a = subs::privacy_filter_settings();
		is_deeply($a->{'extra_terms'}, ['FirstTerm'], 'a pure process reads the house privacy row');
		$set->('SecondTerm');
		my $b = subs::privacy_filter_settings();
		is_deeply($b->{'extra_terms'}, ['FirstTerm'], 'the pure-process settings read is cached briefly');
		local $ENV{JAWNOS_PRIVACY_SETTINGS_TTL} = 0;
		my $c = subs::privacy_filter_settings();
		is_deeply($c->{'extra_terms'}, ['SecondTerm'], 'TTL 0 disables the settings cache');
	}
	$db->disconnect;
}

# placeholder tokens are shielded from later category passes
{
	my $phone = join('-', '555', '123', '4567');
	my $mail = join('@', 'jane', 'example.com');
	my $ssn = join('-', '123', '45', '6789');
	my $phone_tok = join('', '[', '[', 'PHONE_1', ']', ']');
	my $email_tok = join('', '[', '[', 'EMAIL_2', ']', ']');
	my $state = subs::privacy_filter_start(policy('alibaba', {
		privacy_filter => { known_names => 0, extra_terms => ['phone', 'email', 'credential'],
			sensitive_terms => ['address'] },
	}));
	my $orig = "call $phone, mail $mail, id $ssn";
	my $out = subs::privacy_filter_apply($state, $orig);
	like($out, qr/\[\[PHONE_1\]\]/, 'a custom term matching a token prefix does not rewrite the phone placeholder');
	like($out, qr/\[\[EMAIL_1\]\]/, 'nor the email placeholder');
	like($out, qr/\[redacted id\]/, 'nor a fixed label from an earlier pass');
	is(subs::privacy_filter_restore($out, $state), "call $phone, mail $mail, id [redacted id]",
		'and the shielded placeholders still restore to the original values');
	my $already = "keeps $phone_tok and $email_tok intact";
	is(subs::privacy_filter_apply($state, $already), $already,
		'tokens already in the input are not re-filtered');
}

# contact-column non-names do not hide ordinary words, while a real name still does
{
	local $ENV{'JAWNOS_PRIVACY_NAMES'} = 'phone,self,desktop,Jordan';
	my $state = subs::privacy_filter_start(policy('alibaba'));
	my $out = subs::privacy_filter_apply($state, 'the phone, self and desktop note for Jordan');
	like($out, qr/\bphone\b/, 'a device label in the contact list does not hide the word phone');
	like($out, qr/\bself\b/, 'nor self');
	like($out, qr/\bdesktop\b/, 'nor desktop');
	unlike($out, qr/Jordan/, 'a real person name from the list is still hidden');
}

# media content parts obey the media policy and carry clean image data
{
	my $mail = join('@', 'jane', 'example.com');
	my $png = "\x89PNG\r\n\x1a\n"
		. pack('N', 13) . 'IHDR' . ("\0" x 13) . ("\0" x 4)
		. pack('N', length('secret-location')) . 'tEXt' . 'secret-location' . ("\0" x 4)
		. pack('N', 0) . 'IEND' . ("\0" x 4);
	my $b64 = encode_base64($png, '');
	my $system = 'Rules';
	my $msgs = [ { role => 'user', content => [
		{ type => 'text', text => 'look' },
		{ type => 'image_url', image_url => { url => 'data:image/png;base64,' . $b64 } },
	] } ];
	my (undef, undef, $out) = subs::privacy_filter_outbound('openai', 'visual_assistant',
		{ privacy_filter => { known_names => 0 } }, \$system, $msgs);
	my $url = $out->[0]{'content'}[1]{'image_url'}{'url'};
	$url =~ s/^data:[^,]*,//;
	my $clean = decode_base64($url);
	like($clean, qr/^\x89PNG/s, 'a content-part image survives');
	unlike($clean, qr/secret-location/, 'and its metadata is stripped');
	my $amd = [ { role => 'user', content => [
		{ type => 'image', source => { type => 'base64', media_type => 'image/png', data => $b64 } },
	] } ];
	my (undef, undef, $aout) = subs::privacy_filter_outbound('anthropic', 'visual_assistant',
		{ privacy_filter => { known_names => 0 } }, \$system, $amd);
	unlike(decode_base64($aout->[0]{'content'}[0]{'source'}{'data'}), qr/secret-location/,
		'an Anthropic image source is stripped too');
	my $umsgs = [ { role => 'user', content => 'x',
		images => [ { url => 'data:image/png;base64,' . $b64 } ] } ];
	my (undef, undef, $uout) = subs::privacy_filter_outbound('openai', 'visual_assistant',
		{ privacy_filter => { known_names => 0 } }, \$system, $umsgs);
	my $uurl = $uout->[0]{'images'}[0]{'url'};
	$uurl =~ s/^data:[^,]*,//;
	unlike(decode_base64($uurl), qr/secret-location/, 'a top-level image url is stripped as well');
	my $doc = [ { role => 'user', content => [
		{ type => 'text', text => 'mail ' . $mail },
		{ type => 'document', source => { type => 'base64', data => 'QUJD' } },
		{ type => 'file', file => { data => 'QUJD' } },
	] } ];
	my (undef, undef, $dout) = subs::privacy_filter_outbound('openai', 'test',
		{ privacy_filter => { known_names => 0, media => { documents => 0, files => 0 } } }, \$system, $doc);
	is(scalar @{ $dout->[0]{'content'} }, 1, 'media.files/documents=0 drop content parts');
	like($dout->[0]{'content'}[0]{'text'}, qr/\[\[EMAIL_1\]\]/, 'the text part is still filtered');
	my (undef, undef, $don) = subs::privacy_filter_outbound('openai', 'test',
		{ privacy_filter => { known_names => 0, media => { documents => 1, files => 1 } } }, \$system, $doc);
	is(scalar @{ $don->[0]{'content'} }, 3, 'and keep them when allowed');
}

# streaming holds a lowercase placeholder split across deltas
{
	my $mail = join('@', 'jane', 'example.com');
	my $state = subs::privacy_filter_start(policy('alibaba', { privacy_filter => { known_names => 0 } }));
	my $filtered = subs::privacy_filter_apply($state, 'mail ' . $mail);
	my ($tok) = $filtered =~ /(\[\[EMAIL_\d+\]\])/;
	ok(defined $tok, 'the filtered text carries an email token');
	my @seen;
	my $sink = sub { push @seen, $_[1] };
	my $lc = lc($tok // '');
	subs::privacy_filter_stream_push($state, 'text', substr($lc, 0, 5), $sink);
	subs::privacy_filter_stream_push($state, 'text', substr($lc, 5), $sink);
	subs::privacy_filter_stream_finish($state, $sink);
	like(join('', @seen), qr/\Q$mail\E/, 'a lowercase placeholder split across deltas restores');
}

# a known name inside a path or code identifier is operational, not a mention
{
	local $ENV{'JAWNOS_PRIVACY_NAMES'} = 'jawn,table';
	my $state = subs::privacy_filter_start(policy('alibaba'));
	my $path = '.worktrees/jawn-web-css-text/engine/crates/jawn-web/src/lib.rs';
	is(subs::privacy_filter_apply($state, $path), $path,
		'a known name inside a worktree path stays readable');
	my $code = 'my $table_name = jawn_ui::text_size();';
	is(subs::privacy_filter_apply($state, $code), $code,
		'a known name inside a code identifier stays readable');
	my $prose = subs::privacy_filter_apply($state, 'ask jawn about the table');
	unlike($prose, qr/\bjawn\b|\btable\b/, 'a standalone known name in prose is still hidden');
	like($prose, qr/\[\[CUSTOM_\d+\]\]/, 'with a custom placeholder');
	unlike(subs::privacy_filter_apply($state, 'ask Jawn.'), qr/Jawn/,
		'a name before a full stop is still hidden');
}

# the default database path resolves from this checkout even from another cwd
{
	my $tr = tempdir(CLEANUP => 1);
	my $repo = "$tr/repo";
	make_path("$repo/lib/JawnOS/Domain", "$repo/database");
	my $src = "$root/lib/JawnOS/Domain/PrivacyFilter.pm";
	open(my $in, '<:raw', $src) or die "open $src: $!";
	{
		local $/;
		my $code = <$in>;
		close $in;
		my $dst = "$repo/lib/JawnOS/Domain/PrivacyFilter.pm";
		open(my $out, '>:raw', $dst) or die "open $dst: $!";
		print $out $code;
		close $out;
	}
	open(my $db, '>', "$repo/database/jawnos.db") or die "create db: $!";
	close $db;
	my $probe = "$tr/probe.pl";
	open(my $pf, '>:raw', $probe) or die "open $probe: $!";
	print $pf "require q{$repo/lib/JawnOS/Domain/PrivacyFilter.pm};\nprint subs::_pf_db_path(), qq{\n};\n";
	close $pf;
	require Cwd;
	my $old = Cwd::getcwd();
	chdir($tr) or die "chdir $tr: $!";
	my $got = qx{$^X $probe};
	my $rc = $?;
	chdir($old);
	is($rc, 0, 'the path probe exits 0');
	chomp $got;
	is($got, "$repo/database/jawnos.db",
		'the default DB path follows the PrivacyFilter checkout, not the caller cwd');
}

done_testing();
