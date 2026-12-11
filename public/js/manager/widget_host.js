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

// ---- classic chunks --------------------------------------------------------
//
// An ESM widget can be imported and dropped: the module scope dies with it.
// A classic app chunk (the concatenations /js/manager/app.js serves from
// public/js/chunks/) cannot be imported, but it follows the same contract if it
// has no top-level side effects beyond registering a factory. The host proves
// the new text parses BEFORE it tears the old instance down, then injects the
// script and calls the factory it registered. Everything the factory binds goes
// through the same tracked ctx, so a swap cannot leave a listener behind.

// One factory per name; re-running a chunk replaces its entry.
var jawnos_chunk_factories = {};

// One entry per mounted (name, root) pair, like jawnos_widget_registry. The
// same name may mount on several roots.
var jawnos_chunk_registry = [];

// A classic chunk registers itself here at the end of its top-level code:
//   jawnosChunkRegister('assistant', { mount: function (root, ctx, props, state) { ... } });
function jawnosChunkRegister(name, factory) {
	if (!name || !factory) { return; }
	jawnos_chunk_factories[name] = factory;
}

function jawnosChunkEntries(which) {
	if (which && typeof which === 'object') {
		return jawnos_chunk_registry.indexOf(which) >= 0 ? [which] : [];
	}
	var out = [];
	for (var i = 0; i < jawnos_chunk_registry.length; i++) {
		if (jawnos_chunk_registry[i].name === which) { out.push(jawnos_chunk_registry[i]); }
	}
	return out;
}

function jawnosChunkEntry(name, root) {
	for (var i = 0; i < jawnos_chunk_registry.length; i++) {
		var e = jawnos_chunk_registry[i];
		if (e.name === name && e.root === root) { return e; }
	}
	return null;
}

// Append the version as a cache buster. The chunk route may already carry a
// query (app.js?files=...), and a second '?' would be a different URL than the
// one the route answers, so pick the joiner the URL needs.
function jawnosChunkVersioned(url, version) {
	var v = (version === undefined || version === null) ? '' : String(version);
	return url + (url.indexOf('?') < 0 ? '?' : '&') + 'v=' + encodeURIComponent(v);
}

// Prove the new build parses before anything is torn down. fetch() is the only
// step that can fail for a reason the page does not control, and new Function()
// only compiles - it never executes - so a syntax error or a dropped
// connection leaves the running instance exactly as it was.
function jawnosChunkCompile(src) {
	return Promise.resolve()
		.then(function () { return fetch(src); })
		.then(function (res) {
			if (!res || res.ok === false) { throw new Error('chunk ' + src + ' fetch failed'); }
			return res.text();
		})
		.then(function (text) {
			new Function(text);
			return true;
		});
}

// Inject the script and wait for it to execute. Its top-level code registers
// the factory through jawnosChunkRegister.
function jawnosChunkInject(src) {
	return new Promise(function (resolve, reject) {
		var script = document.createElement('script');
		script.src = src;
		script.async = true;
		script.onload = function () { resolve(); };
		script.onerror = function () { reject(new Error('chunk ' + src + ' failed to load')); };
		document.head.appendChild(script);
	});
}

// The one path mount and swap share. `old` (or null) is the instance on this
// root: fetch/compile first, THEN capture state and destroy, THEN inject and
// mount. A compile failure never reaches the teardown.
async function jawnosChunkApply(name, url, version, root, props, old) {
	var src = jawnosChunkVersioned(url, version);

	// 1. Prove the new build parses; nothing has been touched yet.
	await jawnosChunkCompile(src);

	// 2. Carry state, then take the old instance down through its own destroy
	//    and the tracked ctx. A fresh mount has nothing here.
	var state;
	if (old) {
		try {
			state = (old.instance && typeof old.instance.getState === 'function') ? old.instance.getState() : undefined;
		}
		catch (e) { state = undefined; }
		try {
			if (old.instance && typeof old.instance.destroy === 'function') { old.instance.destroy(); }
		}
		catch (e) {
			// A destroy that throws must not wedge the swap; ctx.dispose still runs.
		}
		old.ctx.dispose();
	}

	// 3. Run the new script. A load error here is fatal to this mount: the old
	//    instance is already gone, so say so plainly instead of failing silent.
	try {
		await jawnosChunkInject(src);
	}
	catch (e) {
		try { if (typeof console !== 'undefined' && console.error) { console.error('chunk ' + name + ' could not load after teardown', e); } } catch (ignore) {}
		throw e;
	}

	var factory = jawnos_chunk_factories[name];
	var ctx = jawnosWidgetCtx(root);
	var instance;
	try {
		if (!factory || typeof factory.mount !== 'function') { throw new Error('chunk ' + name + ' did not register a mount()'); }
		instance = factory.mount(root, ctx, props, state);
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
		props: props,
		factory: factory,
		instance: instance,
		ctx: ctx
	};
	if (old) {
		var at = jawnos_chunk_registry.indexOf(old);
		if (at >= 0) { jawnos_chunk_registry[at] = entry; }
		else { jawnos_chunk_registry.push(entry); }
	}
	else {
		jawnos_chunk_registry.push(entry);
	}
	return instance;
}

// Mount (or remount) a classic chunk on one root. The script is fetched and
// syntax-checked before any existing instance on that root is torn down.
async function jawnosChunkMount(name, url, version, root, props) {
	if (!name || !url) { throw new Error('jawnosChunkMount needs a name and a url'); }
	return jawnosChunkApply(name, url, version, root, props, jawnosChunkEntry(name, root));
}

// Swap every root a name is mounted on to the same version.
async function jawnosChunkSwap(name, version) {
	var entries = jawnosChunkEntries(name);
	var latest = null;
	for (var i = 0; i < entries.length; i++) {
		var e = entries[i];
		latest = await jawnosChunkApply(e.name, e.url, version, e.root, e.props, e);
	}
	return latest;
}

// An asset-only landing moves the aggregate `chunks` part; every mounted chunk
// swaps to that one hash. One chunk's failure logs and is left alone; the rest
// still swap.
async function jawnosChunksRefresh(version) {
	var entries = jawnos_chunk_registry.slice();
	var moved = 0;
	for (var i = 0; i < entries.length; i++) {
		var e = entries[i];
		try {
			await jawnosChunkApply(e.name, e.url, version, e.root, e.props, e);
			moved++;
		}
		catch (err) {
			try { if (typeof console !== 'undefined' && console.warn) { console.warn('chunk refresh failed: ' + e.name, err); } } catch (ignore) {}
		}
	}
	return moved;
}
