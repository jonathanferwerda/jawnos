# tests-for: perl/tls.pl scripts/tls_issue.pl
# covers:    The certbot manual-hook command must start with a bare executable
#            path. certbot 5.x validates the hook's first whitespace-separated
#            token as a literal path, so a quoted interpreter ("'/usr/bin/perl'
#            …") is reported as "not found" and the renewal never reaches ACME.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Date::Parse qw(str2time);

require "$FindBin::Bin/../perl/tls.pl";

my $plain = tls::certbot_hook('/usr/bin/perl', '/home/jawn/jawnos/scripts/tls_issue.pl');

is(
	$plain->{'hook'},
	'/usr/bin/perl /home/jawn/jawnos/scripts/tls_issue.pl hook',
	'ordinary paths are unquoted'
);
is($plain->{'disable_validation'}, 0, 'and certbot keeps checking the hook');

# This is the exact thing certbot looks up: the first token, as written.
my ($first) = split ' ', $plain->{'hook'};
ok(-x $first, 'the first token is an executable path');
unlike($first, qr/['"]/, 'the first token carries no quotes');

my $spaced = tls::certbot_hook('/opt/Perl 5/bin/perl', '/srv/my tree/scripts/tls_issue.pl');
is(
	$spaced->{'hook'},
	'"/opt/Perl 5/bin/perl" "/srv/my tree/scripts/tls_issue.pl" hook',
	'a path with a space is quoted so the shell keeps it whole'
);
is($spaced->{'disable_validation'}, 1, 'and the check is off, because it cannot parse quotes');

# --- one certificate per machine -------------------------------------------
# A wildcard key copied to every machine lets any one of them impersonate the
# whole domain. --host asks ACME for this machine's own name only, in its own
# certbot lineage, so a host run can never rotate the house's wildcard.
my $issuer = do {
	open(my $fh, '<', "$FindBin::Bin/../scripts/tls_issue.pl") or die $!;
	local $/;
	<$fh>;
};
like($issuer, qr/\$host_mode = 1 if \$ARGV\[\$i\] eq '--host'/, 'the issuer takes --host');
like($issuer, qr/\$host_mode \? \(\) : \('-d', '\*\.' \. \$domain\)/,
	'a host certificate asks ACME for no wildcard');
like($issuer, qr/\$cert_name = 'host-' \. \$slug/, 'and gets a certbot lineage of its own');
like($issuer, qr/\$out_dir = \$ARGV\[\$i \+ 1\] if \$ARGV\[\$i\] eq '--out'/,
	'it can install somewhere other than server/, for a staged rollout');
like($issuer, qr/copy\(\$full, "\$out_dir\/fullchain\.pem"\)/, 'the pair is installed under --out');
unlike($issuer, qr/'-d', '\*\.' \. \$domain,\n\t'--email'/, 'the wildcard stays the default branch');

# --- the expiry watch (slice 00000187) ---------------------------------------
# --check is a read-only report of days remaining for the three dated
# certificates: the house wildcard, the VPS apex pair and the tailnet control
# certificate. It must never ask ACME, take the issue lock or write the status.
like($issuer, qr/\$check_mode = 1 if \$ARGV\[\$i\] eq '--check'/, 'the issuer takes --check');
like($issuer, qr/jawnos-tls\.timer/, 'the report names the wildcard renewal timer');
like($issuer, qr/headscale-tls-renew\.timer/, 'the report names the control certificate renewal timer');
like($issuer, qr/thejunderground\.com/, 'the report covers the VPS apex pair');
like($issuer, qr/headscale\.jonferwerda\.com/, 'the report covers the control certificate');
like($issuer, qr/cert_days_remaining/, 'the report computes days remaining');
my ($check_block) = $issuer =~ /(if \(\$check_mode\) \{.*?\n\}\n)/s;
ok(defined $check_block && length $check_block, 'the check block is in tls_issue.pl');
unlike($check_block // '', qr/certbot|certonly|say_status|tls_status_write|flock/,
	'--check asks no ACME, writes no status and takes no lock');

is(tls::cert_days_remaining('notAfter=Feb  9 04:18:12 2027 GMT', str2time('2027-02-01 04:18:12 GMT')), 8,
	'days remaining counts from notAfter');
is(tls::cert_days_remaining('Feb  9 04:18:12 2027 GMT', str2time('2027-02-09 04:18:12 GMT')), 0,
	'and a bare date stamp reads the same');
is(tls::cert_days_remaining('', 0), undef, 'an empty stamp is unreadable');
is(tls::cert_days_remaining('not a date', 0), undef, 'a garbled stamp is unreadable');

done_testing();
