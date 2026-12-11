#!/usr/bin/env node
// JawnOS pseudonym icon-set generator.
//
//   node public/icons/sets/build.js
//
// Writes public/icons/sets/<style>/<icon>.svg for every pseudonym button icon,
// and the matching <style>_dark/ cut. Each set is the same glyph library
// rendered in a different visual style, so the whole button row can be reskinned
// from the configure screen; the dark cut is the same style on a face that does
// not glare, chosen automatically while a dark theme is in force.
//
// Glyph convention (all on a 24x24 grid, scaled into a 512 master):
//   {G} -> the glyph colour for the style
//   {D} -> a contrasting "detail" colour for the style

const fs = require('fs');
const path = require('path');

const DIR = __dirname;
const SIZE = 512;

const hsl = (h, s, l) => {
	h = ((h % 360) + 360) % 360;
	return 'hsl(' + Math.round(h) + ',' + Math.round(s * 100) + '%,' + Math.round(l * 100) + '%)';
};

// --- glyphs --------------------------------------------------------------------
const GLYPHS = {
	frog: '<circle cx="12" cy="13.5" r="6.5" fill="{G}"/><circle cx="8.8" cy="9.6" r="2.7" fill="{G}"/><circle cx="15.2" cy="9.6" r="2.7" fill="{G}"/><circle cx="8.8" cy="9.6" r="1.5" fill="{D}"/><circle cx="15.2" cy="9.6" r="1.5" fill="{D}"/><path d="M8.2 15.4q3.8 2.8 7.6 0" fill="none" stroke="{D}" stroke-width="1.8" stroke-linecap="round"/>',
	sun: '<circle cx="12" cy="12" r="5" fill="{G}"/><g stroke="{G}" stroke-width="1.8" stroke-linecap="round"><path d="M12 2v2.4M12 19.6V22M2 12h2.4M19.6 12H22M5 5l1.7 1.7M17.3 17.3 19 19M19 5l-1.7 1.7M6.7 17.3 5 19"/></g><circle cx="10" cy="11" r="1" fill="{D}"/><circle cx="14" cy="11" r="1" fill="{D}"/><path d="M9.8 13.9q2.2 1.7 4.4 0" fill="none" stroke="{D}" stroke-width="1.5" stroke-linecap="round"/>',
	headphones: '<path d="M4 14v-2a8 8 0 0 1 16 0v2" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round"/><rect x="3" y="13" width="4.6" height="7" rx="2.2" fill="{G}"/><rect x="16.4" y="13" width="4.6" height="7" rx="2.2" fill="{G}"/>',
	keyboard: '<rect x="2" y="4.5" width="20" height="15" rx="2.5" fill="{G}"/><g fill="{D}"><rect x="4.5" y="6.8" width="2.9" height="2.5" rx="0.6"/><rect x="8.35" y="6.8" width="2.9" height="2.5" rx="0.6"/><rect x="12.2" y="6.8" width="2.9" height="2.5" rx="0.6"/><rect x="16.05" y="6.8" width="2.9" height="2.5" rx="0.6"/><rect x="4.5" y="10.8" width="2.9" height="2.5" rx="0.6"/><rect x="8.35" y="10.8" width="2.9" height="2.5" rx="0.6"/><rect x="12.2" y="10.8" width="2.9" height="2.5" rx="0.6"/><rect x="16.05" y="10.8" width="2.9" height="2.5" rx="0.6"/><rect x="6.5" y="14.8" width="11" height="2.5" rx="0.7"/></g>',
	calculator: '<rect x="5" y="2.5" width="14" height="19" rx="2.4" fill="{G}"/><rect x="7.5" y="5" width="9" height="3.2" rx="0.8" fill="{D}"/><g fill="{D}"><circle cx="8.6" cy="12" r="1.1"/><circle cx="12" cy="12" r="1.1"/><circle cx="15.4" cy="12" r="1.1"/><circle cx="8.6" cy="15.6" r="1.1"/><circle cx="12" cy="15.6" r="1.1"/><circle cx="15.4" cy="15.6" r="1.1"/><circle cx="8.6" cy="19" r="1.1"/><circle cx="12" cy="19" r="1.1"/><circle cx="15.4" cy="19" r="1.1"/></g>',
	bell: '<path d="M12 2.5A1.6 1.6 0 0 1 13.6 4.1v.5A6 6 0 0 1 17.8 10.3v3.2l1.6 2.5H4.6l1.6-2.5v-3.2A6 6 0 0 1 10.4 4.6v-.5A1.6 1.6 0 0 1 12 2.5z" fill="{G}"/><path d="M7.4 13.6h9.2l.9 1.5H6.5z" fill="{D}"/><rect x="11.1" y="15.4" width="1.8" height="2.2" fill="{G}"/><circle cx="12" cy="18.9" r="2" fill="{G}"/>',
	terminal: '<rect x="2.5" y="3" width="19" height="18" rx="2" fill="{G}"/><g fill="{D}"><circle cx="5.7" cy="6" r="1"/><circle cx="8.7" cy="6" r="1"/><circle cx="11.7" cy="6" r="1"/></g><path d="M4.8 8.6h14.4" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/><path d="M6.2 11.4l3.4 2.9-3.4 2.9" fill="none" stroke="{D}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/><path d="M12 17.4h5.2" fill="none" stroke="{D}" stroke-width="2.2" stroke-linecap="round"/>',
	heart: '<path d="M12 20.5C5.5 16 3 12.8 3 9.4A4.6 4.6 0 0 1 7.6 5c1.8 0 3.3 1 4.4 2.6C13.1 6 14.6 5 16.4 5A4.6 4.6 0 0 1 21 9.4c0 3.4-2.5 6.6-9 11.1z" fill="{G}"/><path d="M5.7 9.9Q6.2 7.7 8.3 7.5" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/>',
	record: '<circle cx="12" cy="12" r="8.5" fill="{G}"/><circle cx="12" cy="12" r="3.2" fill="{D}"/>',
	pencil: '<path d="M3 21 5.5 15.1 15.4 5.2 18.8 8.6 8.9 18.5z" fill="{G}"/><path d="M3 21l.8-2 1.2 1.2z" fill="{D}"/><path d="M6.4 15.9 8.1 17.6" fill="none" stroke="{D}" stroke-width="1.4" stroke-linecap="round"/><path d="M13.1 8.5 14.7 6.9 17.1 9.3 15.5 10.9z" fill="{D}"/>',
	play: '<path d="M7 4.5 19.5 12 7 19.5z" fill="{G}"/>',
	prev: '<path d="M6 5h2.4v14H6z" fill="{G}"/><path d="M19.5 5v14L9 12z" fill="{G}"/>',
	next: '<path d="M18 5h-2.4v14H18z" fill="{G}"/><path d="M4.5 5 15 12 4.5 19z" fill="{G}"/>',
	stop: '<rect x="5" y="5" width="14" height="14" rx="2.4" fill="{G}"/>',
	president: '<path d="M12 2.5 14.9 9l7 .6-5.3 4.6 1.6 6.9L12 17.6 5.8 21.1l1.6-6.9L2.1 9.6 9.1 9z" fill="{G}"/><circle cx="12" cy="12.3" r="2.1" fill="{D}"/>',
	mailbox: '<path d="M3.5 16.5V10a7 7 0 0 1 14 0v6.5z" fill="{G}"/><path d="M6.2 16.5V9.8a4.3 4.3 0 0 1 8.6 0v6.7" fill="none" stroke="{D}" stroke-width="1.8"/><rect x="7.8" y="7.6" width="5.4" height="1.5" rx="0.75" fill="{D}"/><rect x="9.2" y="13.6" width="2.6" height="1.6" rx="0.8" fill="{D}"/><rect x="17.2" y="4.2" width="1.9" height="12.3" rx="0.9" fill="{G}"/><path d="M19.1 4.4h3.4v3h-3.4z" fill="{G}"/><rect x="9.7" y="16.5" width="1.9" height="3.8" fill="{G}"/><rect x="6.8" y="20" width="7.5" height="1.9" rx="0.95" fill="{G}"/>',
	check: '<circle cx="12" cy="12" r="9" fill="{G}"/><path d="M8 12.2 11 15.2 16.3 9.2" fill="none" stroke="{D}" stroke-width="2.7" stroke-linecap="round" stroke-linejoin="round"/>',
	camera: '<path d="M17 10.5V7c0-.55-.45-1-1-1H4c-.55 0-1 .45-1 1v10c0 .55.45 1 1 1h12c.55 0 1-.45 1-1v-3.5l4 4v-11l-4 4z" fill="{G}"/>',
	eye: '<path d="M12 5.5C6.5 5.5 2.7 9.6 1.5 12c1.2 2.4 5 6.5 10.5 6.5S21.3 14.4 22.5 12C21.3 9.6 17.5 5.5 12 5.5z" fill="{G}"/><circle cx="12" cy="12" r="3.4" fill="{D}"/><circle cx="12" cy="12" r="1.4" fill="{G}"/>',
	marker: '<rect x="6" y="3.2" width="2.2" height="16.8" rx="1" fill="{G}"/><path d="M8.2 3.9 19.6 7.3 8.2 10.7z" fill="{G}"/><circle cx="7.1" cy="7.3" r="0.85" fill="{D}"/><rect x="3.2" y="19.9" width="7.8" height="1.9" rx="0.95" fill="{G}"/>',
	monitor: '<rect x="3" y="4.5" width="18" height="12" rx="2" fill="{G}"/><rect x="5.2" y="6.8" width="13.6" height="8.2" rx="1" fill="{D}"/><rect x="11" y="16.5" width="2" height="2.6" fill="{G}"/><rect x="8" y="19.1" width="8" height="1.8" rx="0.9" fill="{G}"/>',
	// the desk's Computer place: an open laptop, as its hand-drawn picture is
	computer: '<rect x="4.5" y="4" width="15" height="10" rx="1.6" fill="{G}"/><rect x="6" y="5.5" width="12" height="7" rx="0.9" fill="{D}"/><path d="M5 15h14l2.6 3.4a1.5 1.5 0 0 1-1.2 2.4H3.6a1.5 1.5 0 0 1-1.2-2.4z" fill="{G}"/><rect x="10.1" y="16.4" width="3.8" height="1.3" rx="0.65" fill="{D}"/>',
	mic: '<rect x="9" y="3" width="6" height="11" rx="3" fill="{G}"/><path d="M6.5 11.5a5.5 5.5 0 0 0 11 0" fill="none" stroke="{G}" stroke-width="2.4" stroke-linecap="round"/><rect x="11" y="16.4" width="2" height="3.2" fill="{G}"/><rect x="8.5" y="19.4" width="7" height="1.8" rx="0.9" fill="{G}"/>',
	renew: '<path d="M19.5 12a7.5 7.5 0 1 1-2.2-5.3" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round"/><path d="M20.2 2.6v5.8h-5.8z" fill="{G}"/>',
	x: '<circle cx="12" cy="12" r="9" fill="{G}"/><path d="M8.1 8.1 15.9 15.9M15.9 8.1 8.1 15.9" fill="none" stroke="{D}" stroke-width="2.7" stroke-linecap="round"/>',
	telephone: '<path d="M7.5 3.5 10 8l-2 2c1 2.2 2.8 4 5 5l2-2 4.5 2.5-1.2 3A2.4 2.4 0 0 1 15.9 20 16 16 0 0 1 4 8.1a2.4 2.4 0 0 1 1.5-2.4z" fill="{G}"/>',
	// the phone app's own handset: the same receiver a call wears, with the
	// signal arcs that say this one places calls
	phone: '<path d="M7.5 3.5 10 8l-2 2c1 2.2 2.8 4 5 5l2-2 4.5 2.5-1.2 3A2.4 2.4 0 0 1 15.9 20 16 16 0 0 1 4 8.1a2.4 2.4 0 0 1 1.5-2.4z" fill="{G}"/><path d="M15.6 4.4a5.2 5.2 0 0 1 4 4M15.8 1.9a8 8 0 0 1 5.9 6" fill="none" stroke="{G}" stroke-width="1.8" stroke-linecap="round"/>',
	question: '<circle cx="12" cy="12" r="9" fill="{G}"/><path d="M9.4 9.2a2.7 2.7 0 0 1 5.2 1c0 1.6-2.2 2-2.2 3.5" fill="none" stroke="{D}" stroke-width="2.5" stroke-linecap="round"/><circle cx="12.2" cy="17.1" r="1.55" fill="{D}"/>',
	paperclip: '<path d="M8.4 12.2 15.9 4.7a3.5 3.5 0 0 1 4.9 4.9l-8.5 8.5a5.6 5.6 0 0 1-7.9-7.9l7.8-7.8" fill="none" stroke="{G}" stroke-width="2.7" stroke-linecap="round"/>',
	speaker: '<path d="M4 9.2h3.4L12 5.2v13.6L7.4 14.8H4z" fill="{G}"/><g fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round"><path d="M15.2 9.2a4 4 0 0 1 0 5.6"/><path d="M17.6 6.8a7.4 7.4 0 0 1 0 10.4"/></g>',
	hourglass: '<path d="M6 2.5h12v4l-4 5.5 4 5.5v4H6v-4l4-5.5-4-5.5z" fill="{G}"/><path d="M9.2 7.1h5.6L12 10.2z" fill="{D}"/><rect x="11.35" y="10.2" width="1.3" height="3.7" fill="{D}"/><path d="M12 13.9 16.2 17.1H7.8z" fill="{D}"/>',
	receipt: '<path d="M3 22l1.5-1.5L6 22l1.5-1.5L9 22l1.5-1.5L12 22l1.5-1.5L15 22l1.5-1.5L18 22l1.5-1.5L21 22V2l-1.5 1.5L18 2l-1.5 1.5L15 2l-1.5 1.5L12 2l-1.5 1.5L9 2 7.5 3.5 6 2 4.5 3.5 3 2z" fill="{G}"/><g stroke="{D}" stroke-width="1.8" stroke-linecap="round"><path d="M6.2 7.8h11.6M6.2 11.4h11.6M6.2 15h9.6"/></g>',
	cake: '<path d="M4 20.5v-5.5h16v5.5z" fill="{G}"/><rect x="6.3" y="14.6" width="1.9" height="3.2" rx="0.95" fill="{D}"/><rect x="15.8" y="14.6" width="1.9" height="3.2" rx="0.95" fill="{D}"/><path d="M4 15c0-1.5 1.2-2.6 2.7-2.6 1 0 1.9.6 2.4 1.5.5-.9 1.4-1.5 2.4-1.5s1.9.6 2.4 1.5c.5-.9 1.4-1.5 2.4-1.5C19.8 12.4 21 13.5 21 15" fill="none" stroke="{G}" stroke-width="1.8" stroke-linejoin="round"/><rect x="10.9" y="7" width="2.2" height="6.8" rx="0.9" fill="{G}"/><path d="M12 2.1c1.4 1.8 2.2 3 2.2 4.3a2.2 2.2 0 1 1-4.4 0c0-1.3.8-2.5 2.2-4.3z" fill="{D}"/>',
	box: '<path d="M3.5 8 12 4l8.5 4v8L12 20 3.5 16z" fill="{G}"/><path d="M3.5 8 12 12l8.5-4M12 12v8" fill="none" stroke="{D}" stroke-width="1.4" stroke-linejoin="round"/>',
	upload: '<path d="M12 3 18 9.6h-3.6V14.4H9.6V9.6H6z" fill="{G}"/><path d="M4 15.8v3.2a1.5 1.5 0 0 0 1.5 1.5h13a1.5 1.5 0 0 0 1.5-1.5v-3.2" fill="none" stroke="{G}" stroke-width="2.4" stroke-linecap="round"/>',
	badge: '<path d="M8.8 12.3 6.8 21.5 12 18.6 17.2 21.5 15.2 12.3z" fill="{G}"/><circle cx="12" cy="9" r="5.6" fill="{G}"/><path d="M12 6.1 12.7 8 14.8 8.1 13.2 9.4 13.7 11.4 12 10.3 10.3 11.4 10.8 9.4 9.2 8.1 11.3 8z" fill="{D}"/>',
	key: '<circle cx="8" cy="8" r="4.5" fill="{G}"/><circle cx="8" cy="8" r="1.6" fill="{D}"/><path d="M11.2 11.2 20 20M16.5 16.5l2-2M18.6 18.6l1.6-1.6" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round"/>',
	diskette: '<rect x="4" y="4" width="16" height="16" rx="2" fill="{G}"/><rect x="8.8" y="4" width="6.4" height="6.4" fill="{D}"/><rect x="7" y="13" width="10" height="7" rx="1" fill="{D}"/>',
	image: '<rect x="3" y="4.5" width="18" height="15" rx="2.2" fill="{G}"/><circle cx="8.2" cy="9.6" r="1.8" fill="{D}"/><path d="M4 18.2 9.2 12l3.2 3.6L15 13l5 5.2z" fill="{D}"/>',
	exit: '<path d="M10.5 4H6.5A2.5 2.5 0 0 0 4 6.5v11A2.5 2.5 0 0 0 6.5 20h4" fill="none" stroke="{G}" stroke-width="2.5" stroke-linecap="round"/><path d="M9.5 12H20" fill="none" stroke="{G}" stroke-width="2.5" stroke-linecap="round"/><path d="M16 8.5 19.5 12 16 15.5" fill="none" stroke="{G}" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>',
	sliders: '<g stroke="{G}" stroke-width="2" stroke-linecap="round"><path d="M7 4v16M12 4v16M17 4v16"/></g><circle cx="7" cy="9" r="2.6" fill="{G}"/><circle cx="12" cy="15" r="2.6" fill="{G}"/><circle cx="17" cy="7" r="2.6" fill="{G}"/><circle cx="7" cy="9" r="1.1" fill="{D}"/><circle cx="12" cy="15" r="1.1" fill="{D}"/><circle cx="17" cy="7" r="1.1" fill="{D}"/>',
	// the Audio panel: a spectrum of bands, already tuned to a curve (the
	// small dots are the tops the knobs travel along)
	equalizer: '<g fill="{G}"><rect x="2.6" y="10" width="3" height="10" rx="1.4"/><rect x="7.1" y="6" width="3" height="14" rx="1.4"/><rect x="11.6" y="12" width="3" height="8" rx="1.4"/><rect x="16.1" y="4.5" width="3" height="15.5" rx="1.4"/></g><g fill="{D}"><circle cx="4.1" cy="11" r="1.7"/><circle cx="8.6" cy="7.2" r="1.7"/><circle cx="13.1" cy="13.2" r="1.7"/><circle cx="17.6" cy="5.7" r="1.7"/></g>',
	dollar: '<circle cx="12" cy="12" r="9" fill="{G}"/><path d="M12 5.6v12.8" fill="none" stroke="{D}" stroke-width="2.4" stroke-linecap="round"/><path d="M15.2 8.8c-.7-1-1.9-1.5-3-1.4-1.8.1-3 1.1-3 2.5 0 1.7 1.6 2.2 3.6 2.6 2 .4 3.5 1.1 3.5 2.8 0 1.7-1.5 2.6-3.4 2.6-1.5 0-2.9-.7-3.5-1.8" fill="none" stroke="{D}" stroke-width="2.4" stroke-linecap="round"/>',
	pause: '<rect x="6" y="5" width="4.2" height="14" rx="1.4" fill="{G}"/><rect x="13.8" y="5" width="4.2" height="14" rx="1.4" fill="{G}"/>',
	detour: '<path d="M4 19.5V15c0-3.9 3.1-7 7-7h2.5" fill="none" stroke="{G}" stroke-width="3" stroke-linecap="round"/><path d="M13.5 4.5 20.5 8l-7 3.5z" fill="{G}"/>',
	code: '<path d="M9.8 5.2 3.2 12l6.6 6.8" fill="none" stroke="{G}" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/><path d="M14.2 5.2l6.6 6.8-6.6 6.8" fill="none" stroke="{G}" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>',
	phone_sms: '<rect x="2.5" y="2.5" width="7.5" height="19" rx="2.2" fill="{G}"/><rect x="4.3" y="5" width="3.9" height="10.5" rx="0.8" fill="{D}"/><path d="M13.3 9.8h6.9a1.8 1.8 0 0 1 1.8 1.8v4.4a1.8 1.8 0 0 1-1.8 1.8h-1.1v2.7l-3-2.7h-2.8a1.8 1.8 0 0 1-1.8-1.8v-4.4a1.8 1.8 0 0 1 1.8-1.8z" fill="{G}"/><path d="M13.8 12.8h5M13.8 15.2h3.4" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/>',
	envelope: '<rect x="3" y="5.5" width="18" height="13" rx="2.4" fill="{G}"/><path d="M4.6 6.4h14.8L12 12.7z" fill="{D}"/>',
	scanner: '<rect x="6.5" y="1.8" width="11" height="10.8" rx="1.2" fill="{G}"/><path d="M9 4.8h6M9 7.4h6M9 10h4" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/><rect x="2.5" y="13" width="19" height="8" rx="2" fill="{G}"/><rect x="5" y="15.2" width="14" height="1.7" rx="0.85" fill="{D}"/><circle cx="18.2" cy="18.6" r="1.05" fill="{D}"/>',
	feeder: '<rect x="7" y="2" width="10" height="13.5" rx="1.2" fill="{G}"/><path d="M9.5 5h5M9.5 7.6h5M9.5 10.2h3.5" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/><rect x="2.8" y="13.8" width="18.4" height="7.3" rx="1.8" fill="{G}"/><rect x="6.2" y="13.9" width="11.6" height="1.7" rx="0.85" fill="{D}"/><path d="M9.3 17.2 12 19.3l2.7-2.1" fill="none" stroke="{D}" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>',
	scraper: '<g transform="rotate(-16 12 12)"><rect x="10.2" y="2.6" width="3.6" height="8.6" rx="1.8" fill="{G}"/><path d="M6.8 9.8h10.4l2.2 10.7H4.6z" fill="{G}"/><path d="M7.6 12.4h8.8" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/><circle cx="12" cy="5.2" r="1" fill="{D}"/></g>',
	wrench: '<path d="M22.7 19l-9.1-9.1c.9-2.3.4-5-1.5-6.9-2-2-5-2.4-7.4-1.3L9 6 6 9 1.6 4.7C.4 7.1.9 10.1 2.9 12.1c1.9 1.9 4.6 2.4 6.9 1.5l9.1 9.1c.4.4 1 .4 1.4 0l2.3-2.3c.4-.4.4-1 0-1.4z" fill="{G}"/>',
	globe: '<circle cx="12" cy="12" r="9" fill="{G}"/><g fill="none" stroke="{D}" stroke-width="1.7"><ellipse cx="12" cy="12" rx="3.6" ry="8.6"/><path d="M4.2 9.2h15.6M4.2 14.8h15.6"/></g>',
	cursor: '<path d="M4.8 2.8 20 10.8 13 12.6 11.4 21z" fill="{G}"/>',
	eyepointer: '<path d="M3.5 3 14 9.3l-4.6 1.2-1.8 5z" fill="{G}"/><path d="M10.2 17.3c2.2-3.1 8.4-3.1 10.6 0-2.2 3.1-8.4 3.1-10.6 0z" fill="{G}"/><circle cx="15.5" cy="17.3" r="2" fill="{D}"/><circle cx="15.5" cy="17.3" r="0.85" fill="{G}"/>',
	ruler: '<path d="M3.6 16.4 16.4 3.6l4 4L7.6 20.4z" fill="{G}"/><g stroke="{D}" stroke-width="2"><path d="M7.4 13.4l2 2M10.4 10.4l2 2M13.4 7.4l2 2"/></g>',
	gear: '<g fill="{G}"><circle cx="12" cy="12" r="5.8"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8" transform="rotate(45 12 12)"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8" transform="rotate(90 12 12)"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8" transform="rotate(135 12 12)"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8" transform="rotate(180 12 12)"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8" transform="rotate(225 12 12)"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8" transform="rotate(270 12 12)"/><rect x="10.3" y="2.6" width="3.4" height="6.4" rx="0.8" transform="rotate(315 12 12)"/></g><circle cx="12" cy="12" r="2.1" fill="{D}"/>',
	spreadsheet: '<rect x="3" y="4" width="18" height="16" rx="2" fill="{G}"/><g stroke="{D}" stroke-width="1.8"><path d="M3 9h18M3 14.5h18M9 4v16M15 4v16"/></g>',
	list: '<g fill="{G}"><circle cx="5" cy="7" r="1.9"/><circle cx="5" cy="12" r="1.9"/><circle cx="5" cy="17" r="1.9"/></g><g stroke="{G}" stroke-width="2.5" stroke-linecap="round"><path d="M9.5 7h9.5M9.5 12h9.5M9.5 17h9.5"/></g>',
	book: '<path d="M11.4 6.4C9.4 5 6.6 4.4 3.5 4.9v12.3c3.1-.5 5.9.1 7.9 1.5z" fill="{G}"/><path d="M12.6 6.4c2-1.4 4.8-2 7.9-1.5v12.3c-3.1-.5-5.9.1-7.9 1.5z" fill="{G}"/><path d="M12 6.8v11" fill="none" stroke="{D}" stroke-width="1.7" stroke-linecap="round"/><g stroke="{D}" stroke-width="1.5" stroke-linecap="round"><path d="M5.4 9.6h4M5.4 12.6h4M14.6 9.6h4M14.6 12.6h4"/></g>',
	photo_camera: '<rect x="2.5" y="6" width="19" height="13" rx="2.4" fill="{G}"/><path d="M8.5 6l1.2-2h4.6L15.5 6z" fill="{G}"/><circle cx="12" cy="12.5" r="4" fill="{D}"/><circle cx="12" cy="12.5" r="1.8" fill="{G}"/>',
	photo_camera_front: '<rect x="2.5" y="6" width="19" height="13" rx="2.4" fill="{G}"/><path d="M8.5 6l1.2-2h4.6L15.5 6z" fill="{G}"/><circle cx="12" cy="10.2" r="2.7" fill="{D}"/><path d="M7.2 17.8c0-2.6 2.1-4.3 4.8-4.3s4.8 1.7 4.8 4.3z" fill="{D}"/>',
	lock: '<rect x="4.5" y="10" width="15" height="10.5" rx="2.2" fill="{G}"/><path d="M8 10V7.4a4 4 0 0 1 8 0V10" fill="none" stroke="{G}" stroke-width="2.5"/><circle cx="12" cy="15" r="1.6" fill="{D}"/>',
	unlock: '<rect x="4.5" y="11" width="15" height="9.5" rx="2.2" fill="{G}"/><path d="M8 11V7.4a4 4 0 0 1 7.4-2.1" fill="none" stroke="{G}" stroke-width="2.5" stroke-linecap="round"/><circle cx="12" cy="15.7" r="1.6" fill="{D}"/>',
	pillow: '<path d="M5 5 8 7h8l3-2-2 3v8l2 3-3-2H8l-3 2 2-3V8z" fill="{G}"/><rect x="8.4" y="8.4" width="7.2" height="7.2" fill="none" stroke="{D}" stroke-width="1.5" stroke-dasharray="2 1.7"/><path d="M10.2 12q1.8 1.3 3.6 0" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/>',
	disc: '<circle cx="12" cy="12" r="9" fill="{G}"/><circle cx="12" cy="12" r="5.3" fill="none" stroke="{D}" stroke-width="1.7"/><circle cx="12" cy="12" r="2.1" fill="{D}"/>',
	info: '<circle cx="12" cy="12" r="9" fill="{G}"/><circle cx="12" cy="7.2" r="1.65" fill="{D}"/><rect x="10.7" y="10.6" width="2.6" height="6.6" rx="1.3" fill="{D}"/>',
	shuffle: '<path d="M10.59 9.17 5.41 4 4 5.41l5.17 5.17 1.42-1.41zM14.5 4l2.04 2.04L4 18.59 5.41 20 17.96 7.46 20 9.5V4h-5.5zm.33 9.41-1.41 1.41 3.13 3.13L14.5 20H20v-5.5l-2.04 2.04-3.13-3.13z" fill="{G}"/>',
	repeat: '<path d="M7 7h10v3l4-4-4-4v3H5v6h2V7zm10 10H7v-3l-4 4 4 4v-3h12v-6h-2v4z" fill="{G}"/>',
	fullscreen: '<path d="M3.4 3.4h7v2.9H6.3v4.1H3.4zM20.6 3.4v7h-2.9V6.3h-4.1V3.4zM20.6 20.6h-7v-2.9h4.1v-4.1h2.9zM3.4 20.6v-7h2.9v4.1h4.1v2.9z" fill="{G}"/>',
	plus: '<g fill="{G}"><rect x="11" y="4" width="2" height="16" rx="1"/><rect x="4" y="11" width="16" height="2" rx="1"/></g>',
	marker_start: '<path d="M5 4h2v16H5z" fill="{G}"/><path d="M9.5 12 18 5.5v13z" fill="{G}"/>',
	marker_end: '<path d="M17 4h2v16h-2z" fill="{G}"/><path d="M14.5 12 6 5.5v13z" fill="{G}"/>',
	jog_wheel: '<circle cx="12" cy="12" r="9" fill="{G}"/><circle cx="12" cy="12" r="2.4" fill="{D}"/><g stroke="{D}" stroke-width="1.3" stroke-linecap="round"><path d="M12 3.6v2.2M12 18.2v2.2M3.6 12h2.2M18.2 12h2.2M6.1 6.1l1.6 1.6M16.3 16.3l1.6 1.6M17.9 6.1l-1.6 1.6M7.7 16.3l-1.6 1.6"/></g>',
	button_on: '<circle cx="12" cy="12" r="9" fill="{G}"/><circle cx="12" cy="12" r="4.4" fill="{D}"/>',
	button_off: '<circle cx="12" cy="12" r="7.4" fill="none" stroke="{G}" stroke-width="3"/><circle cx="12" cy="12" r="1.9" fill="{D}"/>',
	metronome: '<path d="M8 7h8l4 13H4z" fill="{G}"/><path d="M12 16.8 17.8 1.6" fill="none" stroke="{D}" stroke-width="1.9" stroke-linecap="round"/><path d="M15.6 7.3 17.8 1.6" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round"/><rect x="14.7" y="2.3" width="4.6" height="3" rx="1.2" fill="{G}" transform="rotate(19 17 3.8)"/><circle cx="12" cy="16.8" r="1.2" fill="{D}"/>',
	wand: '<path d="M4.3 19.7 15.4 8.6l1.4 1.4L5.7 21.1z" fill="{G}"/><path d="M18.4 3.2l.8 2.1 2.1.8-2.1.8-.8 2.1-.8-2.1-2.1-.8 2.1-.8z" fill="{G}"/><path d="M13.2 3.6l.5 1.4 1.4.5-1.4.5-.5 1.4-.5-1.4-1.4-.5 1.4-.5z" fill="{G}"/>',
	live: '<circle cx="7.5" cy="16.5" r="2.7" fill="{G}"/><path d="M8 11.9a4.8 4.8 0 0 1 4.3 4.1M8.2 8.3a8.4 8.4 0 0 1 7.8 7.7" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round"/>',
	bird: '<path d="M20.5 6.6c-.7.3-1.4.5-2.2.6.8-.5 1.4-1.2 1.7-2.1-.7.4-1.6.8-2.4.9a3.7 3.7 0 0 0-6.4 3.4A10.5 10.5 0 0 1 3.6 5.1a3.7 3.7 0 0 0 1.1 5c-.6 0-1.2-.2-1.7-.5a3.7 3.7 0 0 0 3 3.6c-.5.2-1.1.2-1.7.1a3.7 3.7 0 0 0 3.5 2.6A7.5 7.5 0 0 1 2.5 17.4a10.5 10.5 0 0 0 16.2-8.8c.7-.5 1.3-1.2 1.8-2z" fill="{G}"/>',
	power: '<path d="M12 3.2v8.4" fill="none" stroke="{G}" stroke-width="2.3" stroke-linecap="round"/><path d="M7.7 6.6a7 7 0 1 0 8.6 0" fill="none" stroke="{G}" stroke-width="2.3" stroke-linecap="round"/>',
	bullseye: '<circle cx="12" cy="12" r="9" fill="{G}"/><circle cx="12" cy="12" r="5.4" fill="{D}"/><circle cx="12" cy="12" r="2" fill="{G}"/>',
	knob: '<circle cx="12" cy="12" r="8.8" fill="{G}"/><circle cx="12" cy="12" r="2.6" fill="{D}"/><rect x="11.1" y="2.4" width="1.8" height="4.8" rx="0.9" fill="{D}"/>',
	pedal: '<rect x="3.5" y="2.5" width="17" height="19" rx="2.8" fill="{G}"/><circle cx="12" cy="8.6" r="3" fill="{D}"/><rect x="6" y="14.2" width="12" height="4.6" rx="1.5" fill="{D}"/>',
	cord: '<path d="M12.2 6.7C16.5 8 17 13 15.6 16.9" fill="none" stroke="{G}" stroke-width="2.8" stroke-linecap="round"/><rect x="1.6" y="3.4" width="7.4" height="6.4" rx="1.5" fill="{G}"/><rect x="9" y="5" width="3.2" height="3.4" rx="0.8" fill="{G}"/><path d="M4.2 6v1.4" fill="none" stroke="{D}" stroke-width="1.4" stroke-linecap="round"/><rect x="14.4" y="15.3" width="2.4" height="3.2" rx="0.8" fill="{G}"/><rect x="16.8" y="13.4" width="6" height="7" rx="1.5" fill="{G}"/><path d="M20.6 16.2v1.4" fill="none" stroke="{D}" stroke-width="1.4" stroke-linecap="round"/>',
	jack: '<circle cx="12" cy="12" r="9" fill="{G}"/><circle cx="12" cy="12" r="5" fill="{D}"/><circle cx="12" cy="12" r="1.8" fill="{G}"/>',
	fader: '<rect x="9.6" y="2.8" width="4.8" height="18.4" rx="2.4" fill="{G}"/><rect x="6.4" y="9.6" width="11.2" height="4.4" rx="1.5" fill="{D}"/>',
	groove: '<rect x="10.3" y="2.5" width="3.4" height="19" rx="1.7" fill="{G}"/><g stroke="{G}" stroke-width="1.8" stroke-linecap="round"><path d="M5.6 6h2.4M5.6 10h2.4M5.6 14h2.4M5.6 18h2.4M16 6h2.4M16 10h2.4M16 14h2.4M16 18h2.4"/></g>',
	led: '<circle cx="12" cy="12" r="2.9" fill="{G}"/><g stroke="{G}" stroke-width="2.1" stroke-linecap="round"><path d="M12 3.6v3M12 17.4v3M3.6 12h3M17.4 12h3"/></g>',
	solo: '<circle cx="12" cy="12" r="8.8" fill="{G}"/><path d="M12 6.6l1.7 3.8 4.1.4-3 2.7.9 4-3.7-2-3.7 2 .9-4-3-2.7 4.1-.4z" fill="{D}"/>',
	mute: '<path d="M4 9h3.5L12 5.2v13.6L7.5 15H4z" fill="{G}"/><g stroke="{G}" stroke-width="2.2" stroke-linecap="round"><path d="M15.5 9.5l5 5M20.5 9.5l-5 5"/></g>',
	plugged_in: '<rect x="7.4" y="2.8" width="2.3" height="6.4" rx="0.8" fill="{G}"/><rect x="14.3" y="2.8" width="2.3" height="6.4" rx="0.8" fill="{G}"/><rect x="5" y="9.2" width="14" height="8" rx="2.2" fill="{G}"/><path d="M6.4 13.2h11.2" fill="none" stroke="{D}" stroke-width="1.7" stroke-linecap="round"/><path d="M9.8 17.2h4.4l.9 4.3a1.2 1.2 0 0 1-1.2 1.5H10.1a1.2 1.2 0 0 1-1.2-1.5z" fill="{G}"/>',
	down: '<path d="M20 12l-1.41-1.41L13 16.17V4h-2v12.17l-5.58-5.59L4 12l8 8 8-8z" fill="{G}"/>',
	explosion: '<path d="M12 1.5 13.2 7.4 16.3 4.6 15.7 8.3 20.7 7 16.4 10.8 20.8 12 17.1 13.4 20.8 17.1 15.3 15.3 16.2 19.3 13.3 17 12 22.4 10.8 16.4 7.7 19.5 8.4 15.6 3.3 17 7.4 13.2 3.2 12 7 10.7 3.2 6.9 8.7 8.7 7.8 4.7 10.6 6.9Z" fill="{G}"/><circle cx="12" cy="12" r="2.6" fill="{D}"/>',
	crown: '<path d="M3 8.2l4.2 3.6L12 5l4.8 6.8L21 8.2V19a1.5 1.5 0 0 1-1.5 1.5h-13A1.5 1.5 0 0 1 5 19z" fill="{G}"/><g fill="{D}"><circle cx="8" cy="13" r="1.2"/><circle cx="12" cy="13" r="1.2"/><circle cx="16" cy="13" r="1.2"/></g><path d="M6.5 16.8h11" fill="none" stroke="{D}" stroke-width="1.7" stroke-linecap="round"/>',
	download: '<path d="M11 3h2v8h3l-4 4-4-4h3z" fill="{G}"/><path d="M4 15v3a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-3h-2v3H6v-3z" fill="{G}"/>',
	share: '<circle cx="18" cy="5" r="3.1" fill="{G}"/><circle cx="6" cy="12" r="3.1" fill="{G}"/><circle cx="18" cy="19" r="3.1" fill="{G}"/><path d="M8.3 10.7l7.4-4.3M8.3 13.3l7.4 4.3" fill="none" stroke="{G}" stroke-width="2.5"/>',
	palette: '<path d="M12 3a9 9 0 0 0 0 18c1.1 0 2-.9 2-2 0-.5-.2-1-.5-1.3-.3-.4-.5-.8-.5-1.2 0-1 .8-1.8 1.8-1.8H16a5 5 0 0 0 5-5c0-3.9-4-6.7-9-6.7z" fill="{G}"/><g fill="{D}"><circle cx="7.5" cy="11" r="1.3"/><circle cx="10.5" cy="7.5" r="1.3"/><circle cx="15" cy="7.8" r="1.3"/></g><ellipse cx="14.8" cy="15.2" rx="2" ry="1.4" fill="{D}" transform="rotate(-25 14.8 15.2)"/>',
	contrast: '<circle cx="12" cy="12" r="9" fill="{G}"/><path d="M12 3a9 9 0 0 0 0 18z" fill="{D}"/>',
	brightness: '<g fill="{G}"><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}"/><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}" transform="rotate(45 12 12)"/><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}" transform="rotate(90 12 12)"/><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}" transform="rotate(135 12 12)"/><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}" transform="rotate(180 12 12)"/><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}" transform="rotate(225 12 12)"/><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}" transform="rotate(270 12 12)"/><path d="M10.4 6.9 12 2l1.6 4.9z" fill="{G}" transform="rotate(315 12 12)"/></g><circle cx="12" cy="12" r="4.6" fill="{G}"/>',
	blur: '<circle cx="9" cy="9.5" r="5" fill="{G}"/><circle cx="15" cy="12.5" r="5" fill="{G}"/><circle cx="10" cy="16.5" r="4.2" fill="{G}"/><circle cx="12.3" cy="13" r="2.3" fill="{D}"/>',
	sharpen: '<path d="M12 2.8 21 20H3z" fill="{G}"/><path d="M12 3.2 16 19.6" fill="none" stroke="{D}" stroke-width="1.8" stroke-linecap="round"/>',
	crop: '<path d="M6 2v14a2 2 0 0 0 2 2h14" fill="none" stroke="{G}" stroke-width="2.9"/><path d="M2 6h14a2 2 0 0 1 2 2v14" fill="none" stroke="{G}" stroke-width="2.9"/>',
	fill: '<g transform="rotate(-24 12 11)"><path d="M7 7.5a5 5 0 0 1 10 0" fill="none" stroke="{G}" stroke-width="1.9" stroke-linecap="round"/><path d="M6 7.5h12l-2 11H8z" fill="{G}"/><path d="M7.3 9h9.4" fill="none" stroke="{D}" stroke-width="2" stroke-linecap="round"/></g><path d="M4.8 13.5s2.2 2.7 2.2 4.3a2.2 2.2 0 1 1-4.4 0c0-1.6 2.2-4.3 2.2-4.3z" fill="{G}"/>',
	duplicate: '<rect x="8" y="8" width="13" height="13" rx="2" fill="{G}"/><rect x="3" y="3" width="13" height="13" rx="2" fill="{G}"/><rect x="6.2" y="6.2" width="6.6" height="6.6" rx="1.4" fill="{D}"/>',
	// the search button (search_button) reads as a magnifying glass
	magnifier: '<circle cx="10.3" cy="10.3" r="6.4" fill="none" stroke="{G}" stroke-width="2.7"/><path d="M7.6 8.9a3.7 3.7 0 0 1 1.9-1.9" fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round"/><path d="M14.9 14.9 20.8 20.8" fill="none" stroke="{G}" stroke-width="3.3" stroke-linecap="round"/>',
	// the device lister's neighbour button starts an ssh tunnel, so it gets an
	// arch with the road running in
	tunnel: '<path d="M2.6 20.4v-6.6a9.4 9.4 0 0 1 18.8 0v6.6z" fill="{G}"/><path d="M7.9 20.4v-6a4.1 4.1 0 0 1 8.2 0v6z" fill="{D}"/><path d="M12 16.2v1.6M12 18.6v1.8" fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round"/>',
	backspace: '<path d="M9 5h11a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H9l-6-7z" fill="{G}"/><path d="M11.5 9.5l5 5M16.5 9.5l-5 5" fill="none" stroke="{D}" stroke-width="2.2" stroke-linecap="round"/>',
	thumbsdown: '<g transform="rotate(180 12 12)"><path d="M1 21h4V9H1v12zm22-11c0-1.1-.9-2-2-2h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L14.17 1 7.59 7.59C7.22 7.95 7 8.45 7 9v10c0 1.1.9 2 2 2h9c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73V10z" fill="{G}"/></g>',
	eat: '<g fill="{G}"><rect x="5" y="2" width="1.4" height="9"/><rect x="8" y="2" width="1.4" height="9"/><rect x="11" y="2" width="1.4" height="9"/><path d="M5 11h7.4c0 2-1.5 3.4-3.7 3.4V22H7.7v-7.6C5.5 14.4 5 12.8 5 11z"/></g><path d="M16.5 2c1.6 1.2 2.6 3.2 2.6 6 0 2-1 3.3-2.6 4V22h-1.6V2z" fill="{G}"/>',
	pin: '<path d="M12 2a7 7 0 0 0-7 7c0 5 7 13 7 13s7-8 7-13a7 7 0 0 0-7-7z" fill="{G}"/><circle cx="12" cy="9" r="2.6" fill="{D}"/>',
	server: '<rect x="3" y="3.5" width="18" height="7" rx="2" fill="{G}"/><rect x="3" y="13.5" width="18" height="7" rx="2" fill="{G}"/><circle cx="7" cy="7" r="1.3" fill="{D}"/><circle cx="7" cy="17" r="1.3" fill="{D}"/>',
	title: '<rect x="3.5" y="4.2" width="17" height="4.8" rx="1.3" fill="{G}"/><rect x="10.1" y="7.5" width="3.8" height="9.8" rx="1.2" fill="{G}"/><rect x="4.5" y="19.2" width="15" height="2.7" rx="1.35" fill="{G}"/>',
	vacuum: '<path d="M4 6.2v12a8 3 0 0 0 16 0V6.2a8 3 0 0 0-16 0z" fill="{G}"/><ellipse cx="12" cy="6.2" rx="8" ry="3" fill="none" stroke="{D}" stroke-width="1.6"/><path d="M4 11.2a8 3 0 0 0 16 0M4 15.4a8 3 0 0 0 16 0" fill="none" stroke="{D}" stroke-width="1.6"/><path d="M16.4 7.6 10.2 14" fill="none" stroke="{D}" stroke-width="2.2" stroke-linecap="round"/><path d="M9.5 13 5.6 15.2 9.4 18.8 11.3 14.6z" fill="{D}"/><path d="M10.2 14 6.8 16.4M10.2 14l-1.4 3.4" fill="none" stroke="{G}" stroke-width="1.3" stroke-linecap="round"/>',
	doctor: '<circle cx="12" cy="7" r="4" fill="{G}"/><path d="M4.5 21c0-4.2 3.4-7 7.5-7s7.5 2.8 7.5 7z" fill="{G}"/><path d="M11 13.5h2v2h2v2h-2v2h-2v-2H9v-2h2z" fill="{D}"/>',
	clothesline: '<path d="M4 3.8v16.8M20 3.8v16.8" fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round"/><path d="M4 7c4 2.8 12 2.8 16 0" fill="none" stroke="{G}" stroke-width="1.8"/><g fill="{G}"><rect x="6" y="8.6" width="4.2" height="6.2" rx="0.9"/><rect x="13.8" y="8.6" width="4.2" height="6.2" rx="0.9"/></g><path d="M6.9 13h2.4M14.7 13h2.4" fill="none" stroke="{D}" stroke-width="1.4" stroke-linecap="round"/><g fill="{D}"><rect x="6.6" y="7" width="1.3" height="2.9" rx="0.6"/><rect x="8.8" y="7" width="1.3" height="2.9" rx="0.6"/><rect x="14.4" y="7" width="1.3" height="2.9" rx="0.6"/><rect x="16.1" y="7" width="1.3" height="2.9" rx="0.6"/></g>',
	gift: '<rect x="3.5" y="9.5" width="17" height="11.5" rx="1.6" fill="{G}"/><rect x="2.5" y="6.5" width="19" height="4" rx="1.4" fill="{D}"/><rect x="10.6" y="6.5" width="2.8" height="14.5" fill="{D}"/><path d="M12 6.5C12 4 10.5 3 9 3.7 7.6 4.4 8 6.5 12 6.5zM12 6.5c0-2.5 1.5-3.5 3-2.8C16.4 4.4 16 6.5 12 6.5z" fill="{G}"/>',
	welcome: '<g transform="rotate(-9 8 12.5)"><rect x="6.8" y="3.4" width="2.5" height="9.2" rx="1.25" fill="{G}"/></g><g transform="rotate(-3 11.1 12.8)"><rect x="9.9" y="2.1" width="2.5" height="10.6" rx="1.25" fill="{G}"/></g><g transform="rotate(4 14.2 12.8)"><rect x="13" y="3" width="2.5" height="9.8" rx="1.25" fill="{G}"/></g><g transform="rotate(11 17.3 12.8)"><rect x="16.1" y="4.8" width="2.4" height="8" rx="1.2" fill="{G}"/></g><g transform="rotate(-38 6.8 17.8)"><rect x="5.5" y="9.8" width="2.6" height="8.2" rx="1.3" fill="{G}"/></g><rect x="6.8" y="11" width="10.8" height="9.3" rx="4.2" fill="{G}"/><path d="M9.8 18.6h4.4" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/>',
	wallet: '<rect x="5.5" y="3.5" width="16" height="12" rx="2.4" fill="{G}"/><rect x="3" y="7.5" width="17.5" height="11.5" rx="2.4" fill="{G}"/><path d="M6 7.5h14.5" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/><rect x="14" y="11.5" width="5" height="3.8" rx="1.6" fill="{D}"/>',
	bolt: '<path d="M13 2 4.5 13H11l-1 9 8.5-11H12z" fill="{G}"/>',
	tag: '<path d="M3 11.5V4.5A1.5 1.5 0 0 1 4.5 3h7l9.5 9.5a2 2 0 0 1 0 2.8l-6.7 6.7a2 2 0 0 1-2.8 0z" fill="{G}"/><circle cx="8" cy="8" r="1.8" fill="{D}"/>',
	users: '<g fill="{G}"><circle cx="9" cy="8" r="3.4"/><path d="M2.5 19.5c0-3.6 2.9-6 6.5-6s6.5 2.4 6.5 6z"/></g><g fill="{G}"><circle cx="17.2" cy="9.2" r="2.6"/><path d="M14.9 14.6c3.2 0 5.6 2 5.6 4.9h-3.9c0-1.9-.7-3.6-1.7-4.9z"/></g>',
	building: '<rect x="4" y="3" width="10" height="18" rx="1.4" fill="{G}"/><rect x="15" y="9.5" width="5.5" height="11.5" rx="1.2" fill="{G}"/><g fill="{D}"><rect x="6.2" y="5.8" width="2.3" height="2.3"/><rect x="9.5" y="5.8" width="2.3" height="2.3"/><rect x="6.2" y="9.8" width="2.3" height="2.3"/><rect x="9.5" y="9.8" width="2.3" height="2.3"/><rect x="6.2" y="13.8" width="2.3" height="2.3"/><rect x="9.5" y="13.8" width="2.3" height="2.3"/></g>',
	bulb: '<path d="M12 2a6.5 6.5 0 0 0-3.8 11.8c.5.4.8 1 .8 1.6v.6h6v-.6c0-.6.3-1.2.8-1.6A6.5 6.5 0 0 0 12 2z" fill="{G}"/><rect x="9" y="15.2" width="6" height="5.4" rx="1.4" fill="{G}"/><path d="M9.6 18h4.8" fill="none" stroke="{D}" stroke-width="1.6" stroke-linecap="round"/>',
	clipboard: '<rect x="5" y="4" width="14" height="17" rx="2.2" fill="{G}"/><rect x="9" y="2.4" width="6" height="3.2" rx="1.2" fill="{D}"/><g stroke="{D}" stroke-width="1.4" stroke-linecap="round"><path d="M8.5 10h7M8.5 13.5h7M8.5 17h4"/></g>',
	thought: '<path d="M4.5 4.5h13A2.5 2.5 0 0 1 20 7v6a2.5 2.5 0 0 1-2.5 2.5h-3.8l-3.2 2.9v-2.9H4.5A2.5 2.5 0 0 1 2 13V7A2.5 2.5 0 0 1 4.5 4.5z" fill="{G}"/><circle cx="6.6" cy="19.1" r="2.1" fill="{G}"/><circle cx="3.9" cy="21.3" r="1.5" fill="{G}"/>',
	film: '<rect x="2.5" y="4.5" width="19" height="15" rx="2" fill="{G}"/><g fill="{D}"><rect x="4.4" y="6.4" width="2.6" height="2.6"/><rect x="4.4" y="10.7" width="2.6" height="2.6"/><rect x="4.4" y="15" width="2.6" height="2.6"/><rect x="17" y="6.4" width="2.6" height="2.6"/><rect x="17" y="10.7" width="2.6" height="2.6"/><rect x="17" y="15" width="2.6" height="2.6"/></g><path d="M10.2 9.4 15.4 12l-5.2 2.6z" fill="{D}"/>',
	toggle_on: '<rect x="2.5" y="7" width="19" height="10" rx="5" fill="{G}"/><circle cx="16.5" cy="12" r="3.4" fill="{D}"/>',
	toggle_off: '<rect x="2.5" y="7" width="19" height="10" rx="5" fill="{G}"/><circle cx="7.5" cy="12" r="3.4" fill="{D}"/>',
	burger: '<g stroke="{G}" stroke-width="2.2" stroke-linecap="round"><path d="M4 7h16M4 12h16M4 17h16"/></g>',
	trash: '<path d="M6 6h12v14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2z" fill="{G}"/><rect x="4" y="4" width="16" height="2.6" rx="1.3" fill="{G}"/><rect x="9.5" y="2.5" width="5" height="2.2" rx="1" fill="{G}"/><g stroke="{D}" stroke-width="1.9" stroke-linecap="round"><path d="M9 10.2v7.6M12 10.2v7.6M15 10.2v7.6"/></g>',
	note: '<path d="M5 3.5h14a2 2 0 0 1 2 2V15l-6 6H5a2 2 0 0 1-2-2V5.5a2 2 0 0 1 2-2z" fill="{G}"/><path d="M15 21v-4a2 2 0 0 1 2-2h4z" fill="{D}"/><g stroke="{D}" stroke-width="1.4" stroke-linecap="round"><path d="M7 8h10M7 11.5h10M7 15h5"/></g>',
	// --- app / start-menu glyphs ---
	apps: '<g fill="{G}"><rect x="3" y="3" width="7.6" height="7.6" rx="1.6"/><rect x="13.4" y="3" width="7.6" height="7.6" rx="1.6"/><rect x="3" y="13.4" width="7.6" height="7.6" rx="1.6"/><rect x="13.4" y="13.4" width="7.6" height="7.6" rx="1.6"/></g>',
	clock: '<path d="M11.99 2C6.47 2 2 6.48 2 12s4.47 10 9.99 10C17.52 22 22 17.52 22 12S17.52 2 11.99 2zM12 20c-4.42 0-8-3.58-8-8s3.58-8 8-8 8 3.58 8 8-3.58 8-8 8zm.5-13H11v6l5.25 3.15.75-1.23-4.5-2.67z" fill="{G}"/>',
	// the Clock app's four faces: a twin-bell alarm clock, a stopwatch with
	// its crown, a countdown dial, and a globe carrying the time
	alarm: '<path d="M8.2 6.2a5.6 5.6 0 0 1 7.6 0" fill="none" stroke="{G}" stroke-width="1.9" stroke-linecap="round"/><path d="M6.8 9.2 9 11.6M17.2 9.2 15 11.6" fill="none" stroke="{G}" stroke-width="1.9" stroke-linecap="round"/><g transform="rotate(-24 6.1 8.6)"><path d="M2.2 8.6a3.9 3.9 0 0 1 7.8 0z" fill="{G}"/></g><g transform="rotate(24 17.9 8.6)"><path d="M14.1 8.6a3.9 3.9 0 0 1 7.8 0z" fill="{G}"/></g><path d="M7.3 18.3 5.6 20.8M16.7 18.3l1.7 2.5" fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round"/><circle cx="12" cy="13.8" r="6.6" fill="{G}"/><circle cx="12" cy="13.8" r="5" fill="{D}"/><path d="M12 10.4v3.4l2.3 1.6" fill="none" stroke="{G}" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/><circle cx="12" cy="13.8" r="0.95" fill="{G}"/>',
	stopwatch: '<rect x="8.6" y="2" width="6.8" height="3.2" rx="1.5" fill="{G}"/><path d="M12 2.9v1.4" fill="none" stroke="{D}" stroke-width="1.4" stroke-linecap="round"/><rect x="11" y="4.8" width="2" height="2.6" fill="{G}"/><g transform="rotate(-45 17.4 8.4)"><rect x="15.4" y="7.3" width="4.2" height="2.2" rx="1.1" fill="{G}"/></g><circle cx="12" cy="13.8" r="7" fill="{G}"/><circle cx="12" cy="13.8" r="5.3" fill="{D}"/><path d="M12 10.6v3.2l2.2 1.5" fill="none" stroke="{G}" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/><circle cx="12" cy="13.8" r="0.9" fill="{G}"/>',
	timer: '<circle cx="12" cy="13" r="7.4" fill="{G}"/><path d="M12 13V5.6a7.4 7.4 0 0 1 7.4 7.4z" fill="{D}"/><circle cx="12" cy="13" r="1.5" fill="{D}"/><rect x="10.3" y="2.2" width="3.4" height="3.1" rx="1.1" fill="{G}"/><path d="M9.2 2.6h5.6" stroke="{G}" stroke-width="1.4" stroke-linecap="round"/>',
	world_clock: '<circle cx="10.3" cy="10.3" r="7.9" fill="{G}"/><g fill="none" stroke="{D}" stroke-width="1.5"><ellipse cx="10.3" cy="10.3" rx="3.5" ry="7.9"/><path d="M3.2 7.8q7.1 2.2 14.2 0M4.6 13.8q5.7 2 11.4 0"/></g><circle cx="16.8" cy="16.8" r="4.7" fill="{G}"/><circle cx="16.8" cy="16.8" r="3.5" fill="{D}"/><path d="M16.8 14.6v2.2l1.7 1.1" fill="none" stroke="{G}" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"/><circle cx="16.8" cy="16.8" r="0.75" fill="{G}"/>',
	up: '<path d="M4 12l1.41 1.41L11 7.83V20h2V7.83l5.58 5.59L20 12l-8-8-8 8z" fill="{G}"/>',
	pulse: '<path d="M16 6l2.29 2.29-4.88 4.88-4-4L2 16.59 3.41 18l6-6 4 4 6.3-6.29L22 12V6z" fill="{G}"/>',
	folder: '<rect x="8" y="2.8" width="10.5" height="12" rx="1.6" fill="{D}"/><path d="M3 7a2 2 0 0 1 2-2h3.2l2 2H19a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z" fill="{G}"/>',
	chart: '<rect x="2.8" y="20" width="18.4" height="1.9" rx="0.9" fill="{G}"/><g fill="{G}"><rect x="3.5" y="12" width="3.6" height="8.3" rx="1.2"/><rect x="10.2" y="6" width="3.6" height="14.3" rx="1.2"/><rect x="16.9" y="9" width="3.6" height="11.3" rx="1.2"/></g>',
	aeroplane: '<path d="M21 16v-2l-8-5V3.5a1.5 1.5 0 0 0-3 0V9l-8 5v2l8-2.5V19l-2 1.5V22l3.5-1 3.5 1v-1.5L13 19v-5.5z" fill="{G}"/>',
	chat: '<path d="M11 8.5h7A2.5 2.5 0 0 1 20.5 11v4A2.5 2.5 0 0 1 18 17.5h-1.2v3l-3.2-3H11A2.5 2.5 0 0 1 8.5 15v-4A2.5 2.5 0 0 1 11 8.5z" fill="{D}"/><path d="M6 3.5h8A2.5 2.5 0 0 1 16.5 6v4A2.5 2.5 0 0 1 14 12.5h-4.6L6.2 15.5v-3H6A2.5 2.5 0 0 1 3.5 10V6A2.5 2.5 0 0 1 6 3.5z" fill="{G}"/>',
	music: '<g fill="{G}"><circle cx="6.6" cy="17.4" r="2.7"/><circle cx="17.4" cy="15.4" r="2.7"/><rect x="7.8" y="4.2" width="1.8" height="13.2"/><rect x="18.6" y="2.2" width="1.8" height="13.2"/><rect x="7.8" y="4.2" width="12.6" height="2.3" rx="1.1"/></g>',
	microchip: '<g fill="{G}"><rect x="9.5" y="3" width="1.6" height="3"/><rect x="12.9" y="3" width="1.6" height="3"/><rect x="9.5" y="18" width="1.6" height="3"/><rect x="12.9" y="18" width="1.6" height="3"/><rect x="3" y="9.5" width="3" height="1.6"/><rect x="3" y="12.9" width="3" height="1.6"/><rect x="18" y="9.5" width="3" height="1.6"/><rect x="18" y="12.9" width="3" height="1.6"/><rect x="6" y="6" width="12" height="12" rx="2.4"/></g><rect x="9.4" y="9.4" width="5.2" height="5.2" rx="1.2" fill="{D}"/>',
	ticket: '<path d="M4.5 6.5h15a2 2 0 0 1 2 2v1.3a2.2 2.2 0 0 0 0 4.4v1.3a2 2 0 0 1-2 2h-15a2 2 0 0 1-2-2v-1.3a2.2 2.2 0 0 0 0-4.4V8.5a2 2 0 0 1 2-2z" fill="{G}"/><path d="M15.5 7.6v8.8" fill="none" stroke="{D}" stroke-width="1.7" stroke-dasharray="2 1.6" stroke-linecap="round"/><path d="M8.5 8.8l.9 2.2 2.3.1-1.8 1.4.6 2.3-2-1.3-2 1.3.6-2.3-1.8-1.4 2.3-.1z" fill="{D}"/>',
	cards: '<rect x="9.5" y="3.5" width="10" height="14.5" rx="2" fill="{G}"/><rect x="5" y="6" width="10" height="15" rx="2" fill="{G}" stroke="{D}" stroke-width="1.6"/>',
	piano: '<rect x="3" y="5" width="18" height="14" rx="2" fill="{G}"/><g stroke="{D}" stroke-width="0.6"><path d="M7.5 5v14M12 5v14M16.5 5v14"/></g><g fill="{D}"><rect x="6.1" y="5" width="2.3" height="8.6"/><rect x="10.6" y="5" width="2.3" height="8.6"/><rect x="15.1" y="5" width="2.3" height="8.6"/></g>',
	tetris: '<g fill="{G}"><rect x="2.8" y="5.5" width="5.6" height="5.6" rx="1"/><rect x="9.2" y="5.5" width="5.6" height="5.6" rx="1"/><rect x="15.6" y="5.5" width="5.6" height="5.6" rx="1"/><rect x="9.2" y="11.9" width="5.6" height="5.6" rx="1"/></g>',
	thumbsup: '<path d="M1 21h4V9H1v12zm22-11c0-1.1-.9-2-2-2h-6.31l.95-4.57.03-.32c0-.41-.17-.79-.44-1.06L14.17 1 7.59 7.59C7.22 7.95 7 8.45 7 9v10c0 1.1.9 2 2 2h9c.83 0 1.54-.5 1.84-1.22l3.02-7.05c.09-.23.14-.47.14-.73V10z" fill="{G}"/>',
	person: '<circle cx="12" cy="7.6" r="4.1" fill="{G}"/><path d="M4 20.5c0-4.2 3.6-6.9 8-6.9s8 2.7 8 6.9z" fill="{G}"/><path d="M12 13.6l1.7 2.3-1.7 4.6-1.7-4.6z" fill="{D}"/>',
	people_group: '<circle cx="8.6" cy="7.8" r="3.1" fill="{G}"/><path d="M3 19.5c0-3.3 2.5-5.4 5.6-5.4s5.6 2.1 5.6 5.4z" fill="{G}"/><circle cx="16.4" cy="8.8" r="2.6" fill="{G}"/><path d="M13.4 19.5c0-2.7 1.5-4.5 3.6-4.5 2.3 0 4 1.8 4 4.5z" fill="{G}"/>',
	assistant: '<path d="M4.6 12.8C4.6 7.2 7.6 3.4 12 3.4c4.4 0 7.4 3.8 7.4 9.4" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round"/><circle cx="12" cy="12.2" r="5.9" fill="{G}"/><rect x="2.9" y="10.6" width="3.7" height="5.9" rx="1.85" fill="{G}"/><rect x="17.4" y="10.6" width="3.7" height="5.9" rx="1.85" fill="{G}"/><path d="M19.6 15.8c-.2 1.9-1.5 3-3.5 3.1" fill="none" stroke="{G}" stroke-width="2.3" stroke-linecap="round"/><circle cx="15.7" cy="19" r="1.45" fill="{G}"/><circle cx="10" cy="11.6" r="1.3" fill="{D}"/><circle cx="14" cy="11.6" r="1.3" fill="{D}"/><path d="M10 14q2 1.7 4 0" fill="none" stroke="{D}" stroke-width="1.7" stroke-linecap="round"/>',
	// the Guess-the-gaps button: a baseball cap, front on (the hand-drawn picture
	// it falls back to is a blue cap wearing a badge)
	cap: '<path d="M4 15.4C4 10 7.4 5.8 12 5.8c4.6 0 8 4.2 8 9.6z" fill="{G}"/><path d="M4.5 15.4h15c-.2 1.9-1.6 3.3-3.8 4-2.6.8-5.4.8-8 0-2.2-.7-3.6-2.1-3.8-4z" fill="{G}"/><path d="M5.5 15.4h13" fill="none" stroke="{D}" stroke-width="1.7" stroke-linecap="round"/><path d="M12 8.2C9 9.8 7.6 12.1 7.4 15.2M12 8.2c3 1.6 4.4 3.9 4.6 7" fill="none" stroke="{D}" stroke-width="1.8" stroke-linecap="round"/><circle cx="12" cy="7.2" r="1.15" fill="{D}"/>',
	warehouse: '<path d="M3 20V9.6L12 4l9 5.6V20z" fill="{G}"/><rect x="9.4" y="13.6" width="5.2" height="6.4" fill="{D}"/>',
	shop: '<path d="M20 4H4v2h16V4zm1 10v-2l-1-5H4l-1 5v2h1v6h10v-6h4v6h2v-6h1zm-9 4H6v-4h6v4z" fill="{G}"/>',
	house: '<path d="M10 20v-6h4v6h5v-8h3L12 3 2 12h3v8z" fill="{G}"/>',
	calendar: '<path d="M17 12h-5v5h5v-5zM16 1v2H8V1H6v2H5c-1.11 0-1.99.9-1.99 2L3 19c0 1.1.89 2 2 2h14c1.1 0 2-.9 2-2V5c0-1.1-.9-2-2-2h-1V1h-2zm3 18H5V8h14v11z" fill="{G}"/>',
	blocked: '<path d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zM4 12c0-4.42 3.58-8 8-8 1.85 0 3.55.63 4.9 1.69L5.69 16.9C4.63 15.55 4 13.85 4 12zm8 8c-1.85 0-3.55-.63-4.9-1.69L18.31 7.1C19.37 8.45 20 10.15 20 12c0 4.42-3.58 8-8 8z" fill="{G}"/>',
	moon: '<path d="M20.2 14.8A8.6 8.6 0 1 1 9.2 3.8a6.9 6.9 0 0 0 11 11z" fill="{G}"/>',
	// --- the start menu's category rail: a toolbox, a gamepad, a briefcase
	// and a layered stack; media wears its own clapperboard ---
	accessories: '<g transform="rotate(32 12 12)"><path d="M10.9 2.4h2.2l-.4 3.8h-1.4z" fill="{G}"/><rect x="11.25" y="6.2" width="1.5" height="4.8" fill="{G}"/><rect x="10.1" y="11" width="3.8" height="9.2" rx="1.9" fill="{G}"/><path d="M10.9 14h2.2M10.9 16.4h2.2M10.9 18.8h2.2" fill="none" stroke="{D}" stroke-width="1.5" stroke-linecap="round"/></g><g transform="rotate(-32 12 12)"><circle cx="12" cy="5.6" r="3.3" fill="{G}"/><path d="M10.9 2.5h2.2l-.7 3.4h-.8z" fill="{D}"/><rect x="10.75" y="8.2" width="2.5" height="12" rx="1.25" fill="{G}"/><circle cx="12" cy="18.6" r="0.95" fill="{D}"/></g>',
	games: '<rect x="2.5" y="7.5" width="19" height="9.5" rx="4.75" fill="{G}"/><rect x="5.9" y="11.3" width="1.6" height="4.6" rx="0.8" fill="{D}"/><rect x="4.4" y="12.8" width="4.6" height="1.6" rx="0.8" fill="{D}"/><circle cx="16" cy="11.4" r="1.5" fill="{D}"/><circle cx="18.7" cy="13.7" r="1.5" fill="{D}"/>',
	business: '<rect x="2.5" y="7" width="19" height="13" rx="2.4" fill="{G}"/><path d="M8.6 7V5.6a2 2 0 0 1 2-2h2.8a2 2 0 0 1 2 2V7" fill="none" stroke="{G}" stroke-width="1.7"/><rect x="10.5" y="11.6" width="3" height="3.4" rx="1" fill="{D}"/><path d="M2.5 12.7h19" fill="none" stroke="{D}" stroke-width="1.1"/>',
	system: '<path d="M12 3 3.2 7.5 12 12l8.8-4.5z" fill="{G}"/><path d="M3.2 11.4 12 15.9l8.8-4.5" fill="none" stroke="{G}" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/><path d="M3.2 15.3 12 19.8l8.8-4.5" fill="none" stroke="{G}" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>',
	// the appointment row's three group buttons: a clapperboard, an ellipsis
	// and a linked pair
	media: '<rect x="3" y="8.6" width="18" height="11" rx="2" fill="{G}"/><path d="M3.7 8.6 4.9 4.4h15.9l-1.2 4.2z" fill="{G}"/><g fill="{D}"><path d="M6.2 8.6 7.4 4.4h2.6L8.8 8.6z"/><path d="M11.4 8.6 12.6 4.4h2.6l-1.2 4.2z"/><path d="M16.6 8.6 17.8 4.4h2.6l-1.2 4.2z"/></g>',
	extra: '<rect x="2.5" y="8.8" width="19" height="6.4" rx="3.2" fill="{G}"/><g fill="{D}"><circle cx="7.2" cy="12" r="1.35"/><circle cx="12" cy="12" r="1.35"/><circle cx="16.8" cy="12" r="1.35"/></g>',
	connect: '<rect x="2.6" y="8.3" width="10.6" height="7.4" rx="3.7" fill="none" stroke="{G}" stroke-width="2.3"/><rect x="10.8" y="8.3" width="10.6" height="7.4" rx="3.7" fill="none" stroke="{G}" stroke-width="2.3"/>',
	// --- window chrome: the controls window_maker hangs on every title bar ---
	window_minimize: '<rect x="5.5" y="15.8" width="13" height="3.4" rx="1.7" fill="{G}"/>',
	window_restore: '<path d="M10 5.5h5.5a2 2 0 0 1 2 2V13" fill="none" stroke="{G}" stroke-width="2.5" stroke-linecap="round"/><rect x="6" y="9" width="9.5" height="9.5" rx="1.6" fill="none" stroke="{G}" stroke-width="2.5"/>',
	window_maximize: '<rect x="5.5" y="5.5" width="13" height="13" rx="1.8" fill="none" stroke="{G}" stroke-width="2.5"/>',
	window_close: '<path d="M6.8 6.8 17.2 17.2M17.2 6.8 6.8 17.2" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round"/>',
	// the whole glass: a double-headed diagonal arrow goes out to it, and a pair
	// of arrows pointing at each other comes back from the top right corner
	window_full_viewport: '<path d="M6.5 17.5 17.5 6.5" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round"/><path d="M12.4 5.4h6.2v6.2" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/><path d="M11.6 18.6H5.4v-6.2" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/>',
	window_full_viewport_exit: '<path d="M19.5 4.5 14 10" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round"/><path d="M14 10l-1.2 1.2" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round"/><path d="M12.8 6v5.2h5.2" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/><path d="M4.5 19.5 10 14" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round"/><path d="M10 14l1.2-1.2" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round"/><path d="M11.2 18v-5.2H6" fill="none" stroke="{G}" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>',
	// always on top: a window lifted above the others, with the arrow that says
	// it stays there
	window_always_on_top: '<rect x="3.8" y="9.4" width="16.4" height="11.1" rx="2" fill="{G}"/><path d="M6.5 15h11" fill="none" stroke="{D}" stroke-width="1.7" stroke-linecap="round"/><circle cx="17.8" cy="12" r="1" fill="{D}"/><path d="M10.7 9.8h2.6L12 13.2z" fill="{G}" stroke="{D}" stroke-width="1.5" stroke-linejoin="round"/><rect x="10.6" y="8.4" width="2.8" height="1.8" rx="0.9" fill="{G}"/><circle cx="12" cy="6.2" r="2.9" fill="{G}"/><circle cx="12" cy="6.2" r="0.95" fill="{D}"/>',
	// --- the paperwork family: the store's documents are asked for by their
	// own names, and a bill, a discount and a return each want a shape of
	// their own rather than borrowing one ---
	invoice: '<rect x="4.6" y="2.4" width="14.8" height="19.2" rx="1.8" fill="{G}"/><path d="M7.4 6.8h9.2M7.4 9.9h6" fill="none" stroke="{D}" stroke-width="2" stroke-linecap="round"/><circle cx="14.8" cy="15.7" r="5" fill="{D}"/><path d="M14.8 12.9v5.6" fill="none" stroke="{G}" stroke-width="1.8" stroke-linecap="round"/><path d="M16.8 14.3c-.5-.6-1.1-.9-1.9-.9-1 0-1.7.6-1.7 1.4 0 .9.9 1.2 2 1.4 1.1.2 1.9.6 1.9 1.5 0 .9-.8 1.4-1.8 1.4-.8 0-1.5-.4-2-1" fill="none" stroke="{G}" stroke-width="1.7" stroke-linecap="round"/>',
	percent: '<circle cx="12" cy="12" r="9" fill="{G}"/><path d="M8.4 15.6 15.6 8.4" fill="none" stroke="{D}" stroke-width="1.8" stroke-linecap="round"/><circle cx="8.6" cy="8.6" r="1.9" fill="{D}"/><circle cx="15.4" cy="15.4" r="1.9" fill="{D}"/>',
	return_arrow: '<path d="M14.6 7H8.9a5.4 5.4 0 0 0 0 10.8H21" fill="none" stroke="{G}" stroke-width="2.4" stroke-linecap="round"/><path d="M9.2 3.6 4.8 7l4.4 3.4z" fill="{G}"/>',
	assign: '<circle cx="9.4" cy="8" r="3.5" fill="{G}"/><path d="M3.2 19.8c0-3.3 2.8-5.6 6.2-5.6s6.2 2.3 6.2 5.6z" fill="{G}"/><path d="M15.6 12.4h5.8m0 0-2.5-2.5m2.5 2.5-2.5 2.5" fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>',
	beacon: '<circle cx="12" cy="12.6" r="2.9" fill="{G}"/><path d="M6.4 7a8.4 8.4 0 0 0 0 11.2M17.6 7a8.4 8.4 0 0 1 0 11.2" fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round"/><path d="M3.6 4.2a12.4 12.4 0 0 0 0 16.8M20.4 4.2a12.4 12.4 0 0 1 0 16.8" fill="none" stroke="{G}" stroke-width="1.6" stroke-linecap="round"/>',
	intelligence: '<circle cx="5.5" cy="12" r="2.6" fill="{G}"/><circle cx="18.5" cy="6.5" r="2.6" fill="{G}"/><circle cx="18.5" cy="17.5" r="2.6" fill="{G}"/><path d="M7.8 10.9 16.3 7.2M7.8 13.1l8.5 3.7" fill="none" stroke="{G}" stroke-width="2" stroke-linecap="round"/><circle cx="12" cy="12" r="3.1" fill="{G}"/><circle cx="12" cy="12" r="1.2" fill="{D}"/>',
	reset: '<path d="M4.5 12a7.5 7.5 0 1 0 2.2-5.3" fill="none" stroke="{G}" stroke-width="2.2" stroke-linecap="round"/><path d="M4 3.5v5h5z" fill="{G}"/>',
};

// --- pseudonym icon name -> glyph ---------------------------------------------
const ICONS = {
	'Froggoli': 'frog',
	'Mr. Sun': 'sun',
	'headphones': 'headphones',
	'keyboard': 'keyboard',
	'calculator': 'calculator',
	'bell': 'bell',
	'windows': 'terminal',
	'heart': 'heart',
	'record': 'record',
	'love letter': 'pencil',
	'play': 'play',
	'prev': 'prev',
	'next': 'next',
	'stop': 'stop',
	'Mr. President': 'president',
	'mailbox': 'mailbox',
	'usual_button': 'check',
	'camera': 'camera',
	'eye': 'eye',
	'marker': 'marker',
	'monitor': 'monitor',
	'microphone': 'mic',
	'renew': 'renew',
	'cancel_button': 'x',
	'telephone line': 'telephone',
	'delay_button': 'hourglass',
	'register': 'receipt',
	'cake': 'cake',
	'inventory': 'box',
	'upload': 'upload',
	'badge': 'badge',
	'key': 'key',
	'diskette': 'diskette',
	'gallery': 'image',
	'exit': 'exit',
	'mixer': 'sliders',
	'equalizer': 'equalizer',
	'cash': 'dollar',
	'pause': 'pause',
	'detour': 'detour',
	'code': 'code',
	'phone_sms': 'phone_sms',
	'envelope': 'envelope',
	'flatbed': 'scanner',
	'feeder': 'feeder',
	'scraper': 'scraper',
	'wrench': 'wrench',
	'web_button': 'globe',
	'pointer': 'cursor',
	'eyepointer': 'eyepointer',
	'measures': 'ruler',
	'checkmark': 'check',
	'gear': 'gear',
	'spreadsheet': 'spreadsheet',
	'list': 'list',
	'wiki': 'book',
	'camera_back': 'photo_camera',
	'camera_front': 'photo_camera_front',
	// the same pictures reached through their hand-drawn file names, so
	// icon_for() finds the set's face for the start menu and the phone app too
	'camera back': 'photo_camera',
	'camera front': 'photo_camera_front',
	'phone': 'phone',
	'question mark': 'question',
	'paperclip': 'paperclip',
	'speaker': 'speaker',
	'public': 'globe',
	'enc_button': 'lock',
	'on': 'toggle_on',
	'off': 'toggle_off',
	'burger': 'burger',
	'edit': 'pencil',
	'trash': 'trash',
	'note': 'note',
	// --- app / start-menu icons (named by the source file's basename) ---
	'logo3': 'apps',
	'new sun': 'clock',
	// the Clock app and its four faces, reached by the names the app and the
	// taskbar menu use for their buttons
	'clock': 'clock',
	'alarm': 'alarm',
	'stopwatch': 'stopwatch',
	'timer': 'timer',
	'world_clock': 'world_clock',
	'road ahead': 'up',
	'nonsense': 'hourglass',
	'water': 'pulse',
	// the desk's fixed Computer place, the one picture every set lacked
	'computer': 'computer',
	'folder': 'folder',
	'chart': 'chart',
	'aeroplane': 'aeroplane',
	'strawbeery': 'chat',
	'music': 'music',
	'microchip': 'microchip',
	'ticket': 'ticket',
	'cards': 'cards',
	'piano': 'piano',
	'stop sign': 'stop',
	'tetris': 'tetris',
	'handbook': 'book',
	'speech to text': 'mic',
	'nightlight': 'moon',
	'good': 'thumbsup',
	'vendor': 'person',
	'people': 'people_group',
	'manufacturer': 'warehouse',
	'shop': 'shop',
	'home': 'house',
	'appts': 'calendar',
	'ne pas': 'blocked',
	'up': 'up',
	'padlock unlock': 'unlock',
	'Pillow': 'pillow',
	'cdrom': 'disc',
	'information': 'info',
	'shuffle': 'shuffle',
	'repeat': 'repeat',
	'green screen': 'fullscreen',
	'back': 'prev',
	'forward': 'next',
	'plus': 'plus',
	'start': 'marker_start',
	'end': 'marker_end',
	'jog wheel': 'jog_wheel',
	'ruler': 'ruler',
	'button_pressed_ruby_red': 'button_on',
	'button_depressed_ruby_red': 'button_off',
	'left arrow': 'prev',
	'right arrow': 'next',
	'file': 'note',
	'metronome': 'metronome',
	'automate everything': 'wand',
	'assistant': 'assistant',
	'now': 'live',
	// the two hand-drawn pictures the sets never had: the Guess-the-gaps cap and
	// the Guide's configure button, which reads as the gear every settings control
	// wears
	'hat': 'cap',
	'set_button': 'gear',
	'the bird': 'bird',
	'logo2': 'power',
	'bullseye': 'bullseye',
	'padlock': 'lock',
	// the sealed-file fallback in Folders (/images/make believe/lock.png)
	'lock': 'lock',
	// --- studio instrument / control artwork ---
	'jtune': 'pedal',
	'compressionX': 'pedal',
	'distorjawn': 'pedal',
	'delayed': 'pedal',
	'reverb2': 'pedal',
	'synth': 'pedal',
	'pedal_harmonizer': 'pedal',
	'pedal_de_esser': 'pedal',
	'pedal_modulator': 'pedal',
	'pedal_pitch_shift': 'pedal',
	'pedal_gate': 'pedal',
	'pedal_slider': 'pedal',
	'pedal_overdrive': 'pedal',
	'pedal_wah': 'pedal',
	'pedal_chorus': 'pedal',
	'pedal_vibrato': 'pedal',
	'cord': 'cord',
	'jack': 'jack',
	'slider': 'groove',
	'slider2': 'groove',
	'led_brass': 'led',
	'led_bronze': 'led',
	'led_silver': 'led',
	'solo': 'solo',
	'mute': 'mute',
	'plugged_in': 'plugged_in',
	'mark': 'marker',
	'jog wheel tye dye': 'jog_wheel',
	'down': 'down',
	'explosion': 'explosion',
	'crown': 'crown',
	'add': 'plus',
	'view': 'eye',
	'I': 'info',
	'padlock dial': 'lock',
	'padlock lock': 'lock',
	'supplier': 'person',
	'adopt': 'download',
	'black level': 'contrast',
	'christmas': 'gift',
	'clothesline': 'clothesline',
	'contrast': 'contrast',
	'crop': 'crop',
	'doctor': 'doctor',
	'download': 'download',
	'duplicate': 'duplicate',
	'eat': 'eat',
	'fill': 'fill',
	'gps': 'pin',
	'search_button': 'magnifier',
	'tunnel': 'tunnel',
	'palette': 'palette',
	'server': 'server',
	'share': 'share',
	'sharpen': 'sharpen',
	'title': 'title',
	'vacuum': 'vacuum',
	'WelcomeLogo': 'welcome',
	'backspace': 'backspace',
	'bad': 'thumbsdown',
	'blur': 'blur',
	'brightness': 'brightness',
	// --- pos / placeholder types (main_icon_maker fallbacks) ---
	'account': 'wallet',
	'action': 'bolt',
	'category': 'tag',
	'subcategory': 'tag',
	'club': 'users',
	'community': 'users',
	'team': 'users',
	'corporation': 'building',
	'government': 'building',
	'institution': 'building',
	'customer': 'person',
	'person': 'person',
	'equipment': 'wrench',
	'event': 'calendar',
	'feel': 'heart',
	'idea': 'bulb',
	'media': 'media',
	'model': 'box',
	'product': 'box',
	'thing': 'box',
	'option': 'sliders',
	'place': 'pin',
	'project': 'clipboard',
	'service': 'headphones',
	'thought': 'thought',
	'video': 'film',
	'knob_aqua_logo': 'knob',
	'knob_blue': 'knob',
	'knob_cyan': 'knob',
	'knob_fire_j': 'knob',
	'knob_green': 'knob',
	'knob_green_rounded': 'knob',
	'knob_grey_plain': 'knob',
	'knob_navy': 'knob',
	'knob_orange_grower': 'knob',
	'knob_orange': 'knob',
	'knob_pink': 'knob',
	'knob_red_numbered': 'knob',
	'knob_red': 'knob',
	'knob_star_trek': 'knob',
	'knob_teal_rounded': 'knob',
	'knob_white': 'knob',
	'knob_yellow': 'knob',
	// --- the start menu's category rail; media already has its icon (the
	// clapperboard the appointment row's group button shares) ---
	'accessories': 'accessories',
	'games': 'games',
	'business': 'business',
	'system': 'system',
	// window chrome, asked for by name from window_maker
	'minimize': 'window_minimize',
	'restore': 'window_restore',
	'maximize': 'window_maximize',
	'close': 'window_close',
	'fullview': 'window_full_viewport',
	'fullview_exit': 'window_full_viewport_exit',
	'ontop': 'window_always_on_top',
	// the appointment row's three group buttons
	'extra': 'extra',
	'connect': 'connect',
	// --- the store's paperwork: the appointment header asks for an icon by the
	// appointment's own type, so each document type carries a name of its own ---
	'quote': 'tag',
	'invoice': 'invoice',
	'receipt': 'receipt',
	'sale': 'percent',
	'order': 'clipboard',
	'return': 'return_arrow',
	// --- the other types without a pseudonym to wear ---
	'assign': 'assign',
	'beacon': 'beacon',
	'encrypt': 'lock',
	'reset': 'reset',
	'software': 'apps',
	'info': 'info',
	// --- the taskbar widgets and the last hand-drawn pictures that had no
	// tile. Each is reached by its source basename (icon_for/icon_path, or a
	// widget's own img), so the chosen set can now dress it. The network
	// widget's hand-drawn signal arcs are the beacon; the workspaces stack and
	// the Clock's sessions borrow the layered system and the app grid; a face
	// is the person; a fingerprint stands for the biometric key.
	'desktop': 'monitor',
	'network': 'beacon',
	'notifications': 'bell',
	'power': 'power',
	'sound': 'speaker',
	'workspaces': 'system',
	'star': 'president',
	'face': 'person',
	'fingerprint': 'key',
	'wallet': 'wallet',
	'routing': 'detour',
	'sessions': 'apps',
	'intelligence': 'intelligence',
};

// --- styles --------------------------------------------------------------------
// Each style: render(hue, innerGlyphMarkup) -> full <svg> string.
// `inner` already has {G}/{D} resolved to the style's glyph/detail colours.
const wrapAt = (inner, scale) => '<g transform="translate(' + (256 - 12 * scale) + ',' + (256 - 12 * scale) + ') scale(' + scale + ')">' + inner + '</g>';
const wrap = inner => wrapAt(inner, 11);
// paint an offset translucent silhouette first, then the glyph, for a cheap
// drop shadow that needs no filters (the loud sets lean on big glyphs)
function glyphWithShadow(inner, scale, g, d, shadow, dx, dy) {
	return '<g transform="translate(' + dx + ',' + dy + ')">' + wrapAt(sub(inner, shadow, shadow), scale) + '</g>'
		+ wrapAt(sub(inner, g, d), scale);
}
// a point at radius r from the tile centre, deg degrees clockwise from the top
function polar(r, deg) {
	const a = deg * Math.PI / 180;
	return (256 + r * Math.sin(a)).toFixed(1) + ' ' + (256 - r * Math.cos(a)).toFixed(1);
}

function frame(fill, opts) {
	opts = opts || {};
	const stroke = opts.stroke ? ' stroke="' + opts.stroke + '" stroke-width="' + (opts.sw || 4) + '"' : '';
	const rx = opts.rx == null ? 96 : opts.rx;
	const inset = opts.inset == null ? 48 : opts.inset;
	const w = 512 - inset * 2;
	return '<rect x="' + inset + '" y="' + inset + '" width="' + w + '" height="' + w + '" rx="' + rx + '" fill="' + fill + '"' + stroke + '/>';
}

// Hues 15..210 (orange through cyan-blue) carry far more luminance at a given
// lightness than red/blue/purple, so a white or pale glyph on them needs a
// deeper plate to stay legible. hiLumDrop(h, drop) is the extra lightness to
// subtract in that sector; outside it a style's own lightness stands, which
// keeps each plate's character for the hues that already contrast.
const hiLumDrop = (h, drop) => {
	const hh = ((h % 360) + 360) % 360;
	return (hh >= 15 && hh <= 210) ? drop : 0;
};

// The inverse for neon: saturated blue/violet carries so little luminance at
// a vivid lightness that hue 240 on the near-black plate fell below 3:1 (the
// dark cut at 56% sat100 measured 2.55:1). neonBoost adds back up to `boost`
// lightness in a triangle peaking at 240 and reaching zero at 190 and 290 -
// exactly the hues that need it - so yellow/green/red keep the base lightness
// and stay saturated instead of washing toward pastel.
const neonBoost = (h, boost) => {
	const hh = ((h % 360) + 360) % 360;
	const f = 1 - Math.abs(hh - 240) / 50;
	return f > 0 ? boost * f : 0;
};

// --- jog wheels ----------------------------------------------------------------
// The two jog-wheel pictures are round controls, not square buttons. They are
// drawn as a full-bleed disc in the set's own palette - rim, grip notches,
// grooves, a hub and an off-centre marker that makes a scrub read as a turn -
// and the players clip them to a circle. Drawing them here (rather than leaving
// the hand-drawn PNGs in place) is what lets the music player and the studio
// follow the chosen set like every other control.
function jogWheel(h, is_dark, opts) {
	const o = opts || {};
	const disc = o.disc == null ? 244 : o.disc;
	const faceR = o.faceR == null ? 200 : o.faceR;
	const detail = o.detail || '#ffffff';
	let defs = o.defs || '';
	defs += '<clipPath id="jogDisc"><circle cx="256" cy="256" r="' + disc + '"/></clipPath>'
		+ '<clipPath id="jogFace"><circle cx="256" cy="256" r="' + faceR + '"/></clipPath>';
	let body = '';
	if (o.shadow) {
		body += '<circle cx="' + (256 + o.shadow[0]) + '" cy="' + (256 + o.shadow[1]) + '" r="' + disc + '" fill="' + o.shadow[2] + '"/>';
	}
	body += '<circle cx="256" cy="256" r="' + disc + '" fill="' + (o.rim || 'none') + '"'
		+ (o.rimEdge ? ' stroke="' + o.rimEdge + '" stroke-width="' + (o.rimWidth || 8) + '"' : '') + '/>';
	if (o.rimArt) { body += '<g clip-path="url(#jogDisc)">' + o.rimArt + '</g>'; }
	if (o.notches !== false) {
		for (let i = 0; i < 24; i++) {
			body += '<path d="M' + polar(disc - 2, i * 15) + ' L' + polar(faceR + 6, i * 15) + '" fill="none" stroke="' + detail
				+ '" stroke-width="' + (o.notchWidth || 7) + '" stroke-linecap="round" opacity="' + (o.notchOpacity || 0.5) + '"/>';
		}
	}
	body += '<circle cx="256" cy="256" r="' + faceR + '" fill="' + (o.face || 'none') + '"'
		+ (o.faceEdge ? ' stroke="' + o.faceEdge + '" stroke-width="' + (o.faceWidth || 5) + '"' : '') + '/>';
	if (o.faceArt) { body += '<g clip-path="url(#jogFace)">' + o.faceArt + '</g>'; }
	if (o.grooves !== false) {
		const rings = o.grooves || [faceR * 0.88, faceR * 0.77, faceR * 0.66];
		rings.forEach(r => {
			body += '<circle cx="256" cy="256" r="' + r.toFixed(1) + '" fill="none" stroke="' + detail
				+ '" stroke-width="' + (o.grooveWidth || 3) + '" opacity="' + (o.grooveOpacity || 0.22) + '"/>';
		});
	}
	const hubR = o.hubR == null ? 72 : o.hubR;
	body += '<circle cx="256" cy="256" r="' + hubR + '" fill="' + (o.hub || detail) + '"'
		+ (o.hubEdge ? ' stroke="' + o.hubEdge + '" stroke-width="' + (o.hubWidth || 5) + '"' : '') + '/>';
	body += '<circle cx="256" cy="256" r="' + (hubR * 0.64).toFixed(1) + '" fill="none" stroke="' + detail
		+ '" stroke-width="' + (o.hubGrooveWidth || 3) + '" opacity="0.4"/>';
	if (o.cap !== false) { body += '<circle cx="256" cy="256" r="' + (o.capR || 20) + '" fill="' + (o.cap || detail) + '"/>'; }
	if (o.markerMarkup) {
		body += o.markerMarkup;
	}
	else {
		body += '<circle cx="256" cy="' + (256 - faceR * 0.76).toFixed(1) + '" r="' + (o.markerR || 15) + '" fill="' + (o.marker || detail) + '"/>';
	}
	if (o.after) { body += o.after; }
	if (o.glow) { body = '<g filter="url(#jogGlow)">' + body + '</g>'; }
	return svgWrap(defs + body);
}

// One wheel per style, built from the same colours the style uses for its tiles.
const JOG_WHEELS = {
	cartoon: (h, is_dark) => jogWheel(h, is_dark, {
		rim: hsl(h, 0.85, is_dark ? 0.24 : 0.63 - hiLumDrop(h, 0.28)),
		rimEdge: is_dark ? hsl(h, 0.5, 0.42) : '#1b1b1b', rimWidth: 16,
		face: is_dark ? hsl(h, 0.3, 0.95) : '#ffffff',
		faceEdge: '#1b1b1b', faceWidth: 8,
		detail: is_dark ? 'rgba(0,0,0,0.5)' : 'rgba(0,0,0,0.35)',
		hub: hsl(h, 0.85, is_dark ? 0.24 : 0.63 - hiLumDrop(h, 0.28)), hubEdge: '#1b1b1b', hubWidth: 8,
		marker: hsl(h, 0.95, is_dark ? 0.55 : 0.35),
		notchWidth: 9, notchOpacity: 0.8, grooveOpacity: 0.35,
	}),
	dark: (h, is_dark) => {
		const top = hsl(h, 0.22, is_dark ? 0.18 : 0.24), bot = hsl(h, 0.2, is_dark ? 0.1 : 0.14);
		return jogWheel(h, is_dark, {
			defs: '<defs><linearGradient id="jogBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>',
			rim: 'url(#jogBg)',
			rimEdge: hsl(h, 0.25, is_dark ? 0.32 : 0.38), rimWidth: 5,
			face: hsl(h, 0.22, is_dark ? 0.12 : 0.17),
			faceEdge: hsl(h, 0.25, is_dark ? 0.3 : 0.36), faceWidth: 4,
			detail: hsl(h, 0.25, 0.9),
			hub: hsl(h, 0.2, is_dark ? 0.2 : 0.26), hubEdge: hsl(h, 0.25, 0.9), hubWidth: 4,
			marker: hsl(h, 0.9, is_dark ? 0.6 : 0.66), notchOpacity: 0.35, grooveOpacity: 0.2,
		});
	},
	light: (h, is_dark) => jogWheel(h, is_dark, {
		rim: is_dark ? hsl(h, 0.38, 0.22) : hsl(h, 0.5, 0.96),
		rimEdge: is_dark ? hsl(h, 0.4, 0.42) : hsl(h, 0.4, 0.74), rimWidth: 6,
		face: is_dark ? hsl(h, 0.3, 0.16) : '#ffffff',
		faceEdge: is_dark ? hsl(h, 0.4, 0.42) : hsl(h, 0.4, 0.74), faceWidth: 5,
		detail: is_dark ? hsl(h, 0.45, 0.9) : hsl(h, 0.45, 0.3),
		hub: is_dark ? hsl(h, 0.38, 0.27) : hsl(h, 0.5, 0.9), hubEdge: is_dark ? hsl(h, 0.4, 0.42) : hsl(h, 0.4, 0.74), hubWidth: 4,
		marker: hsl(h, 0.7, is_dark ? 0.55 : 0.45), notchOpacity: 0.35,
	}),
	outline: (h, is_dark) => jogWheel(h, is_dark, {
		rim: 'none', rimEdge: hsl(h, 0.62, is_dark ? 0.78 : 0.34), rimWidth: 9,
		face: 'none', faceEdge: hsl(h, 0.62, is_dark ? 0.78 : 0.34), faceWidth: 6,
		detail: hsl(h, 0.7, is_dark ? 0.54 : 0.62),
		hub: 'none', hubEdge: hsl(h, 0.7, is_dark ? 0.6 : 0.42), hubWidth: 6,
		cap: hsl(h, 0.7, is_dark ? 0.6 : 0.42),
		marker: hsl(h, 0.8, is_dark ? 0.6 : 0.45), notchOpacity: 0.9, grooveOpacity: 0.55,
	}),
	windows: (h, is_dark) => {
		const top = hsl(h, 0.66, is_dark ? 0.32 : 0.58 - hiLumDrop(h, 0.20)), bot = hsl(h, 0.68, is_dark ? 0.18 : 0.42 - hiLumDrop(h, 0.10));
		return jogWheel(h, is_dark, {
			defs: '<defs><linearGradient id="jogBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>',
			rim: 'url(#jogBg)',
			rimEdge: is_dark ? 'rgba(255,255,255,0.28)' : 'rgba(255,255,255,0.35)', rimWidth: 3,
			face: is_dark ? 'rgba(0,0,0,0.18)' : 'rgba(255,255,255,0.18)',
			detail: '#ffffff', hub: 'rgba(255,255,255,0.22)', hubEdge: 'rgba(255,255,255,0.6)', hubWidth: 3,
			marker: '#ffffff', notchOpacity: 0.35,
		});
	},
	mac: (h, is_dark) => {
		const top = hsl(h, 0.78, is_dark ? 0.36 - hiLumDrop(h, 0.05) : 0.68 - hiLumDrop(h, 0.32)), bot = hsl(h, 0.82, is_dark ? 0.2 : 0.46 - hiLumDrop(h, 0.11));
		const defs = '<defs><linearGradient id="jogBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient>'
			+ '<linearGradient id="jogSheen" x1="0" y1="0" x2="0.4" y2="1"><stop offset="0" stop-color="rgba(255,255,255,' + (is_dark ? '0.16' : '0.32') + ')"/><stop offset="0.55" stop-color="rgba(255,255,255,' + (is_dark ? '0.05' : '0.06') + ')"/><stop offset="1" stop-color="rgba(255,255,255,0)"/></linearGradient></defs>';
		const sheen = '<path d="M-40 540 L232 -40 L342 -40 L70 540 Z" fill="url(#jogSheen)"/>';
		return jogWheel(h, is_dark, {
			defs, rim: 'url(#jogBg)', rimArt: sheen,
			rimEdge: 'rgba(255,255,255,' + (is_dark ? 0.32 : 0.5) + ')', rimWidth: 3,
			face: 'rgba(0,0,0,0.08)', faceArt: sheen, faceEdge: 'rgba(255,255,255,0.3)', faceWidth: 3,
			detail: '#ffffff', hub: 'rgba(255,255,255,0.22)', hubEdge: 'rgba(255,255,255,0.6)', hubWidth: 3,
			marker: '#ffffff', notchOpacity: 0.35,
		});
	},
	gnome: (h, is_dark) => {
		const top = hsl(h, 0.34, is_dark ? 0.22 : 0.93), bot = hsl(h, 0.4, is_dark ? 0.13 : 0.8);
		return jogWheel(h, is_dark, {
			defs: '<defs><linearGradient id="jogBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>',
			rim: 'url(#jogBg)',
			rimEdge: is_dark ? 'rgba(255,255,255,0.22)' : 'rgba(0,0,0,0.2)', rimWidth: 3,
			face: is_dark ? hsl(h, 0.3, 0.18) : 'rgba(255,255,255,0.55)',
			faceEdge: is_dark ? 'rgba(255,255,255,0.16)' : 'rgba(0,0,0,0.1)', faceWidth: 3,
			detail: is_dark ? hsl(h, 0.5, 0.86) : hsl(h, 0.6, 0.22),
			hub: is_dark ? hsl(h, 0.34, 0.3) : 'rgba(255,255,255,0.7)',
			hubEdge: is_dark ? hsl(h, 0.5, 0.86) : hsl(h, 0.6, 0.22), hubWidth: 4,
			marker: is_dark ? hsl(h, 0.6, 0.7) : hsl(h, 0.7, 0.32), notchOpacity: 0.3,
		});
	},
	neon: (h, is_dark) => jogWheel(h, is_dark, {
		defs: '<defs><filter id="jogGlow" x="-40%" y="-40%" width="180%" height="180%"><feGaussianBlur stdDeviation="7" result="b"/><feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter></defs>',
		rim: is_dark ? '#07090d' : '#0c0f14',
		rimEdge: hsl(h, 1, is_dark ? 0.5 : 0.6), rimWidth: 4,
		face: is_dark ? '#07090d' : '#0c0f14',
		faceEdge: hsl(h, 1, is_dark ? 0.5 : 0.6), faceWidth: 3,
		detail: hsl(h, 1, (is_dark ? 0.56 : 0.62) + neonBoost(h, is_dark ? 0.12 : 0.08)),
		hub: is_dark ? '#07090d' : '#0c0f14', hubEdge: hsl(h, 1, is_dark ? 0.5 : 0.6), hubWidth: 3,
		marker: hsl(h, 1, (is_dark ? 0.56 : 0.62) + neonBoost(h, is_dark ? 0.12 : 0.08)), glow: true, notchOpacity: 0.75, grooveOpacity: 0.5,
	}),
	pastel: (h, is_dark) => jogWheel(h, is_dark, {
		rim: is_dark ? hsl(h, 0.32, 0.24) : hsl(h, 0.6, 0.8),
		rimEdge: hsl(h, 0.45, is_dark ? 0.48 : 0.62), rimWidth: 3,
		face: is_dark ? hsl(h, 0.3, 0.18) : '#ffffff',
		detail: is_dark ? hsl(h, 0.4, 0.9) : hsl(h, 0.45, 0.3),
		hub: is_dark ? hsl(h, 0.32, 0.28) : hsl(h, 0.6, 0.92),
		marker: is_dark ? hsl(h, 0.6, 0.6) : hsl(h, 0.5, 0.45), notchOpacity: 0.4,
	}),
	mono: (h, is_dark) => jogWheel(h, is_dark, {
		rim: is_dark ? '#111111' : '#ffffff', rimEdge: is_dark ? '#e8e8e8' : '#111111', rimWidth: 14,
		face: is_dark ? '#111111' : '#ffffff', faceEdge: is_dark ? '#e8e8e8' : '#111111', faceWidth: 10,
		detail: is_dark ? '#ffffff' : '#111111',
		hub: is_dark ? '#111111' : '#ffffff', hubEdge: is_dark ? '#e8e8e8' : '#111111', hubWidth: 10,
		marker: is_dark ? '#ffffff' : '#111111', notchWidth: 11, notchOpacity: 1, grooveWidth: 4, grooveOpacity: 0.6,
	}),
	sunburst: (h, is_dark) => {
		const defs = '<defs><path id="jogRay" d="M256 256 L' + polar(500, -7) + ' L' + polar(500, 7) + ' Z"/>'
			+ '<radialGradient id="jogBg" cx="0.5" cy="0.4" r="0.8"><stop offset="0" stop-color="' + hsl(h, 0.95, is_dark ? 0.32 - hiLumDrop(h, 0.04) : 0.6 - hiLumDrop(h, 0.26)) + '"/><stop offset="1" stop-color="' + hsl(h + 24, 0.9, is_dark ? 0.2 : 0.44 - hiLumDrop(h + 24, 0.10)) + '"/></radialGradient></defs>';
		let rays = '';
		for (let i = 0; i < 18; i++) {
			rays += '<use href="#jogRay" transform="rotate(' + (i * 20) + ' 256 256)" fill="rgba(255,255,255,' + (is_dark ? 0.08 : 0.12) + ')"/>';
		}
		return jogWheel(h, is_dark, {
			defs, rim: 'url(#jogBg)', rimArt: rays,
			rimEdge: is_dark ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.22)', rimWidth: 8,
			face: hsl(h, 0.9, is_dark ? 0.22 : 0.42 - hiLumDrop(h, 0.06)), faceEdge: 'rgba(255,255,255,0.4)', faceWidth: 4,
			detail: '#ffffff', hub: 'rgba(255,255,255,0.18)', hubEdge: '#ffffff', hubWidth: 5,
			marker: '#ffffff', notchOpacity: 0.35,
		});
	},
	holographic: (h, is_dark) => {
		const offs = [0, 0.22, 0.45, 0.68, 1];
		let stops = '';
		for (let i = 0; i < offs.length; i++) {
			stops += '<stop offset="' + offs[i] + '" stop-color="' + hsl(h - 50 + i * 64, 0.95, is_dark ? (i % 2 ? 0.44 : 0.3) - hiLumDrop(h - 50 + i * 64, 0.12) : (i % 2 ? 0.58 : 0.44) - hiLumDrop(h - 50 + i * 64, 0.26)) + '"/>';
		}
		const defs = '<defs><linearGradient id="jogBg" x1="0" y1="0" x2="1" y2="1">' + stops + '</linearGradient>'
			+ '<linearGradient id="jogSheen" x1="0" y1="0" x2="0.4" y2="1"><stop offset="0" stop-color="rgba(255,255,255,' + (is_dark ? '0.12' : '0.24') + ')"/><stop offset="1" stop-color="rgba(255,255,255,0)"/></linearGradient></defs>';
		const sheen = '<path d="M-40 540 L232 -40 L342 -40 L70 540 Z" fill="url(#jogSheen)"/>';
		return jogWheel(h, is_dark, {
			defs, rim: 'url(#jogBg)', rimArt: sheen,
			rimEdge: 'rgba(255,255,255,' + (is_dark ? 0.34 : 0.55) + ')', rimWidth: 6,
			face: 'rgba(0,0,0,0.1)', faceArt: sheen, faceEdge: 'rgba(255,255,255,0.3)', faceWidth: 3,
			detail: '#ffffff', hub: 'rgba(255,255,255,0.18)', hubEdge: '#ffffff', hubWidth: 4,
			marker: '#ffffff', notchOpacity: 0.3,
		});
	},
	sticker: (h, is_dark) => {
		let grip = '';
		for (let i = 0; i < 24; i++) {
			grip += '<path d="M' + polar(193, i * 15) + ' L' + polar(176, i * 15) + '" fill="none" stroke="#ffffff" stroke-width="12" stroke-linecap="round" opacity="0.55"/>';
		}
		return jogWheel(h, is_dark, {
			shadow: [7, 9, 'rgba(0,0,0,0.2)'],
			rim: '#ffffff', rimEdge: 'rgba(0,0,0,0.12)', rimWidth: 3,
			face: hsl(h, 0.95, is_dark ? 0.38 - hiLumDrop(h, 0.07) : 0.58 - hiLumDrop(h, 0.24)), faceEdge: '#ffffff', faceWidth: 12,
			faceArt: grip, detail: '#ffffff', notches: false,
			hub: 'rgba(0,0,0,0.18)', hubEdge: '#ffffff', hubWidth: 10,
			marker: '#ffffff', grooveOpacity: 0.3,
		});
	},
	psychedelic: (h, is_dark) => {
		let ring = '';
		for (let s = 0; s <= 60; s++) {
			const a = s / 60 * Math.PI * 2;
			const r = 100 + 3 * Math.sin(3 * a) + 1.3 * Math.sin(5 * a + 0.8);
			ring += (s ? 'L' : 'M') + (r * Math.cos(a)).toFixed(1) + ' ' + (r * Math.sin(a)).toFixed(1);
		}
		const defs = '<defs><path id="jogRing" d="' + ring + ' Z"/></defs>';
		const hues = [0, 72, 144, 216, 288];
		let bands = '';
		for (let i = 0; i < 9; i++) {
			const R = 250 - i * 27;
			bands += '<use href="#jogRing" transform="translate(256,256) scale(' + (R / 100).toFixed(3) + ') rotate(' + (i * 17) + ')" fill="' + hsl(h + hues[i % hues.length], 0.92, is_dark ? (i % 2 ? 0.32 : 0.22) : (i % 2 ? 0.62 : 0.46)) + '"/>';
		}
		return jogWheel(h, is_dark, {
			defs, rim: hsl(h, 0.92, is_dark ? 0.22 : 0.46), rimArt: bands,
			face: 'rgba(0,0,0,0.08)', faceEdge: 'rgba(255,255,255,0.3)', faceWidth: 3,
			detail: is_dark ? hsl(h + 200, 0.6, 0.9) : hsl(h + 200, 0.55, 0.11),
			hub: is_dark ? hsl(h + 200, 0.5, 0.3) : hsl(h + 200, 0.5, 0.2),
			hubEdge: is_dark ? hsl(h + 200, 0.6, 0.9) : hsl(h + 200, 0.55, 0.11), hubWidth: 5,
			marker: is_dark ? '#ffffff' : hsl(h + 200, 0.55, 0.11), grooves: false, notchOpacity: 0.4,
		});
	},
	kaleidoscope: (h, is_dark) => {
		const defs = '<defs><path id="jogWedge" d="M256 256 L' + polar(500, -0.7) + ' L' + polar(500, 30.7) + ' Z"/>'
			+ '<path id="jogLead" d="M256 256 L' + polar(500, 0) + '"/>'
			+ '<radialGradient id="jogShine" cx="0.32" cy="0.26" r="1"><stop offset="0" stop-color="#ffffff" stop-opacity="' + (is_dark ? 0.18 : 0.3) + '"/><stop offset="0.6" stop-color="#ffffff" stop-opacity="0"/></radialGradient></defs>';
		let facets = '';
		for (let i = 0; i < 12; i++) {
			facets += '<use href="#jogWedge" transform="rotate(' + (i * 30) + ' 256 256)" fill="' + hsl(h + i * 14, 0.92, is_dark ? (i % 2 ? 0.34 : 0.22) - hiLumDrop(h + i * 14, 0.08) : (i % 2 ? 0.42 : 0.58) - hiLumDrop(h + i * 14, 0.24)) + '"/>'
				+ '<use href="#jogLead" transform="rotate(' + (i * 30) + ' 256 256)" stroke="rgba(255,255,255,' + (is_dark ? 0.2 : 0.28) + ')" stroke-width="5"/>';
		}
		return jogWheel(h, is_dark, {
			defs, rim: hsl(h, 0.92, is_dark ? 0.24 : 0.55), rimArt: facets,
			face: 'rgba(0,0,0,0.08)', faceArt: '<circle cx="256" cy="256" r="200" fill="url(#jogShine)"/>',
			faceEdge: 'rgba(255,255,255,0.3)', faceWidth: 4,
			detail: '#ffffff', hub: 'rgba(255,255,255,0.18)', hubEdge: '#ffffff', hubWidth: 5,
			marker: '#ffffff', grooves: false, notchOpacity: 0.3,
		});
	},
	clown: (h, is_dark) => {
		const dim = l => is_dark ? Math.max(0.16, l * 0.55) : l;
		const clash = [0, 180, 40, 220, 80, 300];
		let stops = '';
		for (let i = 0; i < clash.length; i++) {
			stops += '<stop offset="' + Math.round(i / (clash.length - 1) * 100) + '%" stop-color="' + hsl(h + clash[i], 1, dim(i % 2 ? 0.55 : 0.67)) + '"/>';
		}
		const defs = '<defs><linearGradient id="jogBg" x1="0" y1="0" x2="1" y2="1">' + stops + '</linearGradient>'
			+ '<pattern id="jogHazard" width="64" height="64" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">'
			+ '<rect width="32" height="64" fill="' + hsl(h + 130, 1, dim(0.52)) + '"/>'
			+ '<rect x="32" width="32" height="64" fill="' + hsl(h + 310, 1, dim(0.6)) + '"/>'
			+ '</pattern></defs>';
		return jogWheel(h, is_dark, {
			defs, rim: 'url(#jogBg)',
			rimArt: '<rect x="-80" y="-80" width="672" height="672" fill="url(#jogHazard)" opacity="' + (is_dark ? 0.32 : 0.45) + '"/>',
			rimEdge: is_dark ? '#f2f2f2' : '#000000', rimWidth: 16,
			face: hsl(h + 50, 1, dim(0.62)), faceEdge: '#ffffff', faceWidth: 8,
			detail: '#ffffff', hub: '#ffffff', hubEdge: '#000000', hubWidth: 8, cap: '#000000',
			marker: hsl(h + 180, 1, dim(0.72)), notchOpacity: 0.5, grooveOpacity: 0.5,
		});
	},
};
const JOG_NAMES = { 'jog wheel': 1, 'jog wheel tye dye': 1 };

// --- studio knobs and pedals ---------------------------------------------------
// Knobs and pedal backdrops are hardware too, not buttons. A knob is a round
// disc with a knurled rim, a hub and a pointer at twelve o'clock (the studio
// rotates it from there); a pedal is a chassis in the pedal's own aspect ratio,
// so the percentage-positioned controls still land where the session expects.
// Both are generated from one per-style palette, so the mixer follows the set.
const PEDAL_SIZES = {
	jtune: [380, 464],
	compressionX: [352, 404],
	distorjawn: [361, 450],
	delayed: [352, 404],
	reverb2: [344, 408],
	synth: [256, 256],
	pedal_harmonizer: [344, 408],
	pedal_de_esser: [344, 408],
	pedal_modulator: [344, 408],
	pedal_pitch_shift: [344, 408],
	pedal_gate: [344, 408],
	pedal_slider: [344, 408],
	pedal_overdrive: [344, 408],
	pedal_wah: [344, 408],
	pedal_chorus: [344, 408],
	pedal_vibrato: [344, 408],
};
const PEDAL_LABELS = { synth: 'JawnSynth', pedal_harmonizer: 'Harmonizer', pedal_de_esser: 'De-esser', pedal_modulator: 'Modulator', pedal_pitch_shift: 'Pitch Shift', pedal_gate: 'Gate', pedal_slider: 'Slider', pedal_overdrive: 'Overdrive', pedal_wah: 'Wah', pedal_chorus: 'Chorus', pedal_vibrato: 'Vibrato' };
const pedalLabel = name => PEDAL_LABELS[name] || (name.charAt(0).toUpperCase() + name.slice(1));
const PEDAL_NAMES = {};
Object.keys(PEDAL_SIZES).forEach(n => { PEDAL_NAMES[n] = 1; });
const PEDAL_MOTIFS = {
	pedal_harmonizer: 'M19 70 a9 7 0 1 0 18 0 a9 7 0 1 0 -18 0 M37 70 L37 30 L73 22 M55 62 a9 7 0 1 0 18 0 a9 7 0 1 0 -18 0 M73 62 L73 22',
	pedal_de_esser: 'M10 55 L18 38 L26 66 L34 36 L42 68 L50 38 L58 66 L66 36 L74 64 L82 40 L90 55 M10 28 L90 28',
	pedal_modulator: 'M20 50 a30 30 0 1 0 60 0 a30 30 0 1 0 -60 0 M20 50 Q35 25 50 50 T80 50',
	pedal_pitch_shift: 'M15 80 L30 80 L30 62 L45 62 L45 45 L60 45 L60 30 L78 30 M70 23 L79 30 L70 37',
	pedal_gate: 'M10 55 Q18 32 26 55 Q34 78 42 55 L58 55 Q66 32 74 55 Q82 78 90 55',
	pedal_slider: 'M12 68 L12 32 L34 32 L34 68 L56 68 L56 32 L78 32 L78 68 L92 68',
	pedal_overdrive: 'M10 70 L28 32 L36 32 L44 70 L52 70 L60 32 L68 32 L76 70 L90 70',
	pedal_wah: 'M10 70 C28 70 32 22 50 22 C68 22 72 70 90 70',
	pedal_chorus: 'M10 42 Q22 24 34 42 T58 42 T82 42 M10 60 Q22 42 34 60 T58 60 T82 60',
	pedal_vibrato: 'M10 50 Q18 30 26 50 T44 50 Q54 30 62 50 T80 50 T94 50'
};
const KNOB_NAMES = {};
Object.keys(ICONS).forEach(n => { if (n.indexOf('knob_') === 0) { KNOB_NAMES[n] = 1; } });
const xmlText = s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

const HARDWARE = {
	cartoon: (h, d) => ({
		rim: hsl(h, 0.85, d ? 0.24 : 0.63 - hiLumDrop(h, 0.28)),
		rimEdge: d ? hsl(h, 0.5, 0.42) : '#1b1b1b', edgeW: 14,
		face: d ? hsl(h, 0.3, 0.95) : '#ffffff', faceEdge: '#1b1b1b', faceW: 8,
		detail: d ? 'rgba(0,0,0,0.5)' : 'rgba(0,0,0,0.35)',
		hub: hsl(h, 0.85, d ? 0.24 : 0.63 - hiLumDrop(h, 0.28)), hubEdge: '#1b1b1b', hubW: 8,
		marker: hsl(h, 0.95, d ? 0.55 : 0.35), text: '#111111', notchOpacity: 0.8,
	}),
	dark: (h, d) => {
		const top = hsl(h, 0.22, d ? 0.18 : 0.24), bot = hsl(h, 0.2, d ? 0.1 : 0.14);
		const detail = hsl(h, 0.25, 0.9);
		return {
			defs: '<defs><linearGradient id="hwBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>',
			rim: 'url(#hwBg)', rimEdge: hsl(h, 0.25, d ? 0.32 : 0.38), edgeW: 5,
			face: hsl(h, 0.22, d ? 0.12 : 0.17), faceEdge: hsl(h, 0.25, d ? 0.3 : 0.36), faceW: 4,
			detail, hub: hsl(h, 0.2, d ? 0.2 : 0.26), hubEdge: detail, hubW: 4,
			marker: hsl(h, 0.9, d ? 0.6 : 0.66), text: detail, notchOpacity: 0.35,
		};
	},
	light: (h, d) => {
		const edge = d ? hsl(h, 0.4, 0.42) : hsl(h, 0.4, 0.74);
		const detail = d ? hsl(h, 0.45, 0.9) : hsl(h, 0.45, 0.3);
		return {
			rim: d ? hsl(h, 0.38, 0.22) : hsl(h, 0.5, 0.96), rimEdge: edge, edgeW: 6,
			face: d ? hsl(h, 0.3, 0.16) : '#ffffff', faceEdge: edge, faceW: 5,
			detail, hub: d ? hsl(h, 0.38, 0.27) : hsl(h, 0.5, 0.9), hubEdge: edge, hubW: 4,
			marker: hsl(h, 0.7, d ? 0.55 : 0.45), text: detail, notchOpacity: 0.35,
		};
	},
	outline: (h, d) => {
		const c = hsl(h, 0.62, d ? 0.78 : 0.34), v = hsl(h, 0.7, d ? 0.54 : 0.62);
		return {
			rim: 'none', rimEdge: c, edgeW: 9, face: 'none', faceEdge: c, faceW: 6,
			detail: v, hub: 'none', hubEdge: hsl(h, 0.7, d ? 0.6 : 0.42), hubW: 6,
			marker: hsl(h, 0.8, d ? 0.6 : 0.45), text: v, notchOpacity: 0.9,
		};
	},
	windows: (h, d) => {
		const top = hsl(h, 0.66, d ? 0.32 : 0.58 - hiLumDrop(h, 0.20)), bot = hsl(h, 0.68, d ? 0.18 : 0.42 - hiLumDrop(h, 0.10));
		return {
			defs: '<defs><linearGradient id="hwBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>',
			rim: 'url(#hwBg)', rimEdge: d ? 'rgba(255,255,255,0.28)' : 'rgba(255,255,255,0.35)', edgeW: 3,
			face: d ? 'rgba(0,0,0,0.18)' : 'rgba(255,255,255,0.18)',
			detail: '#ffffff', hub: 'rgba(255,255,255,0.22)', hubEdge: 'rgba(255,255,255,0.6)', hubW: 3,
			marker: '#ffffff', text: '#ffffff', notchOpacity: 0.35,
		};
	},
	mac: (h, d) => {
		const top = hsl(h, 0.78, d ? 0.36 - hiLumDrop(h, 0.05) : 0.68 - hiLumDrop(h, 0.32)), bot = hsl(h, 0.82, d ? 0.2 : 0.46 - hiLumDrop(h, 0.11));
		const defs = '<defs><linearGradient id="hwBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient>'
			+ '<linearGradient id="hwSheen" x1="0" y1="0" x2="0.4" y2="1"><stop offset="0" stop-color="rgba(255,255,255,' + (d ? '0.16' : '0.32') + ')"/><stop offset="0.55" stop-color="rgba(255,255,255,' + (d ? '0.05' : '0.06') + ')"/><stop offset="1" stop-color="rgba(255,255,255,0)"/></linearGradient></defs>';
		return {
			defs, rim: 'url(#hwBg)', art: '<path d="M-40 540 L232 -40 L342 -40 L70 540 Z" fill="url(#hwSheen)"/>',
			rimEdge: 'rgba(255,255,255,' + (d ? 0.32 : 0.5) + ')', edgeW: 3,
			face: 'rgba(0,0,0,0.08)', detail: '#ffffff', hub: 'rgba(255,255,255,0.22)', hubEdge: 'rgba(255,255,255,0.6)', hubW: 3,
			marker: '#ffffff', text: '#ffffff', notchOpacity: 0.35,
		};
	},
	gnome: (h, d) => {
		const top = hsl(h, 0.34, d ? 0.22 : 0.93), bot = hsl(h, 0.4, d ? 0.13 : 0.8);
		const detail = d ? hsl(h, 0.5, 0.86) : hsl(h, 0.6, 0.22);
		return {
			defs: '<defs><linearGradient id="hwBg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>',
			rim: 'url(#hwBg)', rimEdge: d ? 'rgba(255,255,255,0.22)' : 'rgba(0,0,0,0.2)', edgeW: 3,
			face: d ? hsl(h, 0.3, 0.18) : 'rgba(255,255,255,0.55)', faceEdge: d ? 'rgba(255,255,255,0.16)' : 'rgba(0,0,0,0.1)', faceW: 3,
			detail, hub: d ? hsl(h, 0.34, 0.3) : 'rgba(255,255,255,0.7)', hubEdge: detail, hubW: 4,
			marker: d ? hsl(h, 0.6, 0.7) : hsl(h, 0.7, 0.32), text: detail, notchOpacity: 0.3,
		};
	},
	neon: (h, d) => ({
		defs: '<defs><filter id="hwGlow" x="-40%" y="-40%" width="180%" height="180%"><feGaussianBlur stdDeviation="7" result="b"/><feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter></defs>',
		rim: d ? '#07090d' : '#0c0f14', rimEdge: hsl(h, 1, d ? 0.5 : 0.6), edgeW: 4,
		face: d ? '#07090d' : '#0c0f14', faceEdge: hsl(h, 1, d ? 0.5 : 0.6), faceW: 3,
		detail: hsl(h, 1, (d ? 0.56 : 0.62) + neonBoost(h, d ? 0.12 : 0.08)), hub: d ? '#07090d' : '#0c0f14', hubEdge: hsl(h, 1, d ? 0.5 : 0.6), hubW: 3,
		marker: hsl(h, 1, (d ? 0.56 : 0.62) + neonBoost(h, d ? 0.12 : 0.08)), text: hsl(h, 1, (d ? 0.56 : 0.62) + neonBoost(h, d ? 0.12 : 0.08)), glow: true, notchOpacity: 0.75,
	}),
	pastel: (h, d) => {
		const detail = d ? hsl(h, 0.4, 0.9) : hsl(h, 0.45, 0.3);
		return {
			rim: d ? hsl(h, 0.32, 0.24) : hsl(h, 0.6, 0.8), rimEdge: hsl(h, 0.45, d ? 0.48 : 0.62), edgeW: 3, face: d ? hsl(h, 0.3, 0.18) : '#ffffff',
			detail, hub: d ? hsl(h, 0.32, 0.28) : hsl(h, 0.6, 0.92),
			marker: d ? hsl(h, 0.6, 0.6) : hsl(h, 0.5, 0.45), text: detail, notchOpacity: 0.4,
		};
	},
	mono: (h, d) => ({
		rim: d ? '#111111' : '#ffffff', rimEdge: d ? '#e8e8e8' : '#111111', edgeW: 14,
		face: d ? '#111111' : '#ffffff', faceEdge: d ? '#e8e8e8' : '#111111', faceW: 10,
		detail: d ? '#ffffff' : '#111111', hub: d ? '#111111' : '#ffffff', hubEdge: d ? '#e8e8e8' : '#111111', hubW: 10,
		marker: d ? '#ffffff' : '#111111', text: d ? '#ffffff' : '#111111', notchOpacity: 1,
	}),
	sunburst: (h, d) => {
		const defs = '<defs><path id="hwRay" d="M256 256 L' + polar(500, -7) + ' L' + polar(500, 7) + ' Z"/>'
			+ '<radialGradient id="hwBg" cx="0.5" cy="0.4" r="0.8"><stop offset="0" stop-color="' + hsl(h, 0.95, d ? 0.32 - hiLumDrop(h, 0.04) : 0.6 - hiLumDrop(h, 0.26)) + '"/><stop offset="1" stop-color="' + hsl(h + 24, 0.9, d ? 0.2 : 0.44 - hiLumDrop(h + 24, 0.10)) + '"/></radialGradient></defs>';
		let rays = '';
		for (let i = 0; i < 18; i++) {
			rays += '<use href="#hwRay" transform="rotate(' + (i * 20) + ' 256 256)" fill="rgba(255,255,255,' + (d ? 0.08 : 0.12) + ')"/>';
		}
		return {
			defs, rim: 'url(#hwBg)', art: rays, rimEdge: d ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.22)', edgeW: 8,
			face: hsl(h, 0.9, d ? 0.22 : 0.42 - hiLumDrop(h, 0.06)), faceOpacity: 0.8, faceEdge: 'rgba(255,255,255,0.4)', faceW: 4,
			detail: '#ffffff', hub: 'rgba(255,255,255,0.18)', hubEdge: '#ffffff', hubW: 5,
			marker: '#ffffff', text: '#ffffff', notchOpacity: 0.35,
		};
	},
	holographic: (h, d) => {
		const offs = [0, 0.22, 0.45, 0.68, 1];
		let stops = '';
		for (let i = 0; i < offs.length; i++) {
			stops += '<stop offset="' + offs[i] + '" stop-color="' + hsl(h - 50 + i * 64, 0.95, d ? (i % 2 ? 0.44 : 0.3) - hiLumDrop(h - 50 + i * 64, 0.12) : (i % 2 ? 0.58 : 0.44) - hiLumDrop(h - 50 + i * 64, 0.26)) + '"/>';
		}
		const defs = '<defs><linearGradient id="hwBg" x1="0" y1="0" x2="1" y2="1">' + stops + '</linearGradient>'
			+ '<linearGradient id="hwSheen" x1="0" y1="0" x2="0.4" y2="1"><stop offset="0" stop-color="rgba(255,255,255,' + (d ? '0.12' : '0.24') + ')"/><stop offset="1" stop-color="rgba(255,255,255,0)"/></linearGradient></defs>';
		return {
			defs, rim: 'url(#hwBg)', art: '<path d="M-40 540 L232 -40 L342 -40 L70 540 Z" fill="url(#hwSheen)"/>',
			rimEdge: 'rgba(255,255,255,' + (d ? 0.34 : 0.55) + ')', edgeW: 6,
			face: 'rgba(0,0,0,0.14)', detail: '#ffffff', hub: 'rgba(255,255,255,0.18)', hubEdge: '#ffffff', hubW: 4,
			marker: '#ffffff', text: '#ffffff', notchOpacity: 0.3,
		};
	},
	sticker: (h, d) => ({
		rim: '#ffffff', rimEdge: 'rgba(0,0,0,0.12)', edgeW: 3,
		face: hsl(h, 0.95, d ? 0.38 - hiLumDrop(h, 0.07) : 0.58 - hiLumDrop(h, 0.24)), faceEdge: '#ffffff', faceW: 12,
		detail: 'rgba(0,0,0,0.45)', hub: 'rgba(0,0,0,0.18)', hubEdge: '#ffffff', hubW: 10,
		marker: '#ffffff', text: '#ffffff', notchOpacity: 0.4,
	}),
	psychedelic: (h, d) => {
		let ring = '';
		for (let s = 0; s <= 60; s++) {
			const a = s / 60 * Math.PI * 2;
			const r = 100 + 3 * Math.sin(3 * a) + 1.3 * Math.sin(5 * a + 0.8);
			ring += (s ? 'L' : 'M') + (r * Math.cos(a)).toFixed(1) + ' ' + (r * Math.sin(a)).toFixed(1);
		}
		const defs = '<defs><path id="hwRing" d="' + ring + ' Z"/></defs>';
		const hues = [0, 72, 144, 216, 288];
		let bands = '';
		for (let i = 0; i < 9; i++) {
			const R = 250 - i * 27;
			bands += '<use href="#hwRing" transform="translate(256,256) scale(' + (R / 100).toFixed(3) + ') rotate(' + (i * 17) + ')" fill="' + hsl(h + hues[i % hues.length], 0.92, d ? (i % 2 ? 0.32 : 0.22) : (i % 2 ? 0.62 : 0.46)) + '"/>';
		}
		const detail = d ? hsl(h + 200, 0.6, 0.9) : hsl(h + 200, 0.55, 0.11);
		return {
			defs, rim: hsl(h, 0.92, d ? 0.22 : 0.46), art: bands, rimEdge: 'rgba(255,255,255,0.3)', edgeW: 3,
			face: 'rgba(0,0,0,0.18)', faceOpacity: 0.85, detail,
			hub: d ? hsl(h + 200, 0.5, 0.3) : hsl(h + 200, 0.5, 0.2), hubEdge: detail, hubW: 5,
			marker: d ? '#ffffff' : hsl(h + 200, 0.55, 0.11), text: detail, notchOpacity: 0.4,
		};
	},
	kaleidoscope: (h, d) => {
		const defs = '<defs><path id="hwWedge" d="M256 256 L' + polar(500, -0.7) + ' L' + polar(500, 30.7) + ' Z"/>'
			+ '<path id="hwLead" d="M256 256 L' + polar(500, 0) + '"/>'
			+ '<radialGradient id="hwShine" cx="0.32" cy="0.26" r="1"><stop offset="0" stop-color="#ffffff" stop-opacity="' + (d ? 0.18 : 0.3) + '"/><stop offset="0.6" stop-color="#ffffff" stop-opacity="0"/></radialGradient></defs>';
		let facets = '';
		for (let i = 0; i < 12; i++) {
			facets += '<use href="#hwWedge" transform="rotate(' + (i * 30) + ' 256 256)" fill="' + hsl(h + i * 14, 0.92, d ? (i % 2 ? 0.34 : 0.22) - hiLumDrop(h + i * 14, 0.08) : (i % 2 ? 0.42 : 0.58) - hiLumDrop(h + i * 14, 0.24)) + '"/>'
				+ '<use href="#hwLead" transform="rotate(' + (i * 30) + ' 256 256)" stroke="rgba(255,255,255,' + (d ? 0.2 : 0.28) + ')" stroke-width="5"/>';
		}
		return {
			defs, rim: hsl(h, 0.92, d ? 0.24 : 0.55), art: facets, rimEdge: 'rgba(255,255,255,0.3)', edgeW: 4,
			face: 'rgba(0,0,0,0.12)', faceOpacity: 0.8, detail: '#ffffff',
			hub: 'rgba(255,255,255,0.18)', hubEdge: '#ffffff', hubW: 5,
			marker: '#ffffff', text: '#ffffff', notchOpacity: 0.3,
		};
	},
	clown: (h, d) => {
		const dim = l => d ? Math.max(0.16, l * 0.55) : l;
		const clash = [0, 180, 40, 220, 80, 300];
		let stops = '';
		for (let i = 0; i < clash.length; i++) {
			stops += '<stop offset="' + Math.round(i / (clash.length - 1) * 100) + '%" stop-color="' + hsl(h + clash[i], 1, dim(i % 2 ? 0.55 : 0.67)) + '"/>';
		}
		const defs = '<defs><linearGradient id="hwBg" x1="0" y1="0" x2="1" y2="1">' + stops + '</linearGradient>'
			+ '<pattern id="hwHazard" width="64" height="64" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">'
			+ '<rect width="32" height="64" fill="' + hsl(h + 130, 1, dim(0.52)) + '"/>'
			+ '<rect x="32" width="32" height="64" fill="' + hsl(h + 310, 1, dim(0.6)) + '"/>'
			+ '</pattern></defs>';
		return {
			defs, rim: 'url(#hwBg)', art: '<rect x="-80" y="-80" width="672" height="672" fill="url(#hwHazard)" opacity="' + (d ? 0.32 : 0.45) + '"/>',
			rimEdge: d ? '#f2f2f2' : '#000000', edgeW: 16,
			face: hsl(h + 50, 1, dim(0.62)), faceOpacity: 0.85, faceEdge: '#ffffff', faceW: 8,
			detail: '#ffffff', hub: '#ffffff', hubEdge: '#000000', hubW: 8,
			marker: hsl(h + 180, 1, dim(0.72)), text: '#ffffff', textStroke: '#000000', notchOpacity: 0.5,
		};
	},
};

function knobArt(style, h, is_dark) {
	const p = (HARDWARE[style] || HARDWARE.cartoon)(h, is_dark);
	let defs = p.defs || '';
	defs += '<clipPath id="knobDisc"><circle cx="256" cy="256" r="250"/></clipPath>';
	let body = '<circle cx="256" cy="256" r="250" fill="' + (p.rim || 'none') + '"'
		+ (p.rimEdge ? ' stroke="' + p.rimEdge + '" stroke-width="' + (p.edgeW || 8) + '"' : '') + '/>';
	if (p.art) { body += '<g clip-path="url(#knobDisc)">' + p.art + '</g>'; }
	for (let i = 0; i < 36; i++) {
		body += '<path d="M' + polar(249, i * 10) + ' L' + polar(224, i * 10) + '" fill="none" stroke="' + p.detail
			+ '" stroke-width="9" stroke-linecap="round" opacity="' + (p.notchOpacity == null ? 0.45 : p.notchOpacity) + '"/>';
	}
	body += '<circle cx="256" cy="256" r="222" fill="none" stroke="' + (p.faceEdge || p.detail) + '" stroke-width="' + (p.faceW || 6) + '" opacity="0.55"/>';
	body += '<circle cx="256" cy="256" r="196" fill="' + (p.face || 'none') + '"'
		+ (p.faceEdge ? ' stroke="' + p.faceEdge + '" stroke-width="' + (p.faceW || 6) + '"' : '')
		+ (p.faceOpacity ? ' fill-opacity="' + p.faceOpacity + '"' : '') + '/>';
	body += '<circle cx="256" cy="256" r="148" fill="none" stroke="' + p.detail + '" stroke-width="4" opacity="0.3"/>';
	// the pointer, under the hub so it reads as coming out from beneath it
	body += '<rect x="235" y="62" width="42" height="132" rx="21" fill="' + (p.marker || p.detail) + '"/>';
	body += '<circle cx="256" cy="36" r="14" fill="' + (p.marker || p.detail) + '"/>';
	body += '<circle cx="256" cy="256" r="72" fill="' + (p.hub || p.detail) + '"'
		+ (p.hubEdge ? ' stroke="' + p.hubEdge + '" stroke-width="' + (p.hubW || 5) + '"' : '') + '/>';
	body += '<circle cx="256" cy="256" r="38" fill="none" stroke="' + p.detail + '" stroke-width="4" opacity="0.35"/>';
	if (p.glow) { body = '<g filter="url(#hwGlow)">' + body + '</g>'; }
	return svgWrap(defs + body);
}

function pedalArt(style, name, h, is_dark) {
	const p = (HARDWARE[style] || HARDWARE.cartoon)(h, is_dark);
	const size = PEDAL_SIZES[name] || [352, 404];
	const w = size[0], hh = size[1];
	const label = pedalLabel(name);
	const rad = Math.min(w, hh) * 0.055;
	let defs = p.defs || '';
	defs += '<clipPath id="pedalBody"><rect x="0" y="0" width="' + w + '" height="' + hh + '" rx="' + rad.toFixed(1) + '"/></clipPath>';
	let body = '<rect x="0" y="0" width="' + w + '" height="' + hh + '" rx="' + rad.toFixed(1) + '" fill="' + (p.rim || 'none') + '"'
		+ (p.rimEdge ? ' stroke="' + p.rimEdge + '" stroke-width="' + (p.edgeW || 6) + '"' : '') + '/>';
	if (p.art) {
		body += '<g clip-path="url(#pedalBody)"><g transform="scale(' + (w / 512) + ',' + (hh / 512) + ')">' + p.art + '</g></g>';
	}
	const fx = w * 0.055, fy = hh * 0.06, fw = w * 0.89, fh = hh * 0.88, fr = rad * 0.7;
	body += '<rect x="' + fx.toFixed(1) + '" y="' + fy.toFixed(1) + '" width="' + fw.toFixed(1) + '" height="' + fh.toFixed(1) + '" rx="' + fr.toFixed(1) + '" fill="' + (p.face || 'none') + '"'
		+ (p.faceEdge ? ' stroke="' + p.faceEdge + '" stroke-width="' + (p.faceW || 6) + '"' : '')
		+ (p.faceOpacity ? ' fill-opacity="' + p.faceOpacity + '"' : '') + '/>';
	// A motif badge sits at the left of the title, on the same baseline. It
	// takes a little of the title's width, so the name is set slightly right
	// and a touch smaller than a pedal without one.
	const motif = PEDAL_MOTIFS[name];
	const titleWidth = motif ? fw * 0.72 : fw * 0.9;
	const titleX = motif ? w / 2 + fw * 0.10 : w / 2;
	const fs = Math.min(hh * 0.135, titleWidth / (label.length * 0.6));
	if (motif) {
		const iconH = hh * 0.10, iconScale = iconH / 100;
		body += '<g transform="translate(' + (w * 0.12).toFixed(1) + ',' + (hh * 0.16 - iconH).toFixed(1) + ') scale(' + iconScale.toFixed(3) + ')" fill="none" stroke="' + (p.text || p.detail) + '" stroke-width="12" stroke-linecap="round" stroke-linejoin="round"><path d="' + motif + '"/></g>';
	}
	body += '<text x="' + titleX.toFixed(1) + '" y="' + (hh * 0.16).toFixed(1) + '" text-anchor="middle" font-family="DejaVu Sans, Noto Sans, sans-serif" font-weight="700" font-size="' + fs.toFixed(1) + '" fill="' + (p.text || p.detail) + '"'
		+ (p.textStroke ? ' stroke="' + p.textStroke + '" stroke-width="' + (fs * 0.12).toFixed(1) + '" paint-order="stroke"' : '') + '>' + xmlText(label) + '</text>';
	const gx = w * 0.16, gy = hh * 0.70, gw = w * 0.68, gh = hh * 0.18;
	body += '<rect x="' + gx.toFixed(1) + '" y="' + gy.toFixed(1) + '" width="' + gw.toFixed(1) + '" height="' + gh.toFixed(1) + '" rx="' + (gh * 0.18).toFixed(1) + '" fill="' + (p.hub || p.detail) + '"'
		+ (p.hubEdge ? ' stroke="' + p.hubEdge + '" stroke-width="' + (p.hubW || 5) + '"' : '') + '/>';
	for (let i = 0; i < 4; i++) {
		const ly = gy + gh * (0.18 + i * 0.19), lh = gh * 0.07;
		body += '<rect x="' + (gx + gw * 0.08).toFixed(1) + '" y="' + ly.toFixed(1) + '" width="' + (gw * 0.84).toFixed(1) + '" height="' + lh.toFixed(1) + '" rx="' + (lh / 2).toFixed(1) + '" fill="' + p.detail + '" opacity="0.3"/>';
	}
	const m = Math.min(w, hh) * 0.035, sr = Math.min(w, hh) * 0.014;
	[[m, m], [w - m, m], [m, hh - m], [w - m, hh - m]].forEach(([x, y]) => {
		body += '<circle cx="' + x.toFixed(1) + '" cy="' + y.toFixed(1) + '" r="' + sr.toFixed(1) + '" fill="' + p.detail + '" opacity="0.55"/>';
	});
	if (p.glow) { body = '<g filter="url(#hwGlow)">' + body + '</g>'; }
	return svgWrapBox(defs + body, w, hh);
}

const STYLES = {
	// bright, thick black outline, sticker-ish
	cartoon: {
		label: 'Cartoon',
		render: (h, inner, state, is_dark) => svgWrap(frame(is_dark ? hsl(h, 0.68, 0.24) : hsl(h, 0.85, 0.63 - hiLumDrop(h, 0.28)), { inset: 34, rx: 112, stroke: is_dark ? hsl(h, 0.5, 0.42) : '#1b1b1b', sw: 16 }) + wrap(sub(inner, is_dark ? hsl(h, 0.3, 0.95) : '#ffffff', is_dark ? 'rgba(0,0,0,0.5)' : 'rgba(0,0,0,0.35)'))),
	},
	// near-black gradient, soft light glyph
	dark: {
		label: 'Dark',
		render: (h, inner, state, is_dark) => {
			const g = hsl(h, 0.22, is_dark ? 0.18 : 0.24), b = hsl(h, 0.2, is_dark ? 0.1 : 0.14);
			const svg = '<defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + g + '"/><stop offset="1" stop-color="' + b + '"/></linearGradient></defs>'
				+ frame('url(#bg)', { stroke: hsl(h, 0.25, is_dark ? 0.32 : 0.38), sw: 5, rx: 96 });
			return svgWrap(svg + wrap(sub(inner, hsl(h, 0.25, 0.9), hsl(h, 0.3, 0.42))));
		},
	},
	// pale background with a thin border, dark glyph (dark cut: a deep plate,
	// light glyph)
	light: {
		label: 'Light',
		render: (h, inner, state, is_dark) => svgWrap(frame(is_dark ? hsl(h, 0.38, 0.22) : hsl(h, 0.5, 0.96), { stroke: is_dark ? hsl(h, 0.4, 0.42) : hsl(h, 0.4, 0.74), sw: 6, rx: 96 }) + wrap(sub(inner, is_dark ? hsl(h, 0.45, 0.9) : hsl(h, 0.45, 0.3), is_dark ? hsl(h, 0.4, 0.26) : '#ffffff'))),
	},
	// no background at all, just a coloured glyph (dark cut: a lighter glyph)
	outline: {
		label: 'Outline',
		render: (h, inner, state, is_dark) => svgWrap(wrap(sub(inner, hsl(h, 0.62, is_dark ? 0.78 : 0.34), hsl(h, 0.7, is_dark ? 0.34 : 0.62)))),
	},
	// --- the desktop looks: the shapes Jawndows, Cuperjawno and GNOME users know ---
	// Jawndows Fluent: a flat rounded square with a soft vertical lift, a light
	// rim and a white glyph. Squared corners, calm, no gloss.
	windows: {
		label: 'Jawndows',
		render: (h, inner, state, is_dark) => {
			const top = hsl(h, 0.66, is_dark ? 0.32 : 0.58 - hiLumDrop(h, 0.20)), bot = hsl(h, 0.68, is_dark ? 0.18 : 0.42 - hiLumDrop(h, 0.10));
			const defs = '<defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>';
			return svgWrap(defs
				+ frame('url(#bg)', { inset: 26, rx: 80, stroke: is_dark ? 'rgba(255,255,255,0.28)' : 'rgba(255,255,255,0.35)', sw: 3 })
				+ glyphWithShadow(inner, 12, '#ffffff', 'rgba(0,0,0,0.45)', is_dark ? 'rgba(0,0,0,0.45)' : 'rgba(0,0,0,0.35)', 0, 6));
		},
	},
	// Cuperjawno: a glossy squircle - a strong vertical gradient, a diagonal
	// sheen over the top half and a bright rim, with a white glyph.
	mac: {
		label: 'Cuperjawno',
		render: (h, inner, state, is_dark) => {
			const top = hsl(h, 0.78, is_dark ? 0.36 - hiLumDrop(h, 0.05) : 0.68 - hiLumDrop(h, 0.32)), bot = hsl(h, 0.82, is_dark ? 0.2 : 0.46 - hiLumDrop(h, 0.11));
			const defs = '<defs>'
				+ '<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient>'
				+ '<linearGradient id="sheen" x1="0" y1="0" x2="0.4" y2="1"><stop offset="0" stop-color="rgba(255,255,255,' + (is_dark ? '0.16' : '0.32') + ')"/><stop offset="0.55" stop-color="rgba(255,255,255,' + (is_dark ? '0.05' : '0.06') + ')"/><stop offset="1" stop-color="rgba(255,255,255,0)"/></linearGradient>'
				+ '<clipPath id="plate"><rect x="22" y="22" width="468" height="468" rx="118"/></clipPath>'
				+ '</defs>';
			return svgWrap(defs
				+ '<g clip-path="url(#plate)">'
				+ frame('url(#bg)', { inset: 22, rx: 118 })
				+ '<rect x="22" y="22" width="468" height="250" fill="url(#sheen)"/>'
				+ '</g>'
				+ frame('none', { inset: 22, rx: 118, stroke: 'rgba(255,255,255,' + (is_dark ? 0.32 : 0.5) + ')', sw: 3 })
				+ glyphWithShadow(inner, 12, '#ffffff', 'rgba(0,0,0,0.45)', is_dark ? 'rgba(0,0,0,0.45)' : 'rgba(0,0,0,0.35)', 3, 6));
		},
	},
	// GNOME Adwaita: a flat, muted tile with a gentle top-to-bottom lift and a
	// dark symbolic glyph. Quiet, no gloss - the calm one of the three.
	gnome: {
		label: 'GNOME',
		render: (h, inner, state, is_dark) => {
			const top = hsl(h, 0.34, is_dark ? 0.22 : 0.93), bot = hsl(h, 0.40, is_dark ? 0.13 : 0.80);
			const defs = '<defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="' + top + '"/><stop offset="1" stop-color="' + bot + '"/></linearGradient></defs>';
			return svgWrap(defs
				+ frame('url(#bg)', { inset: 30, rx: 90, stroke: is_dark ? 'rgba(255,255,255,0.22)' : 'rgba(0,0,0,0.2)', sw: 3 })
				+ wrap(sub(inner, is_dark ? hsl(h, 0.5, 0.86) : hsl(h, 0.6, 0.22), is_dark ? hsl(h, 0.48, 0.46) : hsl(h, 0.45, 0.47))));
		},
	},
	// dark panel with a glowing neon glyph
	neon: {
		label: 'Neon',
		render: (h, inner, state, is_dark) => {
			const defs = '<defs><filter id="glow" x="-40%" y="-40%" width="180%" height="180%"><feGaussianBlur stdDeviation="7" result="b"/><feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge></filter></defs>';
			const bg = frame(is_dark ? '#07090d' : '#0c0f14', { stroke: hsl(h, 1, is_dark ? 0.5 : 0.6), sw: 4, rx: 92 });
			const glyphColour = hsl(h, 1, (is_dark ? 0.56 : 0.62) + neonBoost(h, is_dark ? 0.12 : 0.08));
			const glyph = '<g filter="url(#glow)">' + wrap(sub(inner, glyphColour, hsl(h, 1, 0.2))) + '</g>';
			return svgWrap(defs + bg + glyph);
		},
	},
	// soft pastel background, dark glyph (dark cut: a muted plate, light glyph)
	pastel: {
		label: 'Pastel',
		render: (h, inner, state, is_dark) => svgWrap(frame(is_dark ? hsl(h, 0.32, 0.24) : hsl(h, 0.6, 0.8), { stroke: hsl(h, 0.45, is_dark ? 0.48 : 0.62), sw: 3, rx: 104 }) + wrap(sub(inner, is_dark ? hsl(h, 0.4, 0.9) : hsl(h, 0.45, 0.3), is_dark ? hsl(h, 0.32, 0.5) : '#ffffff'))),
	},
	// high-contrast black & white. The time machine's pair still answers the
	// state in colour - the third argument marks a state tile - or the state
	// light would be the one button no set ever obeys. The dark cut inverts the
	// plate and the glyph, so a monochrome theme stays legible either way.
	mono: {
		label: 'Mono',
		render: (h, inner, state, is_dark) => {
			const plate = state ? (is_dark ? hsl(h, 0.8, 0.4) : hsl(h, 0.9, 0.56)) : (is_dark ? '#111111' : '#ffffff');
			const stroke = is_dark ? '#e8e8e8' : '#111111';
			return svgWrap(frame(plate, { inset: 40, rx: 70, stroke: stroke, sw: 14 }) + wrap(sub(inner, is_dark ? '#ffffff' : '#111111', is_dark ? '#111111' : '#ffffff')));
		},
	},
	// --- the loud ones: full-bleed plates with oversized glyphs ---
	// vintage badge: a sunburst of rays behind a big white glyph
	sunburst: {
		label: 'Sunburst',
		render: (h, inner, state, is_dark) => {
			const defs = '<defs>'
				+ '<path id="ray" d="M256 256 L' + polar(480, -7.5) + ' L' + polar(480, 7.5) + ' Z"/>'
				+ '<clipPath id="plate"><rect x="10" y="10" width="492" height="492" rx="128"/></clipPath>'
				+ '<radialGradient id="glow" cx="0.5" cy="0.4" r="0.8">'
				+ '<stop offset="0" stop-color="' + hsl(h, 0.95, is_dark ? 0.32 - hiLumDrop(h, 0.04) : 0.6 - hiLumDrop(h, 0.26)) + '"/>'
				+ '<stop offset="1" stop-color="' + hsl(h + 24, 0.9, is_dark ? 0.2 : 0.44 - hiLumDrop(h + 24, 0.10)) + '"/>'
				+ '</radialGradient></defs>';
			let rays = '';
			for (let i = 0; i < 18; i++) {
				rays += '<use href="#ray" transform="rotate(' + (i * 20) + ' 256 256)" fill="rgba(255,255,255,' + (is_dark ? 0.08 : 0.12) + ')"/>';
			}
			return svgWrap(defs
				+ '<g clip-path="url(#plate)">' + frame('url(#glow)', { inset: 10, rx: 128 }) + rays + '</g>'
				+ frame('none', { inset: 10, rx: 128, stroke: is_dark ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.22)', sw: 8 })
				+ glyphWithShadow(inner, 15, '#ffffff', 'rgba(0,0,0,0.45)', is_dark ? 'rgba(0,0,0,0.5)' : 'rgba(0,0,0,0.38)', 7, 9));
		},
	},
	// iridescent foil sweeping through the wheel, with a glossy diagonal sheen
	holographic: {
		label: 'Holographic',
		render: (h, inner, state, is_dark) => {
			const offs = [0, 0.22, 0.45, 0.68, 1];
			let stops = '';
			for (let i = 0; i < offs.length; i++) {
				stops += '<stop offset="' + offs[i] + '" stop-color="' + hsl(h - 50 + i * 64, 0.95, is_dark ? (i % 2 ? 0.44 : 0.3) - hiLumDrop(h - 50 + i * 64, 0.12) : (i % 2 ? 0.58 : 0.44) - hiLumDrop(h - 50 + i * 64, 0.26)) + '"/>';
			}
			const defs = '<defs>'
				+ '<clipPath id="plate"><rect x="10" y="10" width="492" height="492" rx="128"/></clipPath>'
				+ '<linearGradient id="foil" x1="0" y1="0" x2="1" y2="1">' + stops + '</linearGradient>'
				+ '</defs>';
			const sheen = '<path d="M-60 560 L240 -60 L340 -60 L40 560 Z" fill="rgba(255,255,255,' + (is_dark ? '0.10' : '0.18') + ')"/>'
				+ '<path d="M150 560 L420 -60 L455 -60 L185 560 Z" fill="rgba(255,255,255,' + (is_dark ? '0.05' : '0.08') + ')"/>';
			return svgWrap(defs
				+ '<g clip-path="url(#plate)">' + frame('url(#foil)', { inset: 10, rx: 128 }) + sheen + '</g>'
				+ frame('none', { inset: 10, rx: 128, stroke: 'rgba(255,255,255,' + (is_dark ? '0.34' : '0.55') + ')', sw: 6 })
				+ glyphWithShadow(inner, 15, '#ffffff', 'rgba(20,0,40,0.55)', is_dark ? 'rgba(0,0,0,0.5)' : 'rgba(20,0,40,0.5)', 6, 8));
		},
	},
	// die-cut sticker: white border, saturated core, tossed onto the tile
	sticker: {
		label: 'Sticker',
		render: (h, inner, state, is_dark) => {
			const tilt = 'rotate(-3 256 256)';
			const plate = '<g transform="' + tilt + '">'
				+ '<g transform="translate(7,9)">' + frame('rgba(0,0,0,0.20)', { inset: 20, rx: 128 }) + '</g>'
				+ frame('#ffffff', { inset: 20, rx: 128 })
				+ frame(hsl(h, 0.95, is_dark ? 0.38 - hiLumDrop(h, 0.07) : 0.58 - hiLumDrop(h, 0.24)), { inset: 58, rx: 98 })
				+ '</g>';
			return svgWrap(plate
				+ '<g transform="' + tilt + '">' + glyphWithShadow(inner, 14, '#ffffff', 'rgba(0,0,0,0.4)', is_dark ? 'rgba(0,0,0,0.45)' : 'rgba(0,0,0,0.38)', 4, 6) + '</g>');
		},
	},
	// hypnotic tie-dye: wobbling concentric bands, dark glyph riding on top
	psychedelic: {
		label: 'Psychedelic',
		render: (h, inner, state, is_dark) => {
			// one wavy ring on a 100px radius, reused scaled and rotated per band
			let ring = '';
			for (let s = 0; s <= 60; s++) {
				const a = s / 60 * Math.PI * 2;
				const r = 100 + 3 * Math.sin(3 * a) + 1.3 * Math.sin(5 * a + 0.8);
				ring += (s ? 'L' : 'M') + (r * Math.cos(a)).toFixed(1) + ' ' + (r * Math.sin(a)).toFixed(1);
			}
			const defs = '<defs>'
				+ '<path id="ring" d="' + ring + ' Z"/>'
				+ '<clipPath id="plate"><rect x="10" y="10" width="492" height="492" rx="128"/></clipPath>'
				+ '</defs>';
			const hues = [0, 72, 144, 216, 288];
			let bands = '';
			for (let i = 0; i < 9; i++) {
				const R = 470 - i * 52;
				bands += '<use href="#ring" transform="translate(256,256) scale(' + (R / 100).toFixed(3) + ') rotate(' + (i * 17) + ')" fill="' + hsl(h + hues[i % hues.length], 0.92, is_dark ? (i % 2 ? 0.32 : 0.22) : (i % 2 ? 0.62 : 0.46)) + '"/>';
			}
			return svgWrap(defs
				+ '<g clip-path="url(#plate)">' + bands + '</g>'
				+ frame('none', { inset: 10, rx: 128, stroke: is_dark ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.18)', sw: 6 })
				+ glyphWithShadow(inner, 14, is_dark ? hsl(h + 200, 0.6, 0.9) : hsl(h + 200, 0.55, 0.11), is_dark ? hsl(h + 200, 0.55, 0.42) : hsl(h + 200, 0.5, 0.44), is_dark ? 'rgba(0,0,0,0.65)' : 'rgba(255,255,255,0.7)', 4, 5));
		},
	},
	// stained glass: twelve bright facets with lead lines and a big white glyph
	kaleidoscope: {
		label: 'Kaleidoscope',
		render: (h, inner, state, is_dark) => {
			const defs = '<defs>'
				+ '<path id="wedge" d="M256 256 L' + polar(520, -0.7) + ' L' + polar(520, 30.7) + ' Z"/>'
				+ '<path id="lead" d="M256 256 L' + polar(520, 0) + '"/>'
				+ '<clipPath id="plate"><rect x="10" y="10" width="492" height="492" rx="128"/></clipPath>'
				+ '<radialGradient id="shine" cx="0.32" cy="0.26" r="1"><stop offset="0" stop-color="#ffffff" stop-opacity="' + (is_dark ? 0.18 : 0.3) + '"/><stop offset="0.6" stop-color="#ffffff" stop-opacity="0"/></radialGradient>'
				+ '</defs>';
			let facets = '';
			for (let i = 0; i < 12; i++) {
				facets += '<use href="#wedge" transform="rotate(' + (i * 30) + ' 256 256)" fill="' + hsl(h + i * 14, 0.92, is_dark ? (i % 2 ? 0.34 : 0.22) - hiLumDrop(h + i * 14, 0.08) : (i % 2 ? 0.42 : 0.58) - hiLumDrop(h + i * 14, 0.24)) + '"/>'
					+ '<use href="#lead" transform="rotate(' + (i * 30) + ' 256 256)" stroke="rgba(255,255,255,' + (is_dark ? 0.2 : 0.28) + ')" stroke-width="5"/>';
			}
			return svgWrap(defs
				+ '<g clip-path="url(#plate)">' + facets + frame('url(#shine)', { inset: 10, rx: 128 }) + '</g>'
				+ frame('none', { inset: 10, rx: 128, stroke: is_dark ? 'rgba(255,255,255,0.18)' : 'rgba(0,0,0,0.2)', sw: 6 })
				+ glyphWithShadow(inner, 15, '#ffffff', 'rgba(0,0,0,0.4)', is_dark ? 'rgba(0,0,0,0.5)' : 'rgba(0,0,0,0.38)', 6, 8));
		},
	},
	// the dare, at full tilt: clashing rainbow slabs whose bands rotate their
	// palettes, spinning hazard stripes, counter-spinning polka dots, six
	// twinkling sparkles, a pulsing frame, and a gently swaying gradient glyph.
	// Every icon runs on clock speeds seeded from its own hue, so a screen full
	// of these never syncs up. Do not assign this one if you actually have work
	// to do.
	clown: {
		label: 'Clown Barf',
		render: (h, inner, state, is_dark) => {
			// the dark cut dims the slabs and stripes but keeps every clash; a
			// dark desktop should not be lit up like a fairground
			const dim = l => is_dark ? Math.max(0.16, l * 0.55) : l;
			// per-icon clocks, seeded off the hue, so no two icons in the set share
			// a phase and nothing ever lines up
			const phase = (h % 11) / 10;
			const drift = 14 + (h % 11);
			const spin = 19 + (h % 7);
			const wobble = 3.6 + (h % 9) * 0.35;
			const pulse = 2.4 + (h % 6) * 0.4;
			const wob = (h * 7) % 360;
			// band hues chosen so each one clashes with its neighbours, and every
			// band keeps rotating through its palette at its own pace forever
			const clash = [0, 180, 40, 220, 80, 300];
			let stops = '';
			for (let i = 0; i < clash.length; i++) {
				const cycle = [];
				for (let k = 0; k <= clash.length; k++) {
					cycle.push(hsl(h + clash[(i + k) % clash.length], 1, dim(i % 2 ? 0.55 : 0.67)));
				}
				stops += '<stop offset="' + Math.round(i / (clash.length - 1) * 100) + '%" stop-color="' + cycle[0] + '">'
					+ '<animate attributeName="stop-color" values="' + cycle.join(';') + '" dur="' + (drift + i * 1.3).toFixed(1) + 's" repeatCount="indefinite"/>'
					+ '</stop>';
			}
			const defs = '<defs>'
				+ '<clipPath id="plate"><rect x="10" y="10" width="492" height="492" rx="120"/></clipPath>'
				+ '<linearGradient id="slab" x1="0" y1="0" x2="1" y2="1">' + stops + '</linearGradient>'
				+ '<pattern id="hazard" width="76" height="76" patternUnits="userSpaceOnUse" patternTransform="rotate(45)">'
				+ '<rect width="38" height="76" fill="' + hsl(h + 130, 1, dim(0.52)) + '"><animate attributeName="fill" values="' + [hsl(h + 130, 1, dim(0.52)), hsl(h + 250, 1, dim(0.52)), hsl(h + 10, 1, dim(0.52)), hsl(h + 130, 1, dim(0.52))].join(';') + '" dur="' + (drift + 2).toFixed(1) + 's" repeatCount="indefinite"/></rect>'
				+ '<rect x="38" width="38" height="76" fill="' + hsl(h + 310, 1, dim(0.6)) + '"><animate attributeName="fill" values="' + [hsl(h + 310, 1, dim(0.6)), hsl(h + 70, 1, dim(0.6)), hsl(h + 190, 1, dim(0.6)), hsl(h + 310, 1, dim(0.6))].join(';') + '" dur="' + (drift + 3).toFixed(1) + 's" repeatCount="indefinite"/></rect>'
				+ '</pattern>'
				+ '<pattern id="dots" width="88" height="88" patternUnits="userSpaceOnUse">'
				+ '<circle cx="22" cy="22" r="13" fill="' + hsl(h + 200, 1, dim(0.64)) + '"/>'
				+ '<circle cx="66" cy="66" r="13" fill="' + hsl(h + 24, 1, dim(0.7)) + '"/>'
				+ '</pattern>'
				+ '<linearGradient id="glyph" x1="0" y1="0" x2="1" y2="1">'
				+ '<stop offset="0" stop-color="' + hsl(h + 70, 1, dim(0.32)) + '"/>'
				+ '<stop offset="1" stop-color="' + hsl(h + 250, 1, dim(0.18)) + '"/>'
				+ '</linearGradient>'
				+ '</defs>';
			// the stars twinkle on independent clocks, so the set never settles:
			// kt/scale/fade drive each one's private bloom-and-fade cycle and the
			// half-turn snap lands at a different phase for every star
			const sparkle = (x, y, r, fill, dur, kt, scale, fade) => {
				const d = (dur + phase).toFixed(1);
				return '<g transform="translate(' + x + ',' + y + ')">'
					+ '<g><animateTransform attributeName="transform" type="rotate" values="0;0;45;45" keyTimes="0;0.45;0.55;1" dur="' + d + 's" repeatCount="indefinite"/>'
					+ '<g><animateTransform attributeName="transform" type="scale" values="' + scale + '" keyTimes="' + kt + '" dur="' + d + 's" repeatCount="indefinite"/>'
					+ '<path d="M0 ' + (-r) + 'L' + (r * 0.28) + ' ' + (-r * 0.28) + 'L' + r + ' 0L' + (r * 0.28) + ' ' + (r * 0.28) + 'L0 ' + r + 'L' + (-r * 0.28) + ' ' + (r * 0.28) + 'L' + (-r) + ' 0L' + (-r * 0.28) + ' ' + (-r * 0.28) + 'Z" fill="' + fill + '"/>'
					+ '<animate attributeName="opacity" values="' + fade + '" keyTimes="' + kt + '" dur="' + d + 's" repeatCount="indefinite"/>'
					+ '</g></g></g>';
			};
			const twinkles = [
				[ 100, 96, 36, '#ffffff', 2.6, '0;0.15;0.35;1', '0;1;0.85;0', '0;1;0.9;0' ],
				[ 424, 128, 26, hsl(h + 150, 1, dim(0.72)), 3.1, '0;0.45;0.55;1', '0;0;1.05;0', '0;0;1;0' ],
				[ 126, 424, 26, hsl(h + 320, 1, dim(0.74)), 3.6, '0;0.75;0.85;1', '0;0;1;0', '0;0;1;0' ],
				[ 416, 412, 38, hsl(h + 50, 1, dim(0.68)), 4.1, '0;0.3;0.45;1', '0;1;0.8;0', '0;1;0.8;0' ],
				[ 256, 74, 19, '#ffffff', 4.7, '0;0.62;0.68;1', '0;0;1.2;0', '0;0;1;0' ],
				[ 74, 258, 19, hsl(h + 100, 1, dim(0.76)), 5.3, '0;0.2;0.28;1', '0;1;0;0', '0;1;0;0' ],
			];
			const plate = '<g clip-path="url(#plate)">'
				+ frame('url(#slab)', { inset: 10, rx: 120 })
				+ '<g><animateTransform attributeName="transform" type="rotate" from="' + wob + ' 256 256" to="' + (wob + 360) + ' 256 256" dur="' + spin + 's" repeatCount="indefinite"/><rect x="-160" y="-160" width="832" height="832" fill="url(#hazard)" opacity="' + (is_dark ? 0.32 : 0.45) + '"/></g>'
				+ '<g><animateTransform attributeName="transform" type="rotate" from="' + (-wob) + ' 256 256" to="' + (-wob - 360) + ' 256 256" dur="' + (spin + 4) + 's" repeatCount="indefinite"/><rect x="-160" y="-160" width="832" height="832" fill="url(#dots)" opacity="' + (is_dark ? 0.28 : 0.42) + '"/></g>'
				+ twinkles.map(t => sparkle(...t)).join('')
				+ '</g>';
			const glyph = '<g>'
				+ '<animateTransform attributeName="transform" type="rotate" values="-4.5 256 256;4.5 256 256;-4.5 256 256" dur="' + wobble.toFixed(1) + 's" repeatCount="indefinite"/>'
				+ '<g transform="translate(10,12)">' + wrapAt(sub(inner, '#000000', '#000000'), 15) + '</g>'
				+ '<g transform="translate(5,7)">' + wrapAt(sub(inner, '#ffffff', '#ffffff'), 15) + '</g>'
				+ wrapAt(sub(inner, 'url(#glyph)', '#ffffff'), 15)
				+ '</g>';
			const border = '<rect x="10" y="10" width="492" height="492" rx="120" fill="none" stroke="' + (is_dark ? '#f2f2f2' : '#000000') + '" stroke-width="18">'
				+ '<animate attributeName="stroke-width" values="18;10;18" dur="' + pulse.toFixed(1) + 's" repeatCount="indefinite"/>'
				+ '</rect>';
			const ring = '<g><animate attributeName="opacity" values="0.9;0.3;0.9" dur="' + (pulse + 1.1).toFixed(1) + 's" repeatCount="indefinite"/>'
				+ frame('none', { inset: 30, rx: 100, stroke: '#ffffff', sw: 8 })
				+ '</g>';
			return svgWrap(defs + plate + border + ring + glyph);
		},
	},
};

function sub(inner, g, d) {
	return inner.split('{G}').join(g).split('{D}').join(d);
}
function svgWrap(body) {
	return '<svg xmlns="http://www.w3.org/2000/svg" width="' + SIZE + '" height="' + SIZE + '" viewBox="0 0 512 512">' + body + '</svg>\n';
}
// Pedal backdrops keep the aspect ratio of the hand-drawn picture they replace,
// so the percentage-positioned knobs and footswitch still land in the same place.
function svgWrapBox(body, w, h) {
	return '<svg xmlns="http://www.w3.org/2000/svg" width="' + w + '" height="' + h + '" viewBox="0 0 ' + w + ' ' + h + '">' + body + '</svg>\n';
}

// --- generate ------------------------------------------------------------------
function hashHue(str) {
	let h = 0;
	for (let i = 0; i < str.length; i++) { h = (h * 31 + str.charCodeAt(i)) % 360; }
	return h;
}

// The transport controls keep fixed hues in every colour set: record is red,
// play green, rewind and fast-forward a sunflower yellow, stop blue and the
// music note magenta, whatever the set or the name - each style shows them in
// its own palette. The plain navigation arrows keep the green they share.
// Window chrome is one calm blue, with the close in the red it has earned.
const HUE_OVERRIDES = {
	// the Clock app's faces keep one hue each, the same family as their plain
	// fallback pictures: alarm red, stopwatch green, timer amber, world blue
	intelligence: 270,
	clock: 210,
	alarm: 6,
	stopwatch: 152,
	timer: 32,
	world_clock: 210,
	record: 0,
	play: 120,
	prev: 48,
	next: 48,
	note: 300,
	// the Guess-the-gaps cap keeps the blue of the picture it replaces, and the
	// Guide's configure button the quiet slate a settings control wears
	hat: 216,
	set_button: 220,
	// the appointment row's three group buttons keep one hue each: the media
	// clapper red as the recorders are, the extra ellipsis sunflower yellow,
	// and the linked pair the calm blue of the things that reach out
	media: 0,
	extra: 48,
	connect: 216,
	stop: 216,
	'stop sign': 216,
	back: 148,
	'left arrow': 148,
	forward: 148,
	'right arrow': 148,
	minimize: 216,
	restore: 216,
	maximize: 216,
	close: 0,
	ontop: 216,
	// The studio's knobs keep the colour their name promises, so the channel
	// strip still reads gain-cyan, treble-yellow, mid-green, bass-red, pan-blue
	// in every set; the sets dress them in their own shapes and light.
	knob_aqua_logo: 182,
	knob_blue: 220,
	knob_cyan: 185,
	knob_fire_j: 18,
	knob_green: 130,
	knob_green_rounded: 140,
	knob_grey_plain: 210,
	knob_navy: 226,
	knob_orange_grower: 28,
	knob_orange: 30,
	knob_pink: 330,
	knob_red_numbered: 0,
	knob_red: 0,
	knob_star_trek: 50,
	knob_teal_rounded: 178,
	knob_white: 210,
	knob_yellow: 55,
	// The six pedal backdrops keep the colour of the pedal they replace.
	jtune: 190,
	compressionX: 0,
	distorjawn: 350,
	delayed: 130,
	reverb2: 22,
	synth: 265,
	pedal_harmonizer: 210,
	pedal_de_esser: 168,
	pedal_modulator: 286,
	pedal_pitch_shift: 32,
	pedal_gate: 96,
	pedal_slider: 196,
	pedal_overdrive: 8,
	pedal_wah: 44,
	pedal_chorus: 336,
	pedal_vibrato: 268,
	// the paperwork keeps one calm hue: a quote, an invoice, a receipt and
	// their kin are the same family of paper
	quote: 210,
	invoice: 210,
	receipt: 210,
	sale: 210,
	order: 210,
	return: 210,
};
const hueFor = name => (HUE_OVERRIDES[name] != null ? HUE_OVERRIDES[name] : hashHue(name));

const styleKeys = Object.keys(STYLES);
const iconNames = Object.keys(ICONS);
// Every set ships in a light and a dark cut. The dark cut is what the desktop
// asks for when the active colour scheme is dark; it is written beside the light
// one as <style>_dark, so the same glyph library serves either face.
const CUTS = [
	{ suffix: '', dark: false },
	{ suffix: '_dark', dark: true },
];
let written = 0;

for (const style of styleKeys) {
	for (const cut of CUTS) {
		const dir = path.join(DIR, style + cut.suffix);
		fs.mkdirSync(dir, { recursive: true });
		for (const name of iconNames) {
			const glyph = GLYPHS[ICONS[name]];
			if (!glyph) { throw new Error('Missing glyph for ' + name); }
			// Jog wheels, knobs and pedal backdrops are hardware with their own
			// full-bleed art, not square tiles with the glyph inside one.
			const svg = JOG_NAMES[name]
				? (JOG_WHEELS[style] || JOG_WHEELS.cartoon)(hueFor(name), cut.dark)
				: PEDAL_NAMES[name]
					? pedalArt(style, name, hueFor(name), cut.dark)
					: KNOB_NAMES[name]
						? knobArt(style, hueFor(name), cut.dark)
						: STYLES[style].render(hueFor(name), glyph, 0, cut.dark);
			fs.writeFileSync(path.join(dir, name + '.svg'), svg);
			written++;
		}
	}
}

// The now button reads the time machine's state in its tile: at home it wears
// the same yellow the button's background turns, and while the machine walks,
// the same blue. The pair is rendered by every style from its own hue - the
// styles build all of their colour out of it - and the plain now.svg is left
// alone for the controls that want only the set's colours (the inventory page
// button among them).
const NOW_STATES = { 'now here': 60, 'now time machine': 240 };
for (const style of styleKeys) {
	for (const cut of CUTS) {
		for (const name in NOW_STATES) {
			const svg = STYLES[style].render(NOW_STATES[name], GLYPHS[ICONS['now']], 1, cut.dark);
			fs.writeFileSync(path.join(DIR, style + cut.suffix, name + '.svg'), svg);
			written++;
		}
	}
}

console.log('Wrote ' + written + ' icons across ' + styleKeys.length + ' sets x 2 cuts (' + styleKeys.join(', ') + ')');
