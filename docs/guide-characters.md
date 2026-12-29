# Guide characters

The Guide wears one of seventeen avatars. Jawn keeps his own hand-written
template (`templates/persona/face.html.ep`), now a painted raster rig like the
rest; Froggoli, Shrobbes, Pillow, Mr. President, Mr. Sun, Strawbeery,
Leo-nard, the Appetite Advocate, Alien, Canary, Squirrelly, Madam Withdrawal,
the Doctor, Scarapy, Lily's boyfriend and the Disoriented Cat are data files
under `lib/JawnOS/Domain/Characters/`. Every one of them runs on the same
`public/js/manager/persona_face.js` engine, so the idle repertoire is identical:
breathing and blinking, `look`, `stretch`, `yawn`, `wink`, `dance` and `doze`,
the resting mouth, and the eight moods. The resting loop is timer-scheduled at
20 fps; an act, a mood transition, or the gaze returning to centre returns it
to the display's rate.

The eyes follow the pointer on the desktop companion and on the Intelligence
Guide faces (`#health_guide_face`, `#health_guide_room_face`): `guide.js` aims each
mounted rig with `thejawnFaceAimGaze` (the local-span `thejawnFacePointerGaze`
math, the same idea as the companion's `thejawnCompanionGaze`) while the
pointer moves, and lets it glide back to centre with
`thejawnFaceRelaxGaze` after 2.5 seconds still, like the companion. A 300 ms
poll runs only while an aim is fresh, so a remount or a character swap during
that window lands on the current aim too; Idle and reduced motion keep the
mood's own rest gaze.

The chosen character is a house-wide setting, `health/guide_character`, picked
in **Intelligence → Guide → Guide character**. A machine that chose a character or
Shuffle cadence before the setting became house-wide keeps its own row, and the
readers fall back to it when no house row exists (`guide_character_setting`). The same avatar is drawn on the Guide
pill's portrait, in the large scene on the Guide stage, and on the desktop
companion. Each avatar dresses for the day: Jawn rotates his wardrobe (the
hoodie joined it) and wears an accessory (the suit keeps its tie), and every
data character rotates its plain outfit and two more, wearing its accessory on
the same calendar day. Changing it swaps all three at once, and the stage behind the
large figure becomes that character's place for the day (see Environments). The picker also offers
**Shuffle**: the setting value `shuffle` resolves by slots of the chosen
cadence through the whole cast order (`guide_character_shuffle_id` in
`GuideCharacters.pm`), so the avatar changes on the cadence — five
minutes to twenty-four hours, twelve hours by default (the `Shuffle every`
dropdown that appears when Shuffle is picked) — with nothing stored and
every surface agreeing; the speaking voice follows the slot's character.
Slots are aligned to the epoch in multiples of the cadence, so at twelve
hours they turn at 00:00 and 12:00 UTC.

## Character style

**Intelligence → Guide → Character style** picks the painted look, a house-wide
setting `health/guide_character_style` read by `guide_character_style()` in
`GuideCharacters.pm` (unknown or missing values are `cartoon`):

- `cartoon` (the default) is the original flat vector set in
  `lib/JawnOS/Domain/Characters/<id>.json` (Jawn: the vector
  `templates/persona/face.html.ep`), drawn by the canvas and cairo vector
  paths. These are the rigs the cast wore before the painted repaint.
- `semi-realistic` is the painted raster set. A cast character's
  semi-realistic art is a data file in
  `lib/JawnOS/Domain/Characters/semi-realistic/<id>.json` (its art layers
  under `public/images/characters/<id>/semi-realistic/` for Strawbeery's
  realistic set, or the shared cast layers its `href`s point at); Jawn's is
  `templates/persona/face_semi_realistic.html.ep`, the raster face that
  shipped as his only face between the repaint and this restore.
- `realistic` is the most modelled painting tier, in
  `lib/JawnOS/Domain/Characters/realistic/<id>.json`. Only Strawbeery
  has a realistic painting so far; everyone else falls back to their
  semi-realistic painting, and the picker only offers tiers the
  selected character actually has.

Each data file also carries `frame_inset`: [left, top, right, bottom], the
transparent padding inside the 200x240 rig as fractions of width/height,
measured as the union alpha bounding box of the decor and clothes layers
(Jawn's measured values live in `guide_character_frame_inset` in
`GuideCharacters.pm`). The draggable companions (WebUI, the phone overlay
and the GTK widget) clamp by this visible frame instead of by the box, so
the painted character can stand right at a screen edge with the box and its
listening ring hanging off the glass. Re-measure with ImageMagick
(`identify -format '%wx%h %@'`) when repainting a character.

The companion's words and wardrobe are server-owned too: `Voice.pm`
`voice_companion_greetings`, `voice_companion_outfits` and
`voice_companion_sizes` are the one spec the WebUI, the phone overlay and the
GTK widget adopt from the wake readings (`/manager/sound/wake` and
`/manager/sound/wake/companion?state=1`). Each client keeps a same-shaped
pre-fetch fallback so a tap or a resize never waits on a fetch, and `t/1631`
fails if a fallback drifts from the server's table. Android's native greeting
copy lives in its own repository and adopts the same fields on its next build.

`guide_character_data($id, $style)` and `guide_character_partial($id, $style)`
take the style, defaulting to the house setting, so every surface that draws
the Guide (Intelligence's pill portrait and stage face, the manager page companion,
the sound wake face and overlay, the mail faces) follows it without a reload.
A character whose semi-realistic art has not been painted yet keeps its cartoon
painting: the loader falls back per character, and the wellness reply reports
`style` (the choice) and `art_style` (what was really drawn). Picking a style
posts `guide_character_style` to `/manager/intelligence/guide`; the reply carries the
re-rendered rig and `guide.js` (`healthGuideCharacterApply`) notices the style
changed even when the character id is the same, so the faces swap with the
usual transition. The picker shows a note while Semi-realistic is chosen that
its paintings are still being made. `guide_character_check.pl <id> --style
semi-realistic` can render a styled data file for review.

Strawbeery has all three tiers. Her realistic set,
`lib/JawnOS/Domain/Characters/realistic/strawbeery.json`, points at
`public/images/characters/strawbeery/semi-realistic/` (base, sundress,
festival, iris/lid layers, mouth-open), painted with `qwen-image-3.0-pro`
(base and open mouth) and `wan2.7-image` (the two outfit layers) from her
cartoon paintings and the doodle, then split with the cast splitter. Her
realistic eyes have smaller irises than the cartoon cast, so the iris
and lid layers are cut tight to the iris and the lens is scaled to the
smaller mouth. Her semi-realistic slot holds the cast's raster repaint
of her (the painting that was her cartoon file until the vector restore).

The three sets are the cast's before-and-after-and-more: the vector
cartoon rigs were the production cast until the painted raster repaint
replaced them in place. The vector files are restored as `cartoon`
(with today's voice and role text kept, and a `frame_inset` measured
from each body path), and the raster paintings moved under
`semi-realistic/` unchanged, so Cartoon and Semi-realistic once again
draw different paintings for the whole cast. Jawn
follows the same split - vector face for Cartoon, the raster face for
Semi-realistic - after generated repaints of his exact logo shape were
attempted and rejected for reading rigid beside the cartoon (their
shading pooled a shadow crease at the stem base and broke the swoop
into the nose lobe).

## One character, one JSON file

`lib/JawnOS/Domain/Characters/<id>.json`. The id is lower case and is also the
`data-character` attribute. `lib/JawnOS/Domain/GuideCharacters.pm` loads the
files, validates that they are drawable, and falls back to Jawn for a missing or
broken one.

```json
{
  "id": "froggoli",
  "name": "Froggoli",
  "default_outfit": "plain",
  "mouth_cx": 93,
  "mouth_cy": 170,
  "palette": {
    "body": "#7ec850",
    "skin": "#eef3b0",
    "ink": "#141414",
    "sclera": "#ffffff",
    "accent": "#2a7fa0"
  },
  "body_path": "M 40 60 Q 100 10 160 60 ... Z",
  "decor": "<g> ... ears, rays, spots, hair, a nose ... </g>",
  "clothes": {
    "plain": "<path d=\"...\" fill=\"#2a7fa0\" stroke=\"#141414\" stroke-width=\"2.5\"/>"
  },
  "accessories": {},
  "role": "quick errands, reminders, and getting a small thing done now",
  "voice": {
    "name": "Froggoli",
    "self_description": "I am the hopper: quick, cheerful, and already halfway to the thing you asked for.",
    "temperament": "Eager and plain-spoken. Short sentences, a little bounce, no ceremony.",
    "axes": { "warmth": 0.8, "directness": 0.85, "humor": 0.5,
              "formality": 0.1, "verbosity": 0.25, "initiative": 0.8 },
    "examples": [ { "yes": "Right - I have got it. One hop and it is done.",
                    "no": "Certainly! Allow me to outline a comprehensive plan in twelve parts." } ]
  },
  "arms": {
    "left":  { "path": "M 50 190 C 40 202 36 214 40 226", "pivot": "50 190",
               "hand": "40 226", "color": "#8fc76a", "outline": "#141414",
               "width": 15, "hand_color": "#ece4a6", "open": 85 },
    "right": { "path": "M 150 190 C 160 202 164 214 160 226", "pivot": "150 190",
               "hand": "160 226", "color": "#8fc76a", "outline": "#141414",
               "width": 15, "hand_color": "#ece4a6", "open": 85 }
  }
}
```

- `body_path` — the silhouette, a closed SVG path (`M ... Z`). It is filled,
  outlined, and used as the mouth mask, so it must cover the eyes and mouth.
- `decor_back` — optional raw SVG drawn behind the body: a tail, the sun's rays,
  long hair, a curl.
- `decor` — optional raw SVG drawn over the body and under the eyes: ears,
  spots, short hair, a nose. Use explicit hex colours.
- `decor_front` — optional raw SVG drawn over the mouth rim and under the eyes:
  a tongue, a drool drop, a bubble.
- `clothes` — an object of outfit name → raw SVG. `plain` is required. The
  cast ships a plain outfit and two more, so the rig rotates them by the
  calendar day (three days before it repeats), exactly as Jawn rotates his
  thirteen-outfit wardrobe; a data character with only one outfit keeps it.
  Clothes paint after the eyes and mouth, so leave the mouth (around
  `x 93, y 170`) clear. A torso outfit that can hang past the silhouette
  should clip itself to the character's body, as the Disoriented Cat's
  cardigan, gown and pyjamas do with `disoriented-body-clip`: the template has
  no body clip for data characters, so an unclipped sleeve or hem shows beside
  the right edge instead of on the body.
- `accessories` — an object of name → raw SVG. The rig wears one a day on the
  same calendar day as the outfit, so a character with two accessories changes
  the prop as it changes clothes; each data character ships one. An explicit
  accessory list from a caller still overrides the daily pick.
- `palette` — `body` (the silhouette), `skin` (lids and arms, often the same as
  body), `ink` (outlines and pupils), `sclera` (eye whites), `accent` (spare).
- `mouth_fill` / `mouth_style` — the mouth interior every data character
  carries: `mouth_fill` is its colour (a warm near-black), and `mouth_style`
  is `dark` (a plain dark mouth) or `teeth` (a row of white teeth across the
  top, clipped to the animated mouth). An optional `teeth_gap` (mouth units)
  splits that row with a subtle dark gap between the front teeth. The engine rewrites the fill and the
  teeth clip with the mask and rim every frame. Jawn's painted rig uses the
  same lens mechanism without a `mouth_fill`: its open-mouth layer is clipped
  to the animated lens at his own anchors (69.5, 175.5, scale 0.76 x 0.60), the
oval hole inside his bottom loop.

## The rig contract

The template owns the animated geometry; the data only changes the drawing:

| part | fixed position | why |
| --- | --- | --- |
| eyes | centres `86,103` and `104,103`, sclera `rx 8 ry 11` | blink, wink, lid droop and gaze move them |
| brows | arcs around `y 88` | brow raise and furrow rotate them |
| mouth | `data-cx`/`data-cy`, default `93,170` | the aperture/curve engine rewrites the path |
| arms | pivots `58,166` and `142,166` | stretch, yawn and dance rotate them |
| canvas | `viewBox="0 0 200 240"` | every surface sizes the same rig |

So the body must cover x 78–112, y 92–114 for the eyes and x 63–123, y 152–188
for the mouth. A head-only character (Mr. President) is fine: draw the head to
fill that region and the clothes below it. A round character (Mr. Sun) is fine
too. The arms are hidden until an act raises them; draw a body that can carry
them, or accept that a stretch reaches out from the body's sides.

### Several rigs on one page

The desktop companion, the Intelligence Guide's stage portrait and its editor portrait
are separate `<svg>` elements and can show different characters. Every rig ships
the same readable ids, and `<use href="#...">` plus clip-path/mask/fill
`url(#...)` resolve across the whole document, not inside their own `<svg>`.
`persona_face.js` therefore suffixes each mounted rig's ids
(`thejawn-body-path` → `thejawn-body-path-sN`) and rewrites every reference at
mount and after a live swap installs fresh markup. A swap also copies the
incoming palette onto the root `<svg>`, so a Jawn arriving from a data character
is not drawn in that character's colour. Keep the template ids readable; the
scoping is a runtime concern, so the art checker and the static partial stay as
they are.

## Canvas backend

Every browser surface paints the same rig on a sibling 2D `<canvas>` when
`public/js/manager/persona_canvas.js` is loaded. The manager bundle, the
character demo and the phone overlay load it before `persona_face.js`.
`persona_face.js` compiles the mounted SVG once with `thejawnCanvasBuild` into
a model of Path2D shapes, gradients, clips, masks, groups, per-frame roles and
`[data-motion]` parts, wraps the SVG in a `.thejawn-face-canvas-host` beside a
`.thejawn-face-canvas`, hides the SVG with `visibility:hidden`, and paints
frames with `thejawnCanvasPaint`. The SVG stays the layout anchor and the
source of truth for data attributes, custom properties and the weather layer.
Only the dynamic parts (rig transform, mouth lens, fill, rim and teeth clip,
eye sclera/lids/pupils/brows, arms, tongue/pulse/twitch/spin/sway, warm/cool
wash, outfit/accessory/weather visibility) are recomputed per frame.

The rig is hidden before its first paint, not only when the canvas attaches.
The manager layout, the phone overlay and the character demo run a small head
check for `Path2D` and a 2D context and, when both exist, add
`thejawn_canvas_ready` to `<html>`; the matching rule
(`html.thejawn_canvas_ready svg.thejawn-face:not(.thejawn_face_mini)`) hides
the server-rendered rig from first paint, so the browser never rasterizes the
SVG once and then the canvas. The chat mini face is a static SVG and stays
outside the rule. `thejawnFaceMount` then paints an active face's first canvas
frame synchronously in the same task that attached the canvas, before
`requestAnimationFrame` is scheduled, so no frame presents an empty canvas.
The SVG keeps its plumbing and is shown again with inline `visibility`, which
wins over the head rule: the live-SVG fallback (no canvas model, a failed
build, a detached rig) sets it to `visible`, the swap theatre
(`thejawnFaceCanvasSuspend`) shows the SVG and `thejawnFaceCanvasResume` hides
it again.

The model is rebuilt after a live character swap
(`thejawnFaceInstallMarkup`), on a remount of the same rig (the existing
wrapper and canvas are reused, never double-attached), and whenever
`thejawnFaceCanvasRebuild` runs; `thejawnCanvasInvalidate` can rebuild if the
markup was replaced underneath it. CSS custom properties are resolved from
the SVG root when the model is compiled, so a palette change made without a
remount needs a rebuild. The weather layer is compiled lazily and resynced
when the kind changes or toggles off; a reduced-motion face also repaints on
the weather refresh. The animated arms group composites on a scratch canvas
when `0 < arms < 1`, so its group opacity matches the SVG rather than showing
overlapping sleeve strokes through one another.

When a 2D context or a buildable model is unavailable (no `persona_canvas.js`,
a detached rig with no DOM parent, or a failed build), `thejawnFaceMount`
leaves the DOM untouched and the live SVG path runs as before.

The canvas backing is sized at the host size times
`min(devicePixelRatio, 2)` (the DPR cap is 2), tracks layout with
`ResizeObserver`, mirrors the SVG's transition `transform`, `opacity` and
`transform-origin` with a `MutationObserver`, and copies the SVG's computed
`filter` onto the canvas once at attach. `IntersectionObserver` marks an
offscreen host hidden, which pauses the animation loop until it returns. The
`data-outfit`, `data-mood`, `data-weather`, `data-reduced-motion`,
`data-motion` attributes and the `--thejawn-*` custom properties still update
on the SVG for hosts and CSS.

The desktop companion's GTK widget has a matching native renderer in
`desktop/jawnos_desktop/face_cairo.py`: pure Python + pycairo, needing no GTK,
librsvg or display. It parses the same SVG rig subset and paints one static
pose per state (`gaze`, `blink`, `mouth`, `hearing`, `tilt`/`bob`/`sway`,
`outfit`, `accessories`, `reduced_motion`, and the optional extras) with the
same mouth lens formula; `widget.py` prefers it and falls back to librsvg if
it raises. `desktop/tests/test_face_cairo.py` covers it against `face.svg`
and the `froggoli.svg` fixture. Unlike the browser canvas it is an
event-driven still renderer: it holds secondary motion at the authored pose
and does not run a frame loop.

An animated character swap (`thejawnFaceSwap`) runs on the SVG for its length:
`thejawnFaceCanvasSuspend` first paints the SVG DOM to the canvas's current
pose, hides the canvas and shows the SVG, so the door, bubbles, beams, puffs
and the staged feature swap play exactly as before; `thejawnFaceCanvasResume`
then hides the SVG again, rebuilds the model from the installed markup and
paints the destination on the canvas. Reduced motion and instant swaps skip
the theatre and go straight through `thejawnFaceInstallMarkup`.

Known limitations: the canvas compiler covers the rig's SVG subset (shapes,
`<use>`, clip paths, masks, gradients, transforms and presentation
attributes); `<text>`, `<image>`, patterns, filters and CSS stylesheet rules
are not compiled (the rigs avoid them by contract).

## Health body canvas

The Health app's parametric body figure (the body map used to identify health
concerns) also has a canvas backend: `public/js/manager/health_canvas.js` is
loaded before `health.js` in the manager bundle and the Health lazy chunk. The
figure SVG stays the layout anchor and keeps its transparent `.health_hit`
ellipses on top for hover, clicks and double-clicks; `health.js` wraps the
drawing in `.health_art`, so the canvas paints that group (shapes, computed
CSS paint styles, marker text, blurred glowing zones and the same 2.6-second
pulse, resting under reduced motion) onto the sibling
`#health_body_canvas`. Only when a 2D context and `Path2D` are available does
the SVG get `.health_canvas_on`, which hides `.health_art` with
`visibility: hidden`; without the canvas or on a failed attach the SVG art
stays visible as before. The stage hides the canvas with the body on the
Guide pill, and a `ResizeObserver` keeps the backing size matched to the
display at the document's DPR capped at 2.

`desktop/jawnos_desktop/health_cairo.py` is the native cairo counterpart: pure
Python + pycairo, no GTK or librsvg. It builds the same whole-body SVG
(geometry, hair, clothes, garments, optional glow and marker state) and paints
it through `face_cairo.render_surface`, which gains an optional CSS class
`style_map` (the Health stylesheet's class declarations), `<text>` and
soft-circle glow support. `render_surface(profile, state, width, height)`
accepts a raw detail/close-up SVG via `state["svg"]` as well.
`desktop/tests/test_health_cairo.py` and `t/1627-health-canvas.t` cover it.

The figure is drawn in the cartoon house style: a rounder head on the same
chin line, bold 3.2-unit outlines, capsule limbs with thicker skin strokes
and a soft ground shadow; big white eyes with a blue-grey iris, dark pupil,
two glints and curved brows; a button nose, rosy cheeks and a wide smile;
rounder ears, hands and feet, and hair (long fringe, short cap or curls,
greyed by age) with a highlight. The head is kept slightly wider than tall,
and a shoulder floor (`shoulderHalf >= headRx * 1.05`) stops it outgrowing the
body on a short, slight or narrowly measured profile. The head close-up,
glasses and zone anchors follow the same proportions.

The body map is clinical as well as cartoon: `healthBodyAnatomy` adds the
chest contours and the external reproductive anatomy under the clothes on the
front view, and `healthGenitalArt` draws the vulva, the penis and scrotum, or a
neutral unspecified mound from one scaled local drawing shared by the figure
and the pelvis close-up. The pelvis close-up and the inside-pelvis view draw
the external anatomy and the internal organs (uterus, cervix, vagina, ovaries,
fallopian tubes; prostate, seminal vesicles, vas deferens, testes; both sets for
a neutral profile), and the torso close-up draws breasts or pecs by sex.
`healthDetailPart` takes an optional sex list, so close-up hit areas, glows and
markers only offer parts that exist in the profile's drawing. The inside-chest
cut-away draws the heart and circulation in the same clinical cartoon style:
the pericardium sac behind the heart, the four valves (aortic, mitral,
pulmonary, tricuspid), the left and right coronary arteries, the superior and
inferior vena cava, the pulmonary artery and pulmonary veins, and the existing
heart, aorta and lungs; the new parts stay on the server's `chest` zone. The
health vocabulary (`lib/JawnOS/Domain/HealthVocabulary.pm`) gives these parts
their own symptom shelves, everyday words and default zones (`pelvis` or
`chest`), so tapping them records the existing zone plus the finer part. The
whole-body `pelvis` anchor reaches a little lower over the groin for that
reason.

The lymphatic and immune system is drawn in the same clinical cartoon style,
sex-neutral on every profile, over the existing zones: the palatine tonsils
and adenoids in the mouth close-up (`throat`), the cervical lymph node chains
in the head and neck close-up (`neck`), the axillary chains in the front torso
close-up (`chest`), the inguinal chains along the groin crease in the pelvis
close-up (`pelvis`), the thymus above the heart in the inside-chest view
(`chest`) and the spleen in the inside-belly view (`abdomen`). The nodes are
small bean shapes with faint connecting vessel lines, each with its own
tappable detail part. The vocabulary names their everyday words (lymph node,
gland, swollen glands, tonsil, tonsillitis, adenoid, thymus, spleen), maps
`swollen glands` to the neck nodes, and gives every part its own shelf
(swollen, tender, lump, sore, red, discharge/white spots, pressure and so on)
without adding new server zones or kinds.

close-up also draws the endocrine thyroid gland at the lower neck - left and
right lobes with their isthmus, all recorded under the neck zone and offered
the thyroid shelf (swelling or goiter, lump, fatigue, palpitations, tremor,
sweating, hair loss, weight loss or gain, feeling cold or hot and difficulty
swallowing). The inside-belly view adds the two adrenal glands capping the
kidneys (lower-back zone, with fatigue, dizziness, thirst, palpitations,
sweating and weight loss), and the brain close-up adds the hypothalamus and
pineal gland alongside the pituitary, all under the head zone with their own
shelves (thirst, appetite, sleep, sweating and headache). The health
vocabulary (`lib/JawnOS/Domain/HealthVocabulary.pm`) maps those parts to
everyday words and default zones (`neck`, `lower_back`, `head`, `pelvis` or
`chest`), so tapping them records the existing zone plus the finer part. The
whole-body `pelvis` anchor reaches a little lower over the groin for that
reason.

The nose close-up adds the paranasal sinuses as translucent cut-away cavities
(`health_anatomy_cavity`) around the nasal cavity: frontal, left and right
ethmoid, left and right maxillary, and sphenoid, each a tappable face part. The
ear close-ups add a cut-away inner ear medial to the canal: eardrum, middle ear
with the ossicles, eustachian tube, cochlea and semicircular canals, each a
tappable part on `ear_left`/`ear_right`. The health vocabulary gives the sinus
and inner-ear parts their own symptom shelves, everyday words (sinus, maxillary
sinus, eardrum, tympanic membrane, middle ear, eustachian tube, cochlea,
semicircular canals, inner ear) and default zones; the urinary parts (bladder,
kidney left/right, ureter left/right, urethra and the generic pelvis) offer the
four urinary descriptors.

The wardrobe is drawn entirely in vector, on both the canvas/SVG path and
`health_cairo.py`: `healthGarments` builds tapered tubes and filled panels for
the 15 kinds (hat, glasses, scarf, shirt, sweater, jacket, gloves, underwear,
bra, trousers, jeans, shorts, socks, boots, shoes), each with an ink outline,
trim bands, seams, pockets, buttons, soles or lenses as appropriate. Underwear
(per profile sex) and the bra sit under the outer layers and cover the added
anatomy; the class palette lives in the template (`health_wear`,
`health_wear_alt`, `health_wear_chino`, `health_wear_denim`,
`health_wear_leather`, `health_wear_trim`, `health_wear_sole`,
`health_wear_detail`, `health_wear_button`, `health_glasses_lens`,
`health_glasses_frame`) and in `HEALTH_STYLE_MAP`.

The skin close-up is the generic cross-section in the deeper close-up picker
and `healthDetailRegions.skin`: epidermis, dermis and subcutis with a hair
follicle and shaft, sebaceous gland, sweat gland, nerve ending and nail as
tappable parts. Its vector art uses the `health_skin_*` classes in the
template and `HEALTH_STYLE_MAP`; each part carries the existing `face` server
zone (no new server zone) and the vocabulary maps its words, default zone and
symptom shelf (`epidermis`, `dermis`, `subcutis`, `hair_follicle`,
`sweat_gland`, `sebaceous_gland`, `nerve_ending`, `nail`).

The whole-body figure has a layer option: `healthFigure(profile, view,
clothing, gaze, layer)` defaults to `"skin"` and accepts `"skeleton"` (or
`"bones"`), and `health_cairo.figure_svg` / `render_surface` take the same
`layer` (state also accepts `healthLayer`). The normal skin output is
unchanged; the skeleton layer replaces the body and clothing with a cartoon
skeleton drawn from the same geometry (skull with the cartoon eyes and gaze on
the front, spine, ribcage, pelvis, arm and leg bones, hands and feet hints,
plus shoulder blades and cranial sutures on the back) while every zone anchor
and hit ellipse stays in place. Its `health_bone*` classes live in the
template and `HEALTH_STYLE_MAP`, and the JS and cairo art emit the same class
counts. The **Skin / Skeleton** chips beside Front/Back remember the choice in
local storage under `jawnos_health_layer` through the same state path as the
body side; server-side saves are unchanged.

The cartoon eyes watch the pointer. `healthFigure` writes the iris, pupil and
glints with `data-gaze`, `data-base-cx/cy` and their travel range;
`health_canvas.js` (`healthCanvasAim`, `healthCanvasApplyGaze`,
`healthCanvasGazeSet`, `healthCanvasGazeReset`) slides them inside the white
by rewriting `cx`/`cy`, so the SVG fallback and the canvas traversal move
together. `health.js` throttles `pointermove` to one frame per figure and
rests the eyes at centre on `mouseleave` or window blur; reduced motion keeps
them centred. The aim is stored on the svg, so a redraw from a feeling or a
front/back switch keeps the eyes where the pointer was (the back view has no
face). The head close-up and the deeper eye close-up use the same gaze dots,
so their irises, pupils and glints follow the pointer too; `healthCanvasAim`
anchors on the first gaze dot mapped through the viewBox, so one aim works for
the whole body and the zoomed views alike. Native callers pass
`gaze={"x": -1..1, "y": -1..1}` to `health_cairo.figure_svg` or
`render_surface`.

## Raster characters

A character can be painted instead of vector: `"style": "raster"` in its data
file. The rig is the same SVG skeleton and the same engine, but the art arrives
as raw SVG layers that are usually `<image>` elements in the 200×240 viewBox
(PNG, `x`/`y`/`width`/`height`). `character.html.ep` emits only `decor_back`,
`decor`, `decor_front`, the `data-outfit` groups, `#thejawn-weather` and the
`data-accessory` groups; the vector body, mouth fill and rim, teeth, eyes,
brows, wash and arms are left out, so painted art is never overdrawn with
cartoon features. The loader (`GuideCharacters.pm`) still requires
`clothes.plain`, but a raster character needs no `body_path`. The root `<svg>`
carries `data-style="raster"` (vector characters carry `data-style="vector"`).

`persona_canvas.js` compiles `<image>` into an image node beside the path
shapes: groups, outfit/accessory/weather visibility, `data-motion`, transforms,
clips, masks and opacity all apply as they do to vector nodes, and the paint
step blits the bitmap into its box with `drawImage`. Bitmaps load
asynchronously and are cached by resolved `src` across models; when one
finishes, every model using it repaints through `model.onImageReady`
(`thejawnFaceCanvasPaintFrame` with the last params), so a still face picks up
its layers too. A missing or undecodable bitmap is skipped, not fatal, and the
SVG fallback paints the same `<image>` natively.

`face_cairo.py` paints `<image>` the same way: `href` may be a
`data:image/png;base64,...` URI, an absolute path, or a path relative to
`asset_root` (`state["asset_root"]` or `JAWNOS_FACE_ASSET_ROOT`), and the
bitmap stretches into the x/y/width/height box (pixel size when both are
omitted). Non-PNG formats are skipped.

The first raster art is Froggoli's painted rig in
`public/images/characters/froggoli/`: `base.png` (600×720, three times the
viewBox, the flattened pass-2 painting with the irises painted out to sclera),
`iris-left.png` and `iris-right.png`, `lid-left.png` and `lid-right.png` (skin
patches that slide down to close each eye), and `mouth-open.png` (the mouth
interior taken from the pass-1 open-mouth painting), plus `arm-left.png` /
`arm-right.png` (painted arms behind the torso), `overalls.png` and
`raincoat.png` (full painted outfit layers) and `leaf-pin.png` (the accessory).
Froggoli is the first production raster character:
`lib/JawnOS/Domain/Characters/froggoli.json` has `"style": "raster"`, and
`scripts/guide_character_check.pl` handles raster files (no `body_path`, raster
id checks, web-root PNG hrefs inlined as data URIs for its Chromium preview).
The one-off split is `.shots/lookdev/split_froggoli.py`.

The whole data cast (every character except Jawn) now ships painted raster
rigs too. Each `lib/JawnOS/Domain/Characters/<id>.json` carries `"style":
"raster"`, a painted `base.png` plus per-character `iris-left/right.png`,
`lid-left/right.png` and `mouth-open.png` under
`public/images/characters/<id>/`, and a `face` block measured in the 600x720
layer frame (3 px per viewBox unit). The open-mouth painting supplies the
talking mouth lens while the base keeps the closed smile. Painted arms, outfit
and accessory layers stay optional: a raster character without arm art draws
no arm rig, and its outfit/accessory slots may start as empty `<g/>` until a
painted layer edit lands. Every cast member now has painted full-body layers
for its plain outfit and both rotating outfits (`<id>/<outfit>.png`). Painted
accessory sprites (`<id>/<accessory>.png`, a feathered crop of an accessory
edit over the painted base, positioned in the 200x240 viewBox) are wired into
the JSON accessory slots for alien, appetite_advocate, canary, disoriented_cat,
leonard, lilys_boyfriend, madam_withdrawal, pillow, president, scarapy,
squirrelly and sun. Strawbeery's hair ribbon, the Doctor's stethoscope and
Shrobbes' bell are already part of their painted base, so those slots stay
empty `<g/>` placeholders (Froggoli keeps its painted leaf-pin). The generic
base/open-mouth split lives in `.shots/lookdev/split_cast.py`.

Jawn is painted too. `templates/persona/face.html.ep` is a static raster rig
(same contract as `character.html.ep`, with no stash reads so the demo can
compile it) that points at `public/images/characters/jawn/`: `base.png` (the
looped yellow J with the irises painted out to sclera), `iris-left/right.png`,
`lid-left/right.png`, `mouth-open.png`, 12 full painted outfit layers
(`doctor` is the static default, `plain` is the bare J base) and three
feathered accessory sprites (`bowtie.png`, `tie.png`, `medal.png`) positioned
in the 200x240 viewBox.

He is the looped J of the logo (`public/images/jbuttons/logo1.png`, the
painted `logo2.png`, and `.shots/lookdev/cartoon-refs/jawn.png`): a long
rounded top lobe above the eyes sweeping far out to the right, a short right
arm lobe at eye level (the F-like bar), and a closed bottom loop whose oval
cream-white hole is his mouth. The painted base (`base.png`) was repainted
with `wan2.7-image-pro` from the earlier long-lobe base plus the two logo
references and the cartoon reference; the open mouthed version of the same
hole (`mouth-open.png`, dark cavity, upper teeth, pink tongue) was painted
with `qwen-image-3.0-pro` and cropped to the hole (layer box 44.67, 155,
50 x 40 in the viewBox). All 12 outfit layers were repainted over the new
base with `wan2.7-image` against the previous outfit designs: the five hat
layers wear their hats on the new head, and the seven body outfits (doctor,
sweater, suit, jeans, leather_jacket, scarf, hoodie) fit the new body while
leaving the bottom loop ring and its hole uncovered. The mouth lens opens
inside the loop hole: `data-cx="69.5" data-cy="175.5" data-mouth-sx="0.76"
data-mouth-sy="0.60"`, so the resting lens is a small dark mouth in the hole
and the talking lens fills it with the painted teeth and tongue. The eyes
moved to 71.17/83.0 (left) and 93.67/82.0 (right) with gaze ranges 1.35 x 2.05
and 1.55 x 2.25 and lid travel 13.6 and 15.0; the same painted iris and lid
sprites are re-boxed in the template. The accessory sprites are re-positioned
on the new stem (bowtie at the collar, tie hanging to just above the loop
hole, medal on the chest) and still sit under the mouth lens, so a bow tie or
tie never covers the talking mouth. The shared weather layer keeps its coat
nudge (`data-weather-coat-nudge="-8"`), and Jawn's weather group adds
`data-weather-shades-tx="7.42" data-weather-shades-ty="-22"
data-weather-shades-sx="0.75"` so the hot-weather shades are placed over his
own, smaller and closer eyes instead of the shared vector positions.

Layer order is base, outfits, accessories, mouth lens, eyes, weather.
`scripts/guide_character_check.pl jawn` renders the face template, validates
the raster rig ids and writes a Chromium still like it does for a data
character. `desktop/jawnos_desktop/face.svg` is the same template rendered as
the widget's offline fallback; the widget passes `public/` as `asset_root` to
`face_cairo.render_surface` (and rewrites `/images/...` hrefs to `file://` for
the librsvg fallback) so painted layers resolve on the desktop too.

A raster character's optional `face` block gives it its own anchors instead of
the vector template's fixed 86/104,103 eyes and unscaled mouth lens:

- `eyes.left` / `eyes.right`: `clip` `[cx, cy, rx, ry]` (the lid's clip ellipse
  around the painted opening), `iris_clip` (the ellipse inside the rim the
  iris moves within), `gaze` `[dx, dy]` (iris travel at gaze ±1, viewBox
  units), `iris` (raw SVG, wrapped in `#thejawn-pupil-<side>` carrying
  `data-gaze-range`), and `lid` (raw SVG carrying `id="thejawn-lid-<side>"` and
  `data-lid-travel`, how far the lid layer rests above the eye and slides to
  close).
- `mouth`: `cx`, `cy`, `sx`, `sy` (lens scale about its centre) and `layer`
  (raw SVG clipped by the animated lens through `#thejawn-mouth-teeth-clip` /
  `#thejawn-mouth-fill-clip`). `cx`/`cy` is the centre of the closed mouth
  painted in the base layer, and the `layer` box is centred on the same
  point: measure both against the base painting (rest and yawn stills from
  `scripts/guide_character_check.pl`), because a centre a few units too
  high or low opens the talking mouth visibly off the painted one. The
  template emits the resting lens path with
  `data-mouth-sx` / `data-mouth-sy`; `thejawnFaceMouthPath` and
  `mouth_lens_path` take the same optional scale, so the SVG fallback, the
  canvas and cairo draw the same lens. A raster rig emits no vector `<defs>`
  (body path, mouth mask, eye clips, gradients) and no ground ellipse, so its
  eye and mouth clip ids belong to the character alone.

`persona_canvas.js` reads a layer's `data-gaze-range` and `data-lid-travel` in
preference to the vector defaults (±5 units, 34 units), and cairo does the same
in `_dynamic_transform`. Without a `face` block a raster rig is a single
painted layer (whole-rig motion still runs).

Painted arm layers are optional: `arms.left.art` / `arms.right.art` hold raw
SVG (usually an `<image>` of the arm in the same 200×240 framing), with
`pivot` and `open` as for vector arms. `character.html.ep` then emits
`#thejawn-arms` with `data-arm-mode="raster"` and the two `#thejawn-arm-*`
groups. Unlike vector arms, the group is opaque at rest (the painting already
shows the arms) while the same pivot rotation and `armWave` sway raise them
during arm acts; the canvas, `thejawnFaceApply` and cairo all keep raster arms
at opacity 1. Raster arms are emitted behind the base and outfits so the torso
and armholes overlap the shoulders and the arms show through the openings and
around the silhouette. Raster outfits are full painted layers emitted under
the rig's eye and mouth layers, so the face still animates. A raster rig
without `arms.*.art` emits no `#thejawn-arms` and its arm acts are skipped, so
the arms stay where the painter put them.

## Source art and clipped edges

The originals live in `public/images/make believe/` (Strawbeery is
`public/icons/original/images/make believe/strawbeery.png`). A few were cropped
by the canvas, and the vector version must draw what the crop hid:

- **Mr. Sun** — the bottom of the body and the bottom ray are cut off. `new sun.png`
  is the complete drawing; finish the ring.
- **Froggoli** — the left forefoot/toes touch the left edge. Give the frog a
  complete limb.
- **Shrobbes** — the ear tips touch the top edge. Finish both ears.
- **Pillow** — the ear tips touch the top edge. Finish both ears.
- **Mr. President** — a head only. Add the suit and tie.
- **Strawbeery** — the PNG is opaque and fills its frame. Redraw the whole
  character (long strawberry-orange hair) and give her clothes.
- **Leo-nard** — drawn lying sideways; the bust redraws him upright (round
  ears, orange nose, patchwork waistcoat) with the long orange/yellow/green
  banded tail curling up beside him.
- **Appetite Advocate** — a full-body figure in a yellow zip jacket over
  blue, red paws clasped. The bust keeps the red round-eared head, black
  nose and the yellow jacket; a spoon rides in the pocket.
- **Alien** — a bald peach head with heavy orange eyelids and a blue
  `</>` t-shirt against a scribbled green ground. The bust keeps the
  tired orange-lidded eyes and the code shirt, and adds two bobble
  antennae (his signature sway) and a green hoodie as the second outfit.
- **Canary** — a red songbird with a big beak, wide eyes and a long tail.
  The bust keeps the warm red-orange plumage and beak (its tip sits just
  over the filled mouth, so a wide-open mouth reads as the beak opening),
  with a feather crest (signature sway), a tail behind one shoulder, wing
  shawls and webbed feet.
- **Squirrelly** — a dark brown squirrel with pink hair, a pink nose, a
  toothy grin and an enormous streaked orange tail. The bust keeps the
  pink mane and fringe, the magenta top and red belly, and the tail
  curling up one side (signature wag).
- **Madam Withdrawal** — a pink blossom head with an ear-like side petal,
  a dark spotted centre, its tongue out, on a long green stem with
  magenta leaves. The bust keeps the scalloped petal head, the dark
  centre behind her eyes, the tongue (signature flick) and the leaf
  shawl over a green stem.
- **The Doctor** — a flower like Madam Withdrawal, but brown: a blossom-cloud
  head with glasses and a blue grin on a long blue stem, green leaves
  for arms. The bust keeps the glasses
  (drawn over the rig eyes), the blue filled grin, the leaf shoulders
  (signature sway) and the blue stem; his voice stays careful to send
  real symptoms to a clinician.
- **Scarapy** — a black serpent with a yellow forehead star, magenta
  eye patches and nose ball, and a small red forked tongue. The bust
  keeps all three, with the tongue flicking below the mouth
  (signature) and a magenta-scaled belly.
- **Lily's boyfriend** — an acorn: a wild brown scribble cap over a face
  with pink eye patches and a red nose, on a smooth tan nut body.
  The bust keeps the textured cap, the sprout on top (signature sway),
  the nut face with its black open mouth, and a heart on his chest.
- **Disoriented Cat** — drunkenness or sickness: a ginger cat with huge
  bulging pink-rimmed eyes, tall ears, droopy jowl cheeks with whisker
  curves, a melting nose drip, and two fangs in a dark open mouth.
  The bust keeps all of that, adds a sweat drop and a spinning dizzy
  swirl (signature), and wears rumpled striped pyjamas with one collar
  flap askew and its long tail curled along the floor.
- Uniqueness pass (with the cast above): the Appetite Advocate is a
  hunched-over rat (pointed cream snout, black nose, long whiskers,
  round ears, high shoulders sunk over a yellow jacket); Pillow is a
  fluffy cat (scalloped fur halo, cheek mane, sleepy half-lids, heart
  pendant and her long tail curling round the front) where Shrobbes is
  the active tabby (bold stripes, ear tufts, bell collar, tail up);
  Leo-nard is a lazy mountain lion (golden tan, tufted ears, heavy
  lids, cheek ruffs, dark-tipped tail with the original's rainbow
  bands, patch waistcoat); Mr. President is bald again as drawn
  (wisps only, glasses kept); Froggoli's spots are stronger.

The 2026 cast redraw softened every silhouette, put each outfit inside its
body (a vest and satchel for Froggoli's errand runs, an apron for Shrobbes'
stores, pyjamas and a quilted blanket for Pillow, a sash for Mr. President's
ceremonial days, a sewn-in Hawaiian shirt for Mr. Sun, an apron dress for
Strawbeery), and gave Jawn a stethoscope looped over scrubs under his coat.
Pillow is a pale cream cat since the redraw, so she no longer reads as a
second Shrobbes. Strawbeery's hair is full since the follow-up pass (a wavy
back mass and front locks over her shoulders), every data character's mouth
is filled dark or toothed, Jawn's centrepieces (scrubs, stethoscope, tie)
sit on x94 — the mouth's centre, a touch left of canvas centre — his other
torso outfits are clipped to the J so no panel hangs past the silhouette on
either side, while the doctor coat keeps its original unclipped dimensions
(the fit that was always liked) and hats stay unclipped, worn on top, and the
Health self outline is a cartoon figure whose hair, proportions, build and
belly all answer the listed body metrics. A later wardrobe pass gave every
data character a second non-plain outfit and one accessory, rotating on the
same calendar day as the outfit, and gave Jawn a hoodie and a medal. A torso outfit clipped to the J must draw
its outer edge past the silhouette and let the clip trim it: a piece that stops
inside the edge leaves a strip of bare J beside it, which reads as skin. The
hoodie's left panel, both suit panels and both leather-jacket panels shipped
that way and now run out to x2/x196; the jeans, which are a band and two legs
rather than panels, had the same trouble at the hips until its band and both
legs were widened. `t/764` samples every one of those edges against the J's own
polygon, so the next garment cannot ship with a strip beside it.

## Voice and part

The role and temperament also feed `guide_character_work_profile`, a tracked 1..5 strength profile (reasoning, speed, tools, context, vision, cost) used by the peasantry model resolver; no model id lives in the character JSON.

`role` is one short phrase for what the character is for. It rides in the Guide's
prompt as `Your part in the House: ...` and is shown in Health as
`Helps with: ...`. It is guidance, not a new tool: the character leans toward
that work and never claims an ability it does not have.

`voice` is the character's own speaking persona: `name`, `self_description`,
`temperament`, an `axes` object and up to two example pairs. When the character
is selected, `the_jawn_speaking_persona` lays that voice over the House persona.
The House **charter** never moves: the safety rules stay Jawn's. Jawn has no
`voice` or `role`; he is the House persona itself. The Health editor still tunes
the House persona, and the selected character adds its name and voice on top.

## Environments

Every character has three places of its own, in the one data file both
surfaces that draw a world read: `public/js/character_environments.js`.
Jawn's are the worlds he already had - his room, the underground and the
outdoors; the cast's follow their parts (Froggoli's pond bank and errand
lane, Shrobbes' pantry, Pillow's bedroom, Mr. President's office and vault
of records, Mr. Sun's sunrise hill, Strawbeery's kitchen, and so on).

An environment is a screensaver scene, so it works both ways the cartoon
world works: `kind` picks the painter family (`outdoors`, `house`, `cave`,
`underwater`), `sky`/`sky2`/`hill`/`hill2`/`ground`/`ground2`/`accent`
repaint that family's stops in the place's own light, `particles` says what
drifts (`clouds`, `bubbles`, `motes`, `none`), `orb` is an outdoors sun, moon
or none, and `props` - `[folder, file]` pairs from the house's own pictures,
the screensaver's folders - fill the 2d side-scrolling walk and the 3d
look-around alike, with `landmark` (`[folder, file, x, z, y, size, sky?]`)
the one thing worth turning toward in the round view. The character whose
place it is bounces through the side view.

Each environment also carries `art`, the painted backdrop the Guide stage
draws for it: one 512×768 WebP under
`public/images/rooms/guide/<character>/<id>.webp`, an empty painted place with
open floor for the character. The Guide stage loads it as a full-bleed
`object-fit: cover` layer under the Guide, the pad and the Next place button,
and marks the room `data-art="1"` so the synthetic window, lamp, rug and edge
props step aside; without the picture (or before it loads) the CSS palette is
the room as before. The screensaver ignores `art` and keeps painting the
places from its kind, palette, props and landmark.

The cartoon screensaver visits all fifty-one places a minute each, in cast
order. The Guide pill stage takes the day's place for the chosen character
(calendar day, like the outfits): `healthGuideStageEnvironment` in
`public/js/manager/guide.js` sets the palette as the `--env-*` CSS
variables on `#health_guide_room`, swaps its two edge props for the place's
first pictures, and shows the window and lamp only in a house (the lamp
also in a cave). **Next place**, the small button at the stage's top right,
steps through the character's three places on demand instead; the choice
is remembered per Intelligence window and per character (a character change
starts again at that day's place). With no environments file loaded, the screensaver keeps
its four older shared scenes and the stage keeps Jawn's room.
`t/1224-character-environments.t` pins the shape: three valid places per
character, every picture real, no two prop lists alike.
## Weather wardrobe and the pad

Two Guide switches in **Intelligence → Guide** dress the cast beyond the calendar
rotation. Both are house-wide, so every Guide face and the desktop companion
agree.

**Dress them for the weather** replaces the day's outfit with one shared
weather layer (`#thejawn-weather` in both rig templates, painted by
`thejawnWeatherMarkup` in `persona_face.js`): a yellow raincoat and umbrella
for rain, a parka, beanie and scarf for snow or cold, and a straw sun hat with
shades for a hot day. The layer is one drawing for every character, coloured
from its palette, so a new cast member inherits the wardrobe without a data
file change; the daily outfit and accessory are hidden while it is on. The
paint step fits that drawing to the rig (`thejawnWeatherFit`, from the eye
clips, the mouth centre and the rig's `data-frame-inset`): the hats sit on
the head above the eyes instead of covering a high-eyed or semi-realistic
face, the shades sit on the eyes, the umbrella stands beside the head, and
the coat centres under the face at the painted figure's own width. Jawn's
rig asks for the coat alone to sit 8 units further left
(`data-weather-coat-nudge`), because his J torso is drawn left of the canvas
centre the other characters use; his own `data-weather-shades-*` placement
still wins over the fitted shades. The
kind comes from `GET /manager/weather/guide`, which reads the house's own
ground through `guide_weather_snapshot` and classifies it with
`guide_weather_kind`: snow outranks rain, a wet forecast at or below freezing
is snow, cold is a low at 4 °C or a high at 7 °C, hot is a high at 29 °C, and
clear keeps the calendar outfit. The page checks once on load and every ten
minutes, so a change in the forecast reaches an open desktop. The Now portrait
and the editor preview wear the same weather layer; with the switch off they
keep their own outfits (Now the doctor coat).

**Give them a pad in their own place** draws the `pad` field on each
character's first environment in `character_environments.js` (a chair, table
or window). The Guide stage draws it behind the character with the place's own
colours, sized against the drawn rig and capped at twice its width and height;
the switch puts the stage on that first place, and **Next place** still steps
through the other two, where no pad is drawn. The screensaver ignores the
field.

## Transitions

Changing the character never needs a reload. The Guide picker already
returned the new rig; `persona_face.js` now swaps it in through
`thejawnFaceSwapAndMount`, and Shuffle faces watch the half-day slot in
their draw loop (the companion tick covers reduced-motion faces) and
fetch the new slot's rig from the read-only `guide_character_render`
parameter on the Wellness page route, then swap it in the same way.
Seven effects rotate deterministically by slot (or by swap count for a
manual pick): `poof` (shrink into a burst of puffs), `door` (a door
slides in, the new character walks in behind it), `shrink` (squash to
nothing and spring back), `features` (staged: clothes first, then the
shape — body path and decor — then eyes, mouth dressing, accessories
and arms), `twirl` (a card flip), `bubbles` (sink and rise amid
bubbles) and `transporter` (a shimmer column dematerialises the old
form and materialises the new). Reduced motion swaps instantly.
Every surface in the same slot performs the same effect.

The choice is the house-wide `health/guide_character_transition` setting,
shown as **Intelligence → Guide → Character change transition** in
`templates/apps/intelligence/guide.html.ep`, written through
`lib/JawnOS/Controller/manager_intelligence.pm` and returned by
`lib/JawnOS/Controller/manager_health_app.pm`. The companion element in
`templates/manager.html.ep` and the phone overlay page carry the same
data for `thejawn_companion.js` and `companion_overlay.js`: Shuffle
(the original rotation), None (swap at once), or one of the seven effects
every time. `persona_face.js` resolves it through
`thejawnFaceTransitionForChoice`, and the `data-character-transition`
attribute that the templates carry keeps the Guide faces, the desktop
companion and the phone overlay on the same choice.

**Play a transition when he moves**
(`health/guide_character_relocate_transition`, off by default) changes
automatic relocation of the floating Guide. Off keeps the glide (the CSS
left/top transition in the WebUI companion and the native move animation
on the phone). On plays the chosen transition out at the old spot, places
him at the new spot at mid-swap, and plays the incoming half there —
`thejawnFaceRelocate` for the WebUI companion and the overlay page,
`placeAt` on the Android bridge for the jump. The native GTK widget
(`desktop/jawnos_desktop/widget.py`) reads `character_transition` and
`relocate_transition` from the page's layout payload and fades the face
out at the old spot, jumps, and fades it in at the new one; GTK paints a
static SVG rather than the JS theatre, so each effect gets its own fade
length and Shuffle rotates the effects by move. Shuffle rotates the
effects for moves too; None makes a move instant in every surface.
Dragging is always the person's own motion and never plays a transition.
Adaptive alt-tab hands the glass back to this widget when the WebUI loses
focus; the window is then moved to its adopted or remembered spot while
still withdrawn, before `show()` maps it. A re-mapped notification window is
otherwise placed by the window manager at its own default (often the screen
centre) for a frame, and the out-half of a relocate transition would play
from there; the pre-map move sets the layer-shell margins or requested
geometry first, and the post-show idle and 150 ms restores stay as the
fallback for a WM that re-places after map.

## Their tools

Each role is backed by a read-only Guide tool. They compose the house's own
readers; none writes, so none asks for a confirmation.

| character | tool | reads |
| --- | --- | --- |
| Jawn | `jawn_house` | the house brief: place, today, the next appointment, open tasks, the last note and the latest measures |
| Froggoli | `froggoli_quick` | the next open task and the next appointment |
| Shrobbes | `shrobbes_stores` | a named item across the records, and the Market list (needs and wants) |
| Pillow | `pillow_rest` | the rest suggestion for the week and the last sleep reading (Health must be unlocked) |
| Mr. President | `president_record` | the appointments for today, the next appointment, and the tasks due today |
| Mr. Sun | `sun_day` | the weather now and the appointments for today |
| Strawbeery | `strawbeery_kitchen` | the Market list and the newest note about dinner (or the query) |
| Leo-nard | `leonard_wander` | the weather now and where the person went today |
| Appetite Advocate | `appetite_wants` | the Market wish list and the newest note about snacks |
| Alien | `alien_outside` | the house brief, read from the outside |
| Canary | `canary_alerts` | what is due today and the tasks that have expired |
| Squirrelly | `squirrelly_lost` | a named lost thing across the records, and the last note |
| Madam Withdrawal | `madam_quiet` | where the person is now and the next appointment |
| The Doctor | `doctor_check` | what was measured today and the recurring health patterns (Health must be unlocked) |
| Scarapy | `scarapy_route` | where the person is now and where they went today |
| Lily's boyfriend | `lilys_boyfriend_company` | who the person saw today and the next appointment |
| Disoriented Cat | `disoriented_cat_gentle` | the rest suggestion and recurring patterns, gently (Health must be unlocked) |

The tools are declared in `perl/gb/guide_tools.jawncode` (with the fallback rows
in `perl/gb/03_engines_and_tools.pl`), executed by `cast_tool` in
`lib/JawnOS/Domain/CastTools.pm`, and reachable from the associate
(`GET /manager/help/cast`) and the voice. The role line in the prompt tells the
Guide which one is its own; all six stay available so a question can still find
its owner.

## Arms

`arms.left` and `arms.right` describe the two sleeves. The template draws each
as a thick outline under a coloured stroke, with a hand circle at `hand`; the
engine rotates it about `pivot` by `open * arms` (left positive, right negative)
when the character raises its arms for a stretch, yawn, dance, hover or a
curious mood.

| field | meaning |
| --- | --- |
| `path` | the arm centre line, starting at the shoulder and ending at the hand |
| `pivot` | the shoulder/side point it rotates around - never the neck |
| `hand` | the hand circle's centre |
| `color` / `outline` | the sleeve colour and its ink outline |
| `width` | the sleeve stroke width (the outline is 4 wider) |
| `hand_color` / `hand_r` | the hand's fill and radius |
| `open` | how far it swings up at full raise, in degrees |

Preview the arms with `perl scripts/guide_character_check.pl <id> --act=stretch
--t=1.0` and read `<id>-pose.png`. They must leave the body at a shoulder or a
side, not the neck, and must stay inside the canvas.

## Secondary motion

Any element with `data-motion` is animated by `persona_face.js` on top of the
shared repertoire. The role name is only a label; the attributes choose the
motion:

| attribute | meaning |
| --- | --- |
| `data-pivot="x y"` | rotation pivot |
| `data-swing="deg"` | base sway amplitude (default 6) |
| `data-speed="mult"` | base sway speed (default 1) |
| `data-phase="0..1"` | phase offset |
| `data-gesture="tongue"` | a short extension along `data-angle` |
| `data-gesture="twitch"` | a short extra twist on top of the sway |
| `data-gesture="spin"` | a continuous rotation at `data-spin` deg/sec |
| `data-gesture="pulse"` | a small scale pulse about the pivot |
| `data-period`, `data-length` | tongue/twitch timing, seconds |
| `data-reach="px"`, `data-angle="deg"` | tongue extension and direction |

A motion group must be one element (`<g>` or `<path>`). An authored
`transform` is preserved and the motion is composed after it. A
`data-motion="tongue"` group is hidden at rest and shown only during its pulse,
so draw it at the mouth as if it were already out. Reduced motion holds every
part at its authored pose.

Put a tail, the sun's rays or long hair in `decor_back` (behind the body); ears,
spots, short hair and a nose in `decor`; a tongue in `decor_front` (over the
mouth rim). The eyes and mouth stay the rig's; do not draw those.

## Speaking mouth

While a character is speaking the mouth flaps on `thejawnFaceSpeakMouth(t)` (a
deterministic sum of 4.6 Hz, 1.7 Hz and 6.9 Hz sines, aperture 0.10..0.85).
`thejawnFaceState` blends it in when `opts.speaking` is true or a 0..1 amount,
releases the resting close and softens the mood curve; the same clock is
`speak_mouth` + `speaking=True, seconds=t` in `face_cairo.py`.

The page-level signal is the `jawnos:speaking` document event, raised by
`thejawnFaceAnnounceSpeaking(on, seconds, text)` in `persona_face.js`:

- `public/js/chunks/assistant.js` calls it when the associate TTS route
  (`/manager/assistant/say`) returns its duration estimate;
- `thejawn_companion.js` calls it with the same words/2.5 + 0.8 estimate when
  the wake listener sends a `reply` notice;
- `thejawnFaceSetSpeaking(svg, on, { seconds })` turns one rig on or off, with
  an optional auto-stop timer, and repaints immediately (canvas or SVG,
  including still/reduced-motion faces, which hold one half-open pose).

On the desktop the listener's `speaking` flag is carried by
`/manager/sound/wake` (`voice_status`), and `widget.py` renders a fresh cairo
speaking frame every ~65 ms while it is set.

## Looking at a motion frame

`perl scripts/guide_character_check.pl sun --t=1.2` also writes a still frame
with the real engine (`.shots/characters/sun-pose.png`). For a tongue pulse,
pick t at the peak: `local = ((t + phase*period) % period + period) % period`
equals `length/2`.

## Check one before you commit

```
perl scripts/guide_character_check.pl froggoli
```

It validates the JSON, renders `templates/persona/character.html.ep`, refuses a
rig missing any id `persona_face.js` looks up, and writes
`.shots/characters/<id>.svg` plus a Chromium-rendered `.png` so the art can be
looked at. `.shots/` is gitignored.

## Jawn-web and the compositor

When `jawn-web` is selected as the web engine (or hosts a Manager content
view), the in-page companion still runs `thejawn_companion.js`,
`persona_face.js` and `persona_canvas.js`. The engine supplies the surface
those scripts require:

- `document.createElement('canvas').getContext('2d')` is backed by the
  engine's `CanvasHub`; the element carries `data-jawn-canvas` and layout
  paints its pixels into the page scene.
- `Path2D` (methods and SVG path-data strings), `ctx.fill/stroke/clip(path)`,
  canvas resize in place and `drawImage(otherCanvas)` are implemented in the
  canvas shim.
- The full `Page::run_page` path installs the canvas host functions, and the
  host routes pointer, touch and key input to the page's JS listeners
  (`Page::handle_input_to_js`) as well as the DOM default actions, so the
  companion's drag, gaze, click and keyboard handlers work under `jawn-web`.
- The canvas paint frame re-measures its host on every paint, so a host
  without `ResizeObserver` (`jawn-web`) still sizes the rig once layout lands.
- Raster companion layers (`new Image()` from the painted sets) also load
  and paint: `Image` accepts data URLs and same-origin paths, decodes
  PNG/BMP/GIF/JPEG through `ImageHub`, and `ctx.drawImage(image)` blits into
  the canvas. `Date` local-time methods and multi-argument `new Date(...)`
  are compat-shimmed for `jawnjs`, and `Page::pump_async_at` keeps the DOM
  binding linked while timers, animation frames and jobs run. DOM nodes also
  expose `ownerDocument`, `localName`, `isConnected`, `getAttributeNS` and
  `document.baseURI` so `persona_canvas.js` can attach its canvas, and the
  deflate distance table's codes 28/29 use the RFC 1951 13 extra bits so the
  600x720 painted character PNGs decode (table test, job 00000273).

On the JawnOS compositor session the native floating Guide is the GTK
layer-shell overlay (`widget.py`). `desktop_obstacles.compositor_windows`
reads the compositor `list` rows (native windows and bound page-window
content surfaces on the active desk) so the companion avoids OS windows and
solo content views, mirroring the Sway tree reader. The page face, the GTK
overlay and the Android overlay share one rule for avoidance: a window or a
clickable control covering him moves him off even a manual drop or number 1
pin, and the usual-spots ranking brings him back once the spot clears
(`thejawnCompanionAvoid`, `_avoid_tick` in `widget.py`, and
`companion_overlay.js`); a tickle clears the pin.

### Running on the real Manager page (job 00000283)

On the table's real Manager page the companion only reaches its paint loop
after the engine supplies a few more surfaces the house scripts assume:

- `obj['#thejawn_companion']` (a computed string key starting with `#`) is an
  ordinary property in `jawnjs`; the private-name error is only for
  unrewritten `.#name` syntax. `JSON.parse` accepts negative numbers (the
  layout JSON in `getBoundingClientRect`), `RegExp.exec`/`test` with `g`/`y`
  advance `lastIndex` (the path-bbox scan in `persona_canvas.js`), and
  `String.prototype.toString`/`valueOf` return the string.
- `getComputedStyle(el).getPropertyValue(name)` reads the computed style and
  its `--custom` properties; `document.elementFromPoint`/`elementsFromPoint`
  mirror the pointer hit test; the `hidden` attribute is UA `display: none`.
- `height: N%` resolves against the containing block, a fixed height is not
  stretched by overflowing children, and `position: fixed` boxes anchor to
  the viewport — so the companion is a 72x86 box and its canvas host/SVG fill
  it (the canvas paints into the scene, `alpha=4936` on the table).
- The engine collects garbage at script and pump turn boundaries, resets the
  step budget per top-level turn, and raises the trusted first-party budgets
  (500M steps, 30 s per script, 120 s per turn, 2,000,000 heap objects) for
  the real Manager bundle. `clearTimeout(0/null)` and
  `cancelAnimationFrame(0)` are no-ops.

The table's full Manager page now runs with 0 script failures and the
companion boots, mounts its canvas and is visible in the presented frame
(`logs=4`). Still open: the native overlay's live check on the compositor
session (the table runs Sway; job 00000131) and two post-10 s pump errors
tracked as follow-up.

## Tests

`t/786-guide-characters.t` claims the loader, the template, every data file and
the check script: it renders each character and asserts the rig ids, the clothes
group and the palette, so a broken file fails the push instead of disappearing
behind the Jawn fallback.

`t/1625-persona-canvas.t` covers the canvas backend: the node sandbox fallback
when `persona_canvas.js` or a DOM parent is absent, source pins for the canvas
wiring, bundle and script order, a headless-Chromium pixel smoke of one
character at rest, and the cairo desktop renderer tests when `python3` and
pycairo are available.

## Large-file splits (2026-12-26)

`public/js/manager/thejawn_companion.js` is now an index plus `thejawn_companion/01_desk_presence.js`, `02_speech_bubble.js` and `03_menu_events.js`; its tests read the whole script with `js_source()`.

## Placement parity across surfaces (2026-12-29)

The floating face has three placement implementations that must read the
same: the in-page companion (`thejawn_companion.js` + parts), the phone
overlay (`companion_overlay.js`, in CSS pixels) and the desktop widget
(`desktop/jawnos_desktop/placement.py` + `widget.py`, X11 and Wayland
layer-shell share the one Python core; only the window move differs).
The shared semantics, pinned by `t/777`, `t/1602` and
`desktop/tests/test_placement.py` with the same scenarios:

- a manual/#1 pin is never deleted by being covered - it is simply not
  free while a window or control covers it, and the first clear ranked
  spot (pin first) brings him home whenever the cover clears, on every
  tick, with no in-memory displacement state to lose on restart;
- text and pictures are the soft tier on every surface: they never count
  as a cover for return-home (a soft-covered #1 is home), and an escape
  landing prefers a fully clear cell, then the soft ranked spot;
- clickable controls are strict on every surface: any overlap past the
  margin takes the spot (the bow-depth graze tolerance remains for
  windows only, in-page).

On the phone the native window owns drags, so its manual spot reaches
the overlay page through `metrics()` (`manualX/manualY/manualUntilMs/
manualAtMs` in `JawnCompanionOverlay`, jawnos-app repo): the newest of
the native and page manual choices ranks #1, and standing on the native
manual spot holds it even over soft text. An automatic escape never
clears either pin.

The two JS surfaces no longer carry separate copies of the decision
rules. Their shared pure core is
`public/js/manager/companion_placement_core.js`
(`window.CompanionPlacement`), loaded by the manager bundle right before
`thejawn_companion.js` (`@manager_bundle_files` in
`lib/JawnOS/Manager/Core1_tables_hooks.pm`) and by
`templates/persona/overlay.html.ep` before `companion_overlay.js`. The
overlay's `thejawnOverlay*` choose, home and default-spot functions
delegate to it; the in-page companion delegates the shared box, overlap,
gap, overscan, clamp and hint primitives while keeping its taskbar,
bow-depth graze, toggle-weight and keyboard adapters. The Python port is
pinned to the same language-neutral vectors in
`desktop/tests/fixtures/placement_vectors.json`, run by both
`desktop/tests/test_placement.py` and the `t/1602` node checker, so a
JS/Python drift fails either test. The glass strips are parameters rather
than one constant: the desktop widget uses top 40 / bottom 8 for its
panels, the in-page companion passes its taskbar limit and bar height,
and the phone overlay uses 0/0 with the system bars carried by the native
`over` insets.
