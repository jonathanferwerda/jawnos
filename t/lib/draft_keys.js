#!/usr/bin/env node
// Exercise the shared conversation-key walk in public/js/manager/text_history.js
// through the two composers that use it: chatHistoryKey in chat.js and
// mailDraftKey in mailbox.js.
//
// Only the three functions are evaluated; the files around them bind browser
// handlers at load time. mailWindowFor/mailPick/mailState/mailQuery are faked
// from one mutable conversation, so the two surfaces are asked the same
// question. Output is one assertion per line: "ok <name>" or "not ok <name>",
// and the exit status is the number of failures.

'use strict';

const fs = require('fs');
const vm = require('vm');

const [storePath, chatPath, mailboxPath] = process.argv.slice(2);

function grab(source, name) {
	const m = source.match(new RegExp('function ' + name + '\\([\\s\\S]*?\\n\\}'));
	if (!m) {
		console.log('not ok ' + name + ' is found');
		process.exit(1);
	}
	return m[0];
}

const store = fs.readFileSync(storePath, 'utf8');
const chat = fs.readFileSync(chatPath, 'utf8');
const mailbox = fs.readFileSync(mailboxPath, 'utf8');

const conversation = { thread: '', phone: '', contact: '', section: '', email: '' };

const sandbox = {
	localStorage: {
		getItem(key) { return key === 'mail_email' ? (conversation.email || null) : null; }
	},
	// The window object only has to be non-empty for mailWindowFor's callers.
	mailWindowFor() { return { length: 1 }; },
	mailPick(kind) { return conversation[kind] || ''; },
	mailState() { return { section: conversation.section }; },
	mailQuery(win, selector) {
		return {
			attr(name) {
				if (name !== 'section' || selector.indexOf('.mail_subsection.active') < 0) { return null; }
				return conversation.section || null;
			}
		};
	}
};

vm.createContext(sandbox);
vm.runInContext(
	[grab(store, 'jawnosDraftConversationKey'), grab(chat, 'chatHistoryKey'), grab(mailbox, 'mailDraftKey')].join('\n\n'),
	sandbox
);

let failures = 0;
function ok(name, condition) {
	if (!condition) { failures++; }
	console.log((condition ? 'ok ' : 'not ok ') + name);
}

function reset(next) {
	conversation.thread = '';
	conversation.phone = '';
	conversation.contact = '';
	conversation.section = '';
	conversation.email = '';
	Object.keys(next || {}).forEach(function (k) { conversation[k] = next[k]; });
}

function keys(next) {
	reset(next);
	return { chat: sandbox.chatHistoryKey({}), mail: sandbox.mailDraftKey({}) };
}

// --- the walk is the same shape on both surfaces -----------------------------
let k = keys({ thread: 't1', phone: '5550001', contact: 'c1', section: 'sms' });
ok('a group thread wins for Chat', k.chat === 'chat:thread:t1');
ok('a group thread wins for Mailbox', k.mail === 'mail:thread:t1');

k = keys({ phone: '5550001', contact: 'c1', section: 'sms' });
ok('then the phone number for Chat', k.chat === 'chat:phone:5550001');
ok('then the phone number for Mailbox', k.mail === 'mail:phone:5550001');

k = keys({ contact: 'c1', section: 'sms' });
ok('then the person for Chat', k.chat === 'chat:contact:c1');
ok('then the person for Mailbox', k.mail === 'mail:contact:c1');

k = keys({ section: 'sms' });
ok('then the room for Chat', k.chat === 'chat:section:sms');
ok('then the room for Mailbox', k.mail === 'mail:section:sms');

k = keys({});
ok('and nothing for a window with no conversation (Chat)', k.chat === '');
ok('and nothing for a window with no conversation (Mailbox)', k.mail === '');

// --- the namespaces never cross ----------------------------------------------
k = keys({ thread: 't1', phone: '5550001', contact: 'c1', section: 'sms' });
ok('Chat never names a mail: key', k.chat.indexOf('mail:') < 0);
ok('Mailbox never names a chat: key', k.mail.indexOf('chat:') < 0);
ok('the two keys for one conversation differ', k.chat !== k.mail);

// --- Mailbox's own rung: the email account -----------------------------------
k = keys({ section: 'email', email: 'testing@example.test', phone: '5550001' });
ok('the email account is Mailbox\'s conversation', k.mail === 'mail:email:testing@example.test');
ok('the account comes before the phone', k.mail.indexOf('phone') < 0);
ok('Chat has no email rung and walks on to the phone', k.chat === 'chat:phone:5550001');

k = keys({ section: 'email' });
ok('an email section with no account is still that room (Mailbox)', k.mail === 'mail:section:email');
ok('an email section with no account is that room (Chat)', k.chat === 'chat:section:email');

k = keys({ thread: 't1', section: 'email', email: 'testing@example.test' });
ok('a thread still wins over the email account', k.mail === 'mail:thread:t1');

done_testing();
function done_testing() {
	process.exit(failures > 99 ? 99 : failures);
}
