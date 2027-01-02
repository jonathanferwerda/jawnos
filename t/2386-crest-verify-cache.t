# tests-for: lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/crest_misc.pm lib/JawnOS/Controller/box_office_misc.pm docs/crypto-profile.md
# covers:    the S7 review follow-ups (job 00001397): crest_verify_record caches
#            its outcome for 60 s keyed by the canonical JSON plus both
#            signatures (a cold CK3/hybrid check forks openssl; the repeat does
#            not; a forged record is cached negative too; a 0 s TTL re-runs the
#            check; the map stays bounded; retiring the registry row refuses at
#            once even with a cached ok), crest_key_generate records its chosen
#            tag in $crest_key_mint_tag (CK3 on this box), the public routes
#            that verify a crest code call crest_verify_rate_ok (its cache row
#            keeps the caller in subcontext and the constant crest in device,
#            job 00001448) and the cleanup fails open without a store, and the
#            registry's pure ml-dsa rows are non-hybrid lattice rows.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64 decode_base64);
use JawnOSTest;

plan skip_all => 'openssl is not available' if system('openssl', 'version') != 0;

my $root = abs_path("$FindBin::Bin/..");

# --- a PATH shim around the real openssl logs each call ----------------------
my ($real_dir) = grep { -x "$_/openssl" } split /:/, $ENV{'PATH'};
my $real = "$real_dir/openssl";
my $shim_dir = tempdir('jawnos-crest-count-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $log = "$shim_dir/calls.log";
write_file("$shim_dir/openssl", "#!/bin/sh\necho \"\$*\" >> '$log'\nexec '$real' \"\$@\"\n");
chmod 0755, "$shim_dir/openssl";
local $ENV{'PATH'} = "$shim_dir:$ENV{'PATH'}";
my $calls = sub {
	my $text = -e $log ? read_file($log) : '';
	unlink $log if -e $log;
	return scalar(() = $text =~ /\n/g);
};

# --- a fresh CK3 record ------------------------------------------------------
%subs::crest_verify_cache = ();
my ($pub, $priv) = &subs::crest_key_generate();
is($subs::crest_key_mint_tag, 'CK3', 'crest_key_generate records the chosen CK3 tag (ML-DSA-87)');
my $record = {
	uuid => 'cache-uuid', name => 'House', pubkey => encode_base64($pub, ''),
	fingerprint => &subs::crest_fingerprint($pub), version => 1, issued => 1700000000000,
};
my $signed = &subs::crest_sign_record($record, $priv);
ok(ref $signed eq 'HASH' && $signed->{'sig'}, 'a CK3 record signs');
is($signed->{'alg'}, 'ed25519+ml-dsa-87', 'with the hybrid ML-DSA-87 alg');
$calls->();

# --- the cache: a cold check forks openssl, a repeat does not ----------------
is(&subs::crest_verify_record($signed), 1, 'the hybrid record verifies (cold)');
cmp_ok($calls->(), '>=', 1, 'and the cold check runs openssl');
is(&subs::crest_verify_record($signed), 1, 'the same record verifies again');
is($calls->(), 0, 'from the cache, with no openssl spawn');
{
	local $subs::crest_verify_cache_ttl = 0;
	is(&subs::crest_verify_record($signed), 1, 'with a 0 s TTL the record still verifies');
	cmp_ok($calls->(), '>=', 1, 'and openssl runs again');
}

# --- a forged record is cached negative too ----------------------------------
{
	my $bad = { %$signed };
	my $raw = decode_base64($bad->{'sig_mldsa'});
	substr($raw, 0, 1) = chr(ord(substr($raw, 0, 1)) ^ 1);
	$bad->{'sig_mldsa'} = encode_base64($raw, '');
	%subs::crest_verify_cache = ();
	is(&subs::crest_verify_record($bad), 0, 'a wrong ML-DSA-87 signature is refused (cold)');
	cmp_ok($calls->(), '>=', 1, 'after an openssl check');
	is(&subs::crest_verify_record($bad), 0, 'and a repeat is refused too');
	is($calls->(), 0, 'from the negative cache');
}

# --- retiring the registry row refuses at once, cache or not -----------------
{
	%subs::crest_verify_cache = ();
	is(&subs::crest_verify_record($signed), 1, 'the record verifies and caches');
	my $row = &subs::crypto_profile_row('crest_signature', 'ed25519+ml-dsa-87');
	my $was = $row->{'status'};
	$row->{'status'} = 'retired';
	is(&subs::crest_verify_record($signed), 0, 'retiring the row refuses at once despite the cached ok');
	$row->{'status'} = $was;
	is(&subs::crest_verify_record($signed), 1, 'and restoring the row lets it verify again');
}

# --- the cache map stays bounded ---------------------------------------------
{
	%subs::crest_verify_cache = ();
	local $subs::crest_verify_cache_max = 2;
	for my $i (1 .. 3) {
		my $r = &subs::crest_sign_record({ %$record, uuid => "cache-$i" }, $priv);
		is(&subs::crest_verify_record($r), 1, "distinct record $i verifies");
		$calls->();
	}
	cmp_ok(scalar(keys %subs::crest_verify_cache), '<=', 2, 'the cache map is capped at the max entries');
}

# --- the pure-record branch only reaches non-hybrid lattice rows -------------
{
	my @pure = grep { ($_->{'use'} // '') eq 'crest_signature' && ($_->{'family'} // '') eq 'lattice'
		&& !$_->{'hybrid'} && ($_->{'id'} // '') =~ /^ml-dsa-\d+$/ } @subs::crypto_profile;
	ok(scalar(@pure) >= 2, 'the registry has non-hybrid lattice ml-dsa-<bits> rows for the pure branch');
}

# --- the public routes are per-source rate limited ---------------------------
{
	my $crest = read_file("$root/lib/JawnOS/Controller/crest_misc.pm");
	like($crest, qr/crest_verify_rate_ok\(\$c, 'profile'/, 'the public crest lookup route is per-source rate limited');
	my $box = read_file("$root/lib/JawnOS/Controller/box_office_misc.pm");
	like($box, qr/crest_verify_rate_ok\(\$c, 'ticket'/, 'the public store ticket form is per-source rate limited');
	ok(&subs::crest_verify_rate_ok(undef, 'test', 1, 60), 'the rate limit fails open without a caller or store');
		my $crypt_pm = read_file("$root/lib/JawnOS/Domain/Crypt.pm");
		like($crypt_pm, qr/device => 'crest'/, 'the rate-limit row keeps the device column the constant crest');
		like($crypt_pm, qr/subcontext => \$caller/, 'the caller address rides in subcontext only');
		like($crypt_pm, qr/'__president', 'crest', \$context, \$caller, \$now_ms/, 'the count and delete predicates name the constant device and the caller subcontext');
	# The check names every column of idx1_cache (app, device, context, subcontext)
	# so it is an index seek rather than a scan of the cache table (Freja II speed).
	require DBI;
	my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('CREATE TABLE cache (timestamp VARCHAR(255), server_time VARCHAR(255), app LONGTEXT, context VARCHAR(255), warranty VARCHAR(25), subcontext VARCHAR(25), device VARCHAR(10), uuid VARCHAR(255) unique, ost VARCHAR(25), data BLOB)');
	$dbh->do('CREATE INDEX idx1_cache on cache (app,device,context,subcontext)');
	my $plan = $dbh->selectall_arrayref(q{EXPLAIN QUERY PLAN select count(*) as c from cache where app = ? and device = ? and context = ? and subcontext = ? and server_time > ?}, { Slice => {} }, '__president', 'crest', 'crest_verify_profile', '10.0.0.2', 0);
	my $plan_text = join(' ', map { $_->{'detail'} // '' } @$plan);
	like($plan_text, qr/idx1_cache/, 'the rate-limit count uses the idx1_cache index rather than a scan');
	$dbh->disconnect;
}

# --- the chosen tag is reported from the mint path ---------------------------
{
	my $part = read_file("$root/lib/JawnOS/Manager/Part21.pm");
	like($part, qr/key_tag\s*=>\s*\$subs::crest_key_mint_tag/, 'the crest mint result carries the chosen key tag');
}

done_testing();
