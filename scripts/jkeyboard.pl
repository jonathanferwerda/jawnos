#!/usr/bin/env perl
# jkeyboard.pl - drive the Pico 2 W USB keyboard/mouse through the house
# Embedded HID controls (/manager/embedded/hid), with JSON output for agents.
#
#   perl scripts/jkeyboard.pl boards
#   perl scripts/jkeyboard.pl --chip <chip_id|name> state
#   perl scripts/jkeyboard.pl --chip <chip> arm|off|release
#   perl scripts/jkeyboard.pl --chip <chip> type "make test"
#   perl scripts/jkeyboard.pl --chip <chip> key Enter [--mods ctrl,shift] [--down 1|0]
#   perl scripts/jkeyboard.pl --chip <chip> combo ctrl+c
#   perl scripts/jkeyboard.pl --chip <chip> move 30 0
#   perl scripts/jkeyboard.pl --chip <chip> click [left|right|middle]
#   perl scripts/jkeyboard.pl --chip <chip> wheel -3
#   perl scripts/jkeyboard.pl --chip <chip> report
#
# The house validates every action, sends HID only over the authenticated
# /device/ws socket and keeps the audit row; typed text is never stored by the
# house, only its length. The CLI logs in to this machine's own manager with a
# minted app ticket over loopback (the peer_pull.pl pattern), never a browser.
use strict;
use warnings;

use FindBin qw($RealBin);
use Getopt::Long qw(GetOptionsFromArray :config no_auto_abbrev no_ignore_case);
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

# t/2289: decoded text (a device name or report grep) printed to a pipe/terminal
# needs the UTF-8 output layer.
binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

chdir "$RealBin/.." or die "jkeyboard: cannot find the jawnos root\n";
require './perl/subroutines.pl';

my $JSON = JSON::PP->new->canonical;

sub usage {
	return <<'USAGE';
usage: perl scripts/jkeyboard.pl [--chip CHIP] [--edt microcontroller] <command> [args]

  boards                         list microcontroller boards known to this house
  state | report                 read the cached HID state and recent command log
  arm | off | disarm             arm or disarm the Pico HID keyboard/mouse
  release | release_all          release every held key and mouse button
  type <text>                    type text (96 characters max; text is not audited)
  key <name> [--mods a,b] [--down 1|0]
                                 press a key (Enter, Tab, Esc, Backspace, Up, ...)
  combo <mods+key>               press a combination, e.g. ctrl+shift+t
  move <dx> <dy>                 move the mouse (each -127..127)
  click [left|right|middle]      click a mouse button
  wheel <dy>                     scroll the vertical wheel (-127..127)
  --chip CHIP                    chip id or a device name known to the house
  --edt TYPE                     device type (default microcontroller)
USAGE
}

sub boards_rows {
	my @out;
	my %seen;
	my $rows = eval { &subs::db_select('devices')->hashes } || [];
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		my $ids = eval { decode_json($r->{'chip_ids'} || '[]') } || [];
		foreach my $c ( @{$ids} ) {
			next unless ref $c eq 'HASH' && ($c->{'id'} // '') ne '';
			next if ($c->{'purpose'} // '') ne 'microcontroller';
			next if $seen{ $c->{'id'} }++;
			push @out, {
				chip_id => $c->{'id'},
				name => ($c->{'name'} // $r->{'name'} // ''),
				online => ($c->{'online'} ? 1 : 0),
			};
		}
	}
	return [ sort { ($a->{'name'} // '') cmp ($b->{'name'} // '') || $a->{'chip_id'} cmp $b->{'chip_id'} } @out ];
}

sub resolve_chip {
	my ($want) = @_;
	$want = '' unless defined $want;
	$want =~ s/^\s+|\s+$//g;
	return '' unless length $want;
	my $rows = boards_rows();
	foreach my $b ( @{$rows} ) {
		return $b->{'chip_id'} if lc($b->{'chip_id'}) eq lc($want);
	}
	my @match = grep {
		my $n = $_->{'name'} // '';
		$n ne '' && lc($n) eq lc($want)
	} @{$rows};
	return $match[0]->{'chip_id'} if @match == 1;
	if (@match > 1) {
		die "jkeyboard: more than one board is named '$want'; pass --chip <chip_id> (see boards)\n";
	}
	return $want if $want =~ /\A[A-Za-z0-9_-]{4,64}\z/;
	die "jkeyboard: no microcontroller board matches '$want' (see perl scripts/jkeyboard.pl boards)\n";
}

sub local_session {
	require Mojo::UserAgent;
	my $url = `perl scripts/app_ticket.pl jkeyboard 2>/dev/null`;
	chomp $url;
	die "jkeyboard: could not mint an app ticket\n" unless $url =~ m{^https?://\S+/box_office/};
	my $config = eval { &subs::config_reader() } || {};
	my $dock = $ENV{'PORT_DOCK'} || $config->{'port'} || 3000;
	(my $local = $url) =~ s{^https?://[^/]+}{https://127.0.0.1:$dock};
	my $ua = Mojo::UserAgent->new->insecure(1)->connect_timeout(10);
	$ua = $ua->max_response_size(0);
	my $res = eval { $ua->inactivity_timeout(20)->request_timeout(30)->get($local)->result };
	die "jkeyboard: the app ticket was refused\n" unless $res && $res->is_success;
	my $working = $config->{'working_port'} || 45545;
	return ($ua, "https://127.0.0.1:$working/manager");
}

sub hid_request {
	my ($method, $params) = @_;
	my ($ua, $base) = local_session();
	my $url = $base . '/embedded/hid';
	my $res = eval {
		if (lc($method) eq 'get') {
			$ua->inactivity_timeout(20)->request_timeout(30)->get($url => form => $params)->result;
		}
		else {
			$ua->inactivity_timeout(20)->request_timeout(30)->post($url => form => $params)->result;
		}
	};
	unless ($res && $res->is_success) {
		my $why = $res ? ('HTTP ' . $res->code) : ($@ || 'no answer');
		die "jkeyboard: the house did not answer ($why)\n";
	}
	my $data = eval { decode_json($res->body) };
	die "jkeyboard: the house returned no JSON\n" unless ref $data eq 'HASH';
	return $data;
}

sub main {
	my @args = @_;
	my ($chip, $edt, $mods, $down, $help) = ('', 'microcontroller', '', '', 0);
	my ($ok) = GetOptionsFromArray(\@args,
		'chip=s' => \$chip,
		'edt=s' => \$edt,
		'mods=s' => \$mods,
		'down=s' => \$down,
		'help|h' => \$help,
	);
	if (!$ok || $help) { print usage(); return $ok ? 0 : 2; }
	my $cmd = lc(shift(@args) // '');
	if ($cmd eq '') { print usage(); return 2; }
	if ($cmd eq 'boards') {
		print $JSON->encode({ ok => 1, boards => boards_rows() }), "\n";
		return 0;
	}
	$chip = resolve_chip($chip);
	die "jkeyboard: choose a board with --chip <chip_id|name> (see boards)\n" unless length $chip;
	my %form = (chip_id => $chip, edt => $edt);
	my %extra;
	if ($cmd eq 'state' || $cmd eq 'report') {
		my $data = hid_request('get', { chip_id => $chip, edt => $edt });
		print $JSON->encode($data), "\n";
		return $data->{'ok'} ? 0 : 1;
	}
	elsif ($cmd eq 'arm') { $form{'op'} = 'arm'; }
	elsif ($cmd eq 'off' || $cmd eq 'disarm') { $form{'op'} = 'disarm'; }
	elsif ($cmd eq 'release' || $cmd eq 'release_all') { $form{'op'} = 'release_all'; }
	elsif ($cmd eq 'type') {
		my $text = join(' ', @args);
		$text =~ s/^\s+|\s+$//g;
		die "jkeyboard: type needs text (96 characters max)\n" unless length $text;
		die "jkeyboard: text is longer than 96 characters\n" if length($text) > 96;
		die "jkeyboard: text cannot contain a NUL byte\n" if $text =~ /\x00/;
		$form{'op'} = 'type';
		$form{'text'} = $text;
	}
	elsif ($cmd eq 'key' || $cmd eq 'combo') {
		my $key = shift(@args) // '';
		my @parts;
		if ($cmd eq 'combo') {
			@parts = split /\+/, $key;
			$key = pop @parts if @parts;
			$mods = join(',', @parts) if @parts && !length $mods;
		}
		die "jkeyboard: $cmd needs a key\n" unless length $key;
		die "jkeyboard: bad key name\n" unless $key =~ /\A[A-Za-z0-9_\-+ ]{1,32}\z/;
		$form{'op'} = $cmd;
		$form{'key'} = $key;
		$form{'mods'} = $mods if length $mods;
		$form{'down'} = $down if defined $down && length $down;
	}
	elsif ($cmd eq 'move') {
		my $dx = shift(@args); my $dy = shift(@args);
		die "jkeyboard: move needs dx dy\n" unless defined $dx && defined $dy;
		die "jkeyboard: move wants whole numbers -127..127\n"
			unless $dx =~ /\A-?\d{1,3}\z/ && $dy =~ /\A-?\d{1,3}\z/;
		$form{'op'} = 'move';
		$form{'dx'} = $dx;
		$form{'dy'} = $dy;
	}
	elsif ($cmd eq 'click') {
		my $button = lc(shift(@args) // 'left');
		die "jkeyboard: click button is left, right or middle\n"
			unless $button =~ /\A(?:left|right|middle)\z/;
		$form{'op'} = 'click';
		$form{'button'} = $button;
	}
	elsif ($cmd eq 'wheel') {
		my $dy = shift(@args);
		die "jkeyboard: wheel needs dy (-127..127)\n"
			unless defined $dy && $dy =~ /\A-?\d{1,3}\z/;
		$form{'op'} = 'wheel';
		$form{'dy'} = $dy;
	}
	else {
		print usage();
		return 2;
	}
	my $data = hid_request('post', \%form);
	print $JSON->encode($data), "\n";
	return $data->{'ok'} ? 0 : 1;
}

exit main(@ARGV);
