# tests-for: lib/JawnOS/Domain/Dns.pm lib/JawnOS/Domain/Loader.pm scripts/jawnos_network.pl scripts/jawnos_dns_resolver.pl perl/help/topics_web.pl docs/house-dns.md
# covers:    the house DNS client wiring (job 00001362): the resolver status row,
#            the client resolver order, the Network page's house_dns_status, the
#            snapshot publisher script and the network help topic's House DNS line.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use JSON::PP ();

require "$FindBin::Bin/../lib/JawnOS/Domain/Dns.pm";

my $root = abs_path("$FindBin::Bin/..");

my @rows = (
	{ hostname => 'hub', ip => '192.168.1.10', tailnet_ip => '100.64.0.5', ws_port => '45545', signatorial => 'hub-sig' },
	{ hostname => 'laptop', ip => '10.0.0.7', tailnet_ip => '100.64.0.9', signatorial => 'laptop-sig' },
);
my $zone = subs::house_dns_zone_build(\@rows, { ttl => 30 });

my $status = subs::house_dns_status_row($zone, { port => 53, upstream => '1.1.1.1:53', daemon => 'running' });
is($status->{'present'}, 1, 'a built zone is present');
is($status->{'zone'}, 'house.internal', 'the status names the dedicated house zone');
is($status->{'names'}, 2, 'and counts the names');
is($status->{'clients'}, 4, 'and the roster addresses');
is($status->{'ttl'}, 30, 'and the zone TTL');
is($status->{'port'}, 53, 'and the listener port');
is($status->{'upstream'}, '1.1.1.1:53', 'and the upstream');
is($status->{'guest'}, 'refused', 'the status states the guest policy');
is($status->{'blackout'}, 'clean_fail_resolve_by_address', 'and the blackout policy');
my $absent = subs::house_dns_status_row(undef, {});
is($absent->{'present'}, 0, 'no zone answers present => 0');
is($absent->{'guest'}, 'refused', 'and still states the policy');

my $vpn_order = subs::house_dns_resolver_order('vpn', '100.64.0.5', [ '8.8.8.8', '1.1.1.1' ]);
is($vpn_order->{'house'}, 1, 'on the VPN path the house resolver leads');
is_deeply($vpn_order->{'servers'}, [ '100.64.0.5', '8.8.8.8', '1.1.1.1' ], 'with the machine resolvers after it');
is($vpn_order->{'search'}, 'house.internal', 'and the house zone as the search domain');
my $lan_order = subs::house_dns_resolver_order('lan', '192.168.1.10', [ '8.8.8.8' ]);
is($lan_order->{'house'}, 1, 'the LAN path also uses the house resolver (by its LAN address)');
my $none_order = subs::house_dns_resolver_order('none', '100.64.0.5', [ '8.8.8.8' ]);
is($none_order->{'house'}, 0, 'without a house path the house resolver does not lead');
is_deeply($none_order->{'servers'}, [ '8.8.8.8' ], 'the client keeps its own resolvers');
my $bad_order = subs::house_dns_resolver_order('vpn', 'not-an-address', [ '8.8.8.8', 'junk' ]);
is($bad_order->{'house'}, 0, 'a malformed house address never leads');
is_deeply($bad_order->{'servers'}, [ '8.8.8.8' ], 'and a junk upstream is dropped');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/house_dns_status_row/, 'the status row sub is mapped in Loader.pm');
like($loader, qr/house_dns_resolver_order/, 'and the resolver order sub');
like($loader, qr/house_dns_ipv4_ok/, 'and the strict IPv4 check');
is(subs::house_dns_ipv4_ok('100.64.0.5'), 1, 'a sound dotted quad passes the strict check');
is(subs::house_dns_ipv4_ok('999.1.1.1'), 0, 'a 999 octet is refused');
is(subs::house_dns_ipv4_ok('01.2.3.4'), 0, 'a leading-zero octet is refused');
is(subs::house_dns_ipv4_ok("100.64.0.5\nnameserver 1.1.1.1"), 0, 'a newline cannot ride an address');
is(subs::house_dns_resolver_order('vpn', '999.1.1.1', ['1.1.1.1'])->{'house'}, 0, 'a 999 house address never leads the resolver order');

my $network = read_file("$root/scripts/jawnos_network.pl");
like($network, qr/^sub house_dns_status \{/m, 'the Network script reads the house DNS status');
like($network, qr/\t\tdns       => house_dns_status\(\),/, 'and vpn_status carries the dns block');
like($network, qr/guest    => 'refused'/, 'the status states the guest policy');
like($network, qr/blackout => 'clean_fail_resolve_by_address'/, 'and the blackout policy');

# The status reader only returns documented fields and tolerates a bad file.
my $dir = tempdir(CLEANUP => 1);
my $status_path = "$dir/dnsd.json";
write_file($status_path, JSON::PP->new->encode({
	zone => 'house.internal', digest => 'abc123', names => 3, clients => 5, ttl => 60,
	port => 53, upstream => '1.1.1.1:53', daemon => 'running', dropped => 2, secret => 'must-not-surface',
}));
$ENV{'JAWNOS_DNSD_STATUS'} = $status_path;
my $sub = do {
	open my $fh, '<', "$root/scripts/jawnos_network.pl" or die $!;
	local $/;
	my $text = <$fh>;
	$text =~ /(sub house_dns_status \{.*?\n\})/s ? $1 : '';
};
ok(length $sub, 'the house_dns_status body was extracted from the Network script');
# Run the real sub in a child perl so its package globals ($JSON) are the script's.
my $probe = <<'PERL';
use strict; use warnings; use JSON::PP ();
my $JSON = JSON::PP->new;
my $src = do { local $/; open my $fh, '<', $ARGV[0] or die $!; <$fh> };
my ($sub) = $src =~ /(sub house_dns_status \{.*?\n\})/s;
die "no sub\n" unless $sub;
eval $sub;
die $@ if $@;
my $row = house_dns_status();
print join(',', map { "$_=$row->{$_}" } sort keys %$row), "\n";
PERL
write_file("$dir/probe.pl", $probe);
my $out = `$^X '$dir/probe.pl' '$root/scripts/jawnos_network.pl' 2>&1`;
is($? >> 8, 0, 'the status reader ran') or diag($out);
like($out, qr/present=1/, 'a written status file is present');
like($out, qr/zone=house\.internal/, 'with the zone');
like($out, qr/names=3/, 'and the name count');
like($out, qr/upstream=1\.1\.1\.1:53/, 'and the upstream');
like($out, qr/dropped=2/, 'and the dropped count');
unlike($out, qr/must-not-surface/, 'an extra key in the file never surfaces');
like($out, qr/guest=refused/, 'the guest policy is always reported');

$ENV{'JAWNOS_DNSD_STATUS'} = "$dir/missing.json";
my $missing = `$^X '$dir/probe.pl' '$root/scripts/jawnos_network.pl' 2>&1`;
like($missing, qr/present=0/, 'a missing status file answers present => 0');
like($missing, qr/guest=refused/, 'and still reports the policy');

delete $ENV{'JAWNOS_DNSD_STATUS'};

# --- the publisher script -----------------------------------------------------
my $script = "$root/scripts/jawnos_dns_resolver.pl";
like(read_file($script), qr/^# jawnos_dns_resolver\.pl/m, 'the resolver script names itself');
my $rows_json = "$dir/rows.json";
write_file($rows_json, JSON::PP->new->encode(\@rows));
my $zone_file = "$dir/dnsd.zone";
my $pub_status = "$dir/pub.json";
my $pub = `$^X '$script' --publish --rows-json '$rows_json' --zone-file '$zone_file' --status-file '$pub_status' 2>&1`;
is($? >> 8, 0, 'the publisher exits 0') or diag($pub);
like($pub, qr/published zone house\.internal names=2/, 'and reports the zone it published');
my $snap = read_file($zone_file);
like($snap, qr/^jpndns 1$/m, 'the snapshot names its format version');
like($snap, qr/^zone house\.internal$/m, 'the snapshot carries the zone');
like($snap, qr/^name hub \d+ /m, 'and the hub name');
like($snap, qr/^client 192\.168\.1\.10$/m, 'and the roster clients');
like(read_file($pub_status), qr/"zone"\s*:\s*"house\.internal"/, 'the status file carries the zone');
my $chk = `$^X '$script' --check --zone-file '$zone_file' --status-file '$pub_status' 2>&1`;
is($? >> 8, 0, 'the check passes on a published zone') or diag($chk);
like($chk, qr/policy: zone=house\.internal guest=refused blackout=clean_fail_resolve_by_address/, 'and prints the policy');
my $missing_chk = `$^X '$script' --check --zone-file '$dir/nope.zone' --status-file '$dir/nope.json' 2>&1`;
isnt($missing_chk, 0, 'the check fails when nothing is published');

# --- the help topic ------------------------------------------------------------
my $topic = read_file("$root/perl/help/topics_web.pl");
like($topic, qr/House DNS line shows the zone \(house\.internal\)/, 'the network help topic describes the House DNS line');
like($topic, qr/guests are refused/, 'including the guest policy');
like($topic, qr/resolves by address/, 'and the blackout behaviour');

my $doc = read_file("$root/docs/house-dns.md");
like($doc, qr/jawnos_dns_resolver\.pl/, 'the design note names the publisher script');

done_testing();
