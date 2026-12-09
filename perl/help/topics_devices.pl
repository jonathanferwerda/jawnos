	# ------------------------------------------------------------ devices
# Help registry part 9 of 9: the watch, the deck, the pico, the bridge and the help pages.
package help;

use strict;
our %topic;

$topic{'watch'} = {
		title => 'The T-Watch', category => 'devices',
		summary => 'A wrist clock, notifications and app buttons.',
		body => [
			'The T-Watch is the wearable: a clock that also shows notification lines and screens of app buttons, logs steps, wakes when you raise your wrist to look at it or double tap the screen, and can listen for a voice command. A button you press on it runs that app\'s movement in JawnOS, and a command button runs on every machine unless it names one.',
			'When a notification is due it wakes the screen and shows its time, app and line over the clock, with every button still reachable; tap the face to close it. The Not button replays the last few that fired, newest first, and says "No notifications" when none have.',
			'A button whose toggle is running wears a yellow ring rather than a yellow fill, so the app\'s own colour stays visible. A command reports its outcome on the button that was pressed: an every-machine command flashes green for two seconds when every machine took it and red when one did not; a command naming a machine flashes red only when it could not be handed over at all. When the named machine is away, the house relay keeps the press and delivers it there once that machine is back.',
			'Its listening mode - off, any speech, or a wake word such as Hey Jawn or Jawn Do - is set from the watch row in the Embedded panel; see Voice and wake words. A spoken start or stop for an app named in the house runs it - "Hey Jawn, start Email Test" - and anything else it hears is taken to the Guide as a message, never filed as a note.',
			'The Rec button is a voice memo: hold it, speak, and let go. The clip is transcribed and filed in Notes as a note, and the watch keeps its ten most recent memos - an older one is dropped when the eleventh arrives.',
			'The Com button is push-to-talk: hold it and speak, and it records until you let go. The words are treated as though the wake word had just been said - a recognised start or stop runs, and anything else is taken to the Guide.',
			'Its Net page, opened by the Net button on the app-buttons screen, carries the Wi-Fi, AP, tilt and Bluetooth switches, the Wigi button under BT - which shows how many taps are waiting to be delivered - and the Bluetooth line beside it, which wraps when the bridge\'s name is long.',
			'Its status bar carries the battery (with the time in its place whenever the clock is not the screen you are on) and, hard against the right edge, the name of the machine it is talking to - its homebase - in place of an address.',
			'An answer to a request the guide associate handles arrives on the watch itself: the words on screen, and the voice over its speaker unless the Audio replies toggle on its Embedded row is off.',
			'It talks to JawnOS over Bluetooth through a bridge running on a nearby phone or desktop, and stays with the machine it was paired to (its homebase) - another machine that links to it lets it go again.',
			'A Now Me or BT Now Me from its row in the Embedded panel hands it the Wi-Fi of the machine you pressed it on, so a watch paired over Bluetooth joins the house network without a key being typed. If that machine has been renamed since the pairing, the first re-link repairs the stored homebase.',
			'The watch, deck and Pico join 2.4 GHz Wi-Fi only. A 5 GHz network is refused, and a saved 2.4 GHz twin is used when the machine is on the 5 GHz name.',
			'Its Radio tab shows the channel and the last packet\'s RSSI and SNR, and its Embedded row in the panel carries the same Frequency, Spreading factor, Bandwidth and Transmit power settings as the deck, delivered by Now Me.',
		],
		verified => '2026-12-08',
		related => [ 'voice', 'ble_bridge', 'tdeck', 'embedded' ]
	};
$topic{'tdeck'} = {
		title => 'The T-Deck', category => 'devices',
		summary => 'A handheld terminal with a keyboard and GPS.',
		body => [
			'The T-Deck is the handheld: a keyboard, a touch screen and GPS in a device small enough to carry. It acts as a handheld terminal — a "teletype" — for the machine it is talking to, and it can report where it is.',
			'It can also listen for a voice command: its Voice setting on the Embedded row - Voice: Off, Voice: Any speech (VAD), or Voice: Hey Jawn - starts a clip when it hears speech and sends it to JawnOS to transcribe. See Voice and wake words.',
			'Its Set room is grouped into Screen, Radio and System tabs. Screen carries brightness, volume and the typewriter font, Radio carries the LoRa broadcast and receive toggles and the AP and WiFi credential sends, and System carries Sleep, Save, Restore, Clear Text, Delete and Diag.',
			'Diag is the boot record. When it is lit, the deck appends why each boot happened - the reset reason, the sleep or wake cause and the last step its sleep path reached - to its internal storage, so a crash that ran with the cable out can be read back after the next start. Read it over the USB console with JAWNDIAG dump, or turn it off there with JAWNDIAG off.',
			'An explicit Now Me or BT Now Me also hands the deck this machine\'s Wi-Fi, and repairs a homebase named by an older machine name.',
			'Its radio is 2.4 GHz only; a 5 GHz network is refused.',
			'Its T-Deck row in the Embedded panel also carries its radio and GPS settings. Use the GPS turns the receiver on or off, Constellation chooses GPS + GLONASS (the default), GPS + GLONASS + BeiDou, GPS + BeiDou, GPS only, GLONASS only or BeiDou only, and Update rate sets 1, 2 or 5 Hz. Beside them sit the LoRa mesh controls, shared with the watch on the same 433 MHz band: Frequency (MHz) (433.0 by default), Spreading factor (SF7 to SF12, SF9 by default), Bandwidth (125, 250 or 500 kHz, 125 by default) and Transmit power (dBm) (0 to 22, 22 by default). They are saved on the row and pushed to the deck with Now Me, which keeps them in its config.json. The Radio tab also shows the configured frequency, spreading factor, bandwidth and transmit power, and the RSSI and SNR of the last packet it heard.',
			'On the raw mesh the deck listens before it talks: it checks that the channel is clear before transmitting, reports the RSSI and SNR of each packet it receives, and re-arms its receiver after a send. LoRaWAN still takes precedence: while it is enabled the raw mesh broadcast and receive stand down, and turning LoRaWAN off brings the raw mesh back with its saved settings.',
			'The radio is specific to its band. The T-Deck\'s SX1262 front-end and antenna are made for one band, and LilyGo sells 433, 868 and 915 versions: a 433 deck must stay on 433, and an 868 or 915 deck must use its own band. The band dropdown in the Chat LoRa panel lists every LoRaWAN region but is not a hardware selector - choosing EU868 or US915 on a 433 deck will not make it work there.',
			'The Constellation and Update rate apply to the deck\'s L76K module; a deck on the u-blox fallback keeps its default constellation and 1 Hz. Turning Use the GPS off releases the UART, and turning it on schedules the bring-up for the next idle or sleep window, so it is optional and never blocks a room.',
			'Sleep is the battery saver. The button is a toggle: when it is lit, the deck turns off WiFi, Bluetooth, LoRa receive and the microphone after the screen has gone dark, and spends the idle time in light sleep. A touch, a key or a move of the trackball wakes it and the screen comes back. A deck on USB keeps its radios up, since the cable is supplying the power.',
			'Recordings, voice clips and the generated chimes are written to the SD card when one is mounted; without a card they fall back to the deck\'s internal storage. Config stays on internal storage either way.',
			'Its room buttons behave like the watch\'s: a running toggle wears a yellow ring rather than a yellow fill, and a command reports its outcome on the button - green for two seconds when every machine took an every-machine command, red when one missed it or a command naming a machine could not be handed over.',
			'The Pen page has a target dropdown at the top: Guide sends the typed line to the house\'s Guide, whose answer comes back in the room, while Pen keeps it in a Pen conversation. When the target is Pen, the second dropdown picks which conversation the line joins; with no conversations yet it shows the default one and the house\'s saved conversation takes the turn. Both choices are saved with the rest of the deck\'s config.',
		],
		verified => '2026-12-04',
		related => [ 'watch', 'pico', 'ble_bridge', 'voice' ]
	};
$topic{'pico'} = {
		title => 'The Pico', category => 'devices',
		summary => 'A microcontroller that drives real pins.',
		body => [
			'The Pico 2W is the hands-on device: it drives real-world pins — LED, relay, servo, switch — and holds a small LCD. Jobs are scheduled on it and fire when their time comes, so it can act on the physical world on JawnOS\'s behalf.'
		],
		related => [ 'tdeck', 'watch', 'embedded' ]
	};
$topic{'ble_bridge'} = {
		title => 'The Bluetooth bridge', category => 'devices',
		summary => 'How the watch and boards reach JawnOS.',
		verified => '2026-10-17',
		body => [
			'The devices speak Bluetooth Low Energy, but JawnOS itself is reached over the network, so a small bridge sits in between: a Bluetooth central (on a phone, or on a desktop) that links to a device and relays messages to and from JawnOS over a local socket.',
			'The bridge is the same piece of software on both platforms, so a watch links to whichever machine is in range and can bring its own apps with it.',
			'Each device names itself in a Bluetooth scan response: a small JawnOS payload carrying its chip id and purpose (watch, deck or board). The bridge recognizes that payload before it connects, so a crashed board or a fresh one is adopted and restored without touching its network, and a device already in the fleet comes back to its role as soon as it is in radio range.',
			'A T-Watch is a one-link device, so it stays with the machine it was last paired to from the watch row (its homebase). Another machine that links to it releases it again, so a button press always lands on the right machine. If the homebase drops off the mesh - a phone that switches off - another machine takes the watch over after a while, and hands it back the moment the homebase is seen again. A homebase that merely leaves the network keeps it - only one gone long enough to stop waiting hands over. A button you press on the watch is applied by the machine holding the link, so it lands whatever machine you were looking at; a command button runs on every machine unless it names one.',
			'If a machine is renamed, a device paired to its old name is not stranded: an id no machine answers to is stale, the next machine that links to the device takes it over, and that Now Me rewrites the pairing.',
			'The bridge itself is not limited to one radio: it holds four links by default, and a machine that can carry more may be set up to 25, each named by its address, so a watch, a deck and a board can stay linked together. Sends and releases name the radio they mean, which is what keeps one device\'s message from being applied to another. A message addressed to another chip is relayed to whichever machine holds that device, so devices on different bridges still reach each other, and a phone bridge can carry a watch-to-deck message with no WiFi at all.',
			'You can ask whether a device is up - "is the deck online?", "is the watch connected?" - and the house answers from the last levels pass, naming a board it does not know rather than guessing. A deck, watch or Pico that is on the house network can also be updated over WiFi from the staged firmware: "update the watch over wifi" sends the image this machine already holds, looked up by the device\'s purpose, so no file has to be picked in the browser.',
		],
		related => [ 'watch', 'tdeck', 'pico' ]
	};
$topic{'find_phone'} = {
		title => 'Find your phone', category => 'devices',
		summary => 'Ask where the house last heard from your handset.',
		body => [
			'The house knows your phone by the lines you gave it under Phone, and by the handset itself once it is on the mesh. Ask "where\'s my phone" (or "find my phone", "have you seen my phone", "locate my phone") and JawnOS reads the newest place the phone itself reported, names the measured place it was near, and says when it was there.',
			'With no place fix it answers presence only - "I last heard from your phone <when>; it has not reported a place" - from the handset\'s last contact. It does not guess a location it does not know.',
			'If the house carries more than one handset, name the one you mean ("where is my Pixel phone") so the answer is not ambiguous. A question about the battery, the number or the signal is not a location question and goes to the Guide.',
		],
		verified => '2026-12-02',
		related => [ 'phone', 'watch', 'ble_bridge' ]
	};
$topic{'help_app'} = {
		title => 'This Help app', category => 'features', app => 'help',
		templates => [ 'templates/apps/help.html.ep', 'public/js/manager/help.js', 'public/js/manager/help/03_pending.js', 'public/js/manager/help/04_lessons.js', 'public/js/manager/help/05_labels.js', 'public/js/manager/page_agent.js' ],
		controls => [ 'Ask, or ask it to do it', 'Back to the topics', 'Take the tour', 'Labels', 'Show or hide a label on every control (Alt+Shift+L)', 'This answer was good', 'This answer was not good', "What I've learned", 'Accept', 'Dismiss', 'Forget' ],
		summary => 'The map you are reading now, and its guide.',
		verified => '2026-12-09',
		body => [
			'Help is the built-in guide. Search it, browse by category, or open it contextually: press F1 to read about the window you are focused on. The question-mark button in a window\'s title bar opens a Guide associate for that window — the same Guide, in a chat of its own, already aware of the window it came from. The Take the tour button at the foot of the window replays a short tour of the desktop: its windows, the start menu and its System page, the dock and its pseudonyms, Configure, and how to ask the Guide.',
			'Press Alt+Shift+L, or the Labels button at the foot of the window, to name every control on the page: each one is outlined and carries a small label saying what it does — the same words its hint or its own text already uses — with the id, name or class that names it in smaller type beneath. The labels follow the window in front and the desktop around it; only a label itself takes a press, and pressing it opens that control\'s Help topic, while the window works underneath everywhere else. Press the same keys again, or the button, to put them away. It is there for the moment a page is a set of shapes you cannot read yet.',
			'Each topic hands you to the Guide along the foot: pick a model and ask. It answers in a chat, and it can also act on the screen. "Show me pictures of George Michael" searches your records and opens the photo browser on them; "how far have I walked this month" and "when am I expected to be 180" are read from your own logs; "show Demo City on a map" centres the travel map; "where was I on September 18th" reads the recorded place fixes; and "play Friends" plays every episode it matches, as a list. Asked "when did I last have a beer" or "when am I next free", it reads the oldest, newest and next matching appointment from your own records (across the appointments log and the other tables), and the time machine reads them the same way. It reports each step as it goes, and when the model returns its working beside the answer a small thinking control opens it.',
			'It writes only with your say-so: the Confirmation Requirement. Ask it for an appointment and it stages the proposal and shows you what it would save; nothing is written until you confirm. Ask it to change one you already have — "delay email test by 5 minutes", "make it last 10 minutes", "move it to tomorrow at 3pm" — and it stages that too, then applies it in place. "Stop email test", "stop it in 10 minutes" or "stop it at 5pm" stops the running one at once; "delete the email test one that\'s coming up" (or "the one from yesterday at 3:30pm", "the one a week from now") deletes one, staged for a yes. Say "undo that" and it puts your last change back. The Guide\'s associate - the chat panel that opens at a window\'s size, the same Guide and so carrying every one of these powers - opens with the caret in its composer, ready for the first word, and the box grows to five lines as a question gets long; it carries a Confirm tick beside its close button: untick it and the Guide saves what it proposes without asking. Its configure button also holds Staged: everything the Guide is holding for a yes shows there, each row with a thumbs-up to save it and a trash to throw it away, showing what it is, when, and - when you gave one - how long it lasts, and the chat you left is still there when you come back. It never sends or pays, and never deletes without a yes. While a change is held for a yes, the Guide window shows it in a strip above the composer, with Confirm and Cancel; it is the same proposal a watch can confirm by speaking, and it disappears once either answer arrives.',
			'It can read the weather and answer a history or visit question without a model, and with a window\'s app open it can run that app\'s own actions - read the timers, count a mail folder, add a shopping item - with a write still waiting for your yes.',
			'It can give an appointment or a bill a recurrence in your own words too: "every third Saturday of the month", "every Tuesday for the next 6 weeks except on holidays", "the next five full moons", "my mom\'s next 5 birthdays", or "every anniversary of the birth of Abraham Lincoln until my mom is 80". The appointment you are starting is always the first occurrence. If a detail is missing - a birthday it does not have, or which Tuesday you meant - it opens an associate to ask, and the schedule finishes once you answer.',
			'A name can mean more than one thing - "music" the app or a club called Music, or two people called John Smith. When that happens the Guide asks which one you mean instead of picking for you, and the action then runs on the one you chose. You can name the one you mean more exactly: app:music or club:music fixes the kind, maple/john the house, and john#7f3a the short id shown beside the name. The same rule applies to names spoken to a watch or sent to another machine.',
			'You can also teach it your own word for a thing: say "call sleep zzz", "aka zzz for sleep", or "zzz means sleep", and the Guide remembers it; "forget zzz" drops it. In People, open a construct\'s row to see the other names it already answers to and add one; the x beside a chip forgets it. A word that already means something else is refused rather than made ambiguous. Aliases are kept with the house settings, so every machine understands them, and they work in the chat, on the watch and in commands sent to another machine.',
			'There can be several associates at once: the + in a panel\'s bar opens another, each with its own thread, its own window and help topic, at a window\'s size and stacking in the order you press them, and each with its own proposal waiting for a yes - a page agent renews to the window in front, so it always works on the one you are looking at, and its window history says what was opened and closed. Double-pressing the Assistant button shows the Agents list, where every associate and coding conversation is kept, named by its own words, and a press away from being re-opened or thrown away (see Agents). Its config menu also carries Speak the replies; ticked, each answer is spoken as well as written, through the voice set under Configure → Misc → Speech (Piper first — the same voice the watch\'s answers use).',
			'On the Internet window the question mark is replaced by the Guide\'s page-agent button: press it and the Guide is attached to that window\'s form — it can read the visible fields and fill them in for you, from what you discussed in the conversation, from your records (an appointment, a note, a message, a measure, a place) or from another field on the same form, and it can press the form\'s own buttons. It follows the window in front: open another window and the next turn reads and fills that one, and its window history says what has been opened and closed. Say "fill this in from what we talked about" or "put my phone number in there"; it reports each field it filled, and a green flash shows where the value landed. Closing the panel detaches it. Every other window keeps its question mark for help. It never fills a password field, and never presses Send, Pay or Delete. In any app\'s associate it can also work the window\'s own controls without attaching to the form: press a button, send the app\'s keyboard shortcut, choose an option, focus, hover or scroll, and it checks that the state really changed - a shortcut with Ctrl, Alt or Meta needs your confirmation first.',
			'A thing the visibility rule hides is neither named nor opened here unless its padlock is open, so a hidden album stays out of sight until you unlock it.',
			'It can also tell another of your machines what to do, by name - "on the table, play Friends" - and that machine\'s own guide reads the command there, so it stays on that machine.',
			'You can speak instead of typing: if you press Send with the box empty, the guide starts listening, and Stop turns what you said into words in the box. It uses the same speech-to-text the watch uses. When the Guide\'s transcription role is set to Android on-device (Configure → Plat), the phone\'s own recogniser answers the microphone instead: the words appear in the box as you speak and settle on the final transcript, and no recording is kept. Any other choice, or a machine without the phone\'s recogniser, records the clip and sends it to the house as before. The Converse button turns it into a conversation: the mic opens again after each answer, and the clip ends itself once you stop talking - the pause is measured against the room\'s own noise, learned from the microphone exactly as the keyboard\'s dictation learns it, so a fan or a steady hiss does not keep the mic open - and each thing you say is the next turn of the same thread. Say or type "hey jawn" (or "jawn do") to start one, and "bye jawn" or the End button to stop; while it is on, the button is red. An on-device "hey jawn" listener will call the same switch when its model lands.',
			'Tick the Coding box in the composer (set its model under Configure → Plat → Coding) and the same box becomes the Coding agent. It can change JawnOS\'s own code, check it, and ship it - bumping the version, committing and pushing to GitHub, then restarting - so the program can mend itself from a plain request. When the Guide does not know how the house does something, it asks the Coding agent - which only reads the code and never writes - and a learned control can take a value, such as a seek percentage.',
			'Under each answer - in the Help window and in every associate - is a small good / not-good pair. Press the one that fits and the verdict is kept with the question and the reply, so the guide\'s answers can be judged over time. When the answer pressed a control, a thumbs-up also offers that control as a gesture to approve.',
			'For a task the Guide cannot do, open the associate\'s configuration menu (its gear) and press Watch me, just above Staged, or press Watch me in the Help window: a yellow border appears and a bar says "Watching - do the task, then press Done." The page agent records your presses, keys and field changes - never a password or a secret field - as one multi-step gesture for the app you actually worked in, named from the task words and filed as proposed; approve and merge it in Configure -> Plat -> QA like any other gesture. A Test button then replays what it learned on the same window. An appointment window is scoped by its part of speech, so a task taught on a service appointment is offered on other service appointments and not on a product one.',
			'Drag the assistant onto a control or a window and it explains it. While you drag, a bullseye follows the pointer and the thing under it is outlined, so the drop is never a guess; the element flashes when you let go. When it answers that it does not know an element - a table cell, a label, a figure - say "let me show you where this is read" (or simply drag it again right after it says so), then drag it onto that element. It reads what the element shows, says it back ("got it"), and writes the reading down as a read-only jawncode capability, so the next time you ask it reads the current value from the same place. A learned reading is live, never a frozen number; a reading it can no longer find is said so plainly instead of guessed. Open What I\'ve learned to see every learned reading in a section of its own, above the rule suggestions: its name with the underscores turned into spaces, the words that call it up, and the jawncode source behind a disclosure. Press Forget to remove one - it stops being read at once and will not come back.',
			'Above the topic list is What I\'ve learned. Press it and the window shows the learned readings first - each with its words, source and a Forget button - then the question shapes you have asked more than once, with how many answers worked and how many did not. Each row carries the rule the Guide would follow in an editable box: change the words, then press Accept to keep it, or Dismiss to stop being offered it. An accepted rule is used the next time you use its words; a dismissed one does not come back. Press Back to the topics to return.',
			'You can also teach it new verbs at runtime (Intelligence → Rules): each is a small command naming a primitive and its parameters, and because it is a setting it syncs, so every machine understands the same commands.'
		],
		steps => [
			'Press the page-agent button in the Internet window\'s title bar to attach the Guide to that page.',
			'Ask it to fill the form — "fill this in from what we talked about" — and check the green flash on each field it filled.',
			'Ask it to press the form\'s own save or open button when you want the change carried out; close the panel to detach it.',
			'In any app\'s associate, ask it to press one of the window\'s buttons or use the app\'s own shortcut; it says whether the state actually changed, and asks which control you mean when two share a name.'
		],
		related => [ 'hints', 'handbook', 'assistant', 'voice' ]
	};
$topic{'learned_abilities'} = {
		title => 'Learned abilities (jawncode)', category => 'features', app => 'help',
		templates => [ 'templates/apps/help.html.ep', 'public/js/manager/help/04_lessons.js' ],
		controls => [ 'Disable', 'Forget' ],
		summary => 'The abilities the Guide has written for itself: what they are, where to read their source, and how to turn one off.',
		verified => '2026-12-08',
		body => [
			'A learned ability is something the Guide can do that was written down in jawncode rather than built in. A definition is a small jawncode program: the words that call it up, a one-line description, and the steps it runs. A gesture is one action on the screen - a press, a key, or a field filled - kept so it can be replayed on the same kind of window. A binding names a built-in action and its settings, and a plan is a rule the Guide uses to answer data questions. Each one is proposed first; nothing runs until it is approved and merged.',
			'When the Guide needs an ability it does not have, it can author a definition from your own words and bring it to you for approval - ask it for a value it does not know how to read, for example. The jawncode source is kept with the ability and is always visible and reviewable: open What I\'ve learned in Help, then press Show its jawncode under a definition (or Show its action under a gesture). A learned reading - a definition whose whole body is one read - also has its own section there, above the rest.',
			'Press Forget to remove a learned reading, or Disable to remove any other learned ability. Either way the name leaves the house\'s active list, so the Guide stops using it at once, while the row keeps its history. The full review surface - every proposal, its source, and Build, Approve, Merge and Disable - is Configure → Plat → QA. What I\'ve learned in Help lists the same abilities where you asked for them.',
			'Ask by voice: "what have you learned?", "forget that reading", "accept that lesson". The Guide lists the same active abilities it can run.'
		],
		related => [ 'help_app', 'assistant' ]
	};
$topic{'live_docs'} = {
		title => 'Live docs', category => 'functions',
		templates => [ 'perl/help.pl', 'templates/apps/help.html.ep', 'public/js/manager/help.js' ],
		verified => '2026-12-07',
		summary => 'Help pages that carry a value read when the page is drawn, and examples that open what they describe.',
		body => [
			'Most help is written once and read later, so a version number typed into a sentence goes stale. A live doc fills the value when the page is drawn instead: this page was drawn on {{live:machine}} running JawnOS {{live:version}}, and it is one of {{live:topics}} topics. Open the topic again and the value is read again.',
			'A live value is written as {{live:example_token}}, with a name from the list between the braces. Only these names are filled: version (the installed JawnOS version), machine (this machine\'s name), now (this machine\'s clock at the moment of drawing), ollama (whether a local Ollama answers here), models (how many assistant roles have a model set), languages (how many languages the translator offers), topics (how many help topics this copy carries) and crew (the crew abilities, where that module is loaded). Anything else - a misspelling such as {{live:versoin}}, say - is left on the page exactly as written, so it is visible and does nothing.',
			'Every value is read from the running system, and every one of them is inert text: it is escaped along with the rest of the paragraph, so a machine name can never become markup. Nothing is evaluated, looped over or read from a file a person did not add to the token list by hand.',
			'A topic can also carry runnable examples. Press the button and JawnOS opens the app, or Configure on the named tab, at the place the line describes - the same path the Open button and the Configure tabs already use. There are only two shapes, an app to open and a Configure tab to show; an example holds no URL, no shell command and no path.',
		],
		examples => [
			{ open => 'app', app => 'music' },
			{ configure => 'plat' },
		],
		related => [ 'help_app', 'configure', 'platform' ]
	};
$topic{'keyboard_shortcuts'} = {
		title => 'Keyboard shortcuts', category => 'features',
		summary => 'The keys that move windows and drive each app, gathered on one sheet.',
		verified => '2026-10-24',
		sheet => 1,
		body => [
			'Shortcuts fall into two groups. The desktop keys work whatever is in front: moving, maximising and closing windows, the app switcher, the start menu, dialog boxes and Help itself. An app\'s own keys act only while that app is the front window, and never while the focus is in a text field - a field keeps the space bar, the arrows and Enter for typing. The Super key is the Windows key on a PC and the Command key on a Mac; Folders also accepts Cmd wherever Ctrl is named, while a Terminal keeps Cmd for the browser.',
			'The sheet below is built from the same lists that each app carries on its own Help page, so the two cannot drift apart. Every app with keys of its own is listed here under its name, and the heading is a link straight to its topic. The keys named with an app are the ones worth learning; ordinary form keys such as Enter to press the focused button are not repeated for every box.',
			'The same sheet can be written out as a file for printing or for reading away from the screen: run perl scripts/keyboard_shortcuts.pl from the jawnos folder, which regenerates docs/KEYBOARD-SHORTCUTS.md from this registry. Add --check to the command to ask whether that file is still current; it exits non-zero when it is not.',
			'You can also ask the Guide for one: "what\'s the shortcut for closing a window" reads this same sheet and answers with the keys. Name the action (close, minimise, maximise, the start menu or Help) and it finds the row.',
		],
		related => [ 'windows', 'start_menu', 'search', 'folders', 'terminal', 'hints' ]
	};
1;
