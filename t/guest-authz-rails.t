# tests-for: lib/JawnOS/Controller/download_program_misc.pm lib/JawnOS/Controller/mail_misc.pm lib/JawnOS/Manager/Part25.pm perl/hooks.pl
# covers:    Visitor/guest sessions are refused on owner-only and mesh/local mail
#           hand-over rails; loopback address equality does not bypass the mail
#           hand-over guest block; the mail settings sync is house-only; and the
#           state-changing GET mail poll is behind the CSRF origin gate.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();

# ---- fakes: a request context with no Mojo app -----------------------------

package SecLog;
sub new { bless {}, shift }
sub info  { }
sub error { }
sub warn  { }
sub debug { }
package main;

package SecTx;
sub new {
	my ($class, %a) = @_;
	return bless \%a, $class;
}
sub remote_address { return $_[0]{remote_address}; }
sub local_address  { return $_[0]{local_address}; }
package main;

package SecCtx;
sub new {
	my ($class, %a) = @_;
	return bless {
		session  => $a{session} || {},
		param    => $a{param}   || {},
		tx       => $a{tx},
		rendered => [],
	}, $class;
}
sub session { my ($s, $k) = @_; return $s->{session}{$k}; }
sub param   { my ($s, $k) = @_; return $s->{param}{$k}; }
sub tx      { my ($s) = @_; return $s->{tx}; }
sub render  { my ($s, %o) = @_; push @{ $s->{rendered} }, \%o; return $s; }
package main;

# In the test process both ends are loopback, exactly the topology a tunnel
# proxy produces: remote_address eq local_address. The old local_door carve-out
# trusted that as a mesh proof.
my $loopback = SecTx->new(remote_address => '127.0.0.1', local_address => '127.0.0.1');

# ---- 1. /download_program is owner-only ------------------------------------

require "$root/lib/JawnOS/Controller/download_program_misc.pm";

sub download_with {
	my ($sess) = @_;
	my $c = SecCtx->new(session => $sess, tx => $loopback);
	Manager::action_14674($c);
	return $c;
}

my $dl_guest = download_with({ authentication => 'approved', privilege => 'guest' });
is($dl_guest->{rendered}[0]{status}, 403, 'download_program: an approved guest is 403');
like($dl_guest->{rendered}[0]{text}, qr/denied/i, 'download_program: the guest is told it is denied');

my $dl_resident = download_with({ authentication => 'approved', privilege => 'resident' });
is($dl_resident->{rendered}[0]{status}, 403, 'download_program: a resident is 403 (owner/citizen only)');

my $dl_anon = download_with({});
is($dl_anon->{rendered}[0]{status}, 403, 'download_program: an unapproved session is 403');

# ---- 2. the house privilege ladder -----------------------------------------

ok(!subs::privilege_is_house('guest'),    'guest is below the house rung');
ok(!subs::privilege_is_house('visitor'),  'visitor is below the house rung');
ok(!subs::privilege_is_house(''),         'an unknown/empty privilege is below the house rung');
ok( subs::privilege_is_house('resident'), 'resident is a house session');
ok( subs::privilege_is_house('citizen'),  'citizen is a house session');

# ---- 3. POST /mail/msg refuses a visitor even on the loopback door ---------

require "$root/lib/JawnOS/Controller/mail_misc.pm";
{ no warnings 'once'; $Manager::log = SecLog->new; }

sub mail_post_with {
	my ($sess) = @_;
	my $c = SecCtx->new(
		session => $sess,
		# a valid empty message, no signatorial and no uuid: exercises the auth
		# door without a db_insert, peer relay or backtick side effect.
		param => { msg => '{}' },
		tx    => $loopback,
	);
	Manager::action_45946($c);
	return $c;
}

my $mail_guest = mail_post_with({ authentication => 'approved', privilege => 'guest', ticket_uuid => 'T1' });
my $gr = $mail_guest->{rendered}[0];
ok($gr, 'mail hand-over: a guest request is answered');
is($gr && $gr->{json}{ok}, 0, 'mail hand-over: a guest insert/relay is refused');
like(($gr && $gr->{json}{error}) || '', qr/visitor|websocket/i,
	'mail hand-over: the guest is directed to the scoped websocket rail');

my $mail_resident = mail_post_with({ authentication => 'approved', privilege => 'resident' });
my $rr = $mail_resident->{rendered}[0];
ok($rr, 'mail hand-over: a resident request is answered');
is(($rr && $rr->{json}{error}), undef, 'mail hand-over: a house resident is not turned away');

my $mail_citizen = mail_post_with({ authentication => 'approved', privilege => 'citizen' });
my $cr = $mail_citizen->{rendered}[0];
is(($cr && $cr->{json}{error}), undef, 'mail hand-over: a house citizen is not turned away');

# ---- 4. source-level guards for the rails that render whole views ----------
#
# mail_checker and the CSRF dispatcher build full HTML/Mojo transactions, so the
# gate is asserted at the source boundary the same way t/257 and t/2020 do.

my $part25 = read_file("$root/lib/JawnOS/Manager/Part25.pm");
like($part25,
	qr/\$pre_settings\s*=\s*\[\]\s*unless\s*&\s*subs::privilege_is_house\s*\(/,
	'mail_checker: pushed settings are emptied for non-house sessions before the sync loop');

my $hooks = read_file("$root/perl/hooks.pl");
like($hooks, qr/my %csrf_get\b.*?\/mail\/homepage_form/s,
	'CSRF: the state-changing GET /mail/homepage_form is in the csrf_get origin list');

my $dl_src = read_file("$root/lib/JawnOS/Controller/download_program_misc.pm");
like($dl_src, qr/eq 'citizen'/, 'download_program source carries the owner-rung check');

my $mail_src = read_file("$root/lib/JawnOS/Controller/mail_misc.pm");
like($mail_src, qr/visitor uses the websocket rail/, 'mail hand-over source carries the visitor refusal');
like($mail_src, qr/privilege_is_house/, 'mail hand-over source gates the live-session proof to house');

done_testing();
