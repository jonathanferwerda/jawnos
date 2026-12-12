# tests-for: lib/JawnOS/Domain/Contrast.pm lib/JawnOS/Domain/Name.pm lib/JawnOS/Domain/Loader.pm templates/configure/misc_setting_list.html.ep
# covers:    a Misc override chosen on a theme (texture, icons, cursor, corner)
#            is remembered for that theme. It applies while that theme is in
#            charge, stays off the theme an appointment wears while it runs,
#            and returns when the first theme is restored - the reported case
#            being a texture set to round under Jawndows, a bed appointment
#            starting and stopping, and the desk coming back glass instead of
#            round. A pre-per-theme global override row reads only for the
#            Misc system theme, and a gallery pick files such a row under the
#            theme it replaces instead of clearing it away.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

# Load the lazy domain modules first: their own subs would otherwise replace
# the stubs below.
&subs::contrast_ink('#000000');
&subs::texture_name('soft');
my $probe = &subs::theme_override('texture_override', '');
is($probe, undef, 'theme_override with no slug answers undef without touching the store');

package FakeThemeQuery;
sub hashes {
	my ($self) = @_;
	return $self->{'rows'};
}

package main;

{
	# The store as the stubs see it: per-theme override rows keyed
	# setting|device|subsetting, and legacy global rows (subsetting null)
	# keyed setting|device. $bundle_context is the theme in charge.
	my (%rows, %legacy, %misc);
	my $bundle_context = { slug => 'jawndows', texture => 'glass', corner => '8px' };

	no warnings 'redefine';
	local *subs::signatorial_designer = sub { 'me' };
	local *subs::device_setter = sub { 'computer' };
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		my $key = join '|', $s->{'setting'} // '', $s->{'device'} // '', $s->{'subsetting'} // '';
		return exists $rows{$key} ? $rows{$key} : undef;
	};
	local *subs::misc_setting = sub {
		my ($setting) = @_;
		return exists $misc{$setting} ? $misc{$setting} : undef;
	};
	local *subs::theme_known = sub {
		my ($name) = @_;
		return (defined $name && $name =~ /^(?:jawndows|nord|deepjawn)$/) ? 1 : 0;
	};
	local *subs::db_query = sub {
		my (undef, $setting, $device) = @_;
		my $key = (defined $setting ? $setting : '') . '|' . (defined $device ? $device : '');
		my @found = exists $legacy{$key} ? ({ value => $legacy{$key} }) : ();
		return bless { rows => \@found }, 'FakeThemeQuery';
	};
	local *subs::active_theme_bundle = sub { return $bundle_context };

	%misc = (appearance_theme => 'jawndows', texture => 'soft');

	# --- a per-theme override: remembered, and never leaked -------------------
	%rows = ('texture_override|computer|jawndows' => 'round');
	%legacy = ();

	$bundle_context = { slug => 'jawndows', texture => 'glass' };
	is(&subs::texture_name(), 'round',
		'the round chosen under Jawndows is what Jawndows wears over its glass');

	# bed: a running appointment wears nord instead
	$bundle_context = { slug => 'nord', texture => 'metal' };
	is(&subs::texture_name(), 'metal',
		'while the appointment theme runs, the Jawndows override stays off it');

	# bed stops: Jawndows is restored
	$bundle_context = { slug => 'jawndows', texture => 'glass' };
	is(&subs::texture_name(), 'round',
		'when Jawndows is restored after bed stops, its round returns with it');

	is(&subs::theme_override('texture_override', 'windows'), 'round',
		'an old slug resolves to the renamed theme its override was filed under');

	# --- each theme keeps its own override ------------------------------------
	$rows{'texture_override|computer|nord'} = 'wood';
	$bundle_context = { slug => 'nord', texture => 'metal' };
	is(&subs::texture_name(), 'wood',
		'the appointment theme wears the override chosen on it');
	$bundle_context = { slug => 'jawndows', texture => 'glass' };
	is(&subs::texture_name(), 'round',
		'and Jawndows still wears its own when it returns');

	# --- a legacy global row (before per-theme overrides) ----------------------
	%rows = ();
	%legacy = ('texture_override|computer' => 'round');

	$bundle_context = { slug => 'jawndows', texture => 'glass' };
	is(&subs::texture_name(), 'round',
		'a global override made under the system theme still dresses it');
	is(&subs::theme_override('texture_override', 'jawndows'), 'round',
		'and reads directly for the system theme');

	$bundle_context = { slug => 'nord', texture => 'metal' };
	is(&subs::texture_name(), 'metal',
		'but it does not leak onto the appointment theme while that runs');
	is(&subs::theme_override('texture_override', 'nord'), undef,
		'no override is reported for a theme that never chose one');

	# --- Follow theme for one theme blocks the legacy row for it --------------
	$rows{'texture_override|computer|jawndows'} = '';
	$bundle_context = { slug => 'jawndows', texture => 'glass' };
	is(&subs::theme_override('texture_override', 'jawndows'), '',
		'an explicit Follow theme row for the theme is its answer');
	is(&subs::texture_name(), 'glass',
		'so Jawndows wears its own glass again, without the old global row returning');

	# --- the corner rides the same rule ----------------------------------------
	%rows = ('corner_override|computer|jawndows' => '7');
	%legacy = ('corner_override|computer' => '20');

	$bundle_context = { slug => 'jawndows', corner => '8px' };
	is(&subs::corner_radius(), 7,
		'the corner chosen under Jawndows is remembered for it over the legacy row');

	$bundle_context = { slug => 'nord', corner => '10px' };
	is(&subs::corner_radius(), 10,
		'the legacy corner stays off the appointment theme, which wears its own');

	$bundle_context = { slug => 'jawndows', corner => '8px' };
	is(&subs::corner_radius(), 7,
		'and the remembered corner returns with Jawndows');
}

# --- the write side and the panel -------------------------------------------
my $root = repo_root();
my $name_pm = read_file("$root/lib/JawnOS/Domain/Name.pm");
my $contrast_pm = read_file("$root/lib/JawnOS/Domain/Contrast.pm");
my $loader_pm = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $tpl = read_file("$root/templates/configure/misc_setting_list.html.ep");

like($name_pm, qr/\$subsetting = &theme_canonical\(\$slug\) if length \$slug;/,
	'a local override write is filed under the theme in charge');
unlike($name_pm, qr/my \$override = &misc_setting\('texture_override'\)/,
	'the texture no longer reads one global override for every theme');
like($name_pm, qr/\$appearance_before = &setting_grabber\(\{ app => 'misc', setting => 'appearance_theme', device => \$dev \}\)/,
	'a gallery pick reads the theme its own device row is replacing');
like($name_pm, qr/subsetting => \$previous/,
	'a legacy global override is filed under the theme the pick replaces, not cleared away');
like($contrast_pm, qr/sub theme_override \{/,
	'the per-theme override reader lives beside the active theme bundle');
like($contrast_pm, qr/subsetting is null/,
	'legacy global rows are read only where no subsetting was filed');
like($contrast_pm, qr/my \$override = &theme_override\('icon_set_override', \$bundle->\{'slug'\}\);/,
	'the icon set reads its override for the theme in charge');
like($contrast_pm, qr/my \$override = &theme_override\('cursor_set_override', \$bundle->\{'slug'\}\);/,
	'the cursor set reads its override for the theme in charge');
like($loader_pm, qr/active_theme_bundle theme_override colour_scheme_window_colour/,
	'the lazy loader maps the new domain sub');
like($tpl, qr/theme_override\('texture_override', \$active_theme\)/,
	'the Misc texture picker shows the active theme\'s own override');
like($tpl, qr/theme_override\('icon_set_override', \$active_theme\)/,
	'the Misc icon picker shows the active theme\'s own override');
like($tpl, qr/theme_override\('cursor_set_override', \$active_theme\)/,
	'the Misc cursor picker shows the active theme\'s own override');
like($tpl, qr/theme_override\('corner_override', \$active_theme\)/,
	'the Misc corner slider shows the active theme\'s own override');

done_testing();
