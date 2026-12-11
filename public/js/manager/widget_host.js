// The widget host: the contract a swappable chunk mounts through.
//
// JavaScript that has executed cannot be unloaded from a page, so an edit to an
// app chunk used to force a reload. A widget instead registers as a factory -
// mount(root, ctx, props, state) returning an instance with optional
// destroy()/getState() - and this host owns its lifetime. A swap imports the
// new module BEFORE tearing the old one down, so a failed fetch (a worker
// restarting, a dropped connection) leaves the running widget exactly as it was.
//
// Everything a widget binds goes through ctx, never straight to window. A
// listener or timer that outlives its root keeps firing after the root is gone,
// and on a swap the two copies would double every handler they bound. The host
// keeps no DOM and no demo widget: the caller names a root and a URL.

// One entry per mounted (name, root) pair; the same name may mount on several
// roots (the same clock in a window and on the desk).
var jawnos_widget_registry = [];

// A tracked context. dispose() runs every cleanup once, swallows one cleanup's
// error so the rest still run, and is safe to call again (a destroy path and a
// refresh can both reach it).
function jawnosWidgetCtx(root) {
	var cleanups = [];
	var disposed = false;
	var controller = (typeof AbortController !== 'undefined') ? new AbortController() : null;
	var signal = controller ? controller.signal : undefined;

	function track(fn) {
		cleanups.push(fn);
	}

	// jQuery delegated binding: the widget owns the handler only through ctx.
	function on(target, type, selector, fn) {
		if (disposed || !target || !window.jQuery) { return; }
		window.jQuery(target).on(type, selector, fn);
		track(function () { window.jQuery(target).off(type, selector, fn); });
	}

	// A native listener, removed explicitly (and, when available, tied to the
	// abort signal so code that passed it to addEventListener is covered too).
	function listen(target, type, fn) {
		if (disposed || !target || !target.addEventListener) { return; }
		if (signal) { target.addEventListener(type, fn, { signal: signal }); }
		else { target.addEventListener(type, fn); }
		track(function () { target.removeEventListener(type, fn); });
	}

	function interval(fn, ms) {
		if (disposed) { return 0; }
		var id = setInterval(fn, ms);
		track(function () { clearInterval(id); });
		return id;
	}

	function timeout(fn, ms) {
		if (disposed) { return 0; }
		var id = setTimeout(fn, ms);
		track(function () { clearTimeout(id); });
		return id;
	}

	function raf(fn) {
		if (disposed) { return 0; }
		var id;
		if (typeof requestAnimationFrame === 'function') {
			id = requestAnimationFrame(fn);
			track(function () { cancelAnimationFrame(id); });
		}
		else {
			id = setTimeout(fn, 16);
			track(function () { clearTimeout(id); });
		}
		return id;
	}

	// A MutationObserver, ResizeObserver or IntersectionObserver; disconnect is
	// the only cleanup that exists for all three.
	function observe(observer) {
		if (!disposed && observer && typeof observer.disconnect === 'function') {
			track(function () { observer.disconnect(); });
		}
		return observer;
	}

	// The signal for code that passes { signal } to addeventListener itself.
	// dispose() aborts it, so such a listener goes with the widget.
	function abort() {
		return signal;
	}

	function dispose() {
		if (disposed) { return; }
		// Set first: a cleanup that re-enters dispose must not run the list twice.
		disposed = true;
		var list = cleanups;
		cleanups = [];
		for (var i = 0; i < list.length; i++) {
			try { list[i](); }
			catch (e) {
				try { if (typeof console !== 'undefined' && console.warn) { console.warn('widget cleanup failed', e); } } catch (ignore) {}
			}
		}
		if (controller) { try { controller.abort(); } catch (e) {} }
	}

	return {
		root: root,
		$: window.jQuery,
		on: on,
		listen: listen,
		interval: interval,
		timeout: timeout,
		raf: raf,
		observe: observe,
		abort: abort,
		dispose: dispose
	};
}

function jawnosWidgetEntries(which) {
	if (which && typeof which === 'object') {
		return jawnos_widget_registry.indexOf(which) >= 0 ? [which] : [];
	}
	var out = [];
	for (var i = 0; i < jawnos_widget_registry.length; i++) {
		if (jawnos_widget_registry[i].name === which) { out.push(jawnos_widget_registry[i]); }
	}
	return out;
}

// Import first, mount second. The import is the only step that can fail for a
// reason the page does not control, and doing it before any teardown means a
// failed fetch costs nothing.
async function jawnosWidgetMount(name, root, opts) {
	opts = opts || {};
	var url = opts.url;
	var version = (opts.version === undefined || opts.version === null) ? '' : String(opts.version);
	var mod = await import(url + '?v=' + encodeURIComponent(version));
	if (!mod || typeof mod.mount !== 'function') {
		throw new Error('widget ' + name + ' has no mount()');
	}
	var ctx = jawnosWidgetCtx(root);
	var instance;
	try {
		instance = mod.mount(root, ctx, opts.props, opts.state);
	}
	catch (e) {
		ctx.dispose();
		throw e;
	}
	var entry = {
		name: name,
		root: root,
		url: url,
		version: version,
		props: opts.props,
		module: mod,
		instance: instance,
		ctx: ctx
	};
	jawnos_widget_registry.push(entry);
	return instance;
}

// Swap one entry. Importing the new build comes first (a failure keeps the
// old instance and rethrows); only then does the old instance hand over its
// state and go. `version` is the URL's cache buster, not necessarily a new
// URL: a widget keeps its path and moves to the new build's hash.
async function jawnosWidgetSwapEntry(old, version) {
	var mod = await import(old.url + '?v=' + encodeURIComponent(version));
	var state;
	try {
		state = (old.instance && typeof old.instance.getState === 'function') ? old.instance.getState() : undefined;
	}
	catch (e) {
		state = undefined;
	}
	try {
		if (old.instance && typeof old.instance.destroy === 'function') { old.instance.destroy(); }
	}
	catch (e) {
		// A destroy that throws must not wedge the swap; ctx.dispose still runs.
	}
	old.ctx.dispose();
	var ctx = jawnosWidgetCtx(old.root);
	var instance;
	try {
		if (!mod || typeof mod.mount !== 'function') { throw new Error('widget ' + old.name + ' has no mount()'); }
		instance = mod.mount(old.root, ctx, old.props, state);
	}
	catch (e) {
		ctx.dispose();
		throw e;
	}
	old.module = mod;
	old.instance = instance;
	old.version = version;
	old.ctx = ctx;
	return instance;
}

// A name swaps every root it is mounted on; an entry swaps just that one.
async function jawnosWidgetSwap(nameOrEntry, version) {
	var entries = jawnosWidgetEntries(nameOrEntry);
	var latest = null;
	for (var i = 0; i < entries.length; i++) {
		latest = await jawnosWidgetSwapEntry(entries[i], version);
	}
	return latest;
}

function jawnosWidgetUnmount(nameOrEntry) {
	var entries = jawnosWidgetEntries(nameOrEntry);
	for (var i = 0; i < entries.length; i++) {
		var old = entries[i];
		try {
			if (old.instance && typeof old.instance.destroy === 'function') { old.instance.destroy(); }
		}
		catch (e) {
			// Dispose anyway: a leaking listener is worse than a noisy destroy.
		}
		old.ctx.dispose();
		var at = jawnos_widget_registry.indexOf(old);
		if (at >= 0) { jawnos_widget_registry.splice(at, 1); }
	}
	return entries.length;
}

// An asset-only landing moves the aggregate `widgets` part; every mounted
// widget swaps to that one hash (a per-widget hash is a later optimisation).
// One widget's failed import logs and is left alone; the rest still swap.
async function jawnosWidgetsRefresh(version) {
	var entries = jawnos_widget_registry.slice();
	var moved = 0;
	for (var i = 0; i < entries.length; i++) {
		try {
			await jawnosWidgetSwapEntry(entries[i], version);
			moved++;
		}
		catch (e) {
			try { if (typeof console !== 'undefined' && console.warn) { console.warn('widget refresh failed: ' + entries[i].name, e); } } catch (ignore) {}
		}
	}
	return moved;
}
