# tests-for: lib/JawnOS/Manager/Part18.pm
# covers:    A service charge belongs to the e-transfer it sits nearest, not to
#            an earlier transfer that happens to fall inside the three-day
#            window: Libro's 28 and 30 Nov e-transfers each carry a $1.50 fee,
#            and the 28 Nov line must not take the 30 Nov fee. A small remainder
#            after a transfer end already in the ledger is the fee, so it is
#            filed as an expense, not as a second transfer.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Time::Local qw(timegm);

my ($fh, $dbfile) = tempfile('jawnos-reconcile-fees-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, app_uuid text, account text, '
	. 'movement text, type text, amount real, total real, timestamp text, server_time text, '
	. 'ost text, source text, source_uuid text, item text, vendor text, currency text)');
$db->query('create table warehouse (uuid text, kind text, type text, movement text, account text, '
	. 'app text, project text, item text, model text, quantity real, unit text, amount real, '
	. 'tax real, aux real, total real, duration text, vendor text, manufacturer text, '
	. 'currency text, notes text, state text, warranty text, place text, data text, '
	. 'app_uuid text, source_uuid text, timestamp text, server_time text, ost text)');
$db->query('create table settings (uuid text, app text, device text, setting text, value text, '
	. 'subsetting text, server_time text, ost text, browser_tab_id text, seed text)');
$db->query('create table cache (app text, device text, context text, subcontext text, data text, uuid text, warranty text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

require JawnOS::Manager::Part18;

sub noon {
	my ($y, $m, $d) = @_;
	return timegm(0, 0, 12, $d, $m - 1, $y) * 1000;
}
sub add_money {
	my (%r) = @_;
	$db->query('insert into warehouse (uuid,kind,type,movement,account,app,total,amount,timestamp,item,vendor) '
		. 'values (?,?,?,?,?,?,?,?,?,?,?)',
		$r{'uuid'} || ('w-' . rand()), 'money', 'transaction', $r{'movement'},
		$r{'account'}, $r{'app'} || '', $r{'total'}, $r{'total'}, $r{'timestamp'} . '',
		$r{'item'} || '', $r{'vendor'} || '');
}

my $feb2  = noon(2026, 11, 2);
my $mar3  = noon(2026, 11, 3);
my $nov29 = noon(2026, 11, 29);
my $nov30 = noon(2026, 11, 30);

# The 2 Nov e-transfer: libro holds the -150 transfer, but its fee was booked to
# koho, so libro has only the transfer.
add_money(uuid => 'nov2-transfer', account => 'libro_chequing', movement => 'transfer', app => 'e-transfer', total => -150, timestamp => $mar3);
add_money(uuid => 'nov2-fee-koho', account => 'koho', movement => 'expense', app => 'e-transfer', total => -1.50, timestamp => $mar3);
# The 28 Nov e-transfer: the leg pair is backwards, and the fee is on libro.
add_money(uuid => 'nov28-libro', account => 'libro_chequing', movement => 'transfer', app => 'e-transfer', total => 45, timestamp => $nov29);
add_money(uuid => 'nov28-koho', account => 'koho', movement => 'transfer', app => 'e-transfer', total => -45, timestamp => $nov29);
add_money(uuid => 'nov28-fee', account => 'libro_chequing', movement => 'expense', app => 'e-transfer', total => -1.50, timestamp => $nov29, vendor => 'libro');
# The 30 Nov e-transfer: transfer and fee are both on libro.
add_money(uuid => 'nov30-libro', account => 'libro_chequing', movement => 'transfer', app => 'e-transfer', total => -200, timestamp => $nov30);
add_money(uuid => 'nov30-koho', account => 'koho', movement => 'transfer', app => 'e-transfer', total => 200, timestamp => $nov30);
add_money(uuid => 'nov30-fee', account => 'libro_chequing', movement => 'expense', app => 'e-transfer', total => -1.50, timestamp => $nov30, vendor => 'libro');

my $lines = [
	{ timestamp => $feb2,  amount => -151.50, description => 'e-Transfer - Out Koho Jawn including Service Charge of $-1.50', type => '' },
	{ timestamp => $nov29 - 86400000, amount => -46.50, description => 'e-Transfer - Out Koho Jawn including Service Charge of $-1.50', type => '' },
	{ timestamp => $nov30, amount => -201.50, description => 'e-Transfer - Out Koho Jawn including Service Charge of $-1.50', type => '' },
	{ timestamp => $nov30, amount => -4.00, description => ' Service Fee', type => '' },
];
my $result = Manager::bank_reconcile_result('libro_chequing', $lines, 'libro.csv', undef, undef, undef);
my ($two, $twentyeight, $thirty, $service) = @{ $result->{'lines'} };

is($two->{'record_amount'}, -1.50, 'the 2 Nov line leaves only the $1.50 remainder');
is($two->{'movement'}, 'expense', 'and files it as the fee, not a second transfer');
is(scalar @{ $two->{'parts'} || [] }, 1, 'the 2 Nov line takes its -150 transfer');

is($twentyeight->{'record_amount'}, -45.00, 'the 28 Nov line does not take the 30 Nov fee');
is($twentyeight->{'movement'}, 'transfer', 'its remainder is the missing transfer');
is(scalar @{ $twentyeight->{'parts'} || [] }, 1, 'it takes only its own fee');
is($twentyeight->{'parts'}->[0]->{'uuid'}, 'nov28-fee', 'and that fee is the 29 Nov one');

ok($thirty->{'settled'}, 'the 30 Nov line is settled');
is(scalar @{ $thirty->{'parts'} || [] }, 2, 'from its -200 transfer and its own fee');

is($service->{'amount'}, -4.00, 'the plain service fee is left whole');
is($service->{'movement'}, 'expense', 'and is an expense');
is(scalar @{ $service->{'parts'} || [] }, 0, 'it does not take the e-transfer fee');

my @outstanding = @{ $result->{'outstanding'} || [] };
is(scalar @outstanding, 1, 'only the reversed 28 Nov leg is outstanding');
is($outstanding[0]->{'total'}, 45, 'and it is the +45 left in libro');

# A stated service charge is the only small remainder an e-transfer line may
# take: an unrelated small row inside the window must stay outstanding.
{
	my $t = 1797500000000;
	my @lines = ( { timestamp => $t, amount => -101.50,
		description => 'e-Transfer - Out including Service Charge of $-1.50', service_charge => 1.50 } );
	my @cands = (
		{ uuid => 'main', timestamp => $t, total => -100 },
		{ uuid => 'coffee', timestamp => $t + 3600000, total => -1.00 },
	);
	my $out = Manager::bank_reconcile_match(\@lines, \@cands);
	is($lines[0]->{'record_amount'}, -1.50, 'the stated fee is left to record when its own row is missing');
	ok(!$lines[0]->{'settled'}, 'an unrelated small row does not settle the transfer line');
	is(scalar @{ $lines[0]->{'parts'} || [] }, 1, 'only the main move is taken');
	is(scalar @{$out}, 1, 'the unrelated row stays outstanding');
}

done_testing();
