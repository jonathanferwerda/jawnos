# tests-for: scripts/taste_gate.pl scripts/taste_gate_accepted.json lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm scripts/land_enqueue.pl scripts/land_coordinator.pl scripts/agent_land.pl t/2157-jawn-oracle-taste.t
# covers:    jawn-oracle Tier A: the canonical apps_suggestible helper, the
#            no-private-in-suggestions taste gate and its landing wiring.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use JSON::PP ();
use Test::More;
use JawnOSTest;

my $root = abs_path("$FindBin::Bin/..");

# --- the canonical helper ---------------------------------------------------
my $appointment = read_file("$root/lib/JawnOS/Domain/Appointment.pm");
like($appointment, qr/^sub apps_suggestible\b/m, 'Appointment defines apps_suggestible');
my ($helper) = $appointment =~ /(sub apps_suggestible\b.*?\n\}\n)/s;
ok(defined $helper, 'the helper body is present');
like($helper, qr/app_private_now\(/, 'the helper excludes private apps');
like($helper, qr/internet_app_catalog/, 'and reads the visible catalog when none is given');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/app_visible_now apps_suggestible /, 'Domain/Loader maps apps_suggestible');
require JawnOS::Domain::Loader;
ok(subs::provides('apps_suggestible'), 'the domain loader resolves apps_suggestible');

subs::apps_suggestible([]);    # load the domain module before overriding its filter
{
	no warnings 'redefine';
	local *subs::app_private_now = sub {
		return (defined $_[0] && $_[0] eq 'secret_app') ? 1 : 0;
	};
	my $apps = subs::apps_suggestible([
		{ app => 'notes', title => 'Notes' },
		{ app => 'secret_app', title => 'Secret' },
		{ app => ' notes ', title => 'Dup' },
		{ app => 'bare_app' },
		'not a row',
	]);
	is_deeply([ map { $_->{'app'} } @{$apps} ], [ 'notes', 'bare_app' ],
		'private, duplicate and malformed rows are excluded');
	is($apps->[0]{'title'}, 'Notes', 'a supplied title is kept');
	like($apps->[1]{'title'}, qr/\S/, 'a missing title falls back to format_name');
}

# --- the suggest route uses it ---------------------------------------------
my $help = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my ($route) = $help =~ /(sub action_37761 \{.*?\n\}\n)/s;
ok(defined $route, 'action_37761 is present');
like($route, qr/&subs::apps_suggestible\(\)/, 'the suggest route goes through apps_suggestible');
unlike($route, qr/internet_app_catalog/, 'the route no longer reads the catalog itself');
unlike($route, qr/app_private_now/, 'and no longer repeats the private filter');

# --- the gate ----------------------------------------------------------------
my $script = "$root/scripts/taste_gate.pl";
ok(-f $script, 'scripts/taste_gate.pl exists');
is(system($^X, '-c', $script), 0, 'taste_gate.pl compiles');
ok(-f "$root/scripts/taste_gate_accepted.json", 'the accepted-reasons map exists');
my $accepted = eval { JSON::PP->new->decode(read_file("$root/scripts/taste_gate_accepted.json")) };
is(ref $accepted, 'HASH', 'the accepted map is a JSON object');

my $dir = tempdir(CLEANUP => 1);
make_path("$dir/lib", "$dir/scripts");
write_file("$dir/scripts/taste_gate_accepted.json", "{}\n");
my $bad = <<'PM';
package subs;
# GET /manager/apps/suggest
sub action_suggest {
	my $catalog = &Manager::internet_app_catalog({ visible_only => 1 });
	return [ map { $_->{'app'} } @{$catalog} ];
}
1;
PM
my $good = <<'PM';
package subs;
# GET /manager/apps/suggest
sub action_suggest {
	return eval { &subs::apps_suggestible() } || [];
}
1;
PM
write_file("$dir/lib/bad_suggest.pm", $bad);
write_file("$dir/lib/good_suggest.pm", $good);

sub run_gate {
	my (@args) = @_;
	my $cmd = join(' ', $^X, $script, '--root', $dir, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}

my ($rc, $out) = run_gate('lib/bad_suggest.pm');
is($rc, 1, 'a suggestion route that reads the catalog unfiltered is refused');
like($out, qr/no-private-in-suggestions/, 'the rule is named');
like($out, qr{lib/bad_suggest\.pm:4}, 'the app-source line is named');

($rc, $out) = run_gate('lib/good_suggest.pm');
is($rc, 0, 'the canonical helper passes');

($rc, $out) = run_gate('--json', 'lib/bad_suggest.pm');
my $report = eval { JSON::PP->new->decode($out) };
is(ref $report, 'HASH', 'the JSON report decodes');
is($report->{'ok'}, 0, 'the JSON report says not ok');
is($report->{'violations'}[0]{'rule'}, 'no-private-in-suggestions', 'with the rule name');

write_file("$dir/allow.json", JSON::PP->new->canonical->encode({
	'lib/bad_suggest.pm' => 'admin-only picker that never renders to a person',
}));
($rc, $out) = run_gate('--allow', "$dir/allow.json", 'lib/bad_suggest.pm');
is($rc, 0, 'an accepted reason lets it pass');
like($out, qr/1 accepted/, 'and the pass reports the acceptance');
write_file("$dir/allow-blank.json", '{"lib/bad_suggest.pm":"   "}');
($rc, $out) = run_gate('--allow', "$dir/allow-blank.json", 'lib/bad_suggest.pm');
is($rc, 2, 'a blank accepted reason is a configuration error');

# --- staged diff in a temp repo ---------------------------------------------
my $repo = tempdir(CLEANUP => 1);
make_path("$repo/lib", "$repo/scripts");
system('git', '-C', $repo, 'init', '-q');
system('git', '-C', $repo, 'config', 'user.email', 'test@example.invalid');
system('git', '-C', $repo, 'config', 'user.name', 'Test');
write_file("$repo/scripts/taste_gate_accepted.json", "{}\n");
write_file("$repo/base.txt", "base\n");
system('git', '-C', $repo, 'add', '.');
system('git', '-C', $repo, 'commit', '-qm', 'base');
write_file("$repo/lib/bad_suggest.pm", $bad);

sub run_gate_at {
	my ($where, @args) = @_;
	my $cmd = join(' ', $^X, $script, '--root', $where, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}

($rc, $out) = run_gate_at($repo, '--worktree');
is($rc, 1, 'an untracked bad suggestion is refused in the working tree');
system('git', '-C', $repo, 'add', 'lib/bad_suggest.pm');
($rc, $out) = run_gate_at($repo, '--staged');
is($rc, 1, 'a staged unfiltered suggestion is refused');
like($out, qr{lib/bad_suggest\.pm}, 'naming the staged path');
system('git', '-C', $repo, 'commit', '-qm', 'add bad suggest');
($rc, $out) = run_gate_at($repo, '--range', 'HEAD~1..HEAD');
is($rc, 1, 'a committed bad suggestion is refused over a range');

# --- landing wiring -----------------------------------------------------------
for my $name (qw(land_enqueue.pl land_coordinator.pl agent_land.pl)) {
	my $src = read_file("$root/scripts/$name");
	like($src, qr/taste_gate\.pl/, "$name runs the taste gate");
	like($src, qr/the taste gate refused the branch/, "$name names the refusal");
	like($src, qr/charm_gate\.pl/, "$name runs the charm gate");
	like($src, qr/the charm gate refused the branch/, "$name names the charm-gate refusal");
}

done_testing();
