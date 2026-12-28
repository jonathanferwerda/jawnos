#!/usr/bin/perl
package Manager;

# manager_reading: route actions for the Reading start-menu app. The package
# stays Manager so qualified helper calls and package state resolve like the
# other controller parts (see Controller/manager_gallery.pm). This is a thin
# HTTP layer: shelf, extraction, progress and appointment logic live in
# JawnOS::Domain::Reading (subs::reading_*), landed in v0.1.7682.
use strict;
use warnings;
use utf8;
no warnings 'uninitialized';

use Mojo::JSON qw(decode_json);

# POST bodies are JSON (application/json); fall back to a raw JSON body or
# ordinary form fields for the simple scalar parameters.
sub _reading_json_args {
	my ($c) = @_;
	my $args = eval { $c->req->json };
	unless (ref $args eq 'HASH') {
		my $body = $c->req->body // '';
		$args = ($body =~ /^\s*\{/) ? eval { decode_json($body) } : undef;
	}
	$args = {} unless ref $args eq 'HASH';
	if (my $ts = $c->param('timestamp')) { $args->{'timestamp'} ||= $ts; }
	return $args;
}

# GET /manager/reading - render the app window shell.
sub action_48001 {
	my $c = shift;
	my $contents = $c->render_to_string(template => 'apps/reading', c => $c);
	my $website = &Manager::window_maker(
		{ user_agent => $c->param('user_agent'), app => 'reading', contents => $contents },
		$c->param('timestamp') || &subs::rightNow()
	);
	$c->render(json => { window => $website });
}

# GET /manager/reading/shelf - currently/recently read and all indexed books.
sub action_48002 {
	my $c = shift;
	my $items = eval { &subs::reading_shelf({}) };
	$c->render(json => { ok => 1, items => (ref $items eq 'ARRAY' ? $items : []) });
}

# POST /manager/reading/open - extract a book, upsert its file appointment and
# start the Reading activity session.
sub action_48003 {
	my $c = shift;
	my $args = _reading_json_args($c);
	my $res = eval { &subs::reading_book_open($args) };
	if (!$res || $@) { $res = { ok => 0, error => ($@ || 'open failed') }; }
	$c->render(json => $res);
}

# POST /manager/reading/progress - save chapter/position, bookmarks and notes.
sub action_48004 {
	my $c = shift;
	my $args = _reading_json_args($c);
	my $res = eval { &subs::reading_progress_save($args) };
	if (!$res || $@) { $res = { ok => 0, error => ($@ || 'progress failed') }; }
	$c->render(json => $res);
}

# POST /manager/reading/close - stop the open Reading activity appointment.
sub action_48005 {
	my $c = shift;
	my $args = _reading_json_args($c);
	my $res = eval { &subs::reading_session_stop($args) };
	if (!$res || $@) { $res = { ok => 0, error => ($@ || 'close failed') }; }
	$c->render(json => $res);
}

1;
