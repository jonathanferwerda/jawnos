# tests-for: lib/JawnOS/Controller/manager_misc7.pm lib/JawnOS/Controller/apps_misc.pm public/js/manager/manager/04_search.js templates/start_menu/start_menu.html.ep
# covers:    the start menu's own icons are the house's app catalogue. Every app
#            an icon opens is in the dock/start-menu search index's built-in
#            fallback, so an app is findable before it has a settings row (Stage
#            was the case that found this); the public /apps/start route reads
#            the same grid, including the icons that name their app in a class;
#            and the search opener knows the one id whose app key differs (Office).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();

# The start menu's grid is the catalogue: an <img> names the app it opens in its
# id, or in a class when it has no id. These few ids map to another app key, and
# the skip list is the actions and hardware controls that are not apps.
my %special = (
	ticketmaker      => 'box_office',
	budget           => 'budget',
	image_toggle     => 'gallery',
	main_logo        => 'configure',
	search_app_toggle => 'search',
	office_toggle    => 'office_app',
);
my %skip = map { $_ => 1 } qw(
	home_toggle torch_toggle sms_list_check browser_toggle
	now_toggle site_type_toggle admin_console_toggle dos_game_toggle
);

sub menu_app_keys {
	my ($html) = @_;
	# The source carries ERB; its `%>` would end an <img> tag early, so drop the
	# template code first. The ids and classes are static.
	$html =~ s/<%.*?%>//gs;
	my (@apps, %seen);
	while ($html =~ /<img\b([^>]*)>/g) {
		my $attr = $1;
		my ($id) = $attr =~ /\bid="([^"]*)"/;
		my @keys;
		if (defined $id && length $id) { @keys = ($id); }
		else {
			my ($class) = $attr =~ /\bclass="([^"]*)"/;
			@keys = grep { /^[A-Za-z0-9_]+_toggle\z/ } split /\s+/, ($class || '');
		}
		foreach my $key ( @keys ) {
			next if $skip{$key};
			my $app = $special{$key} || ($key =~ /^(.+)_toggle\z/ ? $1 : '');
			next unless length $app;
			push @apps, $app unless $seen{$app}++;
		}
	}
	return @apps;
}

my $template = read_file("$root/templates/start_menu/start_menu.html.ep");
my @menu_apps = menu_app_keys($template);
ok(scalar(@menu_apps) > 20, 'the start menu names its apps in its icons');

# The dock/start-menu search index carries a built-in fallback because many of
# these apps have no settings row on a fresh machine. Every app the menu draws
# must be in it, or searching for that app finds nothing.
my $route = read_file("$root/lib/JawnOS/Controller/manager_misc7.pm");
my ($body) = $route =~ /(sub action_26091\b.*?\n\})/s;
ok(defined $body, 'the search index action is readable');
my ($builtin_src) = $body =~ /my %builtin = map \{ \$_ => 1 \} qw\((.*?)\);/s;
ok(defined $builtin_src, 'the built-in fallback list is readable');
my %builtin = map { $_ => 1 } split ' ', ($builtin_src || '');
for my $app (@menu_apps) {
	ok($builtin{$app}, "$app is in the search index's built-in fallback");
}
ok($builtin{'stage'}, 'Stage is searchable before it has a settings row');
ok($builtin{'office_app'}, 'Office is searchable under the key its window uses');
ok($builtin{'pen'}, 'Pen is searchable before it has a settings row');
ok(!$builtin{'lora'}, 'LoRa has no key of its own; it is a section of Chat');

# /apps/start reads the same grid for the native launcher. It must map the same
# ids to the same keys, including the class-only icons and Office.
my $apps_route = read_file("$root/lib/JawnOS/Controller/apps_misc.pm");
like($apps_route, qr/office_toggle => 'office_app'/,
	'/apps/start maps the Office icon to office_app');
unlike($apps_route, qr/lora_toggle\s*=>/,
	'/apps/start has no LoRa icon to map; LoRa is consolidated into Chat');
like($apps_route, qr/my \(\$class\) = \$attr =~ \/\\bclass="/,
	'/apps/start reads the class of an icon with no id');
like($apps_route, qr/dos_game_toggle/, '/apps/start leaves the DOS game rows out of the app list');

# The search opener opens a built-in through its toggle. Office's toggle id and
# its window key differ, so it needs the special map.
my $search_js = read_file("$root/public/js/manager/manager/04_search.js");
like($search_js, qr/office_app:\s*'#office_toggle'/,
	'the search opener opens Office through #office_toggle');

done_testing();
