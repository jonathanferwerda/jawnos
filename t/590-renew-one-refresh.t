# tests-for: lib/JawnOS/Manager/Part14.pm public/js/manager/manager/10_appointment_edit.js
# covers:    a renewal asks "is a page showing this app open?" once, before its per-row writes, not once per appointment; it sends one refresh for the app with no uuid; the page redraws only a detail it is actually showing and posts nothing for an unknown uuid

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource;

my $root   = repo_root();
my $part14 = read_file("$root/lib/JawnOS/Manager/Part14.pm");
my $js     = read_file("$root/public/js/manager/manager/10_appointment_edit.js");

# --- the server asks once, before it walks the appointments ----------------

my $renew_at = index($part14, "elsif (\$type eq 'renew') {");
my $delay_at = index($part14, "elsif (\$type eq 'delay') {", $renew_at);
ok($renew_at >= 0 && $delay_at > $renew_at, 'the renew branch is one contiguous block');
my $renew = substr($part14, $renew_at, $delay_at - $renew_at);

my $query_at = index($renew, 'select * from websockets where windows like ?');
my $loop_at  = index($renew, 'foreach my $same (@{$sames}) {');
ok($query_at >= 0, 'a renewal still asks whether a page has the app open');
ok($loop_at >= 0, 'and still walks every appointment to re-anchor its warranty');
ok($query_at >= 0 && $loop_at >= 0 && $query_at < $loop_at,
	'the websocket question is asked once, before the per-row loop');

like($renew, qr/my \$open_windows = &subs::db_query\('select \* from websockets/,
	'the open-window answer has a name of its own');
my $sends = () = $renew =~ /appointmentDetailGrabber/g;
is($sends, 1, 'one refresh is sent for the whole renewal');
like($renew, qr/console_command\('appointmentDetailGrabber', \$app, ''\)/,
	'and it names the app with no uuid, so the page chooses the open detail');
unlike($renew, qr/console_command\('appointmentDetailGrabber', \$app, \$same->\{'uuid'\}\)/,
	'one historic appointment cannot make every page post a detail request');

# --- the page expands an empty uuid and ignores one it is not showing ------

like($js, qr/appointment_detail\[app="' \+ app \+ '"\]/,
	'an empty uuid selects the app\'s detail element(s)');
my $unknown = q{if ($('.appointment_detail[uuid="' + uuid + '"]').length === 0) { return; }};
ok(index($js, $unknown) >= 0, 'a uuid the page is not showing returns without a request');

# --- behaviour under node ---------------------------------------------------
#
# The function is a browser script, so it is lifted out and run in a sandbox
# with a stand-in DOM and a recording $.ajax. A renewal used to send one
# message per historic appointment; each of those made every open page post a
# detail request for a row it was not showing. The cases below pin the page's
# half of that contract.

my $probe_js = <<'PROBE';
'use strict';
const fs = require('fs');
const vm = require('vm');

const source = fs.readFileSync(process.argv[2], 'utf8');

function extract(name, src) {
	const start = src.indexOf('function ' + name + '(');
	if (start < 0) { throw new Error('no ' + name); }
	let depth = 0;
	for (let i = src.indexOf('{', start); i < src.length; i++) {
		if (src[i] === '{') { depth++; }
		else if (src[i] === '}') {
			depth--;
			if (depth === 0) { return src.slice(start, i + 1); }
		}
	}
	throw new Error('unbalanced ' + name);
}

function El(classes, attrs) {
	this.classes = classes || [];
	this.attrs = attrs || {};
	this.children = [];
	this.visible = true;
}
function allDesc(el) {
	let out = [];
	el.children.forEach(function (child) {
		out.push(child);
		out = out.concat(allDesc(child));
	});
	return out;
}
function matchOne(el, part) {
	let ok = true;
	part.replace(/\.([A-Za-z0-9_-]+)/g, function (_all, name) {
		if (el.classes.indexOf(name) < 0) { ok = false; }
		return '';
	});
	part.replace(/\[([A-Za-z0-9_-]+)="([^"]*)"\]/g, function (_all, key, value) {
		if (el.attrs[key] !== value) { ok = false; }
		return '';
	});
	return ok;
}

let roots = [];
function matchAll(sel) {
	if (sel.indexOf(' ') >= 0) { return []; } // only the pre-ajax selectors run
	return roots.filter(function (el) { return matchOne(el, sel); });
}

function J(els) {
	this.els = els || [];
	this.length = this.els.length;
	this.jquery = 'test';
}
J.prototype.each = function (fn) {
	this.els.forEach(function (el, i) { fn.call(el, i, el); });
	return this;
};
J.prototype.attr = function (key) {
	return this.els[0] ? this.els[0].attrs[key] : undefined;
};
J.prototype.closest = function (sel) {
	let out = [];
	this.els.forEach(function (el) {
		for (let cur = el.parent; cur; cur = cur.parent) {
			if (matchOne(cur, sel)) { out.push(cur); break; }
		}
	});
	return new J(out);
};
J.prototype.find = function (sel) {
	let out = [];
	this.els.forEach(function (el) {
		out = out.concat(allDesc(el).filter(function (child) { return matchOne(child, sel); }));
	});
	return new J(out);
};
J.prototype.first = function () { return new J(this.els.slice(0, 1)); };
J.prototype.is = function () { return this.els[0] ? this.els[0].visible : false; };

const requests = [];
function $(sel) {
	if (sel instanceof J) { return sel; }
	if (sel instanceof El) { return new J([sel]); }
	return new J(matchAll(String(sel)));
}
$.ajax = function (opts) { requests.push(opts); };

const wind = new El(['wind'], { app: 'vape' });
const detail = new El(['appointment_detail'], { app: 'vape', uuid: 'u1' });
const appointment = new El(['appointment'], {});
appointment.children.push(detail);
detail.parent = appointment;
const hidden = new El(['appointment_list'], { list: 'distance' });
const alsoHidden = new El(['appointment_list'], { list: 'measures' });
const shown = new El(['appointment_list'], { list: 'notes' });
hidden.visible = false;
alsoHidden.visible = false;
detail.children.push(hidden, alsoHidden, shown);
roots = [wind, detail, appointment];

const sandbox = {
	$: $,
	localStorage: { getItem: function (key) { return key === 'time_machine' ? 'global-machine' : ''; } },
	Date: Date,
	timestamp: 1700000000000,
};
const clockHelpers = ['jawnosApptWindowTimestamp', 'jawnosApptPanelTimestamp', 'jawnosApptPanelTimeMachine']
	.map(function (name) { return extract(name, source); }).join('\n');
const grab = vm.runInNewContext(clockHelpers + '\n' + extract('appointmentDetailGrabber', source) + '\nappointmentDetailGrabber;', sandbox);

let failures = 0;
function ok(condition, name) {
	console.log((condition ? 'ok ' : 'not ok ') + name);
	if (!condition) { failures++; }
}

const start = requests.length;
grab('vape', 'u1');
ok(requests.length === start + 1, 'an open detail is redrawn');
ok(requests[start] && requests[start].data.uuid === 'u1', 'and the request names that detail');
ok(requests[start] && requests[start].data.app === 'vape', 'for the renewed app');

ok(requests[start] && requests[start].data.timestamp === 1700000000000, 'a detail with no window timestamp uses the global clock');
ok(requests[start] && requests[start].data.time_machine === 'global-machine', 'and the global time machine');

const afterOpen = requests.length;
grab('vape', 'gone');
ok(requests.length === afterOpen, 'a uuid this page is not showing posts nothing');

grab('vape', '');
ok(requests.length === afterOpen + 1, 'an empty uuid redraws the detail the page is showing');
ok(requests[afterOpen] && requests[afterOpen].data.uuid === 'u1', 'it expands to that detail\'s uuid');

const afterEmpty = requests.length;
grab('other', '');
ok(requests.length === afterEmpty, 'another app with no detail open posts nothing');

appointment.attrs.timestamp = '1600000000000';
grab(detail.attrs.app, 'u1');
ok(requests[requests.length - 1].data.timestamp === 1600000000000, 'a window timestamp wins when one is present');
ok(requests[requests.length - 1].data.time_machine === '', 'and the window timestamp scopes out the global time machine');
delete appointment.attrs.timestamp;
const afterWindow = requests.length;

roots = [wind];
grab('vape', '');
ok(requests.length === afterWindow, 'an app with no open detail posts nothing');

process.exit(failures);
PROBE

{
	my $node = $ENV{'JAWNOS_NODE'} || '';
	if (!$node) {
		for my $c ('/home/jawn/.local/opt/node/bin/node', '/usr/bin/node', '/usr/local/bin/node') {
			if (-x $c) { $node = $c; last; }
		}
	}
	SKIP: {
		skip 'node is not installed', 2 unless $node;
		my ($fh, $probe) = tempfile(SUFFIX => '.js');
		print $fh $probe_js;
		close $fh;
		my $out = `$node $probe $root/public/js/manager/manager/10_appointment_edit.js 2>&1`;
		is($? >> 8, 0, 'the page redraws the open detail and posts nothing for an unknown one')
			or diag($out);
		unlike($out, qr/^not ok /m, 'and no grabber case failed');
		unlink $probe;
	}
}

done_testing();
