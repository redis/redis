# Redis Gate — specification

Version 0.3 (simplified). Supersedes the 0.2 RFC. Status: implemented as a
loadable module, experimental; see section 7.

Reference design: "conformal gates" by Graeme Boy,
<https://strangechances.com/writings/conformal-gate/>.
Statistical background: Learn then Test (Angelopoulos, Bates, Candès,
Jordan, Lei), <https://arxiv.org/abs/2110.01052>.

## 1. What a gate is

A gate sits in front of something expensive (the *teacher*: an LLM call, a
router, an answer checker) and decides, per request, whether a cheap guess is
good enough to skip it.

You state the error rate you can live with. The gate watches the teacher's
answers, proves on spot-checked requests that its confident guesses stay
inside that error rate, and only then starts answering by itself. It keeps
spot-checking afterwards and stops by itself if it gets worse.

There are two kinds of gate:

* a **classifier gate** learns to guess the teacher's label from text;
* a **score gate** has no model: your application supplies a confidence
  score and the gate learns which scores are safe.

A gate measures agreement with the teacher on the traffic it has seen. It
does not measure truth and it promises nothing about one particular request.

## 2. The whole API

```
GCREATE key ALPHA alpha CLASSES count label [label ...]
        [AUDIT rate] [DELTA delta]
        [ALWAYSDEFER count label [label ...]]
        [CLASSALPHA count label alpha [label alpha ...]]
GCREATE key ALPHA alpha SCORE [AUDIT rate] [DELTA delta]

GPREDICT key TEXT text [FEATURES count name value [name value ...]]
GPREDICT key SCORE score

GLEARN key id LABEL label
GLEARN key id CORRECT <0 | 1>

GADD key TEXT text [FEATURES count name value [name value ...]] LABEL label

GINFO key
GPAUSE key
GRESUME key
GRESET key
```

That is all. `DEL`, `EXPIRE`, `RENAME`, `TYPE` (returns `gate-type`), `DUMP` /
`RESTORE` and `MEMORY USAGE` work as for any key. `COPY` is refused.

Option words (`ALPHA`, `TEXT`, `LABEL`, ...) are not case-sensitive; labels
and feature names are. Numbers are written in decimal, with or without an
exponent.

### GCREATE

Creates a gate. Fails with `BUSYKEY` if the key exists.

| Option | Default | Meaning |
|---|---|---|
| `ALPHA alpha` | required | tolerated error rate among the requests the gate answers by itself, `0 < alpha < 1` |
| `CLASSES count label ...` | | classifier gate: the 2 to 64 labels the teacher can answer |
| `SCORE` | | score gate |
| `AUDIT rate` | `0.05` | share of answerable requests still sent to the teacher as spot checks, `0 < rate <= 1` |
| `DELTA delta` | `0.01` | chance, over the whole life of the key, of ever trusting a guess that does not deserve it, `0 < delta < 1` |
| `ALWAYSDEFER count label ...` | none | never answer with these labels; always ask the teacher |
| `CLASSALPHA count label alpha ...` | `ALPHA` | a stricter error rate for some labels (must be `<= ALPHA`) |

Exactly one of `CLASSES` and `SCORE` is required. `ALWAYSDEFER` and
`CLASSALPHA` need `CLASSES`. Options may come in any order, each at most
once. Labels are 1 to 64 bytes of UTF-8 without control characters, each
listed once; a label is in `ALWAYSDEFER` or in `CLASSALPHA`, not both, and
`ALWAYSDEFER` cannot list every label.

Reply: `OK`.

### GPREDICT

Asks the gate about one request.

* Classifier gate: `TEXT` is the message (at most 1 MiB; the first 4,096
  bytes are read). `FEATURES` optionally adds up to 64 named numbers that
  matter for the decision but are not in the text, for example
  `FEATURES 2 mentioned 1 thread_depth 0.3`. Names follow the rule for
  labels and may not repeat. Scale the values to about `[-1, 1]`; anything
  beyond 4 counts as 4.
* Score gate: `SCORE` is your confidence in `[0, 1]`; higher means more
  trustworthy. (A rounding error outside the range, such as 1.0000001, is
  taken as the end of the range.)

Reply: an array of two elements, the action and its argument.

| Reply | Meaning | What the client does |
|---|---|---|
| `ACCEPT` *label* | the gate answers | use the label; do not call the teacher. For a score gate the second element is null: use your cheap result |
| `ABSTAIN` *id* | the gate does not know | call the teacher, use its answer, then `GLEARN` with the id |
| `AUDIT` *id* | the gate would have answered, but this request is a spot check | same as `ABSTAIN` |
| `ABSTAIN` *null* | the gate does not know and wants no feedback | call the teacher, use its answer |

A retried `GPREDICT` is a new request.

### GLEARN

Tells the gate what the teacher said about a request.

* Classifier gate: `LABEL label`, the teacher's label.
* Score gate: `CORRECT 1` if your cheap result agreed with the teacher,
  `CORRECT 0` if it did not.

Reply: integer `1` if the feedback was used, `0` if the id is unknown, too
old or already used. Retrying is always safe.

### GADD

Classifier gates only. Teaches the gate one labelled example directly, for
example from history. It makes the model better; it never counts as proof.

Reply: integer, the number of examples the gate has learned from.

### GINFO

Reply: a map (a flat field/value array in RESP2).

| Field | Meaning |
|---|---|
| `kind` | `classifier` or `score` |
| `state` | `COLD`, `CALIBRATING`, `ACTIVE` or `PAUSED` |
| `alpha`, `delta`, `audit` | configuration |
| `classes` | the labels (empty for a score gate) |
| `alphas` | error rate per label; `0` means always defer (one element for a score gate) |
| `thresholds` | lowest score the gate currently answers at, per label; null where it does not answer yet (one element for a score gate) |
| `generation` | number of the snapshot now answering, `0` if none |
| `candidate` | number of the snapshot being tested, `0` if none |
| `learned` | labelled examples the model has learned from |
| `requests`, `accepted`, `audited`, `abstained` | request counters |
| `coverage` | estimated share of requests the gate can answer now |
| `audit-samples`, `audit-errors` | answered spot checks of the answering snapshot that have had their turn (they are counted in the order they were asked), and how many disagreed |
| `calibration-samples` | proof collected by the snapshot being tested (or answering) |
| `pending` | requests waiting for `GLEARN` |
| `missing` | requests that were counted as proof without their answer and never got their `GLEARN` (what still waited for its turn when the gate stopped or started over is forgotten and not counted) |
| `revocations` | times the gate stopped answering by itself |
| `memory` | bytes |

Rates, thresholds and `coverage` are doubles (bulk strings in RESP2),
counters are integers.
`coverage` and `audit-errors / audit-samples` are measurements, not
guarantees. A gate does its bookkeeping when it is written to, so `GINFO`
shows an idle gate as of its last write.

States: `COLD` nothing is being tested (a classifier that has not learned
enough yet, or a gate whose answers stopped arriving); `CALIBRATING` a
snapshot is being tested and nothing answers; `ACTIVE` the gate answers;
`PAUSED` see below. A paused gate still shows what it has proven.

### GPAUSE, GRESUME, GRESET

`GPAUSE` stops the gate from answering: where it would have replied
`ACCEPT` or `AUDIT` it replies `ABSTAIN`. Everything else keeps running, so
a paused gate keeps learning and proving itself (shadow mode). `GRESUME`
lets it answer again. `GRESET` forgets everything learned and proven and
restarts the counters, but keeps the configuration (and a pause); use it
when the teacher or the meaning of the inputs changes. All three reply `OK`.

### Errors

`ERR no such key` (every command but `GCREATE` on a missing key), `WRONGTYPE`,
`BUSYKEY`, and `ERR ...` for bad arguments. Arguments are checked completely
before anything changes.

### Client loop

```python
action, arg = r.execute_command("GPREDICT", key, "TEXT", text)
if action == b"ACCEPT":
    return arg.decode()
label = teacher(text)                       # ABSTAIN and AUDIT
if arg is not None:
    r.execute_command("GLEARN", key, arg, "LABEL", label)
return label
```

If Redis is unreachable or returns an error, call the teacher.

## 3. What happens under the covers

Nothing in this section needs configuring.

**Clues.** The text is cut into words, pairs of adjacent words, four-letter
chunks of longer words, and a few structural hints (length, `?` `!` `@`,
links, code blocks). Each clue, and each named feature, is hashed into one of
8,192 buckets. There is no vocabulary to maintain.

**Model.** One learned weight per bucket and label. A guess is the label
whose weights add up highest; its confidence is the model's probability for
that label. The model learns a little from every label it is given
(`GLEARN` and `GADD`).

**Snapshots.** Proof is only valid for a model that does not change, so the
gate tests frozen copies. A classifier gate takes its first snapshot after
1,000 labelled examples and a fresh one every 1,000 after that while none is
being tested. A score gate has nothing to freeze; its first test starts at
`GCREATE`. Snapshots are numbered 1, 2, 3, ... and a number is never reused.

**Spot checks.** Every `GPREDICT` draws a random number before anything is
decided. A request the gate could answer is sent to the teacher anyway with
probability `AUDIT`: that is an `AUDIT` reply. While a label has no proven
threshold yet, every one of its requests goes to the teacher and every
teacher answer counts as proof; nothing is wasted while warming up.

**Proof.** For each label the gate tries 32 confidence thresholds, from one
that answers everything or nearly everything up to 0.999 (0.998 for a score
gate; section 5 has the exact ends), each with a betting test of its own
(start with 1, bet against "the error rate above this threshold is worse
than the target"; grow enough and the threshold is proven). The test may be
checked after every answer without becoming unreliable. Proof always uses
the guess recorded when the request was asked, never a recomputed one, and
is counted in request order, so a slow teacher cannot bias it. The gate
answers at the lowest proven threshold of each label, and keeps testing
lower ones, so coverage grows over time.

**Late and lost answers.** When newer answers are waiting behind a late
one, proof waits for it for a quarter of the feedback timeout (15 seconds by
default), then moves on and counts the request as a wrong guess until its
answer arrives. An answer that has not arrived after the feedback timeout
(one minute) is lost: the request stays a wrong guess and its id is
forgotten. That is the cautious reading. While a threshold is being proven,
a lost answer costs proof (about `2.5 / ALPHA` more requests each), and
answers lost as often as `ALPHA` allows errors stop proof altogether. A
classifier gate leaves such a debt behind with its next snapshot; a score
gate carries it until it is paid, until it stops and starts over by itself
(see below), or until `GRESET`. If your teacher often needs more than a few
seconds, raise `gate.feedback-timeout`; proof and the drift detector then
also wait longer behind an answer that never comes.

**No answers at all.** When 32 requests that were needed as proof end
without an answer in a row, and no answer of any request has arrived since
the first of them was asked, the feedback path is broken and the gate
cannot check itself. It stops answering, keeps its model, and proves itself
again as soon as answers arrive.

**Replacing the answering snapshot.** A newer snapshot takes over only when
it has proven thresholds of its own and answers more of the same
spot-checked requests than the current one. A classifier snapshot that has
not taken over after a generous amount of proof is dropped and the next one
is tried.

**Getting worse.** Spot checks also feed a drift detector tuned to the
error target. It takes them in the order they were asked, as proof does, so
the order in which their answers arrive does not matter as long as they
arrive within the quarter of the feedback timeout that proof waits for
them. When it fires the gate stops answering at once, forgets its model,
and starts over by itself. A spot check whose turn comes without an answer
may hide a disagreement, and counts as missing until its answer arrives.
When so many are missing that the gate can no longer rule that out (16 in a
row at `ALPHA 0.05`, more among right ones), it stops answering, keeps its
model, and proves itself again. Both alarms look for twice the error target
or worse: while disagreements and missing spot checks together stay below
about 1.4 times `ALPHA` they are silent. In practice a gate needs the
answers of clearly more than `1 - ALPHA` of its spot checks, within a
quarter of the feedback timeout.

**Budget.** Snapshot number g may use `DELTA / (g (g + 1))` of the lifetime
budget, split evenly over the thresholds it tests. These shares add up to at
most `DELTA` no matter how many snapshots there are, and `GRESET` never
hands any back.

**Full.** A gate holds at most 4,096 requests waiting for feedback. While
full it answers `ABSTAIN` (without an id) to everything, so a slow or broken
feedback path cannot make it trust anything unchecked.

**Redis.** A gate is one key. `GPREDICT` runs on the primary. Replicas and
the AOF receive what actually happened (the random draw, the clock, the
recorded guess), never the command, so they never re-roll dice. A request
that is given no id (an `ACCEPT`, or an `ABSTAIN` without one) is not
replicated and not written to the AOF, apart from a clock tick when a
waiting request has just timed out. The request counters and `coverage`
are therefore kept by the primary only: a replica, or a gate loaded from an
AOF, shows them for the recorded requests alone. After a restart, a
failover, a `RESTORE` or any other reload Redis cannot show that nothing
was lost, so the gate keeps its model, drops its proof and its waiting
requests at its first write (they are counted nowhere), and proves itself
again by itself.

## 4. The guarantee

For one snapshot and one label, let the *risk* of a threshold be the share
of requests at or above it on which the snapshot disagrees with the teacher.
With probability at least `1 - DELTA` over the life of the key, the gate
never answers at a threshold whose risk is above that label's error rate.

This holds if requests are independent and alike and `GLEARN` reports what
the teacher said. It does not need every answer to arrive: an answer the
gate is not told counts against it, never for it.

It does not hold for traffic unlike what the gate has seen, for one user or
one request, or across a restart or failover that lost writes. The drift
detector is an alarm, not a proof: it sees spot checks only, and it speaks
after the fact. Bursts of near-identical requests and retries weaken the
independence the proof relies on.

## 5. Fixed choices

| Choice | Value |
|---|---|
| buckets | 8,192 |
| thresholds per label | 32, evenly spaced in `log(1 - threshold)`; classifier: from `max(1/classes, 0.25)` to 0.999; score: from 0 to 0.998 |
| betting test | wealth starts at 1 and is multiplied by `1 + c alpha / (1 - alpha)` for a right guess and by `1 - c` for a wrong one; the average over c = 0.1, 0.25, 0.5, 0.9 is what counts |
| proven | when that wealth reaches `32 x labels x g (g + 1) / DELTA` for snapshot g (labels: those the gate may answer; 1 for a score gate) |
| learning rate | 0.1 |
| first snapshot / next snapshot | 1,000 examples (`gate.snapshot-examples`) |
| snapshot dropped | after 10 times the proof a flawless threshold of the strictest label needs, times the number of labels the gate may answer, without taking over (classifier); requests it left to the teacher although their label is one the gate may answer count like proof |
| feedback timeout | 1 minute (`gate.feedback-timeout`, milliseconds); proof moves on without a late answer after a quarter of it, or as soon as more than 16,384 newer answers wait |
| waiting requests | 4,096 (3,072 while they are only wanted as training examples; 16 MiB of stored clues) |
| requests needed as proof that end without an answer in a row before the gate stops | 32 |
| drift detector | likelihood ratios for 2x and 4x the error rate (at most halfway to 1), averaged, over blocks of 64, 512 and 4,096 spot checks taken in the order they were asked, each when proof gets to it; alarm at 1,000, and at 10^9 with the spot checks that had no answer then counted as disagreements (an answer that still arrives while its block lasts is counted for what it is) |

The two names in parentheses are server configuration values, read when a
gate is created.

Where this differs from the reference design. The reference walks the
thresholds in a fixed order from the most confident one down; here each is
tested on its own, which reaches a first proven threshold sooner (far
sooner for a model that is rarely very sure) and, for a model that is often
sure, ends with one to three points less coverage. The reference uses a
running likelihood-ratio detector (e-CUSUM), which is sound when answers
arrive in order; here the detector takes the spot checks in the order they
were asked, in blocks, so that answers arriving late or in batches cannot
set it off and a late answer can still be counted. Lost answers are not
part of the reference design.

## 6. Left out on purpose

Compared with the 0.2 RFC: embedding vectors as input, per-gate dimensions,
learning-rate and regularization settings, soft labels, manual freezing,
`GCONFIG`, reset scopes, teacher and schema version strings, certificate
lifetimes, per-gate memory limits, export and import. Each can be added
later without changing the commands above.

## 7. Status

Experimental. The gate is a loadable module (`modules/gate`) written against
the public module API; nothing in the server itself was changed. It was
built and tested on Linux x86-64 only.

**What is tested.**

* Unit tests of every layer, about 1.9 million checks in all: the betting
  test and the drift detector, the model, the clues, the gate itself
  against a second, independent model of the rules above, argument parsing,
  and the encoding (250,000 corrupted or made-up payloads in every run:
  none may crash, leak, or load into a gate that cannot be saved and loaded
  again). They also pass under the address and undefined-behaviour
  sanitizers (the encoding test with 75,000 payloads there).
* Two simulations (about 154,000 checks): many thousands of gates, to see
  that a threshold whose risk is above the target is proven in fewer than
  `DELTA` of the lives, and what the drift detector makes of late and lost
  answers; and the whole protocol with late, lost and reordered answers,
  outages and slow teachers.
* Four suites that drive a real server, 541 tests: every command and every
  error; a gate's life from `COLD` to `ACTIVE`, drift, late and lost
  answers; RDB, AOF, `DUMP` and `RESTORE`, restarts; replication through a
  chain of replicas, failover, full and partial resynchronization, with the
  digests of every node compared after each scenario.
* The tests were tested too: of 239 one-line changes made to the code on
  purpose, they caught 232; the other 7 were judged to change nothing that
  can be observed.

**What it costs.** One core of a small virtual machine, a gate that is
answering:

| | |
|---|---|
| `GPREDICT`, score gate | 2 microseconds of server time; 700,000 a second from 50 pipelining clients |
| `GPREDICT`, classifier gate, 60 bytes of text | 7 microseconds; 330,000 a second |
| `GPREDICT`, classifier gate, 600 bytes of text | 41 microseconds; 51,000 a second |
| `GPREDICT`, classifier gate, 4,096 bytes or more | 265 microseconds |
| `GLEARN` | 3.5 microseconds |
| memory, score gate | 36 KB |
| memory, classifier gate | 34 KB, plus 33 KB per label for each copy of the model (one while it learns, two or three from its first snapshot on; a gate with two labels needs one label's worth per copy), plus about 1 KB per waiting request with 200 bytes of text |
| replication and AOF | a `GPREDICT` that returns no id (`ACCEPT`, or `ABSTAIN` without an id) writes nothing of its own, only a clock tick of about 60 bytes when a waiting request has just timed out; one that returns an id about 170 bytes (score gate) or the text that was read plus about 190 bytes (classifier gate); a `GLEARN` about 90 bytes |

**Known limits.**

* The guarantee is about traffic like the traffic the gate was proven on.
  Requests of a new kind that the model is confidently wrong about are only
  noticed by the spot checks, after some of them were answered.
* Feedback has to be mostly there and mostly in time. Answers lost about as
  often as `ALPHA` allows errors keep a gate from proving anything: in the
  simulation a gate with `ALPHA 0.05` works with 1% of its answers lost and
  never answers with 5% lost. Answers slower than a quarter of the feedback
  timeout count as missing until they arrive: with the default timeout, a
  gate with ten spot checks a second whose answers all take 16 to 30
  seconds keeps stopping itself and answers a tenth of the time. Raise
  `gate.feedback-timeout` until the slow answers fit into a quarter of it.
* The drift detector is slower than a running detector of the kind the
  reference design uses (e-CUSUM, here with the same likelihood ratios and
  alarm level). After a jump to twice the error target it needs a median of
  485 spot checks at `ALPHA 0.05` (the running detector: 255); after a jump
  to "half wrong", 18 (12). In exchange it raises about a tenth of the
  false alarms (at exactly the target, one in 250,000 spot checks against
  one in 31,000), and answers that arrive late or in batches cannot set it
  off. It sees spot checks only: with the default `AUDIT`, one request in
  twenty of those the gate answers.
* A newer snapshot takes over when it answers more, not when it would
  answer equally much more accurately. A stale snapshot that answers
  everything is ended by the drift detector, which also forgets the model.
* `GINFO` says how often a gate stopped by itself (`revocations`), not why.
* Long texts are not free: reading the clues of a text costs about 65
  microseconds per KB, up to the 4,096 bytes that are read.
* Primary and replicas must run the same build of the module on the same
  kind of machine, because replicas repeat the primary's arithmetic.
  `INFO gate` counts replicated operations that did not fit.
* There is only version 1 of the encoding and of the replication stream; no
  upgrade from one version to another has been exercised.
* Not there: keyspace notifications, `COPY`, tests on a cluster (a gate is a
  single key, so nothing special is expected there).
