# tests-for: public/js/device.js public/js/manager/security/01_house_key.js public/js/universal/08_device_shares_shadow_mode.js lib/JawnOS/Domain/House2.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Loader.pm database/schema.sql lib/JawnOS/Controller/manager_device.pm lib/JawnOS/Controller/manager_security.pm templates/security/recovery.html.ep docs/house-key-phase2.md docs/crypto-profile.md docs/house-key-roles-and-shamir.md
# covers:    Crypto S2 follow-up (job 00001394) - the recovery asker's ML-KEM-768
#            half: house_key_share_requests carries asker_pubkey_kem in the
#            schema and migrations and house_key_share_request_create validates
#            and refuses a bad KEM key; jawnosShareCrypto.wrap_alg3 seals a share
#            as the alg 3 hybrid (44-byte ephemeral X25519 SPKI, 1088-byte
#            ML-KEM-768 ciphertext) that Perl house_key_unwrap opens with the
#            asker's private halves, JS round-trips it through unwrap, and the
#            alg 1 wrap still works; house_key_share_blob_check accepts an alg 3
#            blob only for an asker with a KEM key and refuses garbage, an
#            unknown alg and a truncated blob; the route, template and JS wire
#            the KEM half through (device.js posts kem_pubkey, the release row
#            carries asker_kem, 01_house_key.js calls wrap_alg3).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json encode_json);
use MIME::Base64 qw(encode_base64 decode_base64);
use JawnOSTest;

plan skip_all => 'openssl is not available' if system('openssl', 'version') != 0;

my $root = root();
my $dir  = tempdir('jawnos-asker-kem-XXXXXX', TMPDIR => 1, CLEANUP => 1);

sub pem_to_der {
	my ($pem) = @_;
	my ($b64) = $pem =~ /-----BEGIN [^-]+-----(.+?)-----END [^-]+-----/s;
	return undef unless defined $b64;
	$b64 =~ s/\s+//g;
	return decode_base64($b64);
}

sub kem_keypair {
	my ($name) = @_;
	my $priv = "$dir/$name.key";
	my $pub = "$dir/$name.pub";
	return undef unless system('openssl', 'genpkey', '-algorithm', 'ML-KEM-768', '-out', $priv) == 0;
	return undef unless system('openssl', 'pkey', '-in', $priv, '-pubout', '-out', $pub) == 0;
	my $priv_pem = read_file($priv);
	my $pub_pem = read_file($pub);
	return ($priv_pem, $pub_pem);
}

my ($probe_priv) = kem_keypair('probe');
plan skip_all => 'openssl has no ML-KEM-768' unless defined $probe_priv && length $probe_priv;
my ($kem_priv, $kem_pub) = kem_keypair('kem');
my $kem_der = pem_to_der($kem_pub);
my $kem_b64 = encode_base64($kem_der, '');

require Crypt::PK::X25519;
my $x = Crypt::PK::X25519->new;
$x->generate_key;
my $x_pub_raw = $x->export_key_raw('public');
my $x_pub_b64 = encode_base64($x_pub_raw, '');
my $secret = 'S' x 32;
my $bcheck = sub { my @r = &subs::house_key_share_blob_check(@_); return { 'ok' => $r[0], 'why' => $r[1] }; };

# --- schema, migration and the server validation ------------------------------
my $schema = read_file("$root/database/schema.sql");
my ($req_ddl) = $schema =~ /(house_key_share_requests \(.*?\);)/s;
ok($req_ddl && $req_ddl =~ /\basker_pubkey_kem\b/, 'house_key_share_requests carries asker_pubkey_kem in the schema');
my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations, qr/house_key_share_requests add column asker_pubkey_kem/, 'and the migration adds it');

is(&subs::house_key_share_request_create(encode_base64('short', ''), 'dev', $kem_b64), undef,
	'a short X25519 asker key is refused before the database');
is(&subs::house_key_share_request_create($x_pub_b64, 'dev', 'not a kem key'), undef,
	'a malformed ML-KEM-768 asker key is refused');
is(&subs::house_key_share_request_create($x_pub_b64, 'dev', encode_base64($x->export_key_der('public'), '')), undef,
	'an X25519 SPKI is not an ML-KEM-768 asker key');

# --- the alg 3 blob shape check the release route runs ------------------------
my $blob3 = &subs::house_key_share_wrap($secret, $x_pub_b64, $kem_b64);
ok(defined $blob3 && length $blob3, 'a share wraps alg 3 to X25519 + ML-KEM-768 keys');
my $blob1 = &subs::house_key_share_wrap($secret, $x_pub_b64);
is(&subs::house_key_share_alg_name($blob3), 'x25519+mlkem768', 'the hybrid blob names the alg 3 row');
is(&subs::house_key_share_alg_name($blob1), 'x25519', 'the fallback blob names the alg 1 row');
is_deeply([ &subs::house_key_share_blob_check($blob3, 1) ], [ 1, '' ], 'house_key_share_blob_check accepts an alg 3 blob for an asker with a KEM key');
is($bcheck->($blob3, 0)->{'why'}, 'asker has no ML-KEM-768 key',
	'and refuses alg 3 when the asker advertised no ML-KEM-768 key');
is_deeply([ &subs::house_key_share_blob_check($blob1, 0) ], [ 1, '' ], 'an alg 1 blob is accepted for an asker without a KEM key');
is_deeply([ &subs::house_key_share_blob_check($blob1, 1) ], [ 1, '' ], 'and for one with a KEM key (legacy fallback)');
{
	my $raw = decode_base64($blob3);
	my $bad_alg = $raw; substr($bad_alg, 5, 1) = pack('C', 4);
	is($bcheck->(encode_base64($bad_alg, ''), 1)->{'ok'}, 0, 'an unknown blob alg byte is refused');
	my $bad_magic = $raw; substr($bad_magic, 0, 5) = 'JHKX1';
	is($bcheck->(encode_base64($bad_magic, ''), 1)->{'ok'}, 0, 'a blob without the JHKY1 magic is refused');
	is($bcheck->(encode_base64(substr($raw, 0, length($raw) - 40), ''), 1)->{'ok'}, 0, 'a truncated alg 3 blob is refused');
	my $bad_len = $raw; substr($bad_len, 8 + 44, 2) = pack('n', 1087);
	is($bcheck->(encode_base64($bad_len, ''), 1)->{'ok'}, 0, 'an alg 3 blob whose KEM ciphertext length is not 1088 is refused');
	my $bad_eph = $raw; substr($bad_eph, 6, 2) = pack('n', 32);
	is($bcheck->(encode_base64($bad_eph, ''), 1)->{'ok'}, 0, 'an alg 3 blob whose ephemeral key length is not 44 is refused');
	is($bcheck->('not base64 !!!', 1)->{'ok'}, 0, 'garbage is refused');
	is($bcheck->('', 1)->{'ok'}, 0, 'an empty blob is refused');
	is($bcheck->(encode_base64('x' x 70000, ''), 1)->{'ok'}, 0, 'an oversized blob is refused');
}

# --- the release_add path runs the check (source evidence) ---------------------
my $house2 = read_file("$root/lib/JawnOS/Domain/House2.pm");
like($house2, qr/house_key_share_blob_check\(\$wrapped,/, 'house_key_share_release_add validates the wrapped blob through house_key_share_blob_check');

# --- the wiring across the route, template and JS -----------------------------
my $mdev = read_file("$root/lib/JawnOS/Controller/manager_device.pm");
like($mdev, qr/house_key_share_request_create\(\$pubkey, \$c->param\('name'\), \$c->param\('kem_pubkey'\)\)/,
	'the shares/request route passes kem_pubkey to house_key_share_request_create');
my $msec = read_file("$root/lib/JawnOS/Controller/manager_security.pm");
like($msec, qr/asker_pubkey_kem => \$r->\{'asker_pubkey_kem'\}/, 'the shares/requests list returns asker_pubkey_kem');
my $tmpl = read_file("$root/templates/security/recovery.html.ep");
like($tmpl, qr/asker_kem="<%= \$r->\{'asker_pubkey_kem'\} \|\| '' %>"/, 'the release row carries asker_kem');
my $keyjs = read_file("$root/public/js/manager/security/01_house_key.js");
like($keyjs, qr/var asker_kem = row\.attr\('asker_kem'\)/, '01_house_key.js reads asker_kem from the row');
like($keyjs, qr/S\.wrap_alg3\(raw, asker, asker_kem\)/, 'and seals alg 3 through wrap_alg3 when the asker has a KEM key');
my $devjs = read_file("$root/public/js/device.js");
like($devjs, qr/data\.kem_pubkey = kemB64/, 'device.js posts kem_pubkey on a share ask');
like($devjs, qr/S\.unwrap\(rel\.wrapped, pair\.privateKey, spki, kemPair \? kemPair\.privateKey : null\)/,
	'and passes the asker ML-KEM-768 private key to unwrap');
my $sharejs = read_file("$root/public/js/universal/08_device_shares_shadow_mode.js");
like($sharejs, qr/wrap_alg3: wrap_alg3/, 'jawnosShareCrypto exports wrap_alg3');

# --- live JS round-trip: JS wraps alg 3, Perl unwraps -------------------------
SKIP: {
	my $node = $ENV{'JAWNOS_NODE'} || 'node';
	skip 'node is not installed', 19 if system("$node --version >/dev/null 2>&1") != 0;
	my $node_ok = system($node, '-e', 'process.exit(typeof require("crypto").webcrypto.subtle.encapsulateBits === "function" ? 0 : 1)') == 0;
	skip 'node WebCrypto has no ML-KEM-768', 19 unless $node_ok;
	my $req = "$dir/req.json";
	my $out = "$dir/out.json";
	write_file($req, encode_json({
		x_pub_raw_b64 => $x_pub_b64,
		kem_spki_b64 => $kem_b64,
		secret_b64 => encode_base64($secret, ''),
	}));
	my $rc = system($node, "$root/t/lib/recovery_asker_kem.js", $root, $req, $out);
	ok($rc == 0 && -s $out, 'the node harness ran') or diag("exit " . ($rc >> 8));
	my $res = -s $out ? eval { decode_json(read_file($out)) } : {};
	$res ||= {};
	my @results = @{ $res->{'results'} || [] };
	ok(scalar(@results) > 0, 'the harness reported its checks');
	foreach my $r ( @results ) {
		ok($r->[1] ? 1 : 0, $r->[0]) or diag($r->[2] // '');
	}
	my $js_blob3 = $res->{'blob3_b64'} || '';
	ok(length $js_blob3, 'JS produced an alg 3 blob');
	is(&subs::house_key_unwrap($js_blob3, { x25519 => $x, mlkem768 => $kem_priv }), $secret,
		'Perl house_key_unwrap opens the JS alg 3 wrap with the asker X25519 and ML-KEM-768 private halves');
	is(&subs::house_key_unwrap($js_blob3, $x), undef, 'and the X25519 half alone does not');
	my $js_blob1 = $res->{'blob1_b64'} || '';
	is(&subs::house_key_unwrap($js_blob1, $x), $secret, 'Perl opens the JS alg 1 wrap with the X25519 key alone');
	is_deeply([ &subs::house_key_share_blob_check($js_blob3, 1) ], [ 1, '' ], 'the release blob check accepts the JS alg 3 wrap');
	is($bcheck->($js_blob3, 0)->{'why'}, 'asker has no ML-KEM-768 key', 'and refuses it for an asker without a KEM key');
}

done_testing();
