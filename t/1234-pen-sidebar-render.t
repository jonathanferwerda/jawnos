# tests-for: templates/mail/pen_sections.html.ep templates/mail/pen_sidebar.html.ep
# covers:    The Pen sidebar draws the full model/room editor only for the
#           conversation being edited; every other conversation is a compact
#           picker row, and the editor's pickers share one hidden model
#           catalogue. A window with several rooms therefore does not embed
#           the catalogue once per room. The window itself carries only the
#           shell (roster and active stamps); the editor body is fetched when
#           the Menu opens. Renders both real partials through Mojo::Template
#           with a stub domain layer.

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
}

my $root = repo_root();
my $template = "$root/templates/mail/pen_sections.html.ep";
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
		->render_file("$root/templates/mail/pen_sidebar.html.ep", { settings => $settings });
	die "pen_sidebar did not render\n" if ref $out;
	return $out;
}

my $one = render_sidebar(conversations(1));
my $six = render_sidebar(conversations(6));

my $one_options = () = $one =~ /<option/g;
my $six_options = () = $six =~ /<option/g;
is($six_options, $one_options, 'six conversations cost the same model options as one');
cmp_ok($six_options, '<', 120, 'the pickers carry only their own choice, not the whole list');

is(scalar(() = $six =~ /class="pen_model_catalogue"/g), 1, 'one shared catalogue is rendered for the room editor');
like($six, qr/data-model-catalogue="pen"/, 'and every model picker names it');
is(scalar(() = $six =~ /class="pen_cast_table"/g), 1, 'one roster table is drawn');
is(scalar(() = $six =~ /class="pen_room_controls"/g), 1, 'one room editor is drawn');
is(scalar(() = $six =~ /class="chatbot_configure/g), 7, 'while every conversation still gets its picker row (plus the new one)');
is(scalar(() = $one =~ /class="chatbot_configure/g), 2, 'one conversation renders its row plus the new one');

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
