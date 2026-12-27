# tests-for: qa/lib/Oracle.pm qa/ui/oracle_parity.pl qa/ui/oracle_baselines.pl qa/run.pl t/2211-oracle-notify.t
# covers:    the opt-in charm review notify wiring: Oracle::notify_findings posts
#            a finding to /manager/intelligence/claims/charm/notify over loopback,
#            the parity/baselines/QA runner expose --notify-url and stay silent
#            unless a URL is configured.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use IO::Socket::INET;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/qa/lib/Oracle.pm";

my $dir = tempdir(CLEANUP => 1);
my $listen = IO::Socket::INET->new(
	LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 5, ReuseAddr => 1,
);
plan skip_all => 'cannot bind a loopback listener' unless $listen;
my $port = $listen->sockport;
my $capture = "$dir/request.txt";
my $pid = fork();
die "fork failed: $!" unless defined $pid;
if ($pid == 0) {
	$SIG{'ALRM'} = sub { exit 2 };
	alarm 10;
	my $conn = $listen->accept();
	exit 3 unless $conn;
	binmode $conn;
	my $req = '';
	while (my $line = <$conn>) {
		$req .= $line;
		last if $line =~ /^\r?\n$/;
	}
	my ($len) = $req =~ /Content-Length:\s*(\d+)/i;
	if ($len) {
		my $body = '';
		my $got = read($conn, $body, $len);
		$req .= $body if defined $got;
	}
	if (open(my $fh, '>', $capture)) {
		print $fh $req;
		close $fh;
	}
	print $conn "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"ok\":1}";
	close $conn;
	exit 0;
}
close $listen;

{
	local $ENV{'JAWNOS_ORACLE_NOTIFY_URL'} = '';
	local $ENV{'JAWNOS_ORACLE_NOTIFY_COOKIE'} = '';
	my $res = Oracle::notify_findings(
		[ {
			rule => 'visual_flat_palette', detail => '100% neutral palette',
			count => 2, route => '/manager', evidence => { screenshot => '/tmp/x.png' },
		} ],
		url => "http://127.0.0.1:$port", cookie => 'jawnos_session=test',
		engine => 'jawnweb', report => 'qa/ui/baselines/jawn-web.json',
	);
	waitpid($pid, 0);
	is($res->{'ok'}, 1, 'notify_findings reports success');
	is($res->{'skipped'}, 0, 'nothing was skipped with a URL');
	is($res->{'sent'}, 1, 'one finding was posted');
	is($res->{'url'}, "http://127.0.0.1:$port/manager/intelligence/claims/charm/notify",
		'the endpoint is the charm notify route');
}
my $req = read_file($capture);
like($req, qr{POST /manager/intelligence/claims/charm/notify HTTP/},
	'the POST hits the charm notify route');
like($req, qr/rule=visual_flat_palette/, 'carrying the rule');
like($req, qr/route=%2Fmanager/, 'the route');
like($req, qr/engine=jawnweb/, 'the engine');
like($req, qr/count=2/, 'and the count');
like($req, qr/Cookie:\s*jawnos_session=test/i, 'with the configured cookie header');

for my $name (qw(oracle_parity.pl oracle_baselines.pl)) {
	my $src = read_file("$root/qa/ui/$name");
	like($src, qr/--notify-url/, "$name accepts --notify-url");
	like($src, qr/Oracle::notify_findings/, "$name calls Oracle::notify_findings");
}
my $runner = read_file("$root/qa/run.pl");
like($runner, qr/--notify-url/, 'qa/run.pl accepts --notify-url');
like($runner, qr/Oracle::notify_findings/, 'and calls Oracle::notify_findings for accumulated findings');

done_testing();
