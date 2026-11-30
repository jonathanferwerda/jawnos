# tests-for: lib/JawnOS.pm
# covers:    A request over the threshold logs one line with its path only;
#            the query string (a ticket token rides there), headers and params
#            never reach the log, and a negative threshold disables it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use Mojolicious;
use Mojo::Log;
use Test::Mojo;

# Requiring JawnOS.pm only defines the class (`startup` is what boots it), so
# the hook is installed on a bare app here and the Manager/DB stack never loads.
require JawnOS;

sub make_app {
	my $app = Mojolicious->new;
	$app->routes->get('/fast' => sub { shift->render(text => 'fast') });
	$app->routes->get('/slow' => sub {
		select(undef, undef, undef, 0.02);
		shift->render(text => 'slow');
	});
	$app->routes->get('/boom' => sub { die "boom\n" });
	JawnOS::install_slow_request_hook($app);
	return $app;
}

# --- the pure helpers ---------------------------------------------------------
{
	local $ENV{'JAWNOS_SLOW_REQUEST_MS'};
	delete $ENV{'JAWNOS_SLOW_REQUEST_MS'};
	is(JawnOS::slow_request_threshold_ms(), 250, 'unset falls back to 250 ms');
	$ENV{'JAWNOS_SLOW_REQUEST_MS'} = '';
	is(JawnOS::slow_request_threshold_ms(), 250, 'empty falls back to 250 ms');
	$ENV{'JAWNOS_SLOW_REQUEST_MS'} = '0';
	is(JawnOS::slow_request_threshold_ms(), 0, 'zero means every request');
	$ENV{'JAWNOS_SLOW_REQUEST_MS'} = '-5';
	is(JawnOS::slow_request_threshold_ms(), -5, 'a negative value disables the hook');
	$ENV{'JAWNOS_SLOW_REQUEST_MS'} = 'abc';
	is(JawnOS::slow_request_threshold_ms(), 250, 'non-numeric falls back to 250 ms');
}

is(
	JawnOS::slow_request_line(12.6, 'GET', '/manager', 200),
	'slow request ms=13 method=GET path=/manager status=200',
	'the line is one integer-ms record, path only'
);
is(
	JawnOS::slow_request_line(4, undef, undef, undef),
	'slow request ms=4 method=- path=/ status=0',
	'missing facts still make a parseable line'
);

# --- the hook ----------------------------------------------------------------
my $app = make_app();
my $captured = '';
open my $handle, '>>', \$captured or die "scalar log handle: $!";
my $log = Mojo::Log->new(level => 'debug');
$log->handle($handle);
$app->log($log);
my $t = Test::Mojo->new($app);

{
	local $ENV{'JAWNOS_SLOW_REQUEST_MS'} = 1;
	$captured = '';
	$t->get_ok('/slow')->status_is(200)->content_is('slow');
	like($captured, qr/slow request ms=\d+ method=GET path=\/slow status=200/,
		'a slow request is logged with its path and status');
}

{
	# A fast request over a one-millisecond threshold may or may not be logged;
	# zero makes the decision deterministic.
	local $ENV{'JAWNOS_SLOW_REQUEST_MS'} = 0;
	$captured = '';
	$t->get_ok('/fast')->status_is(200)->content_is('fast');
	like($captured, qr/slow request ms=\d+ method=GET path=\/fast status=200/,
		'threshold zero logs every request');
}

{
	local $ENV{'JAWNOS_SLOW_REQUEST_MS'} = 1;
	$captured = '';
	$t->get_ok('/slow?s=SECRETTOKEN')->status_is(200)->content_is('slow');
	like($captured, qr/path=\/slow status=200/,
		'a ticketed request is still logged');
	unlike($captured, qr/SECRETTOKEN/, 'the query string never reaches the log');
	unlike($captured, qr/Query|cookie|authorization/i,
		'headers, cookies and parameters never reach the log');
}

{
	local $ENV{'JAWNOS_SLOW_REQUEST_MS'} = 0;
	$captured = '';
	$t->get_ok('/boom')->status_is(500);
	like($captured, qr/slow request ms=\d+ method=GET path=\/boom status=0/,
		'a dying request is timed before it is rethrown');
}

{
	local $ENV{'JAWNOS_SLOW_REQUEST_MS'} = -1;
	$captured = '';
	$t->get_ok('/slow')->status_is(200)->content_is('slow');
	unlike($captured, qr/slow request/, 'a negative threshold disables the hook');
}

done_testing();
