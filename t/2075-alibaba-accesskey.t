# tests-for: lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/configure/plat_setting_list.html.ep templates/apps/intelligence/cost.html.ep public/js/manager/configure/03_platform_misc.js public/js/manager/intelligence.js perl/help/topics_apps.pl perl/help/topics_functions.pl scripts/alibaba_credits.py
# covers:    reading Alibaba Token Plan Credits through the official Model
#            Studio GetSubscriptionStats API with an AccessKey, saving the
#            AccessKey on the Cost card, and the ACS3 request signature.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp ();
use Mojo::JSON qw(encode_json decode_json);

require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai3;

my $root = "$FindBin::Bin/..";

{ package AccessKeyPollRows; sub new { bless { rows => $_[1] }, $_[0] } sub hashes { return $_[0]->{'rows'} } }

# ---- the official API request, response and polling ------------------------
{
	my $python = `command -v python3 2>/dev/null`;
	chomp $python;
	if (!length $python) {
		skip 'python3 is not installed', 19;
	}
	else {
		my $tmp = File::Temp::tempdir(CLEANUP => 1);
		write_file("$tmp/check.py", <<'PY');
import importlib.util
import json
import os
import sys

spec = importlib.util.spec_from_file_location("alibaba_credits", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

doc = {
    "Success": True,
    "Code": "200",
    "Message": "successful",
    "Data": {
        "SubscriptionStartTime": 1781422733,
        "SubscriptionEndTime": 1800460800000,
        "Items": [{
            "SeatType": "pro",
            "SeatRefreshTime": 1800460800000,
            "TotalSeats": 1,
            "AssignedSeats": 1,
            "SeatCredits": 200000,
            "SeatRemainingCredits": 198591.4325,
        }],
    },
}
parsed = mod.parse_subscription_stats(doc)

seconds_doc = {
    "Success": True,
    "Code": "200",
    "Data": {"Items": [{
        "SeatRefreshTime": 1781422734,
        "SeatCredits": 100,
        "SeatRemainingCredits": 40,
    }]},
}
seconds_parsed = mod.parse_subscription_stats(seconds_doc)
missing = mod.parse_subscription_stats({"Code": "401", "Message": "denied"})
no_remaining = mod.parse_subscription_stats({"Data": {"Items": [{"SeatCredits": 100}]}})

headers = mod.acs3_headers("LTAItest", "test-secret", "2026-12-19T00:00:00Z", "nonce-1")

class FakeResponse:
    status = 200
    def __init__(self, payload):
        self.payload = payload
    def __enter__(self):
        return self
    def __exit__(self, *args):
        return False
    def read(self):
        return self.payload

captured = {}
def fake_urlopen(req, timeout=25):
    captured["url"] = req.full_url
    captured["headers"] = dict(getattr(req, "headers", {}))
    return FakeResponse(json.dumps(doc).encode("utf-8"))

mod.urllib.request.urlopen = fake_urlopen
os.environ["ALIBABA_ACCESS_KEY_ID"] = "LTAItest"
os.environ["ALIBABA_ACCESS_KEY_SECRET"] = "test-secret"
polled = mod.poll()

def fake_urlopen_empty(req, timeout=25):
    return FakeResponse(b'{"Success":true}')

old_home = os.environ.get("HOME", "")
mod.urllib.request.urlopen = fake_urlopen_empty
os.environ["HOME"] = "/nonexistent-jawnos-home"
fallback = mod.poll()
os.environ["HOME"] = old_home

print(json.dumps({
    "parsed": parsed,
    "seconds": seconds_parsed,
    "missing": missing,
    "no_remaining": no_remaining,
    "headers": headers,
    "polled": polled,
    "captured": captured,
    "fallback": fallback,
}))
PY
		my $out = `$python "$tmp/check.py" "$root/scripts/alibaba_credits.py" 2>&1`;
		my $doc = eval { decode_json($out) };
		ok(ref $doc eq 'HASH', 'the helper module runs');
		my $parsed = (ref $doc->{'parsed'} eq 'HASH') ? $doc->{'parsed'} : {};
		ok($parsed->{'ok'}, 'GetSubscriptionStats maps a seat response');
		is($parsed->{'source'}, 'accesskey', 'and says the AccessKey API answered');
		is($parsed->{'total_credits'}, 200000, 'with the seat Credits total');
		cmp_ok(abs($parsed->{'remaining_credits'} - 198591.4325), '<', 1e-6, 'the remaining Credits');
		cmp_ok(abs($parsed->{'used_credits'} - 1408.5675), '<', 1e-6, 'and the used Credits');
		cmp_ok(abs($parsed->{'percentage'} - 0.70428375), '<', 1e-6, 'and the percentage');
		is($parsed->{'reset_at'}, 1800460800000, 'and the cycle refresh time in milliseconds');
		is($doc->{'seconds'}{'reset_at'}, 1781422734000, 'a seconds reset time is widened to milliseconds');
		is($doc->{'missing'}{'ok'}, 0, 'an API error is not a reading');
		is($doc->{'no_remaining'}{'ok'}, 0, 'a missing remainder is not a reading');
		my $auth = $doc->{'headers'}{'authorization'} || '';
		like($auth, qr/^ACS3-HMAC-SHA256 Credential=LTAItest,SignedHeaders=accept;host;x-acs-action;x-acs-content-sha256;x-acs-date;x-acs-signature-nonce;x-acs-version,Signature=[0-9a-f]{64}$/,
			'the request carries the ACS3-HMAC-SHA256 signature over the signed headers');
		unlike($auth, qr/test-secret/, 'the secret is not in the Authorization header');
		is($doc->{'captured'}{'url'}, 'https://modelstudio.ap-southeast-1.aliyuncs.com/tokenplan/subscription/stats',
			'poll uses the Token Plan GetSubscriptionStats endpoint');
		ok($doc->{'polled'}{'ok'}, 'the AccessKey environment variables select the API path');
		is($doc->{'polled'}{'source'}, 'accesskey', 'and report the API as the source');
		is($doc->{'fallback'}{'ok'}, 0, 'an empty GetSubscriptionStats response falls back to the browser');
		like($doc->{'fallback'}{'error'} || '', qr/no Chromium cookie store found/, 'and reports the missing browser read');
		like($doc->{'fallback'}{'error'} || '', qr/no subscription data/, 'alongside the API answer');
	}
}

# ---- the poll uses the saved AccessKey without a Chromium profile -----------
{
	my $tmp = File::Temp::tempdir(CLEANUP => 1);
	no warnings 'redefine', 'once';
	local $ENV{'HOME'} = $tmp;
	my ($run_command, $run_params, $written);
	my %settings = (
		alibaba_access_key_id => 'LTAItest',
		alibaba_access_key_secret => 'CIPHER',
	);
	local *subs::ai_provider_ready = sub { return 1 };
	local *subs::rightNow = sub { return 1700000000000 };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		my $name = $q->{'setting'} || '';
		return '__all' if $name eq 'ai_balance_provider';
		return $settings{$name};
	};
	local *subs::suds_grabber = sub { return 'suds' };
	local *subs::note_decrypter = sub { my ($suds, $value) = @_; return ($value eq 'CIPHER') ? 'plain-secret' : undef };
	local *subs::subprocessor_command = sub {
		my ($command, $params) = @_;
		$run_command = $command;
		$run_params = $params;
		return { ok => 1, output => encode_json({
			ok => 1, source => 'accesskey',
			used_credits => 1408.5675, total_credits => 200000,
			remaining_credits => 198591.4325, percentage => 0.70428375,
			reset_at => 1800460800000,
		}) };
	};
	local *subs::ai_balance_report = sub { return { at => 0, rows => [], history => {} } };
	local *subs::db_select_simple = sub { return AccessKeyPollRows->new([]) };
	local *subs::db_insert = sub { my ($table, $row) = @_; $written = $row; return 1 };
	local *subs::db_update = sub { my ($table, $row) = @_; $written = $row; return 1 };
	local *subs::db_query = sub { return 1 };
	local *subs::ai_balance_push = sub { return 1 };
	local *subs::setting_setter = sub { return $_[0] };

	my $result = subs::ai_alibaba_credits_poll({ force => 1 });
	ok($result && $result->{'ok'}, 'the AccessKey poll succeeds without a browser profile');
	is($result->{'source'}, 'accesskey', 'and keeps the API source');
	is_deeply($run_params->{'env'}, {
		ALIBABA_ACCESS_KEY_ID => 'LTAItest',
		ALIBABA_ACCESS_KEY_SECRET => 'plain-secret',
	}, 'the decrypted AccessKey reaches the helper through the environment');
	ok(!(grep { defined $_ && /plain-secret/ } @{$run_command || []}), 'the secret is not an argument');
	my $polled = $written ? decode_json($written->{'data'})->{'alibaba_credits'} : {};
	is($polled->{'source'}, 'accesskey', 'the shared reading keeps the API source');
	cmp_ok(abs(($polled->{'remaining_credits'} || 0) - 198591.4325), '<', 1e-6, 'and its remaining Credits');
}

# ---- saving the AccessKey on the Cost card ----------------------------------
{
	require "$root/lib/JawnOS/Controller/manager_intelligence.pm";
	package FakeAccessKeyController;
	sub new { my ($class, $params) = @_; return bless { params => $params || {}, json => undef }, $class }
	sub param { my ($self, $name) = @_; return $self->{'params'}->{$name} }
	sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'}; return 1 }
	package main;
	no warnings 'redefine', 'once';
	my (@saved, @encrypted, $polled, $captured, %settings);
	local *subs::ui = sub { my ($t) = @_; return defined $t ? $t : '' };
	local *subs::setting_grabber = sub { my ($q) = @_; return $settings{ $q->{'setting'} } };
	local *subs::setting_setter = sub { my ($row) = @_; push @saved, $row; return $row };
	local *subs::suds_grabber = sub { return 'suds' };
	local *subs::note_encrypter = sub {
		my ($suds, $value) = @_;
		push @encrypted, [ $suds, $value ];
		return 'SEALED:' . $value;
	};
	local *subs::ai_alibaba_credits_poll = sub { $polled++; return { ok => 1, remaining_credits => 199900 } };
	local *subs::ai_balance_capture = sub { $captured++; return 1 };
	local *subs::ai_subscription_balance = sub { return { remaining_credits => 199900 } };

	my $c = FakeAccessKeyController->new({ access_key_id => ' LTAI123 ', access_key_secret => ' shh ' });
	Manager::action_92009($c);
	ok($c->{'json'}{'ok'}, 'an AccessKey saves');
	is($c->{'json'}{'access_key_id'}, 'LTAI123', 'the answer echoes the trimmed ID');
	is($c->{'json'}{'access_key_set'}, 1, 'and says the AccessKey is set');
	is($c->{'json'}{'polled'}, 1, 'saving polls the API');
	is_deeply([ map { $_->{'setting'} } @saved ], [ 'alibaba_access_key_id', 'alibaba_access_key_secret' ],
		'the ID and sealed secret are stored');
	is($saved[0]->{'value'}, 'LTAI123', 'the ID is stored plain');
	is($saved[1]->{'value'}, 'SEALED:shh', 'the secret is stored sealed');
	is_deeply(\@encrypted, [ [ 'suds', 'shh' ] ], 'the secret is sealed with the house key');
	is_deeply([ map { $_->{'device'} } @saved ], [ 'all', 'all' ], 'as house-wide settings');
	is($polled, 1, 'and the API is polled once');
	is($captured, 1, 'then a balance reading is captured');

	@saved = (); @encrypted = (); $polled = 0; $captured = 0;
	%settings = ( alibaba_access_key_secret => 'SEALED:old' );
	my $keep = FakeAccessKeyController->new({ access_key_id => 'LTAI123', access_key_secret => '' });
	Manager::action_92009($keep);
	ok($keep->{'json'}{'ok'}, 'a blank secret keeps the saved one');
	is_deeply([ map { $_->{'setting'} } @saved ], [ 'alibaba_access_key_id' ], 'only the ID is rewritten');
	is($polled, 1, 'and the API is polled with the kept secret');

	@saved = (); @encrypted = (); $polled = 0; $captured = 0;
	%settings = ( alibaba_access_key_secret => 'SEALED:old' );
	my $clear = FakeAccessKeyController->new({ access_key_id => '', access_key_secret => '' });
	Manager::action_92009($clear);
	ok($clear->{'json'}{'ok'}, 'clearing both removes the AccessKey');
	is_deeply([ map { $_->{'setting'} } @saved ], [ 'alibaba_access_key_id', 'alibaba_access_key_secret' ],
		'both settings are cleared');
	is($saved[1]->{'value'}, '', 'with an empty secret');
	is($polled, 0, 'and no API poll');

	@saved = (); @encrypted = (); $polled = 0; $captured = 0;
	%settings = ();
	my $no_secret = FakeAccessKeyController->new({ access_key_id => 'LTAI123', access_key_secret => '' });
	Manager::action_92009($no_secret);
	is($no_secret->{'json'}{'ok'}, 0, 'an ID with no secret is refused');
	is(scalar @saved, 0, 'without writing settings');

	my $no_id = FakeAccessKeyController->new({ access_key_id => '', access_key_secret => 'shh' });
	Manager::action_92009($no_id);
	is($no_id->{'json'}{'ok'}, 0, 'a secret with no ID is refused');
	is(scalar @saved, 0, 'without writing settings');
}

# ---- source wiring -----------------------------------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr/\[\s*92009\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/subscription_access_key'\s*,\s*'action_92009'\s*\]/,
	'the AccessKey form posts to route 92009');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub action_92009\b/, 'the controller defines the AccessKey action');
like($controller, qr/alibaba_access_key_secret/, 'it stores the AccessKey secret');
like($controller, qr/note_encrypter/, 'sealed like a provider key');
my $ai3 = read_file("$root/lib/JawnOS/Domain/Ai3.pm");
like($ai3, qr/alibaba_access_key_id/, 'the poll reads the saved AccessKey ID');
like($ai3, qr/ALIBABA_ACCESS_KEY_SECRET/, 'and passes the secret through the environment');
like($ai3, qr/use_access_key/, 'an AccessKey poll does not require a Chromium profile');
my $script = read_file("$root/scripts/alibaba_credits.py");
like($script, qr/GetSubscriptionStats/, 'the helper calls the official GetSubscriptionStats API');
like($script, qr{/tokenplan/subscription/stats}, 'on the Token Plan subscription path');
like($script, qr/ACS3-HMAC-SHA256/, 'signed with ACS3-HMAC-SHA256');
like($script, qr/SeatCredits/, 'reading the seat Credits total');
like($script, qr/SeatRemainingCredits/, 'and the remaining Credits');
like($script, qr/SeatRefreshTime/, 'and the cycle refresh time');
like($script, qr/2026-02-10/, 'for the ModelStudio 2026-02-10 version');
my $plat = read_file("$root/templates/configure/plat_setting_list.html.ep");
like($plat, qr/alibaba_access_key_id/, 'the Platform panel carries the AccessKey ID input under Alibaba (subscription)');
like($plat, qr/alibaba_access_key_secret/, 'and the secret input');
like($plat, qr/alibaba_access_key_save/, 'with a save button');
my $tpl = read_file("$root/templates/apps/intelligence/cost.html.ep");
like($tpl, qr/Configure → Plat/, 'the Cost card points to Configure → Plat for the AccessKey');
unlike($tpl, qr/intelligence_subscription_access_key_id/, 'and no longer carries the AccessKey inputs itself');
my $js = read_file("$root/public/js/manager/configure/03_platform_misc.js");
like($js, qr{url: '/manager/intelligence/subscription_access_key'}, 'the Configure panel posts to the AccessKey route');
my $intel_js = read_file("$root/public/js/manager/intelligence.js");
unlike($intel_js, qr/intelligence_subscription_access_key_save/, 'the Intelligence page no longer binds the moved form');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/GetSubscriptionStats/, 'the Intelligence help names the official API');
my $functions = read_file("$root/perl/help/topics_functions.pl");
like($functions, qr/GetSubscriptionStats/, 'the Platform help names the official API');

done_testing();
