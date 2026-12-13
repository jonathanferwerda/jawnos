# tests-for: templates/pen/sections.html.ep templates/pen/config.html.ep templates/pen/sidebar.html.ep
# covers:    The Pen sidebar is a plain conversation list: one compact row
#           per conversation and no editor at all. The full model/room
#           editor for the selected conversation is pen/config, fetched
#           when the in-chat configuration panel opens, and its pickers
#           share one hidden model catalogue however many rooms exist.
#           The window itself carries only the shell (roster and active
#           stamps); the list body is fetched when the Menu opens. Renders
#           the real partials through Mojo::Template with a stub domain
#           layer.

use strict;
use warnings;

use Test::More;
use Mojo::Template;
use Mojo::JSON qw(encode_json);
use RepoSource;

{
	package subs;

	my $count = 0;
	sub random_string_creator { $count++; return 'new-placeholder' }
	sub rightNow { return 1_800_000_100_000 }
	sub format_name {
		my ($name) = @_;
		return 'Pen' unless defined $name && length $name;
		return ucfirst $name;
	}
	sub ui { return defined $_[0] ? $_[0] : '' }
	sub icon_for { return '/icons/trash.png' }
	sub setting_grabber { return '' }
	sub pen_room_senses {
		return [
			{ key => 'coding', name => 'Coding agent', enabled => 1, available => 1 },
			{ key => 'semantic', name => 'Semantic index', enabled => 0, available => 1 },
		];
	}
	sub pen_coding_threads { return [] }
	sub guide_characters_list {
		return [ { id => 'jawn', name => 'Jawn' }, { id => 'froggoli', name => 'Froggoli' } ];
	}
	sub pen_room_participants {
		return [ { key => 'jawn', character => 'jawn', name => 'Jawn', model => '', system_message => '', media => [qw(image audio video)], vision => 0 } ];
	}
	sub pen_room_chair_key { return '' }
	sub pen_room_schedule_minutes { return 0 }
	sub pen_room_owner_choices { return [] }
	sub pen_room_owner_label { return 'House owner' }
	sub pen_room_owner_person { return undef }
}

my $root = repo_root();
my $template = "$root/templates/pen/sections.html.ep";
ok(-f $template, 'the Pen sidebar partial is present');

my @models;
for my $group (1 .. 2) {
	for my $i (1 .. 20) {
		push @models, { model => "model-$group-$i", name => "Group $group model $i", short => "Model $i", group => "Provider $group" };
	}
}

sub render_sidebar {
	my ($conversations) = @_;
	my $settings = {
		chatbot_conversation => 'conv0',
		chatbot_model => 'model-1-1',
		chatbot_system_message => 'House notes.',
		chatbot_conversations => encode_json($conversations),
	};
	my $out = Mojo::Template->new(auto_escape => 1, vars => 1, name => 'pen_sections')
		->render_file($template, { settings => $settings, chatbot_models => \@models });
	die "pen_sections did not render\n" if ref $out;
	return $out;
}

sub conversations {
	my ($n) = @_;
	my %conversations;
	for my $i (0 .. $n - 1) {
		my $uuid = "conv$i";
		$conversations{$uuid} = {
			uuid => $uuid,
			chatbot_conversation_name => $uuid,
			chatbot_model => 'model-1-1',
			chatbot_system_message => 'Room notes.',
			participants => [ { character => 'jawn' } ],
		};
	}
	return \%conversations;
}

sub render_shell {
	my ($conversations) = @_;
	my $settings = {
		chatbot_conversation => 'conv0',
		chatbot_conversations => encode_json($conversations),
	};
	my $out = Mojo::Template->new(auto_escape => 1, vars => 1, name => 'pen_sidebar')
		->render_file("$root/templates/pen/sidebar.html.ep", { settings => $settings });
	die "pen_sidebar did not render\n" if ref $out;
	return $out;
}

my $one = render_sidebar(conversations(1));
my $six = render_sidebar(conversations(6));

is(scalar(() = $six =~ /class="pen_conv_row/g), 6, 'the list draws one plain row per conversation');
is(scalar(() = $one =~ /class="pen_conv_row/g), 1, 'and one row for one conversation');
is(scalar(() = $six =~ /<option/g), 0, 'with no model pickers in the list at all');
is(scalar(() = $six =~ /pen_model_catalogue|pen_cast_table|chatbot_configure/g), 0,
	'and no editor, catalogue or roster in the list');
is(scalar(() = $six =~ /class="pen_current_badge"/g), 1, 'the selected conversation wears the one Current badge');
like($six, qr/>Conv5</, 'and every conversation is named in its row');

# The selected conversation's editor (the in-chat configuration panel).
sub render_config {
	my ($conversations) = @_;
	my $settings = {
		chatbot_conversation => 'conv0',
		chatbot_model => 'model-1-1',
		chatbot_system_message => 'House notes.',
		chatbot_conversations => encode_json($conversations),
	};
	my $out = Mojo::Template->new(auto_escape => 1, vars => 1, name => 'pen_config')
		->render_file("$root/templates/pen/config.html.ep", { settings => $settings, chatbot_models => \@models });
	die "pen_config did not render\n" if ref $out;
	return $out;
}

my $config = render_config(conversations(6));
cmp_ok(scalar(() = $config =~ /<option/g), '<', 120, 'the pickers carry only their own choice, not the whole list');
is(scalar(() = $config =~ /class="pen_model_catalogue"/g), 1, 'one shared catalogue is rendered for the room editor');
like($config, qr/data-model-catalogue="pen"/, 'and every model picker names it');
is(scalar(() = $config =~ /class="pen_cast_table"/g), 1, 'one roster table is drawn');
is(scalar(() = $config =~ /class="pen_room_controls"/g), 1, 'one room editor is drawn');
is(scalar(() = $config =~ /class="chatbot_configure/g), 1, 'for the selected conversation only');
like($config, qr/setting="chatbot_conversation_name"/, 'and it owns the conversation name');

# The window carries only the shell until the Menu asks for the editor.
my $shell = render_shell(conversations(6));
unlike($shell, qr/pen_cast_table|pen_model_catalogue|chatbot_configure/,
	'the shell carries no room editor and no model catalogue');
like($shell, qr/data-pen-sidebar="1"/, 'it marks the body the Menu will fetch');
like($shell, qr/id="pen_selected_data"[^>]*uuid="conv0"/, 'and the conversation the composer sends to');
like($shell, qr/id="pen_roster_data"/, 'and keeps the roster the @ autocomplete reads');
like($shell, qr/id="pen_active_data"/, 'and the active stamps the spinner reads');
is(scalar(() = $shell =~ /<option/g), 0, 'with no model options at all');

done_testing();
