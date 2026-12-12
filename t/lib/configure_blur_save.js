// Harness for the Configure blur save in public/js/manager/configure.js:
// the focusin snapshot, the focusout fallback and the in-flight marker.
// It lifts exactly that slice out of the file named on the command line and
// runs it against a fake jQuery, because the whole bundle needs a browser.

const fs = require('fs');
const path = process.argv[2];
if (!path) { console.log('not ok no configure.js path'); process.exit(1); }
const src = fs.readFileSync(path, 'utf8');

let failures = 0;
function ok(cond, name) {
	console.log((cond ? 'ok ' : 'not ok ') + name);
	if (!cond) { failures++; }
}

const start = src.indexOf('function jawnosConfigureSaveValue');
const focusout = src.indexOf("$(document).on('focusout', '.configure_input'");
const end = src.indexOf('});', focusout);
ok(start >= 0 && focusout > start && end > focusout, 'the save-value and blur handlers are present to lift');
if (start < 0 || focusout < 0 || end < 0) { process.exit(1); }

const handlers = {};
function wrap(el) {
	const w = {
		length: 1,
		__jawnWrap: true,
		attr(name) { return el.attrs[name]; },
		val(v) { if (arguments.length) { el.value = v; return w; } return el.value; },
		prop(name) { return name === 'checked' ? !!el.checked : el[name]; },
		data(k, v) {
			if (arguments.length > 1) { el.data[k] = v; return w; }
			return el.data[k];
		},
		removeData(k) { delete el.data[k]; return w; },
		trigger(ev) { el.triggers.push(ev); return w; },
	};
	return w;
}
function $(arg) {
	if (arg === document) {
		return { on(ev, sel, fn) { handlers[ev] = fn; } };
	}
	if (arg && arg.__jawnWrap) { return arg; }
	return wrap(arg);
}
const document = {};

eval(src.slice(start, end + 3));

ok(typeof handlers.focusin === 'function', 'a focusin handler watches configure inputs');
ok(typeof handlers.focusout === 'function', 'a focusout handler watches configure inputs');

function field(attrs, value, extra) {
	return Object.assign({ attrs: attrs || {}, value: value, checked: false, data: {}, triggers: [] }, extra || {});
}
function focus(el) { handlers.focusin.call(el); }
function blur(el) { handlers.focusout.call(el); }

// typed with script (the soft keys' setRangeText/value= path): no native
// change ever fires, so the focusout fallback must post it
const warranty = field({ setting: 'warranty', app: 'milk' }, '-10y');
focus(warranty);
warranty.value = '-5y';
blur(warranty);
ok(warranty.triggers.join(',') === 'change', 'a script-typed warranty posts on focusout');

// left untouched: nothing to save
const untouched = field({ setting: 'warranty', app: 'milk' }, '-10y');
focus(untouched);
blur(untouched);
ok(untouched.triggers.length === 0, 'leaving a field unedited posts nothing');

// edited back to the value it held at focus: nothing to save
const reverted = field({ setting: 'warranty', app: 'milk' }, '-10y');
focus(reverted);
reverted.value = '-5y';
reverted.value = '-10y';
blur(reverted);
ok(reverted.triggers.length === 0, 'a value edited back to its focus value posts nothing');

// a native change already in flight for this value: no second post
const raced = field({ setting: 'warranty', app: 'milk' }, '-10y');
focus(raced);
raced.value = '-5y';
raced.data.configure_inflight_value = '-5y';
blur(raced);
ok(raced.triggers.length === 0, 'a value already saved by its change event is not posted twice');

// a checkbox reads as on/off, the way the change handler posts it
const box = field({ setting: 'unique', app: 'milk', type: 'checkbox' }, 'checked', { checked: true });
focus(box);
box.checked = false;
blur(box);
ok(box.triggers.join(',') === 'change', 'a checkbox save value follows its checked state');

process.exit(failures ? 1 : 0);
