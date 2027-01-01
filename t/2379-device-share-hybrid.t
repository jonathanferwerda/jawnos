# tests-for: lib/JawnOS/Domain/House2.pm lib/JawnOS/Controller/manager_security.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Loader.pm
# covers:    the device share key transport carries the ML-KEM-768 half end to
#            end on the server side: paired_devices.share_pubkey_kem exists in
#            the schema and migrations, the share key route validates and stores
#            it (and refuses a malformed one, clears on empty, leaves on absent),
#            house_key_share_wrap seals an alg 3 hybrid when the KEM half is on
#            file and falls back to alg 1 without it (never silently downgrading
#            a bad key), house_key_share_recipient maps a device row to the wrap
#            recipient, and house_key_share_alg_name reads the registry.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64 decode_base64);
use JawnOSTest;

plan skip_all => 'openssl is not available' if system('openssl', 'version') != 0;

my $root = root();
my $dir  = tempdir('jawnos-share-hybrid-XXXXXX', TMPDIR => 1, CLEANUP => 1);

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
my $kem_der   = pem_to_der($kem_pub);
my $kem_b64   = encode_base64($kem_der, '');

require Crypt::PK::X25519;
my $x = Crypt::PK::X25519->new;
$x->generate_key;
my $x_pub_raw = $x->export_key_raw('public');
my $x_pub_b64 = encode_base64($x_pub_raw, '');
my $share = 'S' x 32;

# --- schema and migration -----------------------------------------------------
my $schema = read_file("$root/database/schema.sql");
my ($paired_ddl) = $schema =~ /(CREATE TABLE IF NOT EXISTS paired_devices \(.*?\);)/s;
ok($paired_ddl && $paired_ddl =~ /\bshare_pubkey_kem\b/, 'paired_devices carries share_pubkey_kem in the schema');
my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations, qr/alter table paired_devices add column share_pubkey_kem/, 'and the migration adds it');

# --- the ML-KEM-768 public key check ------------------------------------------
my $pem = &subs::house_key_share_kem_public($kem_b64);
ok(defined $pem && $pem =~ /^-----BEGIN PUBLIC KEY-----/ && $pem =~ /-----END PUBLIC KEY-----\n\z/,
	'a base64 SPKI DER ML-KEM-768 key is accepted and normalised to PEM');
is(pem_to_der($pem), $kem_der, 'and the PEM holds the same DER');
is(&subs::house_key_share_kem_public($kem_pub), $pem, 'the PEM form is accepted as well');
is(&subs::house_key_share_kem_public(encode_base64("\x30\x82" . ('x' x 40), '')), undef,
	'a short SEQUENCE is refused');
is(&subs::house_key_share_kem_public(encode_base64("\x30\x82" . ('x' x 1200), '')), undef,
	'a 1206-byte body without the ML-KEM-768 header is refused');
{
	# the OID buried after the header is not an ML-KEM-768 key
	my $buried = pack('H*', '308204b2') . ('\0' x 8) . pack('H*', '0609608648016503040402');
	$buried .= '\0' x (1206 - length $buried);
	is(&subs::house_key_share_kem_public(encode_base64($buried, '')), undef,
		'a DER with the OID buried elsewhere is refused');
}
my $x_spki = $x->export_key_der('public');
is(&subs::house_key_share_kem_public(encode_base64($x_spki, '')), undef,
	'an X25519 SPKI is not an ML-KEM-768 key');
is(&subs::house_key_share_kem_public(encode_base64('y' x 3000, '')), undef, 'an oversized value is refused');
is(&subs::house_key_share_kem_public('not base64 !!!'), undef, 'garbage is refused');
is(&subs::house_key_share_kem_public(''), undef, 'and an empty value names no key');

# --- the wrap: hybrid with both halves, alg 1 without -------------------------
my $blob3 = &subs::house_key_share_wrap($share, $x_pub_b64, $kem_b64);
my $raw3 = defined $blob3 ? decode_base64($blob3) : '';
is(substr($raw3, 0, 5), 'JHKY1', 'a device with an ML-KEM-768 half gets a JHKY1 share blob');
is(unpack('C', substr($raw3, 5, 1)), 3, 'written under alg 3');
is(&subs::house_key_unwrap($blob3, { x25519 => $x, mlkem768 => $kem_priv }), $share,
	'and the device unwraps it with both halves');
is(&subs::house_key_unwrap($blob3, $x), undef, 'the X25519 key alone does not open it');
is(&subs::house_key_share_alg_name($blob3), 'x25519+mlkem768', 'the alg name comes from the registry row');

my $blob1 = &subs::house_key_share_wrap($share, $x_pub_b64);
is(unpack('C', substr(decode_base64($blob1), 5, 1)), 1, 'a device without the KEM half falls back to alg 1');
is(&subs::house_key_unwrap($blob1, $x), $share, 'and opens with the X25519 key');
is(&subs::house_key_share_alg_name($blob1), 'x25519', 'recorded as x25519');

is(&subs::house_key_share_wrap($share, $x_pub_b64, encode_base64('z' x 40, '')), undef,
	'a malformed ML-KEM-768 half refuses the wrap instead of downgrading to alg 1');

# --- the device row as a wrap recipient ---------------------------------------
my $plan_only = &subs::house_key_share_recipient({ share_pubkey => $x_pub_b64 });
ok(ref($plan_only) eq 'Crypt::PK::X25519', 'an X25519-only device row is a classical recipient');
is(&subs::house_key_wrap_alg($plan_only), 1, 'and would be wrapped alg 1');
my $hybrid = &subs::house_key_share_recipient({ share_pubkey => $x_pub_b64, share_pubkey_kem => $kem_b64 });
ok(ref($hybrid) eq 'HASH' && $hybrid->{'x25519'} && $hybrid->{'mlkem768'}, 'a row with the KEM half is a hybrid recipient');
is(&subs::house_key_wrap_alg($hybrid), 3, 'and would be wrapped alg 3');
is(&subs::house_key_share_recipient({ share_pubkey => $x_pub_b64, share_pubkey_kem => 'bad' }), undef,
	'a row with a corrupt KEM half is refused');
is(&subs::house_key_share_recipient({ share_pubkey => encode_base64('short', ''), share_pubkey_kem => $kem_b64 }), undef,
	'a row with a bad X25519 half is refused');
is(&subs::house_key_share_recipient({}), undef, 'a row with no share key is not a recipient');

# --- the share key route ------------------------------------------------------
require "$root/lib/JawnOS/Controller/manager_security.pm";
{ package FakeSecurityCtx;
	sub new {
		my ($class, %o) = @_;
		return bless { %o, rendered => undef }, $class;
	}
	sub session {
		my ($self, $key, $value) = @_;
		$self->{'session'}{$key} = $value if @_ > 2;
		return $self->{'session'}{$key};
	}
	sub param { my ($self, $key) = @_; return $self->{'params'}{$key}; }
	sub render { my ($self, %o) = @_; $self->{'rendered'} = $o{'json'} // $o{'text'}; return 1; }
}
{
	my $make = sub {
		my (%params) = @_;
		return FakeSecurityCtx->new(
			session => { authentication => 'approved', privilege => 'citizen', device_uuid => 'dev-1' },
			params => \%params,
		);
	};
	my @updates;
	no warnings 'redefine';
	local *subs::db_update = sub { my ($table, $values, $where) = @_; push @updates, [ $table, $values, $where ]; return 1; };

	my $c = $make->(share_pubkey => $x_pub_b64, share_pubkey_kem => $kem_b64);
	Manager::action_38234($c);
	is(($c->{'rendered'} || {})->{'ok'}, 1, 'the share key route accepts an ML-KEM-768 half with the X25519 key');
	my $update = $updates[-1] ? $updates[-1][1] : {};
	is($update->{'share_pubkey'}, $x_pub_b64, 'it stores the X25519 half');
	is($update->{'share_pubkey_kem'}, $kem_b64, 'and the ML-KEM-768 half as base64 SPKI DER');
	is(($updates[-1] || [])->[0], 'paired_devices', 'on the paired device row');

	my $before = scalar @updates;
	$c = $make->(share_pubkey => $x_pub_b64, share_pubkey_kem => encode_base64('z' x 60, ''));
	Manager::action_38234($c);
	is(($c->{'rendered'} || {})->{'ok'}, 0, 'a malformed ML-KEM-768 half is refused');
	is(($c->{'rendered'} || {})->{'error'}, 'bad kem key', 'with a bad kem key error');
	is(scalar @updates, $before, 'and nothing is stored');

	# the route writes only the caller's session device, never a named one
	$c = $make->(share_pubkey => $x_pub_b64, device_uuid => 'other-device');
	Manager::action_38234($c);
	is_deeply($updates[-1][2], { uuid => 'dev-1' }, 'the share key is stored on the session device only');

	# the PEM form is accepted and stored as base64 SPKI DER
	$c = $make->(share_pubkey => $x_pub_b64, share_pubkey_kem => $kem_pub);
	Manager::action_38234($c);
	is(($c->{'rendered'} || {})->{'ok'}, 1, 'a PEM ML-KEM-768 half is accepted');
	is($updates[-1][1]{'share_pubkey_kem'}, $kem_b64, 'and stored in the one base64 DER form');

	$c = $make->(share_pubkey => $x_pub_b64);
	Manager::action_38234($c);
	is(($c->{'rendered'} || {})->{'ok'}, 1, 'a device that sends only the X25519 key still registers');
	ok(!exists $updates[-1][1]{'share_pubkey_kem'}, 'and the stored ML-KEM-768 half is left alone');

	$c = $make->(share_pubkey => $x_pub_b64, share_pubkey_kem => '');
	Manager::action_38234($c);
	is($updates[-1][1]{'share_pubkey_kem'}, '', 'an empty ML-KEM-768 half clears it');
}

done_testing();
