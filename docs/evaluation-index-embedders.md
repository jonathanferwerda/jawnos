# Evaluation index — embedder comparison

Measured on `dev` (2026-12-12) for the Evaluation report index. The question:
which embedder should retrieve the report a question is about, and should it be
the Guide's model or a separate one?

The harness is `qa/evaluation-index/bench.pl`. It runs the shipped embedding
call (`subs::ai_embedding_texts`), normalizes the vectors and scores cosine, so a
model that wins here is one the Evaluation index can actually use. It writes
nothing. The corpus is the committed synthetic fixture
`qa/evaluation-index/fixture.json`: 15 reports, one per scope, and exactly 60
queries, four per report. Each query names a report that exists; the shapes are
direct, paraphrase, measure, correlation, typo and prediction. No house report
text is in the fixture.

## Results (15 reports, 60 queries)

| model | params | dim | build s | query s | top-1 | top-3 | top-5 | MRR |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `nomic-embed-text` | 137M | 768 | 17.1 | 21.6 | **51/60** | **59/60** | 59/60 | **0.919** |
| `mxbai-embed-large` | 334M | 1024 | 26.9 | 17.4 | **51/60** | **59/60** | **60/60** | 0.915 |
| `qwen3-embedding:0.6b` | 0.6B | 1024 | 19.8 | **4.1** | 49/60 | 58/60 | **60/60** | 0.899 |
| `granite-embedding:278m` | 278M | 768 | 20.4 | 30.5 | 49/60 | 57/60 | **60/60** | 0.893 |
| `all-minilm` | 23M | 384 | **0.9** | **0.6** | 47/60 | 58/60 | 59/60 | 0.879 |

Build is the 15-report embed; query is the 60-query embed. Timings are
wall-clock on one CPU box and are indicative, not a contract. The corpus is
small, so the absolute seconds are not the decision; the ranking and the
dimension are.

## By query shape

| model | direct | paraphrase | measure | correlation | prediction | typo |
|---|---|---|---|---|---|---|
| `nomic-embed-text` | 15/15 | 13/13 | 2/3 | 8/13 | 11/14 | 2/2 |
| `mxbai-embed-large` | 15/15 | 13/13 | 2/3 | 8/13 | 11/14 | 2/2 |
| `qwen3-embedding:0.6b` | 14/15 | 11/13 | 3/3 | 8/13 | 11/14 | 2/2 |
| `granite-embedding:278m` | 15/15 | 13/13 | 2/3 | 9/13 | 8/14 | 2/2 |
| `all-minilm` | 15/15 | 11/13 | 2/3 | 8/13 | 9/14 | 2/2 |

The direct and paraphrase shapes are nearly saturated; the separation is in
**correlation** and **prediction** queries, where the model has to connect a
symptom ("less afternoon rest") to the report that explains it. `nomic` and
`mxbai` lead there; `granite` wins correlation top-1 by one but pays for it in
predictions.

## Recommendation

**Use `nomic-embed-text`, shared with the Guide.** It has the best top-1 and
MRR, is tied for the best top-3, and is already the Guide's default. Sharing the
model with the Guide is the right call: the hub loads one model
(`OLLAMA_MAX_LOADED_MODELS: "1"`) and serves one request at a time
(`OLLAMA_NUM_PARALLEL: "1"`), so a second model would evict the Guide's between
calls.

Keep the **index** separate. The Guide's `run/semantic_index.json` is the public
help catalogue; Evaluation history is sealed personal prose with a different
cadence and consumer. The code-index measurement already showed that merging
corpora roughly triples the Guide's build and index size
(`docs/code-index-embedders.md`, *Merged vs separate*). The shared part is the
embed service, not the file.

`mxbai-embed-large` is the fallback if the corpus later rewards a larger vector:
it ties `nomic` on top-1 and has the best top-5 here, but it is 1024-d, slower to
build, and is not the model the Guide already runs. `qwen3-embedding:0.6b` has
the fastest queries and a perfect top-5, but a lower top-1 and is 1024-d.
`all-minilm` is the speed floor, not the choice. `granite-embedding:278m` stays
the code index's model; it did not beat `nomic` on this prose task.

## Caveats

- The 15-report corpus is synthetic and short. A live export with the real
  report lengths, duplicates and house shorthand is the next calibration; the
  harness accepts `--reports FILE --queries FILE`.
- One query per shape per report is a direction test, not a confidence interval.
  The correlation/prediction cells are 13–14 queries each.
- The harness embeds one document per report; it does not chunk long reports or
  rerank. Those are later levers if top-3 is not enough.
- The fixture and self-test run without Ollama; the model table needs the local
  daemon and is not a CI test.

## Reproduce

```sh
JAWNOS_OLLAMA_EMBED_URL=http://127.0.0.1:11434/api/embed \
  perl qa/evaluation-index/bench.pl --root ~/jawnos

# one model, machine-readable
JAWNOS_OLLAMA_EMBED_URL=http://127.0.0.1:11434/api/embed \
  perl qa/evaluation-index/bench.pl --root ~/jawnos --models nomic-embed-text --json

# fixture and scoring only, no daemon
perl qa/evaluation-index/bench.pl --self-test

# a local live export (same shapes)
perl qa/evaluation-index/bench.pl --reports reports.json --queries queries.json
```
