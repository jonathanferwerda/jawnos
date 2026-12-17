# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Sent.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Controller/manager_misc13.pm templates/apps/help.html.ep templates/apps/search.html.ep templates/configure/plat_setting_list.html.ep templates/layouts/manager.html.ep templates/pen/config.html.ep public/css/manager.css public/js/manager/model_picker.js public/js/manager/ide_agent.js public/js/manager/marker/02_input_panel.js perl/help/topics_functions.pl perl/help/topics_features.pl perl/help/topics_apps.pl
# covers:    the shared LLM list format (name, capabilities and price), the
#            house-wide favourites setting and labels, stars on every picker
#            row, the Favourites section at the top of the providers panel and
#            the card at the top of Plat -> Provider access.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use RepoSource;
use JawnOSTest;

my $root = repo_root();
subs::preload('pen_model_list');
subs::preload('ai_model_favourites');

# --- the display helper every model list shares ----------------------------
{
	local *subs::ui = sub { return $_[0] };
	is(subs::ai_model_choice_label({ name => 'gpt-4o', caps => [ 'chat', 'vision' ], paid => 1 }),
		'gpt-4o · chat+vision · paid', 'a model names its caps and paid price');
	is(subs::ai_model_choice_label({ name => 'qwen4-max', caps => [ 'chat' ], trial => 1 }),
		'qwen4-max · chat · free trial', 'a trial model says free trial');
	is(subs::ai_model_choice_label({ short => 'llama', name => 'Ollama · llama', caps => [ 'chat', 'other' ], paid => 0 }),
		'llama · chat · free', 'a grouped row uses its short name and drops the other cap');
}

# --- the favourites setting reads and writes cleanly ------------------------
{
	my ($stored, $written);
	local *subs::setting_grabber = sub {
		my ($p) = @_;
		return $stored if ($p->{'setting'} || '') eq 'ai_model_favourites';
		return undef;
	};
	local *subs::setting_setter = sub { $written = $_[0]; return 1; };

	$stored = '["openai:gpt-4o", "openai:gpt-4o", " @table/llama "]';
	my $got = subs::ai_model_favourites();
	is_deeply($got, [ 'openai:gpt-4o', '@table/llama' ], 'the array is trimmed, deduped and ordered');

	$stored = JSON::PP->new->encode(JSON::PP->new->encode([ 'deepseek:deepseek-flash' ]));
	is_deeply(subs::ai_model_favourites(), [ 'deepseek:deepseek-flash' ], 'a double-encoded array is read too');

	$stored = undef;
	is_deeply(subs::ai_model_favourites(), [], 'no saved row is an empty list');

	my $saved = subs::ai_model_favourites_set([ 'openai:gpt-4o', 'bad value', 'openai:gpt-4o' ]);
	is_deeply($saved, [ 'openai:gpt-4o' ], 'the setter cleans the list before saving');
	is($written->{'app'}, 'mail', 'favourites belong to the mail settings');
	is($written->{'setting'}, 'ai_model_favourites', 'under their own setting');
	is($written->{'device'}, 'all', 'and are house-wide');
	is_deeply(JSON::PP->new->decode($written->{'value'}), [ 'openai:gpt-4o' ], 'stored as a JSON array');
}

# --- every flattened choice carries the rich fields -------------------------
{
	my $choices = subs::pen_model_choices([
		{ id => 'openai', label => 'OpenAI', models => [
			{ value => 'openai:gpt-4o', name => 'gpt-4o', caps => [ 'chat', 'vision' ], paid => 1 },
		] },
	]);
	is_deeply($choices->[0]->{'caps'}, [ 'chat', 'vision' ], 'the chooser keeps the model capabilities');
	is($choices->[0]->{'paid'}, 1, 'and whether it is paid');
}

# --- the loader knows the new helpers ---------------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
for my $name (qw(ai_model_choice_label ai_model_choice_suffix ai_model_favourites ai_model_favourites_set)) {
	like($loader, qr/\b\Q$name\E\b/, "$name is in the domain loader map");
}

# --- the shared list look, from every template ------------------------------
my $search = read_file("$root/templates/apps/search.html.ep");
like($search, qr/join\('\+', \@scaps\)/, 'Search rows name their capabilities');
like($search, qr/\$m->\{'paid'\}/, 'and mark a paid model');

my $help_tpl = read_file("$root/templates/apps/help.html.ep");
like($help_tpl, qr/join\('\+', \@hcaps\)/, 'the Guide rows name their capabilities');
like($help_tpl, qr/\$cm->\{'paid'\}/, 'and mark a paid model');

my $pen_tpl = read_file("$root/templates/pen/config.html.ep");
like($pen_tpl, qr/join\('\+', \@pcaps\)/, 'the Pen rows name their capabilities');
like($pen_tpl, qr/\$cm->\{'paid'\}/, 'and mark a paid model');

my $plat = read_file("$root/templates/configure/plat_setting_list.html.ep");
like($plat, qr/my \$model_label = sub/, 'Plat renders the shared model label');
like($plat, qr/<%= \$model_label->\(\$m\) %>/, 'the fallback picker uses the same rich label');
like($plat, qr/id="ai_favourites_card"/, 'Provider access carries a favourites card');
like($plat, qr/id="ai_fav_list"/, 'with the favourites list inside it');
like($plat, qr/class="button ai_fav_remove"/, 'and a Remove button per favourite');
my $fav_at = index($plat, 'id="ai_favourites_card"');
my $prov_at = index($plat, 'foreach my $p ( @{$providers} )');
ok($fav_at >= 0 && $prov_at > $fav_at, 'the favourites card sits at the top of the providers list');

my $layout = read_file("$root/templates/layouts/manager.html.ep");
like($layout, qr/var jawnos_model_favourites = <%== \$desk->\{'ai_model_favourites_json'\}/, 'the page seeds the picker with the saved favourites');

my $remote = read_file("$root/lib/JawnOS/Domain/Remote.pm");
like($remote, qr/caps => \[/, 'the QA model choices carry capabilities too');
my $coding = read_file("$root/lib/JawnOS/Controller/manager_misc11.pm");
like($coding, qr/ai_model_choice_label\(\$_\)/, 'the Coding model list sends the shared label');
my $marker_ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc13.pm");
like($marker_ctrl, qr/ai_model_choice_label/, 'the Marker model list sends the shared label');
like($marker_ctrl, qr/caps\s*=> \$row_caps/, 'and its capabilities');
my $marker_js = read_file("$root/public/js/manager/marker/02_input_panel.js");
like($marker_js, qr/m\.label/, 'the Marker picker shows the shared label');

# --- the picker: stars, favourites and disabled rows ------------------------
my $js = read_file("$root/public/js/manager/model_picker.js");
like($js, qr/model_picker_star/, 'every model row has a favourite star');
like($js, qr/ai_model_favourites/, 'the star writes the house favourites setting');
like($js, qr/\/manager\/setting_setter/, 'through the settings setter');
like($js, qr/t\('Favourites'\)/, 'the picker draws a Favourites heading');
like($js, qr/favourites: true/, 'as its own top section');
like($js, qr/model_picker_group['"\s+]*\+[^;]*favourites/, 'it wears the favourites group class');
like($js, qr/option\.disabled/, 'a disabled model cannot be chosen');
like($js, qr/select\.marker_ai_model, select\.ide_agent_model/, 'Marker and Coding selects are enhanced too');
like($js, qr/jawnosModelPickerSync/, 'the dynamically filled pickers refresh their button label');
like($js, qr/classList\.add\('jawnos_model_select'\)/, 'an enhanced select wears the marker class so the native control hides');
like($js, qr/sync\(select, button\);[\s\S]*?open\(select, button\)/, 'opening refreshes the button from the selected value');
like($js, qr/setInterval\(syncAll/, 'external value changes are reflected in the button label');

my $ide_tpl = read_file("$root/templates/apps/ide_agent.html.ep");
like($ide_tpl, qr/class="ide_agent_defaults_model"/, 'the defaults panel keeps its model select');
like($ide_tpl, qr/class="ide_agent_model"/, 'and each conversation keeps its model select');

my $css = read_file("$root/public/css/manager.css");
like($css, qr/select\.model_picker_native \{ display:none !important; \}/, 'every enhanced select hides its native control');
like($css, qr/\.model_picker_star\.on/, 'the star has an on style');
like($css, qr/\.model_picker_group\.favourites/, 'and the favourites group is highlighted');
like($css, qr/\.ai_fav_list/, 'the Plat favourites card has styles');
like($css, qr/\.model_picker_item\.disabled/, 'disabled rows are dimmed');

my $ide = read_file("$root/public/js/manager/ide_agent.js");
like($ide, qr/m\.label/, 'the Coding picker uses the shared label');
like($ide, qr/jawnosModelPickerSync/, 'and syncs the enhanced picker after filling it');
like($ide, qr/jawnosModelPickerScan\(pick\[0\]\)/, 'the conversation picker is scanned even if the page missed it');
like($ide, qr/jawnosModelPickerScan\(dmodel\[0\]\)/, 'and the defaults picker too');

my $help = read_file("$root/perl/help/topics_functions.pl");
like($help, qr/favourites/i, 'the Plat help topic names favourites');
like($help, qr/capabilities and free, free trial or paid price/, 'and the shared model list format');

done_testing();
