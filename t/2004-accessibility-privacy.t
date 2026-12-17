# tests-for: lib/JawnOS/Domain/Accessibility.pm templates/configure/accessibility_list.html.ep public/js/manager/configure/17_accessibility.js perl/help/topics_configure.pl
# covers:    the Accessibility pill's privacy controls: defaults for the new
#            config fields, normalization/sanitization of blocked packages and
#            clamped integers, old stored blobs picking up defaults, the
#            Configure template and JS controls, the paused indicator, the
#            metadata-only audit ring, and the Configure help topic.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Accessibility.pm";
subs::preload($_) for qw(rightNow setting_grabber setting_setter);

# --- defaults ----------------------------------------------------------------
my $defaults = subs::accessibility_config_normalize(undef);
is($defaults->{'paused'} ? 1 : 0, 0, 'paused defaults to false');
is_deeply($defaults->{'blocked_packages'}, [], 'blocked_packages defaults to an empty list');
is($defaults->{'redact_fields'} ? 1 : 0, 1, 'redact_fields defaults to true');
is($defaults->{'retention_minutes'}, 0, 'retention_minutes defaults to 0');
is($defaults->{'audit_keep'}, 50, 'audit_keep defaults to 50');

# --- old stored blobs get the new defaults -----------------------------------
my $old = subs::accessibility_config_normalize({
	enabled => 1, capture_text => 1, debounce_ms => 600, max_nodes => 400, keep_snapshots => 10,
});
is($old->{'paused'} ? 1 : 0, 0, 'an old blob reads paused as false');
is_deeply($old->{'blocked_packages'}, [], 'an old blob reads blocked_packages as an empty list');
is($old->{'redact_fields'} ? 1 : 0, 1, 'an old blob reads redact_fields as true');
is($old->{'retention_minutes'}, 0, 'an old blob reads retention_minutes as 0');
is($old->{'audit_keep'}, 50, 'an old blob reads audit_keep as 50');

# --- booleans and clamps ------------------------------------------------------
my $toggles = subs::accessibility_config_normalize({
	paused          => 'on',
	redact_fields   => 'false',
	retention_minutes => '99999',
	audit_keep      => '9999',
	unknown_field   => 'dropped',
});
is($toggles->{'paused'} ? 1 : 0, 1, 'a truthy paused reads back true');
is($toggles->{'redact_fields'} ? 1 : 0, 0, 'a false redact_fields reads back false');
is($toggles->{'retention_minutes'}, 10080, 'retention_minutes is clamped to one week');
is($toggles->{'audit_keep'}, 500, 'audit_keep is clamped to 500');
ok(!exists $toggles->{'unknown_field'}, 'unknown fields are dropped');

my $low = subs::accessibility_config_normalize({
	paused => 'yes', redact_fields => 0, retention_minutes => '-5', audit_keep => '0',
});
is($low->{'retention_minutes'}, 0, 'a negative retention_minutes clamps to 0');
is($low->{'audit_keep'}, 1, 'audit_keep clamps to 1');
my $nonsense = subs::accessibility_config_normalize({
	retention_minutes => 'soon', audit_keep => 'many',
});
is($nonsense->{'retention_minutes'}, 0, 'an unparsable retention_minutes falls back to 0');
is($nonsense->{'audit_keep'}, 50, 'an unparsable audit_keep falls back to 50');

# --- blocked_packages sanitization -------------------------------------------
my @many = map { "com.example.app$_" } (0 .. 249);
my $blocked = subs::accessibility_config_normalize({
	blocked_packages => [
		' ca.libro ', 'ca.libro', '', '  ', 'com.facebook.orca',
		"bad\x01pkg", { package => 'com.nested' }, 'x' x 300,
		@many,
	],
});
my @bp = @{ $blocked->{'blocked_packages'} };
is($bp[0], 'ca.libro', 'blocked packages are trimmed and deduped');
is($bp[1], 'com.facebook.orca', 'the second distinct package is kept');
is($bp[2], 'badpkg', 'control characters are stripped');
ok(!grep { ref $_ } @bp, 'non-string entries are dropped');
is(length($bp[3]), 200, 'a long package is capped at 200 characters');
cmp_ok(scalar @bp, '<=', 200, 'the blocked package list is capped at 200 entries');
is($blocked->{'blocked_packages'}->[0], 'ca.libro', 'order is preserved');

my $not_array = subs::accessibility_config_normalize({ blocked_packages => 'ca.libro' });
is_deeply($not_array->{'blocked_packages'}, [], 'a non-array blocked_packages falls back to empty');

# --- save/load round-trip keeps the new fields --------------------------------
{
	my %settings;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $settings{ $a->{'setting'} }; };
	local *subs::setting_setter  = sub { my ($a) = @_; $settings{ $a->{'setting'} } = $a->{'value'}; return 1; };
	local *subs::rightNow        = sub { return 1_800_000_000_000 };
	my $sig = 'c' x 32;
	my $saved = subs::accessibility_apply({
		device => $sig,
		config => {
			paused => 1, redact_fields => 0, retention_minutes => 90, audit_keep => 25,
			blocked_packages => [ 'ca.libro', ' ca.libro ', 'com.facebook.orca' ],
		},
	});
	is($saved->{'ok'}, 1, 'saving the privacy fields succeeds');
	my $got = subs::accessibility_for($sig);
	is($got->{'paused'} ? 1 : 0, 1, 'paused is stored');
	is($got->{'redact_fields'} ? 1 : 0, 0, 'redact_fields is stored');
	is($got->{'retention_minutes'}, 90, 'retention_minutes is stored');
	is($got->{'audit_keep'}, 25, 'audit_keep is stored');
	is_deeply($got->{'blocked_packages'}, [ 'ca.libro', 'com.facebook.orca' ], 'blocked_packages is stored deduped');
}

# --- template and JS presence ------------------------------------------------
my $template = read_file("$root/templates/configure/accessibility_list.html.ep");
like($template, qr/class="accessibility_paused"/, 'the template has the Pause capture checkbox');
my @pause_controls = ($template =~ /class="accessibility_paused"/g);
is(scalar @pause_controls, 1, 'only one Pause capture control is drawn, so the save cannot read a stale twin');
like($template, qr/class="accessibility_redact_fields"/, 'the template has the Redact password fields checkbox');
like($template, qr/class="accessibility_blocked_package"/, 'the template has blocked package inputs');
like($template, qr/class="accessibility_blocked_add"/, 'the template has Add blocked package');
like($template, qr/class="accessibility_blocked_remove"/, 'the template has Remove blocked package');
like($template, qr/class="accessibility_blocked_row accessibility_blocked_row_template"/, 'each view carries its own blocked-package template row');
like($template, qr/class="accessibility_retention_minutes"/, 'the template has Retention (minutes)');
like($template, qr/class="accessibility_audit_keep"/, 'the template has Audit keep');
like($template, qr/class="cfg-note accessibility_paused_indicator"/, 'the template has a paused indicator');
like($template, qr/class="accessibility_audit"/, 'the template has the audit ring list');
like($template, qr/&subs::ui\('Pause capture'\)/, 'Pause capture is a translatable label');
like($template, qr/&subs::ui\('Redact password fields'\)/, 'Redact password fields is a translatable label');
like($template, qr/&subs::ui\('Blocked packages'\)/, 'Blocked packages is a translatable label');
like($template, qr/&subs::ui\('Retention \(minutes\)'\)/, 'Retention (minutes) is a translatable label');
like($template, qr/&subs::ui\('Audit keep'\)/, 'Audit keep is a translatable label');

my $js = read_file("$root/public/js/manager/configure/17_accessibility.js");
like($js, qr/\.accessibility_paused/, 'the JS gathers paused and toggles the paused note');
like($js, qr/\.accessibility_redact_fields/, 'the JS gathers redact_fields');
like($js, qr/\.accessibility_blocked_package/, 'the JS gathers blocked packages');
like($js, qr/\.accessibility_blocked_add/, 'the JS adds a blocked package row');
like($js, qr/\.accessibility_blocked_remove/, 'the JS removes a blocked package row');
like($js, qr/\.accessibility_retention_minutes/, 'the JS gathers retention_minutes');
like($js, qr/\.accessibility_audit_keep/, 'the JS gathers audit_keep');
like($js, qr/input\.accessibility_app_package/, 'the JS reads the editable tracked-app package field');
like($js, qr/paused:\s*view\.find\('\.accessibility_paused'\)/, 'accessibilityGather sends paused');
like($js, qr/blocked_packages:\s*\[\]/, 'accessibilityGather sends blocked_packages');
like($js, qr/retention_minutes:/, 'accessibilityGather sends retention_minutes');
like($js, qr/audit_keep:/, 'accessibilityGather sends audit_keep');

# --- help topic ---------------------------------------------------------------
require "$root/perl/help.pl";
my $topic = help::get('configure');
my $body = join ' ', @{ $topic->{'body'} || [] };
like($body, qr/Pause capture/, 'the Configure help mentions Pause capture');
like($body, qr/Redact password fields/, 'the Configure help mentions Redact password fields');
like($body, qr/Blocked packages/, 'the Configure help mentions Blocked packages');
like($body, qr/Retention \(minutes\)/, 'the Configure help mentions Retention (minutes)');
like($body, qr/Audit keep/, 'the Configure help mentions Audit keep');
like($body, qr/audit ring/, 'the Configure help mentions the audit ring');
like($body, qr/metadata only/, 'the Configure help says the audit ring is metadata only');

done_testing();
