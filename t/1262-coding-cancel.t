# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm public/js/manager/coding.js
# covers:    Stop. The request is its own setting, so the worker's state save
#           (after a step, or a live delta) cannot write the flag back to 0; the
#           worker checks that setting as well as the snapshot; the pane sends
#           the run id and the route accepts the older "run" name too.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Slurp qw(read_file);
use Test::More;

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;

my $root = "$FindBin::Bin/..";

my (%settings, %states);
{
	no warnings 'redefine';
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$settings{ $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $settings{ $o->{'setting'} };
	};
	local *subs::coding_run_state_load = sub {
		my ($id) = @_;
		return $states{$id} || {};
	};
	local *subs::coding_run_state_save = sub {
		my ($id, $state) = @_;
		$states{$id} = { %{$state} };
		return 1;
	};
	local *subs::coding_run_push = sub { 1 };
	local *subs::rightNow = sub { 1_700_000_000_000 };

	$states{7} = { conversation => 'ide', state => 'active', steps => [] };
	ok(&subs::coding_run_cancel(7), 'a stop is accepted');
	is($settings{'coding_cancel_7'}, 1_700_000_000_000, 'the durable flag is written');
	is($states{7}{'cancel'}, 1, 'and the snapshot carries it');

	# The worker saves its own copy after the step; that copy may not have the
	# flag. The durable setting is what must still answer.
	$states{7} = { conversation => 'ide', state => 'active', steps => [] };
	ok(&subs::coding_run_cancel_requested(7), 'the durable flag survives a state save');

	delete $settings{'coding_cancel_7'};
	ok(!&subs::coding_run_cancel_requested(7), 'with neither copy the run is not stopped');
	$states{7}{'cancel'} = 1;
	ok(&subs::coding_run_cancel_requested(7), 'an older snapshot flag is still honoured');
}

{
	no warnings 'redefine';
	local *subs::coding_run_state_load = sub { return {} };
	local *subs::setting_setter = sub { 1 };
	ok(!&subs::coding_run_cancel(99), 'a stop for an unknown run is refused');
}

# ---- the press is wired to the id and the worker checks the durable flag ----
my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
like($coding, qr/sub coding_run_cancel_requested\b/, 'the worker has the durable check');
like($coding, qr/coding_cancel_/, 'the flag has its own setting');
like($coding, qr/&coding_run_cancel_requested\(\$id\)/, 'and the loop calls it');
like($coding, qr/setting_setter\(\{/, 'the stop writes the setting');

my $js = read_file("$root/public/js/manager/coding.js");
like($js, qr/id: run/, 'the pane sends the run id');
like($js, qr/run: run/, 'and keeps the older name for an older server');

my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc11.pm");
like($ctrl, qr/\$c->param\('run'\)/, 'the route accepts the older "run" name');
like($ctrl, qr/sub action_37570\b/, 'the cancel action is present');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/coding_run_cancel_requested/, 'the helper is in the domain map');

done_testing();
