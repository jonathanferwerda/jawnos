# Subtitle glossaries

A subtitle glossary is the list of names a show spells one way and whisper
hears another — **Worf**, not "Wolf"; **Riker**, not "Rieker". It lives beside
the episodes as a visible text file:

```
<show folder>/subtitles.glossary
```

The engine reads it before transcribing and rewrites cue text as the transcript
is produced. It is not a hidden cache: a person can open it, fix a name, and the
next episode uses the fix.

## The file

```
# JawnOS subtitle glossary
# One "wrong => right" per line. Lines starting with # are comments.
prompt: Star Trek: The Next Generation. Captain Jean-Luc Picard, Commander William Riker, Lieutenant Worf.

Rieker => Riker
Wolf => Worf
```

- `prompt:` is a one-line description of the show and its main characters,
  handed to the speech model as context. It is capped at 1200 characters.
- Every other non-comment line is `wrong => right`. Keys are matched
  **case-sensitively** and **whole-word** (`Wolf` does not touch `Wolfgang` or
  `wolf`), and only cue text is rewritten. Timestamps, cue numbers, `WEBVTT`
  headers, `NOTE`/`STYLE`/`REGION` blocks and blank lines are left alone.
- Empty keys, empty values and identity pairs (`X => X`) are ignored, so a
  half-edited file is still safe.
- Up to 40 replacements are kept in a generated file. A hand edit may have more.

The file is written atomically (a temp file in the same folder, then a rename),
so an interrupted run cannot leave a torn glossary for the next episode.

## Automatic generation

When a folder has no glossary, JawnOS builds one:

1. It seeds a prompt from the folder name, its parent folder (a `Season 1`
   folder borrows the show's name) and the episode file names.
2. It may read a short sample of `.vtt`/`.srt` text already on disk to collect
   capitalised names. At most 8 KB across the first sidecars is read.
3. It asks the house chat model (`chatbot_model`) for strict JSON:

   ```json
   {
     "prompt": "one or two sentences naming the show and its main characters",
     "replacements": { "Wolf": "Worf", "Rieker": "Riker" }
   }
   ```

4. It validates the answer — prompt ≤ 1200 characters, ≤ 40 replacements,
   non-empty, no identity mappings, no common grammar words — and writes the
   file.

The file *is* the cache. The first episode of a season calls the model once;
every later episode in that folder reads the file it wrote.

If the model is unavailable, not configured or answers badly, a prompt-only
glossary is still written (`ok => 0` with the error). That gives the next run a
real file and a person something useful to edit. `--no-ai` skips the model
entirely and writes that prompt-only file: **no network access at all**.

## Privacy

**Audio and video are never opened, sampled, encoded or sent anywhere.** The
only things a model can see are:

- the show title implied by the folder and parent folder names,
- the episode file names,
- optionally, a short sample of subtitle text that already exists on disk.

Nothing else leaves the machine. With `--no-ai`, nothing leaves at all.

## Commands

```
perl scripts/subtitle_glossary.pl --folder DIR [--force] [--no-ai] [--print] [--json]
```

| flag | meaning |
| --- | --- |
| `--folder DIR` | the show folder holding the episodes (required) |
| `--force` | ask the model even when a glossary already exists |
| `--no-ai` | never call the model; write a prompt-only glossary |
| `--print` | print the glossary's own text as well as the JSON report |
| `--json` | keep the JSON report on STDOUT when `--print` is also given |

Without `--print`, STDOUT is the JSON report. With `--print` alone, the text is
on STDOUT and the report on STDERR; add `--json` to swap them. The script exits
`0` when the glossary was written or read, and `1` on an error. It is safe to
run from the tree root or a worktree, and safe to run by hand.

## The function interface

The engine and the UI call the domain layer, not the script:

```perl
# Read, or generate once and cache. Never dies; `error` is a sentence.
my $g = &subs::subtitle_glossary_for($folder);
# {
#   prompt       => 'Star Trek: The Next Generation. ...',
#   replacements => { 'Wolf' => 'Worf', 'Rieker' => 'Riker' },
#   path         => '/shows/Star Trek/subtitles.glossary',
#   source       => 'file' | 'generated' | 'none',
#   error        => '',
# }

# Rewrite cue text only. Returns $text unchanged when there is no glossary and
# never generates one or touches the network.
my $clean = &subs::subtitle_glossary_apply($folder, $vtt_text);
```

Lower-level pieces are available too: `subtitle_glossary_path`,
`subtitle_glossary_read`, `subtitle_glossary_parse`,
`subtitle_glossary_file_text` and `subtitle_glossary_generate`. All are listed
in `lib/JawnOS/Domain/Loader.pm`.

## Known limits

- Matching is literal, whole-word and case-sensitive. A misspelling spelled
  differently in the transcript (`Wolff`, lowercase `wolf`) is not caught.
- The model is only as good as the show title it is given. An ambiguous folder
  name produces a cautious, smaller glossary.
- A generated glossary is a suggestion written to disk, not a locked answer.
  Correct it by hand; `--force` rebuilds it only when asked.
