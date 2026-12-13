package Manager;

# Manager helpers, part 39: the Pen app's own render. Pen kept a mailbox
# umbrella render for its window and sidebar; these helpers build only what the
# Pen template needs (the selected conversation's thread, its roster and the
# room bar's data), so the app no longer walks the mailbox's contacts, social
# constructs, email and dials for a pen window.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Mojo::JSON qw(decode_json encode_json);

our $device;

# The decrypted rows of one Pen conversation, oldest first in the template.
# A public row is sealed on the way out (the depublicizer does the same over the
# socket), and a sealed row is opened for this request only. Returns the rows,
# the conversation uuid it read, and the person's manager file.
sub pen_thread_rows($c, $uuid) {
	my $settings = &subs::pen_settings();
	my $conversation_uuid = defined $uuid && length $uuid ? "$uuid" : ($settings->{'chatbot_conversation'} || '');
	my $me = &manager_file_maker($c->session('name'));
	my $q = &subs::db_fresh(
		'select * from pen_messages where timestamp < ? and contact = ? and conversation_uuid = ? order by timestamp desc LIMIT 30',
		&subs::rightNow(), 'pen', $conversation_uuid,
	);
	# db_fresh hands back a result object on a store read and an arrayref on a
	# fresh/fixture read; the mailbox renderer makes the same distinction.
	my $mails = ref($q) eq 'ARRAY' ? $q : ($q ? $q->hashes : []);
	# the old solo rows with no conversation were the Pen's before rooms
	eval { &subs::db_query('delete from pen_messages where contact = ? and conversation_uuid is null', 'pen') };
	foreach my $m ( @{$mails} ) {
		if (($m->{'status'} // '') eq 'public' && $c->session('privilege') eq 'citizen') {
			&subs::db_query(
				'update pen_messages set status=?, body =? where uuid =?',
				'sent',
				&subs::note_encrypter(&subs::session_suds($c), $m->{'body'}, $m->{'timestamp'}),
				$m->{'uuid'},
			);
		}
		else {
			$m->{'body'} = &mail_text_chars(&subs::note_decrypter(&subs::suds_grabber(), $m->{'body'}, $m->{'ost'}));
		}
		if ($m->{'subject'}) {
			$m->{'subject'} = &mail_text_chars(&subs::note_decrypter(&subs::session_suds($c), $m->{'subject'}, $m->{'ost'}));
		}
		$m->{'decrypted'} = 'yes';
	}
	return ($mails, $conversation_uuid, $me);
}

# The Pen window: the thread and the sidebar shell, and nothing else. The
# sidebar body and the thread each have their own route so a switch or a save
# never has to rebuild this window.
sub pen_checker($c) {
	my $incoming_data = eval { return decode_json $c->param('incoming_data') } || {};
	my $settings = &subs::pen_settings();
	my ($mails, $conversation_uuid, $me) = &pen_thread_rows($c, $settings->{'chatbot_conversation'} || '');
	# The live session person the bar may name, when the relation calls them the
	# principal. The page hands the same value to the bar's label and to pen.js's
	# live rebuild, so a guest or an unknown row is never named and the room's
	# scheduled owner remains the fallback.
	my $pen_live = &subs::pen_room_live_person($c);
	my $contents = $c->render_to_string(
		template => 'apps/pen',
		settings => $settings,
		mail => $mails,
		incoming_data => $incoming_data,
		me => $me,
		conversation_uuid => $conversation_uuid,
		pen_live => $pen_live,
		config => &subs::config_reader(),
		device => $device,
	);
	my $website = &Manager::window_maker({ user_agent => $c->param('user_agent'), app => 'pen', contents => $contents }, $c->param('timestamp'));
	return $website;
}

# The room editor's pickers, from the shared catalogue. Kept out of the
# window render: the sidebar asks for it only when the Menu opens, so opening
# Pen does not probe the model providers for a panel nobody has opened.
sub pen_sidebar_models {
	&subs::preload('pen_model_list');
	return &subs::pen_model_choices(&subs::ai_catalogue_available(&subs::ai_model_catalogue('chat')));
}

1;
