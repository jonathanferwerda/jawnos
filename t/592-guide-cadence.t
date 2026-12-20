# tests-for: lib/JawnOS/Domain/GuideAudit.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/system_setting_list.html.ep templates/configure/answer_cache.html.ep perl/jobs.pl perl/help/topics_configure.pl public/js/manager/configure.js public/js/manager/configure/14_guide_audit.js
# covers:    The Guide audit's schedule, mirroring the locator audit: enabled and
#           cadence defaults, the interval and report window, next/due from a
#           banked report, the read/write round-trip of the report setting, the
#           run's failure when the script is missing and its success path, the
#           completion/loop audit riding on the same run (including a missing
#           completion script, and a completion report already folded into the
#           guide audit JSON so the sibling script is not spawned), the Configure
#           route's JSON answer, the machine
#           label map the audit uses for cache devices, and the template, jobs,
#           help and JS wiring.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use Mojo::Template;
use JawnOSTest;

my $root = root();

# The real definitions exist before the local globs below replace them.
require "$root/lib/JawnOS/Domain/GuideAudit.pm";

# ---- defaults and the interval ---------------------------------------------
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { undef };
	is(&subs::guide_audit_enabled(), 1, 'the butler is on by default');
	is(&subs::guide_audit_cadence(), 'off', 'an unset cadence reads as off');
	is(&subs::guide_audit_interval('off'), 0, 'off has no interval');
	is(&subs::guide_audit_interval('hourly'), 3600 * 1000, 'hourly is an hour');
	is(&subs::guide_audit_interval('daily'), 86400 * 1000, 'daily is a day');
	is(&subs::guide_audit_interval('weekly'), 7 * 86400000, 'weekly is seven days');
	is(&subs::guide_audit_interval('monthly'), 30 * 86400000, 'monthly is thirty days');
	is(&subs::guide_audit_interval('yearly'), 365 * 86400000, 'yearly is a year');
	is(&subs::guide_audit_days('off'), 7, 'the button reads the script default window');
	is(&subs::guide_audit_days('monthly'), 30, 'a monthly cadence reads thirty days');
	is(&subs::guide_audit_days('yearly'), 365, 'and a yearly one a year');
}
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { 'off' };
	is(&subs::guide_audit_enabled(), 0, 'off turns the butler off');
	local *subs::setting_grabber = sub { 'no' };
	is(&subs::guide_audit_enabled(), 0, 'no turns the butler off');
	local *subs::setting_grabber = sub { 'on' };
	is(&subs::guide_audit_enabled(), 1, 'on turns it back on');
}
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { 'hourly' };
	is(&subs::guide_audit_cadence(), 'hourly', 'a known cadence is read from the settings');
	local *subs::setting_grabber = sub { 'nonsense' };
	is(&subs::guide_audit_cadence(), 'off', 'an unknown cadence reads as off');
}

# ---- next and due from a banked report -------------------------------------
{
	no warnings 'redefine';
	my $now = 1_000_000_000_000;
	local *subs::rightNow = sub { $now };
	local *subs::setting_grabber = sub { 'hourly' };
	local *subs::guide_audit_report = sub { {} };
	is(&subs::guide_audit_due(), 1, 'with no report yet the audit is due');
	is(&subs::guide_audit_next(), 0, 'and there is no next run to show');

	local *subs::guide_audit_report = sub { { at => $now - 30 * 60 * 1000, ok => 1 } };
	is(&subs::guide_audit_due(), 0, 'a run half an hour ago is not due');
	is(&subs::guide_audit_next(), $now + 30 * 60 * 1000, 'the next run is an hour after the last');

	local *subs::guide_audit_report = sub { { at => $now - 2 * 3600 * 1000, ok => 1 } };
	is(&subs::guide_audit_due(), 1, 'a run two hours ago is due');

	local *subs::guide_audit_report = sub { { at => $now - 2 * 3600 * 1000, attempt => $now - 60 * 1000, ok => 0 } };
	is(&subs::guide_audit_due(), 0, 'a failure backs off for five minutes');
}
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { 'off' };
	local *subs::guide_audit_report = sub { {} };
	local *subs::rightNow = sub { 1_000_000_000_000 };
	is(&subs::guide_audit_due(), 0, 'a paused butler is never due');
	is(&subs::guide_audit_next(), 0, 'and has no next run');
}

# ---- the report round-trips through this machine's setting ------------------
{
	no warnings 'redefine';
	my (%store, %saved);
	local *subs::ai_house_me = sub { 'machine-a' };
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$saved{ $h->{'setting'} } = { %{$h} };
		$store{ $h->{'setting'} } = $h->{'value'};
		return { app => $h->{'app'} };
	};
	local *subs::setting_grabber = sub { my ($h) = @_; return $store{ $h->{'setting'} } };

	is_deeply(&subs::guide_audit_report(), {}, 'an unset report reads as empty');
	ok(&subs::guide_audit_bank({ at => 1234, ok => 1, total => 9, speed => { fast_share => 80 } }),
		'a report banks');
	is($saved{'guide_audit_report'}{'device'}, 'machine-a', 'under this machine\'s own device');
	is($saved{'guide_audit_report'}{'app'}, '__president', 'in the house settings app');

	my $report = &subs::guide_audit_report();
	is($report->{'total'}, 9, 'and reads back its turns');
	is($report->{'speed'}{'fast_share'}, 80, 'and its speed');
	is($report->{'machine'}, 'machine-a', 'naming the machine that made it');
}

# ---- a run fails cleanly when the checkout has no script -------------------
{
	no warnings 'redefine';
	my $dir = tempdir(CLEANUP => 1);
	my (%store, %settings);
	{
		package FakeMinion;
		sub lock   { 1 }
		sub unlock { 1 }
	}
	package main;
	local *subs::home = sub { $dir };
	local *subs::ai_house_me = sub { 'machine-a' };
	local *subs::minion_grabber = sub { bless {}, 'FakeMinion' };
	local *subs::rightNow = sub { 1_000_000_000_000 };
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$settings{ $h->{'setting'} } = $h;
		$store{ $h->{'setting'} } = $h->{'value'};
		return {};
	};
	local *subs::setting_grabber = sub { my ($h) = @_; return $store{ $h->{'setting'} } };

	is(&subs::guide_audit_run({ reason => 'test' }), 0, 'a missing script fails the run');
	my $report = &subs::guide_audit_report();
	is($report->{'ok'}, 0, 'the failure is recorded');
	is($report->{'attempt'}, 1_000_000_000_000, 'with its attempt time');
	like($report->{'error'}, qr/no scripts\/guide_audit\.pl/, 'and what went wrong');
	is($settings{'guide_audit_report'}{'device'}, 'machine-a', 'the failure is banked on this machine');
}

# ---- a run banks the script's JSON report ----------------------------------
{
	no warnings 'redefine';
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/scripts");
	write_file("$dir/scripts/guide_audit.pl", <<'FAKE');
print '{"days":7,"total":4,"speed":{"fast_share":75,"p50":10,"p95":20},"misses":{"total":1,"semantic_pressure":{"text":"one miss over four turns"}}}';
FAKE
	write_file("$dir/scripts/guide_completion_audit.pl", <<'FAKE');
print '{"days":7,"total":4,"runs":2,"findings":[{"conversation":"c1","question":"turn the light on","started_at":1000,"actions":[],"flags":["no_terminal"],"terminal":null}],"summary":{"cap":0,"repeat_failed":0,"retry_after_success":0,"staged_loop":0,"no_terminal":1,"waived_but_staged":0}}';
FAKE
	my (%store, %settings);
	{
		package FakeMinion;
		sub lock   { 1 }
		sub unlock { 1 }
	}
	package main;
	local *subs::home = sub { $dir };
	local *subs::ai_house_me = sub { 'machine-a' };
	local *subs::minion_grabber = sub { bless {}, 'FakeMinion' };
	local *subs::rightNow = sub { 1_000_000_000_000 };
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$settings{ $h->{'setting'} } = $h;
		$store{ $h->{'setting'} } = $h->{'value'};
		return {};
	};
	local *subs::setting_grabber = sub { my ($h) = @_; return $store{ $h->{'setting'} } };

	ok(&subs::guide_audit_run({ reason => 'test' }), 'a run banks the report');
	my $report = &subs::guide_audit_report();
	is($report->{'ok'}, 1, 'the report is marked ok');
	is($report->{'total'}, 4, 'and carries what the script found');
	is($report->{'reason'}, 'test', 'with the reason it ran');
	is($report->{'at'}, 1_000_000_000_000, 'stamped when it finished');
	is($settings{'guide_audit_report'}{'device'}, 'machine-a', 'the report names this machine');
	is($settings{'guide_audit_marker'}{'device'}, 'all', 'the audit marker lands on the house row');
	is($settings{'guide_audit_marker'}{'app'}, '__president', 'in the house settings app');
	is($store{'guide_audit_marker'}, 1_000_000_000_000, 'at the moment the audit ran');
	my $completion = $report->{'completion'} || {};
	is($completion->{'ok'}, 1, 'the completion audit rides on the same run');
	is(scalar @{ $completion->{'findings'} || [] }, 1, 'carrying its findings');
	is($completion->{'summary'}{'no_terminal'}, 1, 'and its summary');
}

# ---- an embedded completion report skips the sibling script --------------
{
	no warnings 'redefine';
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/scripts");
	write_file("$dir/scripts/guide_audit.pl", <<'FAKE');
print '{"days":7,"total":3,"speed":{"fast_share":100},"completion":{"ok":1,"days":7,"total":3,"runs":1,"findings":[{"conversation":"embedded","question":"play music","started_at":1000,"actions":[],"flags":["no_terminal"],"terminal":null}],"summary":{"cap":0,"repeat_failed":0,"retry_after_success":0,"claimed_unverified":0,"staged_loop":0,"no_terminal":1,"waived_but_staged":0,"pronoun_failed":0,"recall_failed":0}}}';
FAKE
	write_file("$dir/scripts/guide_completion_audit.pl",
		"open(my \$fh, '>', '$dir/ran.txt') or die \$!;\nprint \$fh 'ran';\nclose \$fh;\nexit 1;\n");
	my (%store, %settings);
	{
		package FakeMinion;
		sub lock   { 1 }
		sub unlock { 1 }
	}
	package main;
	local *subs::home = sub { $dir };
	local *subs::ai_house_me = sub { 'machine-a' };
	local *subs::minion_grabber = sub { bless {}, 'FakeMinion' };
	local *subs::rightNow = sub { 1_000_000_000_000 };
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$settings{ $h->{'setting'} } = $h;
		$store{ $h->{'setting'} } = $h->{'value'};
		return {};
	};
	local *subs::setting_grabber = sub { my ($h) = @_; return $store{ $h->{'setting'} } };

	ok(&subs::guide_audit_run({ reason => 'test' }), 'a run with embedded completion banks');
	my $report = &subs::guide_audit_report();
	is($report->{'ok'}, 1, 'the report is marked ok');
	my $completion = $report->{'completion'} || {};
	is($completion->{'ok'}, 1, 'the embedded completion report is kept');
	is(scalar @{ $completion->{'findings'} || [] }, 1, 'with its finding');
	is($completion->{'findings'}[0]{'conversation'}, 'embedded',
		'from the guide audit JSON rather than the sibling');
	is($completion->{'summary'}{'no_terminal'}, 1, 'and its nine-flag summary');
	ok(!-e "$dir/ran.txt", 'the sibling completion script was never spawned');
}

# ---- a missing completion script keeps the guide report ---------------------
{
	no warnings 'redefine';
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/scripts");
	write_file("$dir/scripts/guide_audit.pl", <<'FAKE');
print '{"days":7,"total":2,"speed":{"fast_share":50}}';
FAKE
	my (%store, %settings);
	{
		package FakeMinion;
		sub lock   { 1 }
		sub unlock { 1 }
	}
	package main;
	local *subs::home = sub { $dir };
	local *subs::ai_house_me = sub { 'machine-a' };
	local *subs::minion_grabber = sub { bless {}, 'FakeMinion' };
	local *subs::rightNow = sub { 1_000_000_000_000 };
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$settings{ $h->{'setting'} } = $h;
		$store{ $h->{'setting'} } = $h->{'value'};
		return {};
	};
	local *subs::setting_grabber = sub { my ($h) = @_; return $store{ $h->{'setting'} } };

	ok(&subs::guide_audit_run({ reason => 'test' }), 'the guide audit still banks');
	my $report = &subs::guide_audit_report();
	is($report->{'ok'}, 1, 'the guide report stays ok');
	is($report->{'total'}, 2, 'with what the guide script found');
	my $completion = $report->{'completion'} || {};
	is($completion->{'ok'}, 0, 'the completion audit is marked failed');
	like($completion->{'error'}, qr/no scripts\/guide_completion_audit\.pl/,
		'saying the completion script is missing');
}

# ---- the Configure button answers with the report's key fields -------------
require "$root/lib/JawnOS/Controller/manager_configure4.pm";
{
	package FakeCtx;
	sub new    { return bless { json => undef }, shift }
	sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'}; return 1 }
}
package main;
{
	no warnings 'redefine';
	local *subs::guide_audit_run = sub { 1 };
	local *subs::guide_audit_report = sub {
		return {
			at    => 77,
			ok    => 1,
			total => 5,
			speed => { fast_share => 60, p50 => 12, p95 => 40 },
			misses => {
				total => 2,
				semantic_pressure => { text => 'two misses over five turns' },
			},
			completion => {
				ok       => 1,
				findings => [ { flags => ['cap'] }, { flags => ['no_terminal'] } ],
				summary  => { cap => 1, no_terminal => 1 },
			},
		};
	};
	my $c = FakeCtx->new;
	Manager::action_19401($c);
	my $json = $c->{'json'} || {};
	is($json->{'ok'}, 1, 'the route answers ok');
	is($json->{'at'}, 77, 'with the report time');
	is($json->{'turns'}, 5, 'and the turn count');
	is($json->{'fast_share'}, 60, 'the fast share');
	is($json->{'p50'}, 12, 'p50');
	is($json->{'p95'}, 40, 'and p95');
	is($json->{'misses'}, 2, 'the misses');
	like($json->{'semantic'}, qr/two misses/, 'and the semantic-pressure line');
	is($json->{'error'}, '', 'with no error on a good run');
	is($json->{'completion_ok'}, 1, 'the route answers the completion audit ok');
	is($json->{'completion_findings'}, 2, 'with its finding count');
	is($json->{'completion_summary'}{'cap'}, 1, 'and its summary');
}

# ---- the answer-cache card: the local headline and the per-machine line ----
# The card is its own partial so these render the real template, not a copy of
# it. subs::ui/lang would need the language layer, so a pass-through stub keeps
# the assertions on the markup the card builds.
my $cache_tpl = "$root/templates/configure/answer_cache.html.ep";
ok(-f $cache_tpl, 'the answer-cache partial is present');

sub render_answer_cache {
	my (%args) = @_;
	no warnings 'redefine', 'once';
	local *subs::ui   = sub { defined $_[0] ? $_[0] : '' };
	local *subs::lang = sub { defined $_[0] ? $_[0] : '' };
	my $out = Mojo::Template->new(auto_escape => 1, vars => 1, name => 'answer_cache')
		->render_file($cache_tpl, { %args });
	die "answer_cache did not render: $out\n" if ref $out;
	return $out;
}

{
	my $html = render_answer_cache(
		guide_audit => { at => 1_000, volume => { cache_hit => { hits => 3, known => 4, rate => 75 } } },
		pen_answer_cache => {
			device => 'machine-a', hits => 7, misses => 3, known => 10, rate => 70,
			updated => 1_000,
			devices => {
				'machine-a' => { hits => 7, misses => 3, updated => 1_000 },
				'machine-b' => { hits => 2, misses => 1, updated => 1_100 },
			},
		},
		machine_name => { 'machine-a' => 'dev' },
		local_device => 'machine-a',
	);
	like($html, qr/by machine:\s*dev 7\/10 \(70%\), machine-b 2\/3 \(67%\)/,
		'two machines: the card names each one with its own rate');
	like($html, qr/Pen answers\s+7\/10 \(70%\)/,
		'and still renders the local Pen headline');
	like($html, qr/Guide\s+3\/4 \(75%\)/, 'beside the Guide cache line');
	unlike($html, qr/guide_cache_by_machine/,
		'an older report with no per-device cut draws no Guide breakdown');
	like($html, qr/class="button pen_cache_reset"/, 'with the Reset button');
}

{
	my $html = render_answer_cache(
		guide_audit => {},
		pen_answer_cache => {
			device => 'machine-a', hits => 7, misses => 3, known => 10, rate => 70,
			devices => { 'machine-a' => { hits => 7, misses => 3 } },
		},
		machine_name => { 'machine-a' => 'dev' },
		local_device => 'machine-a',
	);
	unlike($html, qr/pen_cache_by_machine/, 'one machine: the breakdown is hidden');
	like($html, qr/Pen answers\s+7\/10 \(70%\)/, 'while the local headline still renders');
	unlike($html, qr/by machine:/, 'and no by-machine label is drawn');
}

{
	# The local machine comes first even when its name sorts after a peer's.
	my $html = render_answer_cache(
		guide_audit => {},
		pen_answer_cache => {
			device => 'machine-z', hits => 7, misses => 3, known => 10, rate => 70,
			devices => {
				'machine-a' => { hits => 2, misses => 1 },
				'machine-z' => { hits => 7, misses => 3 },
			},
		},
		machine_name => { 'machine-z' => 'dev' },
		local_device => 'machine-z',
	);
	like($html, qr/by machine:\s*dev 7\/10 \(70%\), machine-a 2\/3 \(67%\)/,
		'the local machine leads the breakdown whatever its name sorts as');
}

{
	# A machine that has not counted is not named, and a peer with the only
	# count still gets its line: the headline says this machine's zero.
	my $html = render_answer_cache(
		guide_audit => {},
		pen_answer_cache => {
			device => 'machine-a', hits => 0, misses => 0, known => 0, rate => 0,
			devices => {
				'machine-a' => { hits => 0, misses => 0 },
				'machine-b' => { hits => 1, misses => 1 },
			},
		},
		machine_name => {},
		local_device => 'machine-a',
	);
	like($html, qr/by machine:\s*machine-b 1\/2 \(50%\)/,
		'a peer with the only count keeps its line');
	unlike($html, qr/by machine:[^<]*machine-a/, 'a machine with no lookups is not named');
}

# The Guide's own cut by device comes from the banked report. Two devices name
# each one with the report's rate, the local device leads whatever its name
# sorts as, and a peer keeps its slot beside the local one.
{
	my $html = render_answer_cache(
		guide_audit => {
			at => 1_000,
			volume => { cache_hit => {
				hits => 4, known => 7, rate => 57, local_device => 'machine-z',
				by_device => [
					{ device => 'machine-z', hits => 3, known => 4, rate => 75 },
					{ device => 'machine-a', hits => 1, known => 3, rate => 33 },
				],
			} },
		},
		pen_answer_cache => {
			device => 'machine-a', hits => 7, misses => 3, known => 10, rate => 70,
			devices => {
				'machine-a' => { hits => 7, misses => 3 },
				'machine-b' => { hits => 2, misses => 1 },
			},
		},
		machine_name => { 'machine-z' => 'dev' },
		local_device => 'machine-z',
	);
	like($html, qr/Guide by machine:\s*dev 3\/4 \(75%\), machine-a 1\/3 \(33%\)/,
		'two devices: the Guide cut names each one, the local device first');
	like($html, qr/Pen answers\s+7\/10 \(70%\)/, 'the Pen headline still renders');
	like($html, qr/by machine:\s*machine-a 7\/10 \(70%\), machine-b 2\/3 \(67%\)/,
		'and Pen\'s own per-machine line stays beneath the Guide cut');
	like($html, qr/class="button pen_cache_reset"/, 'with the Reset button still there');
}

# A banked report carries the house's own label for each device: the card
# prints it rather than resolving the raw key again, so the CLI and the card
# read the same name.
{
	my $html = render_answer_cache(
		guide_audit => {
			at => 1_000,
			volume => { cache_hit => {
				hits => 4, known => 7, rate => 57, local_device => 'computer',
				by_device => [
					{ device => 'computer', label => 'dev (computer)', hits => 3, known => 4, rate => 75 },
					{ device => 'mobile', label => 'Phone (mobile)', hits => 1, known => 3, rate => 33 },
				],
			} },
		},
		pen_answer_cache => {},
		machine_name => {},
		local_device => 'computer',
	);
	like($html, qr/Guide by machine:\s*dev \(computer\) 3\/4 \(75%\), Phone \(mobile\) 1\/3 \(33%\)/,
		'the card prints the report\'s machine labels, raw key beside the name');
}

# One Guide device's share is already the headline, so its cut is hidden; a
# device with no lookups adds no row and is never named.
{
	my $html = render_answer_cache(
		guide_audit => {
			at => 1_000,
			volume => { cache_hit => {
				hits => 3, known => 4, rate => 75,
				by_device => [ { device => 'machine-a', hits => 3, known => 4, rate => 75 } ],
			} },
		},
		pen_answer_cache => { device => 'machine-a', hits => 0, misses => 0, known => 0, rate => 0 },
		machine_name => {},
		local_device => 'machine-a',
	);
	unlike($html, qr/guide_cache_by_machine/, 'one Guide device: its breakdown is hidden');
	like($html, qr/Guide\s+3\/4 \(75%\)/, 'while the Guide headline still renders');
}
{
	my $html = render_answer_cache(
		guide_audit => {
			at => 1_000,
			volume => { cache_hit => {
				hits => 1, known => 1, rate => 100,
				by_device => [
					{ device => 'machine-a', hits => 1, known => 1, rate => 100 },
					{ device => 'machine-c', hits => 0, known => 0, rate => 0 },
				],
			} },
		},
		pen_answer_cache => {},
		machine_name => {},
		local_device => 'machine-a',
	);
	unlike($html, qr/guide_cache_by_machine/, 'a zero device does not add a Guide line');
	unlike($html, qr/machine-c/, 'and is never named');
}

# ---- the machine label map --------------------------------------------------
# guide_turn.device is usually a class, so the label comes from the house's own
# machine table: a signatorial keeps its machine's name, the local class names
# this machine ("dev (computer)"), a peer class names exactly one peer, and a
# class two peers share stays raw because the house cannot tell them apart.
{
	no warnings 'redefine';
	local *subs::device_labels = sub { { s1 => 'dev', s2 => 'Laptop', m1 => 'Phone' } };
	local *subs::remote_machine_lister = sub { [
		{ signatorial => 's1', hostname => 'me' },
		{ signatorial => 's2', hostname => 'Laptop', device => 'computer' },
		{ signatorial => 'm1', hostname => 'Phone', device => 'mobile' },
	] };
	local *subs::signatorial_designer = sub { 's1' };
	local *subs::device_setter = sub { 'computer' };
	local *subs::machine_name = sub { 'dev' };
	local *subs::ui = sub { defined $_[0] ? $_[0] : '' };
	my $map = &subs::guide_audit_device_labels();
	is($map->{'computer'}, 'dev (computer)', 'the local class names this machine');
	is($map->{'mobile'}, 'Phone (mobile)', 'a class only one peer carries names that peer');
	is($map->{'s2'}, 'Laptop', 'a signatorial key keeps its machine name, undoubled');
	is($map->{'m1'}, 'Phone', 'and is never written "Phone (m1)"');
	ok(!exists $map->{'unknown'}, 'a key no machine claims is left for the caller to keep raw');
}

{
	no warnings 'redefine';
	# Two computers share the class and neither is local, so the house does not
	# know which one checked the cache: the key stays raw.
	local *subs::device_labels = sub { { s1 => 'Table', s2 => 'Laptop' } };
	local *subs::remote_machine_lister = sub { [
		{ signatorial => 's1', hostname => 'Table', device => 'computer' },
		{ signatorial => 's2', hostname => 'Laptop', device => 'computer' },
	] };
	local *subs::signatorial_designer = sub { 's9' };
	local *subs::device_setter = sub { 'mobile' };
	local *subs::machine_name = sub { 'Phone' };
	local *subs::ui = sub { defined $_[0] ? $_[0] : '' };
	my $map = &subs::guide_audit_device_labels();
	ok(!exists $map->{'computer'}, 'a class two peers carry is left raw');
	is($map->{'mobile'}, 'Phone (mobile)', 'while the local class still names this machine');
}

{
	no warnings 'redefine';
	# A machine whose name already is the key is not doubled.
	local *subs::device_labels = sub { { s1 => 'Phone' } };
	local *subs::remote_machine_lister = sub { [ { signatorial => 's1', hostname => 'me' } ] };
	local *subs::signatorial_designer = sub { 's1' };
	local *subs::device_setter = sub { 'Phone' };
	local *subs::machine_name = sub { 'Phone' };
	local *subs::ui = sub { defined $_[0] ? $_[0] : '' };
	my $map = &subs::guide_audit_device_labels();
	is($map->{'s1'}, 'Phone', 'a signatorial equal to its name is not doubled');
	ok(!exists $map->{'Phone'}, 'and the class it runs is not written "Phone (Phone)"');
}

{
	no warnings 'redefine';
	# device_labels() answers "this device" when the machine has no house label
	# of its own; machine_name() is the app's own name for this box, so the
	# local class still reads as a real name ("dev (computer)").
	local *subs::device_labels = sub { { s1 => 'this device' } };
	local *subs::remote_machine_lister = sub { [ { signatorial => 's1', hostname => 'me' } ] };
	local *subs::signatorial_designer = sub { 's1' };
	local *subs::device_setter = sub { 'computer' };
	local *subs::machine_name = sub { 'dev' };
	local *subs::ui = sub { defined $_[0] ? $_[0] : '' };
	my $map = &subs::guide_audit_device_labels();
	is($map->{'computer'}, 'dev (computer)',
		'the generic "this device" falls back to the app\'s own machine name');
}

# ---- the wiring: route, template, jobs, help and JS ------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_configure4.pm");
like($routes, qr#\[19401, 'post', '/manager/configure/guide_audit/run', 'action_19401'\]#,
	'the route reaches the new action');

my $tpl = read_file("$root/templates/configure/system_setting_list.html.ep");
like($tpl, qr/data-acc="sys-guide-audit"/, 'the Sys panel has the Guide audit block');
like($tpl, qr/class="guide_audit_enabled"/, 'with the butler switch');
like($tpl, qr/class="guide_audit_cadence"/, 'the cadence');
like($tpl, qr/class="button guide_audit_run"/, 'and the run-now button');
like($tpl, qr/semantic_pressure/, 'showing the semantic-pressure line');
my $cache_card = read_file($cache_tpl);
like($tpl, qr/include 'configure\/answer_cache'/, 'the Sys panel includes the answer-cache card');
like($cache_card, qr/Answer cache/, 'the card names the answer cache');
like($cache_card, qr/Pen answers/, 'and the Pen answer line beside the Guide\'s');
like($cache_card, qr/pen_answer_cache/, 'reading the Pen counter the controller passes in');
like($cache_card, qr/by machine:/, 'and the per-machine breakdown line');
like($cache_card, qr/Guide by machine:/, 'the Guide gets its own per-device breakdown line');
like($tpl, qr/local_device => \$device/,
	'the Sys panel hands the card this machine\'s device so it leads');
like(read_file("$root/lib/JawnOS/Controller/manager_configure4.pm"),
	qr/pen_answer_cache => &subs::pen_answer_cache_stats\(\)/,
	'the Sys panel load reads the live Pen counter');
like($routes, qr#/manager/configure/pen_cache/reset#,
	'the Reset button has its own route');
like($tpl, qr/Completion audit/, 'the Sys panel names the completion audit');
like($tpl, qr/completion/, 'and shows the completion report');
like($tpl, qr/repeat_failed/, 'with the repeated-failure summary');
like($tpl, qr/retry_after_success/, 'the retry-after-success summary');
like($tpl, qr/staged_loop/, 'the staged-loop summary');
like($tpl, qr/waived_but_staged/, 'and the no-confirmation-rule summary');
like($tpl, qr/claimed_unverified/, 'the unproven-claim summary');
like($tpl, qr/pronoun_failed/, 'the bare-pronoun summary');
like($tpl, qr/recall_failed/, 'and the explicit-recall summary');
like($tpl, qr/data-acc="sys-choice-rescue"/, 'the Sys panel has the choice rescue card');
like($tpl, qr/choice_rescue/, 'the card reads the rescue report');
like($tpl, qr/by_reason/, 'and its reasons');
like($tpl, qr/cfg-rescue-trend/, 'the card draws the rescue trend');
like(read_file("$root/perl/help/topics_configure.pl"), qr/Choice rescue card/,
	'the Configure help topic names the choice rescue card');

like(read_file("$root/perl/jobs.pl"), qr/guide_audit_tick/,
	'the master ticks the Guide audit');
like(read_file("$root/perl/help/topics_configure.pl"), qr/Guide audit/,
	'the Configure help topic names the block');
like(read_file("$root/perl/help/topics_configure.pl"), qr/turn ledger/,
	'and says what it reads');
like(read_file("$root/perl/help/topics_configure.pl"), qr/completion and loop audit/,
	'and names the completion/loop audit');
like(read_file("$root/perl/help/topics_configure.pl"), qr/Pen answers/,
	'and the Pen answer-cache line the card shows');

my $js = read_file("$root/public/js/manager/configure/14_guide_audit.js");
like($js, qr#/manager/configure/guide_audit/run#, 'the script posts the run route');
like($js, qr/guide_audit_cadence/, 'the cadence handler writes the setting');
like($js, qr/guide_audit_enabled/, 'and the butler switch writes its setting');
like($js, qr/\.pen_cache_reset[\s\S]*?\/manager\/configure\/pen_cache\/reset[\s\S]*?#system_setting_lister/,
	'the Reset handler posts the reset and reloads the Sys panel so every machine re-reads');
like(read_file("$root/public/js/manager/configure.js"), qr/14_guide_audit\.js/,
	'the split manifest names the new part');

like(read_file("$root/lib/JawnOS/Domain/Loader.pm"), qr/JawnOS::Domain::GuideAudit/,
	'the loader maps the new module');
ok(subs::provides('guide_audit_run'), 'and the run helper is reachable by name');

done_testing();
