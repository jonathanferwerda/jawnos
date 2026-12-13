package Manager;

# manager_pen: the Pen app's own routes. Pen used to borrow the mailbox
# umbrella's render and its delete route; the window, editor, thread, field
# save, conversation switch, delete and the two voice endpoints now live here.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Mojo::JSON qw(decode_json encode_json);

# GET /manager/pen
sub action_33100 {
	my $c = shift;
	$c->render(text => &pen_checker($c));
}

# GET /manager/pen/sidebar
# The conversation list body, fetched the first time the Menu opens. The
# window carries only the shell; the plain list is built here.
sub action_33101 {
	my $c = shift;
	return $c->render(status => 403, text => '') unless $c->session('privilege') eq 'citizen';
	my $html = $c->render_to_string(
		template => 'pen/sections',
		settings => &subs::pen_settings(),
	);
	$c->render(text => $html);
}

# GET /manager/pen/config
# The selected conversation's editor, fetched when the in-chat
# configuration panel opens (and re-fetched on a switch once opened).
sub action_33108 {
	my $c = shift;
	return $c->render(status => 403, text => '') unless $c->session('privilege') eq 'citizen';
	my $html = $c->render_to_string(
		template => 'pen/config',
		settings => &subs::pen_settings(),
		chatbot_models => &pen_sidebar_models(),
	);
	$c->render(text => $html);
}

# GET /manager/pen/thread
# Only the conversation half, for a switch or a delete: the client replaces
# #conversation and leaves the sidebar, the shell and the room bar alone.
sub action_33102 {
	my $c = shift;
	return $c->render(status => 403, text => '') unless $c->session('privilege') eq 'citizen';
	my ($mails, $conversation_uuid, $me) = &pen_thread_rows($c, $c->param('conversation_uuid') || '');
	my $html = $c->render_to_string(
		template => 'pen/conversation',
		mail => $mails,
		me => $me,
		incoming_data => { sidebar => 0 },
		conversation_uuid => $conversation_uuid,
	);
	$c->render(text => $html);
}

# POST /manager/pen/field
# A field op from the editor, merged into the Pen conversation store. The app
# settings it carries are the shared assistant role (the room's model and
# notes default), which stays in `mail` where Configure -> Plat writes it.
sub action_33103 {
	my $c = shift;
	return $c->render(json => { ok => 0, error => 'citizen only' }) unless $c->session('privilege') eq 'citizen';
	my $data = eval { decode_json $c->param('incoming_data') } || {};
	$data = {} unless ref $data eq 'HASH';
	foreach my $ps ( @{ (ref $data->{'settings'} eq 'ARRAY') ? $data->{'settings'} : [] } ) {
		next unless ref $ps eq 'HASH';
		my $setting = $ps->{'setting'} // '';
		next unless length $setting;
		# The assistant role's defaults are shared (Configure -> Plat owns
		# them); a conversation field belongs to Pen's own store.
		my $app = ($setting eq 'chatbot_model' || $setting eq 'chatbot_model_fallback' || $setting eq 'chatbot_system_message')
			? 'mail' : 'pen';
		&subs::setting_setter({ app => $app, setting => $setting, value => $ps->{'value'} });
	}
	&subs::pen_room_merge_ops($data->{'pen_room_ops'});
	$c->render(json => { ok => 1 });
}

# POST /manager/pen/select
sub action_33104 {
	my $c = shift;
	return $c->render(json => { ok => 0 }) unless $c->session('privilege') eq 'citizen';
	my $uuid = $c->param('conversation_uuid') // '';
	$uuid =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'No conversation named.' })
		unless $uuid =~ /\A[A-Za-z0-9_-]{1,80}\z/;
	&subs::pen_setting_set('chatbot_conversation', $uuid);
	$c->render(json => { ok => 1, conversation_uuid => $uuid });
}

# POST /manager/pen/delete
# Drop the conversation's messages and its stored entry, then move the Pen to
# the next conversation the client chose (or none).
sub action_33105 {
	my $c = shift;
	return $c->render(json => { ok => 0 }) unless $c->session('privilege') eq 'citizen';
	my $uuid = $c->param('conversation_uuid') // '';
	my $next = $c->param('next') // '';
	$uuid =~ s/^\s+|\s+$//g;
	$next =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'No conversation named.' })
		unless $uuid =~ /\A[A-Za-z0-9_-]{1,80}\z/;
	$next = '' unless $next =~ /\A[A-Za-z0-9_-]{1,80}\z/;
	&subs::db_delete('pen_messages', { conversation_uuid => $uuid });
	&subs::pen_room_merge_ops([ { uuid => $uuid, ops => [ { scope => 'delete_conversation' } ] } ]);
	&subs::pen_setting_set('chatbot_conversation', $next);
	$c->render(json => { ok => 1, conversation_uuid => $next });
}

# POST /manager/pen/ask
# One synchronous answer for a voice turn: the same assistant role and system
# the Pen uses, called here rather than filed as a conversation turn.
sub action_33106 {
	my $c = shift;
	my $prompt = $c->param('prompt') // '';
	$prompt =~ s/^\s+|\s+$//g;
	return $c->render(json => { ok => 0, error => 'Tell me what to ask Pen.' })
		unless length $prompt;
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'chatbot_model' })
		|| &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' });
	unless (defined $model && length $model) {
		$c->render(json => { ok => 0, error => 'No Pen model is set (Configure -> Plat).' });
		return;
	}
	my $fallback = &subs::setting_grabber({ app => 'mail', setting => 'chatbot_model_fallback' })
		|| &subs::setting_grabber({ app => 'mail', setting => 'help_assistant_fallback' });
	my $system = 'You are Pen, the house\'s general chat inside JawnOS. Answer the request directly in plain text. '
		. 'No preamble and no markdown.';
	my $messages = [
		{ role => 'system', content => $system },
		{ role => 'user', content => $prompt },
	];
	my $thinking = &subs::ai_role_thinking_effective('chatbot_model');
	my ($text, $err) = &subs::ai_chat_with_fallback($model, $fallback, $messages, $thinking, 'chatbot_model');
	unless (defined $text && length $text) {
		$c->render(json => { ok => 0, error => ($err || 'Pen did not answer.') });
		return;
	}
	$c->render(json => { ok => 1, answer => $text, model => $model });
}

# POST /manager/pen/stop
# The round loop in mail_ws reads this stamp between speakers and takes no
# further turns once it is newer than the message that started the round. The
# running stamp is cleared too, so the conversation list stops spinning.
sub action_33107 {
	my $c = shift;
	my $uuid = $c->param('conversation_uuid') // '';
	$uuid =~ s/^\s+|\s+$//g;
	unless ($uuid =~ /\A[A-Za-z0-9_-]{1,80}\z/) {
		return $c->render(json => { ok => 0, error => 'No conversation named.' });
	}
	my $stamp = &subs::rightNow();
	&subs::pen_setting_set('pen_stop_' . $uuid, $stamp);
	&subs::pen_setting_set('pen_active_' . $uuid, '');
	$c->render(json => { ok => 1, stopped => $stamp + 0 });
}

1;
