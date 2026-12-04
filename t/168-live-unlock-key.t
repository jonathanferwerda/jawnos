# tests-for: lib/JawnOS/Domain/House2.pm lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/Loader.pm
# covers:    a live image whose vault was never seeded resolves its key from ~/UNLOCK-CODE.txt, judges it against the level-1 canary, and seeds the vault; a wrong code is refused and seeds nothing. A seal opens under exactly the key that made it; a rotation writes the oldkey row before the vault moves and re-seals a value under the new key; the queued key_reseal job and rotation_resume_check finish a rotation cut short; and an offline peer's catch-up pull records the prior key, marks the rotation pending and queues the re-seal.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "lib";
use Test::More;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use File::Slurp qw(write_file);
use JawnOSTest;

# VM 103's Exit failed because a live image never seeds the vault: firstboot
# builds the database with the unlock code as the level-1 canary and no ticket,
# and the live-local session opens the manager without passing through
# login_gate, which is the only thing that calls vault_seed. backup_now() then
# had no secret, openssl wrote nothing, and leave() refused (correctly) to
# shred the house behind it.
#
# The image writes its code beside the house (~/UNLOCK-CODE.txt, mode 0600) for
# the person at the machine, so suds_grabber() now reads it when the vault and
# the legacy ticket are both empty. suds_current() judges the candidate, so the
# file cannot become a key unless it is the canary's own secret.

my $root = root();
my $tmp  = tempdir('jawnos-unlock-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $code = '12345678';

# --- a machine shaped exactly like a fresh live image -----------------------
my $dir = "$tmp/image";
make_path("$dir/database", "$dir/scripts", "$dir/home");
copy("$root/database/schema.sql", "$dir/database/schema.sql") or die "schema: $!";
copy("$root/database/initial.enc", "$dir/database/initial.enc") or die "seed: $!";
copy("$root/scripts/jawnos_setup.pl", "$dir/scripts/jawnos_setup.pl") or die "setup: $!";
symlink("$root/perl", "$dir/perl") or die "perl: $!";
symlink("$root/lib",  "$dir/lib")  or die "lib: $!";

my $pid = open(my $setup, '-|');
die "fork: $!" unless defined $pid;
if (!$pid) {
	chdir $dir or exit 127;
	$ENV{'HOME'} = "$dir/home";
	open STDERR, '>&', \*STDOUT or exit 127;
	exec $^X, 'scripts/jawnos_setup.pl', '--seed', '--name', 'JawnOS', '--code', $code;
	exit 127;
}
my $setup_out = do { local $/; <$setup> };
close $setup;
is($? >> 8, 0, 'the live-image seed succeeds') or diag($setup_out);

# The app must read this tree, not the checkout's live database.
$subs::install_dir = $dir;
$subs::home_dir    = "$dir/home";
$gb::database_holder = {};

sub vault_rows {
	my $q = subs::db_query("select count(*) as n from settings where app = '__president' and setting = 'vault'");
	my $row = $q ? $q->hash : undef;
	return $row ? $row->{'n'} : -1;
}

# --- the precondition the failure came from --------------------------------
my @vault_before = subs::vault_read();
is(scalar(@vault_before), 0, 'a fresh live image has no vault');
my @legacy_before = subs::legacy_suds();
is(scalar(@legacy_before), 0, 'and no legacy ticket to derive the key');
is(vault_rows(), 0, 'the settings table holds no vault row');
is(subs::suds_grabber(), undef, 'with no local key, nothing resolves');

# --- a file that is not the canary's secret is not a key -------------------
write_file("$dir/home/UNLOCK-CODE.txt", "99999999\n");
is(subs::local_code_suds(), undef, 'a wrong code is refused by the canary');
is(subs::suds_grabber(), undef, 'and it does not become the key');
is(vault_rows(), 0, 'a wrong code seeds nothing');

write_file("$dir/home/UNLOCK-CODE.txt", "not-a-code\n");
is(subs::local_code_suds(), undef, 'a file that is not a numeric code is refused');

# --- the Windows installer keeps it beside the app dir, one level up --------
# Setup seeds before it knows who will run the house, so the code is written to
# the install root (<Install>\unlock-code.txt) while the app lives in
# <Install>\app. It is prose there, not a bare number.
my $install_code = "$tmp/unlock-code.txt";
write_file($install_code,
	"JawnOS unlock code: $code\r\n\r\nEnter this code at the JawnOS login screen.\r\n");
is(subs::local_code_suds(), $code, "the installer's file beside the app dir is read");
unlink $install_code;
is(subs::local_code_suds(), undef, 'and with it gone nothing else is a key');

# --- the machine's own code is the key, and it seeds the vault -------------
write_file("$dir/home/UNLOCK-CODE.txt", "  $code \n");
is(subs::local_code_suds(), $code, 'the code beside the house is accepted');
is(subs::suds_grabber(), $code, 'suds_grabber resolves it');
is(vault_rows(), 1, 'the vault is seeded from it');
my ($vault) = subs::vault_read();
is($vault, $code, 'the vault now carries the key');

my $canary = subs::db_select('security', ['credential'], { level => 1 })->hash->{'credential'};
is(subs::decrypter($vault, $canary), $code,
	'the backup secret resolves: decrypter(key, canary) is the key');

my $plain = "$tmp/plain.txt";
my $sealed = "$tmp/sealed.enc";
write_file($plain, 'the house ' x 6000);
ok(subs::openssl_file_crypt('e', 'aes-256-cbc', subs::decrypter($vault, $canary), $plain, $sealed, 0, 1),
	'a backup sealed with that secret succeeds');
cmp_ok(-s $sealed, '>', 5000, 'and holds real ciphertext, above the restore floor');

# --- once seeded, the vault is the source; the file may be deleted ---------
unlink "$dir/home/UNLOCK-CODE.txt";
$gb::suds = undef;
$gb::duty_time = undef;
$gb::database_holder = {};
is(subs::local_code_suds(), undef, 'no code file is left');
is(subs::suds_grabber(), $code, 'the seeded vault still resolves the key');

# --- the seal opens under exactly the key that made it ----------------------
# A JS1 blob names its format; decrypter_strict opens it under one secret and
# refuses the empty-key fallback. A value from the empty-passphrase era still
# opens under the empty secret, but a real key must not accept it.
subtest 'a stored value opens under exactly one secret' => sub {
	require JawnOS::Domain::Sync;
	require JawnOS::Domain::Crypt;

	my $K    = 'rotation-seal-key-one';
	my $Knew = 'rotation-seal-key-two';

	my $v = subs::encrypter($K, 'payload');
	like($v, qr/^JS1:/, 'encrypter writes a JS1 blob');
	is(subs::crypt_simple_unwrap($K, $v), 'payload', 'the sealing key unwraps it');
	is(subs::crypt_simple_unwrap($Knew, $v), undef, 'a different key does not');

	my $empty = subs::encrypter('', 'payload');
	is(subs::crypt_simple_unwrap('', $empty), 'payload',
		'a value sealed under the empty secret opens with it');
	is(subs::crypt_simple_unwrap($K, $empty), undef,
		'but a real key refuses it instead of falling back');
};

# --- a rotation moves a value to the new key --------------------------------
# The sweep's first step is one value from one house key to another; the result
# is a fresh JS1 blob the new key opens.
subtest 'a rotation re-seals a value under the new key' => sub {
	require JawnOS::Domain::Sync;
	require JawnOS::Domain::Crypt;

	my $K    = 'rotation-seal-key-one';
	my $Knew = 'rotation-seal-key-two';
	my $v    = subs::encrypter($K, 'payload');

	my $re = subs::rotation_reseal_value($v, $K, $Knew);
	ok(defined $re, 'a rotation re-seals the value');
	like($re // '', qr/^JS1:/, 'under the new key, as a JS1 blob');
	is(subs::decrypter($Knew, $re), 'payload', 'and the new key opens it');
};

# --- a rotation writes the oldkey row before anything moves -----------------
# A kill between the vault flip and the sweep must leave the old key reachable
# from the new one, so the wrap lands first.
sub slurp_source {
	my ($rel) = @_;
	open(my $fh, '<', "$root/$rel") or die "open $rel: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub sub_body {
	my ($rel, $name) = @_;
	my $text = slurp_source($rel);
	return $1 if $text =~ /^sub\s+\Q$name\E[^\n]*\n(.*?)^\}/ms;
	return '';
}

my $rotate    = sub_body('lib/JawnOS/Domain/Crypt.pm', 'rotate_house_key');
my $oldkey_at = index($rotate, "level => 'oldkey'");
my $seed_at   = index($rotate, 'vault_seed($Knew');
my $canary_at = index($rotate, 'update security set credential');
cmp_ok($oldkey_at, '>=', 0, 'the rotation writes an oldkey row');
cmp_ok($seed_at, '>', $oldkey_at, 'before the vault moves to the new key');
cmp_ok($canary_at, '>', $oldkey_at, 'and before the level-1 canary is rewritten');

# --- the queue finishes a rotation cut short --------------------------------
like(sub_body('lib/JawnOS/Domain/Key.pm', 'minion_task_list'),
	qr/key_reseal\s*=>\s*\\&rotation_sweep_job/,
	'the queue runs key_reseal through rotation_sweep_job');
like(sub_body('lib/JawnOS/Domain/Crypt.pm', 'rotation_resume_check'),
	qr/enqueue\(\s*'key_reseal'/,
	'a pending marker enqueues the finishing sweep');

# --- an offline peer's catch-up pull keeps the key it left -----------------
# A machine that was offline during a rotation still holds the replaced key.
# A named-peer probe returns before it touches the live house; a real pull
# records the prior key, marks the rotation pending, then queues both re-seals.
my $pull     = sub_body('lib/JawnOS/Domain/House2.pm', 'vault_pull_from_peer');
my $probe_at = index($pull, 'return $suds if scalar keys %only;');
my $pold_at  = index($pull, "level => 'oldkey'");
my $pmark_at = index($pull, "setting => 'rotation_pending'");
my $pkey_at  = index($pull, "enqueue('key_reseal'");
my $pfold_at = index($pull, "enqueue('folders_reseal'");
cmp_ok($probe_at, '>=', 0, 'a named-peer probe returns before writing anything');
cmp_ok($probe_at, '<', $pold_at, 'the probe guard precedes the oldkey row');
cmp_ok($pold_at, '<', $pmark_at, 'the oldkey row precedes the pending marker');
cmp_ok($pmark_at, '<', $pkey_at, 'the marker precedes the key re-seal');
cmp_ok($pkey_at, '<', $pfold_at, 'and the key re-seal precedes the folder re-seal');

done_testing();
