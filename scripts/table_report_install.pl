#!/usr/bin/env perl
# table_report_install.pl - install, start, inspect or remove the table
# condition reporter (scripts/table_report.pl) on a house machine over ssh.
#
#   perl scripts/table_report_install.pl                 # install/start on table
#   perl scripts/table_report_install.pl --machine table
#   perl scripts/table_report_install.pl --status
#   perl scripts/table_report_install.pl --uninstall
#
# It copies the reporter to ~/.local/bin/jawnos-table-report.pl and installs a
# systemd user unit jawnos-table-report.service (enabling linger so it starts at
# boot). It never touches the Pico itself and sends no secrets.
use strict;
use warnings;
use FindBin qw($RealBin);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

my $JSON = JSON::PP->new->canonical;

chdir "$RealBin/.." or die "table_report_install: cannot find the jawnos root\n";

my %opt = (machine => 'table', status => 0, uninstall => 0, help => 0);
GetOptions(
	'machine=s' => \$opt{'machine'},
	'status' => \$opt{'status'},
	'uninstall' => \$opt{'uninstall'},
	'help|h' => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

sub usage {
	my ($code) = @_;
	print <<'USAGE';
usage: perl scripts/table_report_install.pl [--machine NAME]
                                            [--status|--uninstall]

  --machine NAME  house machine to install on (default: table)
  --status        ask systemd whether the reporter is running
  --uninstall     stop, disable and remove the reporter and its unit
USAGE
	exit $code;
}

my $machine = $opt{'machine'} // 'table';
die "table_report_install: machine name must be a plain house name\n"
	unless $machine =~ /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/;

my $reporter = "$RealBin/table_report.pl";
die "table_report_install: missing $reporter\n" unless -f $reporter;

sub ssh_run {
	my ($remote, $stdin_data) = @_;
	my @cmd = ('perl', "$RealBin/remote_machine.pl", 'ssh', $machine, '--', $remote);
	my $pid = open(my $fh, '|-');
	die "table_report_install: cannot fork ssh: $!\n" unless defined $pid;
	if ($pid == 0) {
		exec(@cmd) or exit 127;
	}
	print $fh $stdin_data if defined $stdin_data;
	close $fh;
	return $? >> 8;
}

if ($opt{'status'}) {
	my $rc = ssh_run('XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user is-active jawnos-table-report.service 2>&1; XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user status --no-pager jawnos-table-report.service 2>&1 | head -8');
	print $JSON->encode({ ok => ($rc == 0 ? 1 : 0), machine => $machine, rc => $rc }), "\n";
	exit($rc == 0 ? 0 : 1);
}

if ($opt{'uninstall'}) {
	my $rc = ssh_run('XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user disable --now jawnos-table-report.service 2>/dev/null; rm -f "$HOME/.config/systemd/user/jawnos-table-report.service" "$HOME/.local/bin/jawnos-table-report.pl"; XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user daemon-reload 2>/dev/null; echo removed');
	print $JSON->encode({ ok => ($rc == 0 ? 1 : 0), machine => $machine, removed => ($rc == 0 ? 1 : 0) }), "\n";
	exit($rc == 0 ? 0 : 1);
}

open(my $in, '<:raw', $reporter) or die "table_report_install: cannot read reporter: $!\n";
local $/;
my $script = <$in>;
close $in;

my $install_rc = ssh_run(
	'mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user" && cat > "$HOME/.local/bin/jawnos-table-report.pl" && chmod +x "$HOME/.local/bin/jawnos-table-report.pl"',
	$script
);
if ($install_rc != 0) {
	print $JSON->encode({ ok => 0, error => 'copy_failed', machine => $machine }), "\n";
	exit 1;
}

my $unit = <<'UNIT';
[Unit]
Description=JawnOS table condition reporter (jkeyboard)
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/perl %h/.local/bin/jawnos-table-report.pl
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
UNIT
my $unit_rc = ssh_run(
	'cat > "$HOME/.config/systemd/user/jawnos-table-report.service"',
	$unit
);
if ($unit_rc != 0) {
	print $JSON->encode({ ok => 0, error => 'unit_write_failed', machine => $machine }), "\n";
	exit 1;
}

my $start_rc = ssh_run(
	'XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user daemon-reload && XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user enable --now jawnos-table-report.service && (sudo -n loginctl enable-linger "$(id -u)" >/dev/null 2>&1 || true) && echo started'
);
print $JSON->encode({
	ok => ($start_rc == 0 ? 1 : 0),
	machine => $machine,
	installed => 1,
	started => ($start_rc == 0 ? 1 : 0),
	service => 'jawnos-table-report.service',
}), "\n";
exit($start_rc == 0 ? 0 : 1);
