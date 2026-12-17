# tests-for: lib/JawnOS.pm perl/hooks.pl templates/
# covers:    Every HTML page carries one enforced Content-Security-Policy,
#           set centrally after dispatch, whose script-src names the session
#           nonce and no longer allows inline script. The exact directive list,
#           that a page response gets it, that JSON and media do not, that a
#           route's own policy is never overwritten. Every executable inline
#           <script> in the templates asks for the nonce; a data block does not.
#           Also worker-src and script-src: the blob module Cesium draws the
#           globe's workers from, and the blob it then loads its own code from,
#           are admitted while no third-party origin is. Also HSTS: one max-age
#           value, sent only on a secure request, never over plain http and never
#           over a value a route set itself.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Find;
use File::Slurp qw(read_file);
use JawnOSTest;
require JawnOS;
require Mojo::Headers;

sub source { return read_file(root() . '/' . $_[0]) }

my $EXPECTED = join('; ',
	"default-src 'self'",
	"script-src 'self' 'nonce-abc' 'unsafe-eval' blob:",
	"worker-src 'self' blob:",
	"style-src 'self' 'unsafe-inline'",
	"img-src 'self' data: blob: https:",
	"media-src 'self' data: blob: https:",
	"connect-src 'self' ws: wss: https:",
	"font-src 'self' data:",
	"frame-src 'self' https:",
	"object-src 'none'",
	"base-uri 'self'",
	"form-action 'self'",
	"frame-ancestors 'self'",
);

# --- the policy is exactly the reviewed list --------------------------------
is(JawnOS::content_security_policy('abc'), $EXPECTED,
	'the policy is the reviewed directive list, in order');
like(JawnOS::content_security_policy('abc'), qr{(?:^|; )script-src 'self' 'nonce-abc' 'unsafe-eval' blob:(?:;|$)},
	'script-src admits the nonce and nothing inline');
unlike(JawnOS::content_security_policy('abc'), qr/script-src[^;]*'unsafe-inline'/,
	'the enforced value no longer allows inline script');
like(JawnOS::content_security_policy('abc'), qr{(?:^|; )worker-src 'self' blob:(?:;|$)},
	'Cesium\'s same-origin blob worker is admitted');
unlike(JawnOS::content_security_policy('abc'), qr/worker-src[^;]*https?:/,
	'and no third-party worker origin is');
like(JawnOS::content_security_policy('abc'), qr{(?:^|; )script-src [^;]*\bblob:(?:;|$)},
	'and the blob its worker loads its own code from is owned by the same policy');
unlike(JawnOS::content_security_policy('abc'), qr/script-src[^;]*https?:/,
	'without admitting a third-party script origin');
is(JawnOS::content_security_policy('abc'), JawnOS::content_security_policy('abc'),
	'and does not change between calls with the same nonce');
my $without = JawnOS::content_security_policy();
unlike($without, qr/'nonce-/, 'no nonce source when the caller gives none');
unlike($without, qr/script-src[^;]*'unsafe-inline'/, 'and still no inline script');

# --- a page gets it, other responses do not ---------------------------------
my $page = Mojo::Headers->new;
$page->content_type('text/html;charset=UTF-8');
is(JawnOS::apply_csp($page, '/manager', 'abc'), 1, 'an HTML page response takes the policy');
is($page->header('Content-Security-Policy'), $EXPECTED,
	'and carries the exact header value');
is($page->header('Content-Security-Policy-Report-Only'), undef,
	'and no report-only sibling is sent once the value is enforced');

# --- the enforced value names the session nonce -----------------------------
my $nonce = JawnOS::csp_nonce_value();
like($nonce, qr/\A[0-9a-f]{36}\z/, 'a nonce is 18 bytes of hex');
isnt($nonce, JawnOS::csp_nonce_value(), 'a fresh one is minted per call');
my $policy = JawnOS::content_security_policy($nonce);
like($policy, qr{(?:^|; )script-src 'self' 'nonce-\Q$nonce\E' 'unsafe-eval' blob:(?:;|$)},
	'the enforced value names the nonce the templates use');
unlike($policy, qr/script-src[^;]*'unsafe-inline'/, 'and drops unsafe-inline for script');
like($policy, qr{(?:^|; )style-src 'self' 'unsafe-inline'(?:;|$)},
	'the style line stays as it is; it is out of scope');

my $nonced = Mojo::Headers->new;
$nonced->content_type('text/html;charset=UTF-8');
is(JawnOS::apply_csp($nonced, '/manager', $nonce), 1,
	'a page with a nonced inline script takes the policy');
is($nonced->header('Content-Security-Policy'), $policy,
	'and the header names the response nonce');
is($nonced->header('Content-Security-Policy-Report-Only'), undef,
	'with no report-only sibling');

# --- the helper keeps one nonce per response --------------------------------
# The value itself is the OS-backed one above; the request wiring is a package
# variable set by before_dispatch and read by the hook (pinned below).

my $json = Mojo::Headers->new;
$json->content_type('application/json;charset=UTF-8');
is(JawnOS::apply_csp($json, '/manager/window_maker'), 0, 'JSON is left alone');
is($json->header('Content-Security-Policy'), undef, 'with no CSP header added');

my $asset = Mojo::Headers->new;
$asset->content_type('application/javascript');
is(JawnOS::apply_csp($asset, '/js/manager.js'), 0, 'a script asset is left alone');

my $image = Mojo::Headers->new;
$image->content_type('image/png');
is(JawnOS::apply_csp($image, '/file_open'), 0, 'a media response is left alone');

my $pdf = Mojo::Headers->new;
$pdf->content_type('application/pdf');
is(JawnOS::apply_csp($pdf, '/file_open'), 0, 'a PDF document is left alone');

# /file_open can serve a file's raw bytes under the default text/html: that body
# is data, not one of the app's pages, so it keeps no policy.
my $raw = Mojo::Headers->new;
$raw->content_type('text/html');
is(JawnOS::apply_csp($raw, '/file_open'), 0,
	'/file_open text/html bytes are data, not a page');

# --- a route's own policy wins ----------------------------------------------
my $own = Mojo::Headers->new;
$own->content_type('text/html');
$own->header('Content-Security-Policy' => "default-src 'none'");
is(JawnOS::apply_csp($own, '/manager/embedded'), 0,
	'a route that set its own policy keeps it');
is($own->header('Content-Security-Policy'), "default-src 'none'",
	'and the route value is unchanged');
is($own->header('Content-Security-Policy-Report-Only'), undef,
	'and no report-only policy is added over the route\'s own');

# A route may set a report-only value without an enforced one; the enforced
# value is still ours to add, and the route's report stays.
my $own_report = Mojo::Headers->new;
$own_report->content_type('text/html');
$own_report->header('Content-Security-Policy-Report-Only' => "script-src 'none'");
is(JawnOS::apply_csp($own_report, '/manager', 'abc'), 1,
	'a report-only value of a route does not block the enforced one');
is($own_report->header('Content-Security-Policy-Report-Only'), "script-src 'none'",
	'and the route value is unchanged');
like($own_report->header('Content-Security-Policy'), qr/'nonce-abc'/,
	'while the enforced value names the nonce');

# --- HSTS: secure requests only ---------------------------------------------
is(JawnOS::strict_transport_security(), 'max-age=31536000',
	'HSTS is one reviewed max-age value');

my $secure = Mojo::Headers->new;
$secure->content_type('text/html');
is(JawnOS::apply_hsts($secure, 1), 1, 'a secure response takes HSTS');
is($secure->header('Strict-Transport-Security'), 'max-age=31536000',
	'with the exact header value');

my $plain = Mojo::Headers->new;
$plain->content_type('text/html');
is(JawnOS::apply_hsts($plain, 0), 0, 'a plain-http response does not');
is($plain->header('Strict-Transport-Security'), undef, 'and gets no HSTS header');

my $own_hsts = Mojo::Headers->new;
$own_hsts->header('Strict-Transport-Security' => 'max-age=60');
is(JawnOS::apply_hsts($own_hsts, 1), 0, 'a route that set its own value keeps it');
is($own_hsts->header('Strict-Transport-Security'), 'max-age=60',
	'and the route value is unchanged');

# --- the policy is installed in one central place ---------------------------
my $hooks = source('perl/hooks.pl');
like($hooks,
	qr/Manager::app->hook\(after_dispatch => sub \{\n\s+my \(\$c\) = \@_;\n\s+JawnOS::apply_csp\(\$c->res->headers, \$c->req->url->path->to_string \/\/ '', \$subs::csp_nonce\);/,
	'the after_dispatch hook calls the one helper with the headers, path and response nonce');
like($hooks, qr/\$subs::csp_nonce = \$c->session\('csp_nonce'\)/,
	'the nonce is read from the session before dispatch');
like($hooks, qr/\$c->session\(csp_nonce => \$subs::csp_nonce\);/,
	'and minted into the session only when it is absent');
like($hooks, qr/\$subs::csp_nonce = JawnOS::csp_nonce_value\(\);/,
	'from the OS-backed generator');
like($hooks, qr/\$subs::csp_nonce = '';/,
	'and cleared after the response names it');
like($hooks, qr/JawnOS::apply_hsts\(\$c->res->headers, \$c->req->is_secure\);/,
	'and asks for HSTS with the request secure flag');
is(scalar(() = $hooks =~ /Content-Security-Policy/g), 1,
	'and no other place in hooks.pl writes the header');

my @controller = sort glob(root() . '/lib/JawnOS/Controller/*.pm');
my @writers = grep {
	my $text = read_file($_);
	$text =~ /header\(\s*'Content-Security-Policy'/
} @controller;
is(scalar @writers, 0, 'no route sets the header by hand');

# --- the honesty the comment promises ---------------------------------------
like($hooks, qr/nonce/, 'the hook comment names the nonce');
my $app = source('lib/JawnOS.pm');
like($app, qr/nonce/, 'and the policy comment does too');
unlike(JawnOS::content_security_policy('abc'), qr/script-src[^;]*'unsafe-inline'/,
	'no inline script is admitted by the enforced value');

# --- every executable inline script asks for the nonce ---------------------
# A data block (<script type="application/json">) is not script and needs no
# nonce. Every other inline block in the templates must name the helper, or the
# report-only policy would refuse it the day the enforced policy takes that line.
my $tree = root();
my (@inline);
find(
	{ no_chdir => 1, wanted => sub {
		push @inline, $File::Find::name if -f $_ && /\.ep\z/;
	} },
	"$tree/templates",
);
my $executable = 0;
my @bare;
for my $file (sort @inline) {
	my $text = read_file($file);
	(my $rel = $file) =~ s{^\Q$tree/\E}{};
	# Every opening tag is one line here, and the nonce expression itself
	# contains '>' (the arrow), so a tag-ended regex would stop inside it.
	for my $line (split /\n/, $text) {
		next unless $line =~ /<script\b/;
		next if $line =~ /\bsrc\s*=/i;
		next if $line =~ /type\s*=\s*["']application\/(?:json|ld\+json)/i;
		$executable++;
		push @bare, "$rel: $line" unless $line =~ /\bnonce\s*=\s*["']<%= &subs::csp_nonce\(\) %>["']/;
	}
}
cmp_ok($executable, '>=', 70, 'the template tree has the inline scripts this pins')
	or diag("found $executable");
is_deeply(\@bare, [], 'every executable inline <script> asks for the session nonce')
	or diag(join("\n", @bare[0 .. ($#bare > 9 ? 9 : $#bare)]));

# The data blocks are deliberately not nonced; the count keeps this scan from
# passing because a template was emptied.
my $data_blocks = 0;
for my $file (@inline) {
	my $text = read_file($file);
	$data_blocks += () = $text =~ /<script\b[^>]*type\s*=\s*["']application\/json/gi;
}
cmp_ok($data_blocks, '>=', 20, 'and the JSON data blocks stay unnonced');

# A window is built in Perl, not in a template: the maker's own inline script
# must carry the same nonce, and no string-built script may miss it.
like(source('lib/JawnOS/Manager/Part22.pm'),
	qr{<script nonce="' \. &subs::html_text\(&subs::csp_nonce\(\)\) \. '" id="window_script_},
	'the window maker nonces the script it builds');

done_testing();
