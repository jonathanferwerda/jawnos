use strict;
use warnings;

sub patch {
	my ($path, $from, $to) = @_;
	open my $in, '<:raw', $path or die "open $path: $!";
	local $/;
	my $text = <$in>;
	close $in;
	my $count = ($text =~ s/\Q$from\E/$to/);
	die "anchor not found ($count) in $path\n---\n$from\n---\n" unless $count == 1;
	open my $out, '>:raw', $path or die "write $path: $!";
	print {$out} $text;
	close $out;
	print "patched $path\n";
}

my $part = 'lib/JawnOS/Manager/Part28.pm';

patch($part,
"\t\tmy \$ua = Mojo::UserAgent->new;\n\t\t\$ua->insecure(1);\n\t\tmy \$url = Mojo::URL->new('wss://' . \$host . ':' . \$peer_port . '/manager/remote_input/ws');\n",
"\t\tmy \$ua = Mojo::UserAgent->new;\n\t\t\$ua->insecure(1);\n\t\t# Mojo holds the connection's user agent weakly, so an agent that only\n\t\t# lives in this closure is collected the moment \$start returns: the\n\t\t# connection closes before the handshake can answer (\"Premature\n\t\t# connection close\"). The entry keeps every dialling agent alive until\n\t\t# one answer settles the dial.\n\t\t\$entry->{'dial_uas'}->{\$host} = \$ua;\n\t\tmy \$url = Mojo::URL->new('wss://' . \$host . ':' . \$peer_port . '/manager/remote_input/ws');\n");

patch($part,
"\t\t\$ua->on(start => sub { my (\$ua, \$tx) = @_; eval { &subs::peer_sign_request(\$tx->req); 1 } });\n",
"\t\t\$ua->on(start => sub {\n\t\t\tmy (\$ua, \$tx) = @_;\n\t\t\tmy \$ok = eval { &subs::peer_sign_request(\$tx->req); 1 };\n\t\t\t\$log->info('remote input socket sign failed for ' . (\$entry->{'uuid'} || '?') . ': ' . (\$@ || 'no key')) if !\$ok && \$log;\n\t\t});\n");

patch($part,
"\t\t\tunless (\$socket) {\n\t\t\t\t\$answered++;\n\t\t\t\t\$log->info('remote input socket declined for ' . (\$entry->{'uuid'} || '?') . ' at ' . \$host . ' code=' . (\$tx && \$tx->res ? (\$tx->res->code // 'none') : 'none') . (\$tx && \$tx->error ? ' (' . (\$tx->error->{'message'} // '') . ')' : '')) if \$log;\n",
"\t\t\tunless (\$socket) {\n\t\t\t\t\$answered++;\n\t\t\t\tmy \$snippet = (\$tx && \$tx->res) ? substr((\$tx->res->body // ''), 0, 80) : '';\n\t\t\t\t\$log->info('remote input socket declined for ' . (\$entry->{'uuid'} || '?') . ' at ' . \$host . ' code=' . (\$tx && \$tx->res ? (\$tx->res->code // 'none') : 'none') . (\$tx && \$tx->error ? ' (' . (\$tx->error->{'message'} // '') . ')' : '') . (\$snippet ne '' ? ' body=' . \$snippet : '')) if \$log;\n");

patch($part,
"\t\t\t\t\$won = 1;\n\t\t\t\t\$entry->{'dial_host'} = \$host;\n\t\t\t\t\$log->info('remote input socket answered for ' . (\$entry->{'uuid'} || '?') . ' at ' . \$host) if \$log;\n\t\t\t\t&\$clear_next();\n\t\t\t\tMojo::IOLoop->remove(delete \$entry->{'dial_timer'}) if \$entry->{'dial_timer'};\n\t\t\t\t&remote_input_socket_adopt(\$entry, \$socket, \$ua, \$key, \$rm, \$generation);\n\t\t\t\treturn;\n",
"\t\t\t\t\$won = 1;\n\t\t\t\t\$entry->{'dial_host'} = \$host;\n\t\t\t\t\$log->info('remote input socket answered for ' . (\$entry->{'uuid'} || '?') . ' at ' . \$host) if \$log;\n\t\t\t\t&\$clear_next();\n\t\t\t\tMojo::IOLoop->remove(delete \$entry->{'dial_timer'}) if \$entry->{'dial_timer'};\n\t\t\t\t&remote_input_socket_adopt(\$entry, \$socket, \$ua, \$key, \$rm, \$generation);\n\t\t\t\tdelete \$entry->{'dial_uas'};\n\t\t\t\treturn;\n");

patch($part,
"\t\t\t# The other address answered after this one: let this socket go.\n\t\t\teval { \$socket->finish };\n",
"\t\t\t# The other address answered after this one: let this socket go.\n\t\t\tdelete \$entry->{'dial_uas'}->{\$host};\n\t\t\teval { \$socket->finish };\n");

patch($part,
"\t\t\$entry->{'dialing_at'} = 0;\n\t\t\$entry->{'failed_until'} = time + 5;\n\t\t\$remote_input_ws_failed{\$key} = time + 5;\n\t\t\$log->info('remote input socket declined for ' . (\$entry->{'uuid'} || '?') . ' (every address)') if \$log;\n\t\t&remote_input_http_flush(\$entry, \$rm);\n",
"\t\t\$entry->{'dialing_at'} = 0;\n\t\t\$entry->{'failed_until'} = time + 5;\n\t\t\$remote_input_ws_failed{\$key} = time + 5;\n\t\tdelete \$entry->{'dial_uas'};\n\t\t\$log->info('remote input socket declined for ' . (\$entry->{'uuid'} || '?') . ' (every address)') if \$log;\n\t\t&remote_input_http_flush(\$entry, \$rm);\n");

patch($part,
"\t\t\$entry->{'dialing_at'} = 0;\n\t\t\$entry->{'failed_until'} = time + 5;\n\t\t\$remote_input_ws_failed{\$key} = time + 5;\n\t\t\$log->info('remote input socket dial gave up for ' . (\$entry->{'uuid'} || '?') . ' (no answer)') if \$log;\n",
"\t\t\$entry->{'dialing_at'} = 0;\n\t\t\$entry->{'failed_until'} = time + 5;\n\t\t\$remote_input_ws_failed{\$key} = time + 5;\n\t\tdelete \$entry->{'dial_uas'};\n\t\t\$log->info('remote input socket dial gave up for ' . (\$entry->{'uuid'} || '?') . ' (no answer)') if \$log;\n");

patch($part,
"\t\tdelete \$entry->{'awaiting_ack'};\n\t\tdelete \$entry->{'awaiting_since'};\n\t\tdelete \$entry->{'probe_sent'};\n\t\t# A clean finish is the peer's release: the next batch may dial at\n",
"\t\tdelete \$entry->{'awaiting_ack'};\n\t\tdelete \$entry->{'awaiting_since'};\n\t\tdelete \$entry->{'probe_sent'};\n\t\tdelete \$entry->{'dial_uas'};\n\t\t# A clean finish is the peer's release: the next batch may dial at\n");
