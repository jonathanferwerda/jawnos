package subs;

# UiPackages: the Packages app's protocol screen.
#
# It reads the machine's package-manager status through subs::packages_status()
# (the detected manager, runtime or read-only note) and lists each manager with
# its version, re-reading on Refresh.  Loaded by UiProtocol.
use strict;
use warnings;
use utf8;

our %UI_PROTOCOL_PACKAGES_VIEW = ( scroll => 0, scroll_max => 0 );

sub _ui_protocol_packages_view {
	return \%UI_PROTOCOL_PACKAGES_VIEW;
}

sub _ui_protocol_packages_source {
	local $@;
	my $status = eval { &subs::packages_status() };
	$status = ref $status eq 'HASH' ? $status : {};
	my $backends = ref $status->{'backends'} eq 'ARRAY' ? $status->{'backends'} : [];
	my @managers;
	foreach my $backend (@{$backends}) {
		next unless ref $backend eq 'HASH';
		my $name = defined $backend->{'name'} && !ref $backend->{'name'} ? "$backend->{'name'}" : '';
		my $label = defined $backend->{'label'} && !ref $backend->{'label'} && length "$backend->{'label'}"
			? "$backend->{'label'}" : $name;
		next unless length $label;
		push @managers, {
			name => $name,
			label => $label,
			version => defined $backend->{'version'} && !ref $backend->{'version'} ? "$backend->{'version'}" : '',
			tool => defined $backend->{'tool'} && !ref $backend->{'tool'} ? "$backend->{'tool'}" : '',
		};
	}
	my $aur = '';
	if (defined $status->{'aur_helper'} && !ref $status->{'aur_helper'} && length "$status->{'aur_helper'}") {
		$aur = "$status->{'aur_helper'}";
	}
	elsif (defined $status->{'aur'} && !ref $status->{'aur'} && length "$status->{'aur'}") {
		$aur = "$status->{'aur'}";
	}
	return {
		ok => $status->{'ok'} ? 1 : 0,
		kind => defined $status->{'kind'} && !ref $status->{'kind'} ? "$status->{'kind'}" : 'none',
		runtime => defined $status->{'runtime'} && !ref $status->{'runtime'} ? "$status->{'runtime'}" : 'computer',
		manager => defined $status->{'manager'} && !ref $status->{'manager'} ? "$status->{'manager'}" : '',
		manager_version => defined $status->{'manager_version'} && !ref $status->{'manager_version'} ? "$status->{'manager_version'}" : '',
		aur => $aur,
		read_only => $status->{'read_only'} ? 1 : 0,
		runtime_note => defined $status->{'runtime_note'} && !ref $status->{'runtime_note'} ? "$status->{'runtime_note'}" : '',
		runtime_binaries => int($status->{'runtime_binaries'} || 0),
		restart_needed => $status->{'restart_needed'} ? 1 : 0,
		managers => \@managers,
		scroll => int($UI_PROTOCOL_PACKAGES_VIEW{'scroll'} || 0),
	};
}

sub _ui_protocol_packages_line {
	my ($manager) = @_;
	return '' unless ref $manager eq 'HASH';
	my $label = defined $manager->{'label'} && length "$manager->{'label'}"
		? "$manager->{'label'}" : (defined $manager->{'name'} ? "$manager->{'name'}" : '');
	my $version = defined $manager->{'version'} ? "$manager->{'version'}" : '';
	return length $version ? sprintf('%s - %s', $label, $version) : $label;
}

sub _ui_protocol_packages_screen {
	my ($raw, $width, $height) = @_;
	my $state = ref $raw eq 'HASH' ? $raw : {};
	my $w = int($width || 0) || 480;
	$w = 240 if $w < 240;
	my $h = int($height || 0) || 320;
	$h = 180 if $h < 180;
	my $pad = int($w / 24);
	$pad = 12 if $pad < 12;
	$pad = 24 if $pad > 24;
	my $text_w = $w - $pad * 2;

	my $managers = ref $state->{'managers'} eq 'ARRAY' ? $state->{'managers'} : [];
	my @rows = grep { ref $_ eq 'HASH' } @{$managers};
	my $count = scalar @rows;
	my $kind = defined $state->{'kind'} ? "$state->{'kind'}" : 'none';

	my $manager_text;
	if ($kind eq 'runtime') {
		$manager_text = _ui_protocol_ui('This runtime');
	}
	elsif (!$count) {
		$manager_text = _ui_protocol_ui('No package manager');
	}
	else {
		my $first = $rows[0];
		$manager_text = defined $first->{'label'} && length "$first->{'label'}"
			? "$first->{'label'}" : (defined $first->{'name'} ? "$first->{'name'}" : '');
		my $version = defined $first->{'version'} ? "$first->{'version'}" : '';
		if (!length $version && defined $state->{'manager_version'} && length "$state->{'manager_version'}") {
			$version = "$state->{'manager_version'}";
		}
		$manager_text = sprintf('%s %s', $manager_text, $version) if length $version;
	}

	my $count_text = !$count
		? ($kind eq 'runtime' ? _ui_protocol_ui('Prebuilt runtime') : _ui_protocol_ui('No package manager'))
		: $count == 1 ? _ui_protocol_ui('1 manager')
		: sprintf('%d %s', $count, _ui_protocol_ui('managers'));

	my @items = (
		ui_protocol_panel('bg', [ 0, 0, $w, $h ], '#0d1117'),
		ui_protocol_text('title', [ $pad, $pad, $text_w, 14 ],
			_ui_protocol_ui('Packages'), '#ffffff', 2),
	);
	my $y = $pad + 20;
	push @items, ui_protocol_text('manager', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($manager_text, $text_w, 1), '#ffffff', 1);
	$y += 10;
	push @items, ui_protocol_text('count', [ $pad, $y, $text_w, 7 ],
		ui_protocol_fit_text($count_text, $text_w, 1), '#a0afc3', 1);
	$y += 10;
	my $aur = defined $state->{'aur'} ? "$state->{'aur'}" : '';
	if (length $aur) {
		push @items, ui_protocol_text('aur', [ $pad, $y, $text_w, 7 ],
			ui_protocol_fit_text(sprintf('%s %s', _ui_protocol_ui('AUR through'), $aur), $text_w, 1),
			'#a0afc3', 1);
		$y += 10;
	}

	my $button_h = 28;
	my $button_y = $h - $pad - $button_h;
	my $list_y = $y + 2;
	my $list_h = $button_y - $pad - $list_y;
	$list_h = 40 if $list_h < 40;
	my $row_h = 24;
	my $viewport = $list_h - 8;
	$viewport = 1 if $viewport < 1;
	my $scroll_max = $count * $row_h - $viewport;
	$scroll_max = 0 if $scroll_max < 0;
	my $scroll = int($state->{'scroll'} || 0);
	$scroll = 0 if $scroll < 0;
	$scroll = $scroll_max if $scroll > $scroll_max;
	$UI_PROTOCOL_PACKAGES_VIEW{'scroll'} = $scroll;
	$UI_PROTOCOL_PACKAGES_VIEW{'scroll_max'} = $scroll_max;

	push @items, ui_protocol_list('managers', [ $pad, $list_y, $text_w, $list_h ],
		'#111927', $scroll, $scroll_max, text_color => '#ffffff', radius => 6);
	my $clip = [ $pad + 2, $list_y + 2, $text_w - 10, $list_h - 4 ];
	if (!$count) {
		my $placeholder = defined $state->{'runtime_note'} && length "$state->{'runtime_note'}"
			? "$state->{'runtime_note'}"
			: ($kind eq 'runtime' && int($state->{'runtime_binaries'} || 0) > 0
				? sprintf('%d %s', int($state->{'runtime_binaries'}), _ui_protocol_ui('binaries'))
				: _ui_protocol_ui('No package manager'));
		push @items, ui_protocol_text('empty',
			[ $pad + 8, $list_y + 10, $text_w - 16, 7 ],
			ui_protocol_fit_text($placeholder, $text_w - 16, 1), '#8c96a5', 1, clip => $clip);
	}
	else {
		for my $index (0 .. $#rows) {
			my $y_row = $list_y + 4 + $index * $row_h - $scroll;
			push @items, ui_protocol_text("manager_$index",
				[ $pad + 6, $y_row, $text_w - 20, $row_h - 4 ],
				ui_protocol_fit_text(_ui_protocol_packages_line($rows[$index]), $text_w - 20, 1),
				'#ffffff', 1, clip => $clip);
		}
	}

	push @items, ui_protocol_button('refresh', [ $pad, $button_y, 110, $button_h ],
		_ui_protocol_ui('Refresh'), '#233044', '#ffffff', 'packages.refresh', radius => 6);
	return \@items;
}

sub _ui_protocol_packages_scroll {
	my ($delta) = @_;
	my $max = int($UI_PROTOCOL_PACKAGES_VIEW{'scroll_max'} || 0);
	my $next = int($UI_PROTOCOL_PACKAGES_VIEW{'scroll'} || 0) + int($delta || 0);
	$next = 0 if $next < 0;
	$next = $max if $next > $max;
	$UI_PROTOCOL_PACKAGES_VIEW{'scroll'} = $next;
	return { handled => 1, changed => 1 };
}

sub _ui_protocol_packages_action {
	my ($message) = @_;
	return { handled => 0 } unless ref $message eq 'HASH';
	my $kind = defined $message->{'kind'} ? $message->{'kind'} : '';
	my $target = defined $message->{'target'} ? $message->{'target'} : '';
	my $value = defined $message->{'value'} ? $message->{'value'} : '';
	if (($kind eq 'press' || !length $kind)
		&& ($value eq 'packages.refresh' || $target eq 'refresh')) {
		return { handled => 1, force => 1 };
	}
	if ($kind eq 'scroll' && $target eq 'managers') {
		my $delta = int($value);
		my $notches = abs($delta) >= 120 ? int(abs($delta) / 120) : 1;
		$notches = 1 if $notches < 1;
		my $step = ($delta >= 0 ? 24 : -24) * $notches;
		return _ui_protocol_packages_scroll($step);
	}
	if ($kind eq 'key' && $target eq 'managers') {
		my %steps = (
			Down => 24, Up => -24, PageDown => 96, PageUp => -96,
			Home => -999999, End => 999999,
		);
		return _ui_protocol_packages_scroll($steps{$value}) if exists $steps{$value};
		return { handled => 1 };
	}
	return { handled => 0 };
}

ui_protocol_register(
	app => 'packages',
	title => 'Packages',
	source => sub { return _ui_protocol_packages_source(); },
	screen => sub {
		my ($state, $width, $height) = @_;
		return _ui_protocol_packages_screen($state, $width, $height);
	},
	action => sub {
		my ($message) = @_;
		return _ui_protocol_packages_action($message);
	},
);

1;
