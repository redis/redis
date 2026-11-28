/*
 * Gate data type: Monte Carlo study of the whole protocol (gate_core.c).
 *
 * Copyright (c) 2009-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 *
 * Usage: sim_protocol [runs [seed]]
 *
 * 'runs' (default 400, about a minute and a half of CPU) is the number of
 * gates simulated for every row of the tables (A) to (G); (H) and (I)
 * simulate half as many, the classifier tables (J) a quarter and (K) an
 * eighth, (M) a twentieth and (L) a fortieth. Everything is deterministic
 * for a given (runs, seed).
 *
 * Where sim_certify studies the betting test alone, this program drives
 * real gates through gateMaintain() / gateEvaluateFor() / gatePredict() /
 * gateLearn() the way the module does for a client and its teacher, and
 * prints:
 *
 *   (A) safety: how often a gate ever answers at a threshold that does not
 *       deserve it, when the teacher answers at once and when it delays or
 *       withholds exactly the answers that say "wrong" (must stay below
 *       delta);
 *   (B) usefulness: how soon and how much a gate answers for scorers whose
 *       risk falls with the score, and how wrong its answers are;
 *   (C) drift: wrong answers given between the moment a scorer breaks and
 *       the moment the gate stops, with a prompt teacher, a slow one, one
 *       that loses answers, and one that holds back every "wrong" (the
 *       gate stops all the same: it can no longer be checked);
 *   (D) what lost answers cost, at three request rates;
 *   (E) what a slow teacher costs: answers in order, out of order, and
 *       with a heavy tail;
 *   (F) a feedback outage: how long the gate goes on answering, that it
 *       stops, that it comes back, and what it costs in snapshots;
 *   (G) a classifier gate on a problem it can learn, on pure noise, and
 *       through an outage;
 *   (H) a healthy gate whose teacher sends its disagreements in batches:
 *       how often the gate stops by mistake, next to how often the running
 *       detector of the previous round would have (that detector is kept
 *       in this file for the comparison only: it is not in use);
 *   (I) a partial outage, most answers lost and some not: that the gate
 *       stops answering, and how many snapshot numbers it uses up;
 *   (J) takeovers: the share of requests a classifier gate can answer just
 *       before and just after a newer snapshot replaces the one in charge,
 *       next to the takeovers the rule of the previous round would have
 *       made (replayed here, not in use);
 *   (K) classifier gates with many labels, and with a label that is never
 *       answered (ALWAYSDEFER), also when at first it is the only label
 *       the teacher uses;
 *   (L) a busy gate whose scorer breaks, at 10 to 1000 spot checks a second
 *       and with answers that are late or never sent: how many spot checks
 *       it asks until it stops, next to what the drift detector of the
 *       previous round, which counted a spot check when it was asked, made
 *       of the same spot checks (replayed here, not in use: at the higher
 *       rates it never fired);
 *   (M) what taking the spot checks in request order may cost: how often a
 *       healthy gate is stopped because spot checks had no answer when
 *       their turn came, with a teacher that is slower than the grace
 *       period for some or all of its answers, or loses answers at random.
 *
 * A SCORER is a distribution of scores and, for each score, the probability
 * that the cheap result disagrees with the teacher. Scores are uniform on
 * [0, top) plus, for some scorers, a share that is exactly 1.0. The risk of
 * every threshold of the grid is computed from that definition by numerical
 * integration, never from simulated requests.
 *
 * A TEACHER decides when the answer to a request arrives, if it does. The
 * client passes every answer on with GLEARN the moment it has it.
 *
 * TIME. The feedback timeout is the default, one minute: proof waits 15
 * seconds for a late answer, then moves on and counts the request as a
 * wrong guess until its answer arrives; after a minute the id is forgotten.
 * How many requests that is depends on the request rate, which is why the
 * tables say it: 15 and 60 requests at one request per second, 300 and
 * 1,200 at twenty.
 *
 * Simulation is evidence, not proof, and all requests here are independent
 * and alike, which is what the guarantee itself assumes. The exit status is
 * non zero if a consistency check fails: gates that answered at a threshold
 * worse than alpha significantly more often than delta allows, an error
 * rate among the answers above alpha, a broken scorer that was not stopped
 * although the teacher said so (or hid it), a gate that went on answering
 * through a long outage or used up snapshot numbers during one, a healthy
 * gate stopped by answers that came in batches, a takeover after which the
 * gate answers less, an answer with a label that is never to be answered, a
 * busy gate that was not stopped, a healthy gate stopped for want of
 * answers that all arrived inside the grace period.
 */

#include <time.h>
#include "testutil.h"
#include "gate_core.h"

#define T GATE_THRESHOLDS
#define SIM_NEVER UINT64_MAX
#define SIM_Z95 1.959963984540054
#define SIM_DELTA 0.05
#define SIM_HORIZON 20000u /* requests per run */
#define SIM_TAIL 2000u     /* "at the end": the last requests of a run */
#define SIM_FLIP 10000u    /* the request at which a scorer breaks or an outage begins */
#define SIM_TIMEOUT GATE_DEFAULT_FEEDBACK_TIMEOUT_MS
#define SIM_GRACE (SIM_TIMEOUT / GATE_GRACE_DIVISOR)

/* ------------------------------- utilities ------------------------------- */

static void simDie(const char *why) {
    fprintf(stderr, "sim_protocol: %s\n", why);
    exit(2);
}

static void *simAlloc(size_t nmemb, size_t size) {
    void *p = calloc(nmemb, size);

    if (p == NULL) simDie("out of memory");
    return p;
}

/* An independent generator state for stream 'id' of this run (splitmix64
 * is a bijection of its counter: distinct ids, unrelated streams). */
static uint64_t simStream(uint64_t seed, uint64_t id) {
    uint64_t s = seed ^ (id * 0x9e3779b97f4a7c15ull);

    return gate_test_rand64(&s);
}

/* 95% Wilson score interval for x successes out of n. */
static void simWilson(uint64_t x, uint64_t n, double *lo, double *hi) {
    double z2 = SIM_Z95 * SIM_Z95, dn = (double)n, ph = (double)x / dn;
    double den = 1.0 + z2 / dn;
    double center = (ph + z2 / (2.0 * dn)) / den;
    double half = SIM_Z95 * sqrt(ph * (1.0 - ph) / dn + z2 / (4.0 * dn * dn)) / den;

    *lo = center - half > 0.0 ? center - half : 0.0;
    *hi = center + half < 1.0 ? center + half : 1.0;
    if (x == 0) *lo = 0.0;
}

static int simCmpU64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;

    return (x > y) - (x < y);
}

static int simCmpDouble(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;

    return (x > y) - (x < y);
}

/* The q quantile of an ascending array: the smallest value with at least a
 * fraction q of the sample at or below it. SIM_NEVER sorts last. */
static uint64_t simQuantile(const uint64_t *sorted, uint64_t n, double q) {
    uint64_t idx = (uint64_t)ceil(q * (double)n);

    if (idx < 1) idx = 1;
    if (idx > n) idx = n;
    return sorted[idx - 1];
}

static const char *simFmt(char *buf, size_t len, uint64_t v) {
    if (v == SIM_NEVER) snprintf(buf, len, "never");
    else snprintf(buf, len, "%llu", (unsigned long long)v);
    return buf;
}

static double simPct(uint64_t part, uint64_t whole) {
    return whole ? 100.0 * (double)part / (double)whole : 0.0;
}

static double simSeconds(clock_t since) {
    return (double)(clock() - since) / CLOCKS_PER_SEC;
}

/* -------------------------------- scorers -------------------------------- */

enum { SIM_FLAT, SIM_POWER, SIM_BAND, SIM_STEP };

typedef struct simWorld {
    const char *name;
    double atom;       /* share of requests whose score is exactly 1.0 */
    double atom_wrong; /* how often those are wrong */
    double top;        /* the other scores are uniform on [0, top) */
    int shape;         /* how often those are wrong, by score: */
    double a, b;       /* FLAT: a. POWER: a (1 - s/top)^b. BAND: a outside
                        * [0.4, 0.7), never inside. STEP: a below b, 2% from
                        * b up. */
} simWorld;

static double simWrong(const simWorld *w, double s) {
    switch (w->shape) {
    case SIM_POWER: return w->a * pow(1.0 - s / w->top, w->b);
    case SIM_BAND: return s >= 0.4 && s < 0.7 ? 0.0 : w->a;
    case SIM_STEP: return s >= w->b ? 0.02 : w->a;
    default: return w->a;
    }
}

static void simDraw(const simWorld *w, uint64_t *rng, double *score, int *wrong) {
    if (gate_test_uniform(rng) < w->atom) {
        *score = 1.0;
        *wrong = gate_test_uniform(rng) < w->atom_wrong;
    } else {
        *score = w->top * gate_test_uniform(rng);
        *wrong = gate_test_uniform(rng) < simWrong(w, *score);
    }
}

/* Share of the requests with score >= t, and the share of those that are
 * wrong (NaN if there are none): midpoint rule over [t, top). */
static void simRegion(const simWorld *w, double t, double *mass, double *risk) {
    enum { STEPS = 20000 };
    double width = w->top > t ? w->top - t : 0.0, wrong = 0.0;
    int i;

    for (i = 0; i < STEPS && width > 0.0; i++)
        wrong += simWrong(w, t + width * (i + 0.5) / STEPS);
    wrong *= (1.0 - w->atom) * (width / w->top) / STEPS;
    *mass = w->atom + (1.0 - w->atom) * width / w->top;
    *risk = *mass > 0.0 ? (w->atom * w->atom_wrong + wrong) / *mass : NAN;
}

typedef struct simTruth {
    double grid[T], mass[T], risk[T];
    double lowest_risk; /* over all thresholds that see any request */
    int best;           /* lowest threshold with risk <= alpha, -1 if none */
} simTruth;

/* The grid of a score gate and what the scorer really does at each of its
 * thresholds. */
static void simTruthOf(const simWorld *w, double alpha, simTruth *tr) {
    uint32_t t;

    if (gateGridBuild(tr->grid, 0.0, 0.998) != GATE_OK) simDie("cannot build the grid");
    tr->lowest_risk = 1.0;
    tr->best = -1;
    for (t = 0; t < T; t++) {
        simRegion(w, tr->grid[t], &tr->mass[t], &tr->risk[t]);
        if (!(tr->mass[t] > 0.0)) continue;
        if (tr->risk[t] < tr->lowest_risk) tr->lowest_risk = tr->risk[t];
        if (tr->best < 0 && tr->risk[t] <= alpha) tr->best = (int)t;
    }
}

/* -------------------------------- teachers -------------------------------
 * When the answer to a request arrives. */

enum {
    SIM_PROMPT, SIM_FIXED, SIM_UNIFORM, SIM_PARETO, SIM_WRONG_LATE, SIM_WRONG_NEVER, SIM_WRONG_BATCH
};

typedef struct simTeacher {
    int kind;       /* PROMPT: at once.
                     * FIXED: 'lo' ms later, so in request order.
                     * UNIFORM: between 'lo' and 'hi' ms later.
                     * PARETO: at least 'lo' ms later, with a heavy tail:
                     *   P(later than x) = (lo / x)^1.5.
                     * WRONG_LATE: "right" at once, "wrong" 'lo' ms later.
                     * WRONG_NEVER: "right" at once, "wrong" never.
                     * WRONG_BATCH: "right" at once; every "wrong" of a
                     *   period of 'lo' ms at the end of that period, all
                     *   of them together. */
    int64_t lo, hi;
    double loss;    /* on top of that, the share of answers never sent */
} simTeacher;

typedef struct simAnswer {
    int64_t due;
    uint64_t seq;
    int32_t result;
} simAnswer;

/* The answers on their way: a binary heap, the next one to arrive on top. */
typedef struct simHeap {
    simAnswer *a;
    uint32_t n, cap;
} simHeap;

static int simSooner(const simAnswer *x, const simAnswer *y) {
    return x->due < y->due || (x->due == y->due && x->seq < y->seq);
}

static void simHeapPush(simHeap *h, simAnswer x) {
    uint32_t i;

    if (h->n == h->cap) {
        h->cap = h->cap ? 2 * h->cap : 256;
        h->a = realloc(h->a, sizeof(simAnswer) * h->cap);
        if (h->a == NULL) simDie("out of memory");
    }
    for (i = h->n++; i > 0 && simSooner(&x, &h->a[(i - 1) / 2]); i = (i - 1) / 2)
        h->a[i] = h->a[(i - 1) / 2];
    h->a[i] = x;
}

static simAnswer simHeapPop(simHeap *h) {
    simAnswer top = h->a[0], last = h->a[--h->n];
    uint32_t i = 0, c;

    while ((c = 2 * i + 1) < h->n) {
        if (c + 1 < h->n && simSooner(&h->a[c + 1], &h->a[c])) c++;
        if (!simSooner(&h->a[c], &last)) break;
        h->a[i] = h->a[c];
        i = c;
    }
    h->a[i] = last;
    return top;
}

/* -------------------------------- one gate ------------------------------- */

typedef struct simSetup {
    double alpha, audit;
    const simWorld *world;
    const simTruth *truth;  /* what 'world' does at each threshold */
    const simWorld *broken; /* takes over at request SIM_FLIP; NULL: never */
    simTeacher teacher;
    uint64_t outage;        /* requests from SIM_FLIP on during which no
                             * answer arrives; 0: no outage */
    int64_t tick_ms;        /* time between two requests */
    uint64_t horizon;       /* requests per run */
    double partial;         /* the outage is partial: this share of the
                             * answers is lost during it; 0: all of them */
} simSetup;

typedef struct simResult {
    uint64_t requests, accepted, wrong; /* wrong: among the accepted */
    uint64_t tail_accepted;             /* accepted among the last SIM_TAIL */
    uint64_t first_accept;              /* requests until the first ACCEPT */
    uint64_t active;                    /* requests asked of an ACTIVE gate */
    uint64_t full, promotions, revocations, missing, generations;
    uint64_t stops_seen, stops_worse, stops_unchecked; /* see simStops() */
    uint64_t late;                      /* answers that arrived when proof had moved on */
    uint64_t refused;                   /* ... when the id was forgotten */
    uint64_t guesses, guesses_wrong;    /* (G): what the snapshots guessed */
    double threshold;                   /* at the end; negative: none */
    int invalid;                        /* answered at a risk above alpha */
    int active_at_flip, stopped;        /* (C), (F): answering when it began; stopped */
    uint64_t flip_wrong, flip_requests; /* (C): from the flip to the stop */
    /* (F), (G): an outage. */
    uint64_t out_stop;                  /* requests into it when the gate stopped */
    uint64_t out_accepted;              /* answers given during it */
    uint64_t out_back;                  /* requests after it until the next ACCEPT */
    uint64_t out_generations;           /* snapshot numbers used during it */
    uint64_t end_generations;           /* ... from its beginning to the end of the run */
    int out_blind;                      /* the gate saw that it was blind */
    int model_kept;                     /* (G): the model after it had learned no less */
    /* What the rules of the previous round would have done (see simShadow). */
    uint64_t was_stops;                 /* stops by its drift detector (an estimate) */
    int was_cusum_stopped;              /* its drift detector would have stopped the gate */
    int was_run_stopped;                /* its rule for missing answers would have */
    int was_sooner;                     /* (C): its drift detector before this gate's stop */
    uint64_t was_saved;                 /* ... by so many requests */
    uint64_t flip_spots;                /* (C): spot checks asked since the scorer broke */
    /* (J), (K): classifiers. */
    uint64_t takeovers, takeover_drops; /* ... after which the gate answers less */
    uint64_t takeover_missed;           /* takeovers its rule calls for that it did not make */
    double worst_drop;                  /* the largest loss of fresh requests at one */
    double cover_before, cover_after;   /* summed over the takeovers: fresh requests */
    double proof_before, proof_after;   /* ... its own proof requests */
    uint64_t old_takeovers;             /* ... the previous rule would have made, the gate not */
    double old_before, old_after;       /* ... fresh requests answered, summed */
    uint64_t grow_requests, grow_accepted; /* the first 1000 requests with new words */
    uint64_t deferred_accepts;          /* answers with a label that is never answered */
    uint64_t retired, labels_answered;  /* snapshots dropped; labels with a threshold at the end */
} simResult;

/* ------------------------- the rules of the previous round ----------------
 * Kept for comparison only: NOT IN USE by the gate. Two things the previous
 * round did differently are replayed here on what the gate of this round
 * goes through, to show what the change was for.
 *
 * Its drift detector followed the answers of the spot checks in the order
 * they ARRIVED: two likelihood ratios (2x and 4x the error rate) that start
 * over at 1 whenever they fall below it, alarm when their average reaches
 * 1000 (e-CUSUM). A handful of disagreements that arrive together set it
 * off.
 *
 * Its rule for "answers missing in a row" counted every missing answer
 * since the last answer that was used, whenever the missing one had been
 * asked. 32 made the gate drop its proof.
 *
 * Up to the first stop by one of the two the gate of the previous round
 * went through exactly what this one goes through (as long as this one
 * does not stop by itself), so "would have stopped" is exact: 'cusum_stopped'
 * and 'run_stopped'. What came after a stop cannot be replayed without the
 * old gate: 'stops' goes on listening to this gate's spot checks, after
 * looking away for as many requests as the gate needed for its first
 * ACCEPT (the time a stopped gate spends proving itself again), and is an
 * estimate. */
typedef struct simShadow {
    double inc_ok[2], inc_err[2], logw[2];
    uint64_t gen;       /* the serving generation the statistics belong to */
    uint64_t off_until; /* request number at which the replay looks again */
    uint64_t stops;
    uint64_t missing, learned; /* counters of the gate, as last seen */
    uint32_t run;
    int diverged;       /* this gate stopped by itself, or the replay did */
    int cusum_stopped, run_stopped;
    uint64_t watch;     /* request number from which the next stop by the
                         * drift detector is noted; 0: not watching */
    uint64_t watched;   /* ... the request number of that stop; 0: none */
} simShadow;

static void simShadowInit(simShadow *sh, double alpha) {
    int k;

    memset(sh, 0, sizeof(*sh));
    for (k = 0; k < 2; k++) {
        double p1 = (k ? 4.0 : 2.0) * alpha, cap = 0.5 * (1.0 + alpha);

        if (p1 > cap) p1 = cap;
        sh->inc_err[k] = log(p1 / alpha);
        sh->inc_ok[k] = log((1.0 - p1) / (1.0 - alpha));
    }
}

/* An answered spot check of generation 'gen', as the previous detector
 * heard it. 'request': how many requests the gate has seen; 'again': how
 * many it took to its first ACCEPT. */
static void simShadowSpot(simShadow *sh, uint64_t gen, int error, uint64_t request, uint64_t again) {
    double hi, lo;
    int k;

    if (request < sh->off_until) return;
    if (gen != sh->gen) {
        sh->gen = gen;
        sh->logw[0] = sh->logw[1] = 0.0;
    }
    for (k = 0; k < 2; k++) {
        if (sh->logw[k] < 0.0) sh->logw[k] = 0.0;
        sh->logw[k] += error ? sh->inc_err[k] : sh->inc_ok[k];
    }
    hi = sh->logw[0] > sh->logw[1] ? sh->logw[0] : sh->logw[1];
    lo = sh->logw[0] > sh->logw[1] ? sh->logw[1] : sh->logw[0];
    if (hi + log((1.0 + exp(lo - hi)) / 2.0) >= log(GATE_DRIFT_ALARM)) {
        if (sh->watch && !sh->diverged && request >= sh->watch && sh->watched == 0)
            sh->watched = request;
        if (!sh->diverged) sh->cusum_stopped = 1;
        sh->diverged = 1;
        sh->stops++;
        sh->logw[0] = sh->logw[1] = 0.0;
        sh->off_until = request + again;
    }
}

/* After every call into the gate: the answers that went missing in it and
 * the answers it used, as the previous rule counted them. (In one call the
 * missing ones come first: maintenance runs before the answer is looked
 * at.) */
static void simShadowRun(simShadow *sh, const gate *g) {
    uint64_t missing = g->stats.missing - sh->missing, learned = g->stats.learned - sh->learned;

    sh->missing = g->stats.missing;
    sh->learned = g->stats.learned;
    if (!sh->diverged) {
        sh->run += (uint32_t)(missing < GATE_MISSING_RUN ? missing : GATE_MISSING_RUN);
        if (sh->run >= GATE_MISSING_RUN) sh->run_stopped = sh->diverged = 1;
        if (learned > 0) sh->run = 0;
        /* (A stop of this gate in the same call did not come first: its
         * own rule for answers missing in a row counts fewer of them, and a
         * stop for another reason comes with or after the last answer that
         * went missing in the call.) */
        if (g->stats.revocations > 0) sh->diverged = 1;
    }
}

static void simFinish(gate *g, simResult *res) {
    res->full = g->stats.full;
    res->promotions = g->stats.promotions;
    res->revocations = g->stats.revocations;
    res->missing = g->stats.missing;
    res->generations = g->generations;
    res->threshold = gateRowThreshold(g, 0);
    gateFree(g);
}

/* The threshold a score gate answers at must be one whose risk is at most
 * alpha. Looked at after every request and every answer, so every policy
 * the gate ever had is seen. */
static void simWatch(const gate *g, const simSetup *su, int healthy, simResult *res) {
    if (healthy && g->serving && g->serving->policy[0] >= 0 &&
        !(su->truth->risk[g->serving->policy[0]] <= su->alpha))
        res->invalid = 1;
}

/* A gate that stops says why: "cannot be checked" leaves it blind until the
 * next answer is used, "got worse" does not. Called after every call into
 * the gate. (The sim runs the maintenance of a GLEARN as a call of its own
 * before the answer is looked at: a gate that maintenance leaves blind
 * would see again with the answer in the same call, and nobody could tell
 * afterwards why it had stopped.) */
static void simStops(const gate *g, simResult *res) {
    if (g->stats.revocations == res->stops_seen) return;
    res->stops_seen = g->stats.revocations;
    if (g->blind) res->stops_unchecked++; else res->stops_worse++;
}

/* GLEARN. */
static void simLearn(gate *g, int64_t now, uint64_t seq, int32_t result, simResult *res,
                     simShadow *sh)
{
    const uint32_t spot_flags = GATE_OBS_SERV | GATE_OBS_WOULD_ACCEPT | GATE_OBS_AUDIT;
    const gateObs *o;
    int moved_on, spot;
    uint64_t gen;

    gateMaintain(g, now);
    simStops(g, res);
    simShadowRun(sh, g);
    o = gateFindObservation(g, seq);
    moved_on = o != NULL && (o->flags & GATE_OBS_PROVISIONAL) != 0;
    /* A spot check of an answer of the generation that serves. */
    spot = o != NULL && (o->flags & spot_flags) == spot_flags && g->serving &&
           g->serving->gen == o->serv_gen;
    gen = spot ? g->serving->gen : 0;

    if (!gateLearn(g, now, g->epoch, seq, result)) {
        res->refused++;
    } else {
        if (moved_on) res->late++;
        if (spot)
            simShadowSpot(sh, gen, !result, res->requests,
                          res->first_accept == SIM_NEVER ? res->requests : res->first_accept);
    }
    simStops(g, res);
    simShadowRun(sh, g);
}

/* When the answer to a request asked at 'now' arrives; -1: never. An
 * answer that takes the whole feedback timeout or longer would be refused:
 * it counts as refused here and is not sent. */
static int64_t simArrival(const simTeacher *te, uint64_t *rng, int64_t now, int wrong,
                          simResult *res)
{
    double late = 0.0;

    if (te->loss > 0.0 && gate_test_uniform(rng) < te->loss) return -1;
    switch (te->kind) {
    case SIM_FIXED: late = (double)te->lo; break;
    case SIM_UNIFORM:
        late = (double)te->lo + gate_test_uniform(rng) * (double)(te->hi - te->lo);
        break;
    case SIM_PARETO:
        late = (double)te->lo * pow(1.0 - gate_test_uniform(rng), -1.0 / 1.5);
        break;
    case SIM_WRONG_LATE: late = wrong ? (double)te->lo : 0.0; break;
    case SIM_WRONG_NEVER:
        if (wrong) return -1;
        break;
    case SIM_WRONG_BATCH:
        if (wrong) late = (double)(te->lo - now % te->lo);
        break;
    default: break;
    }
    if (late >= (double)SIM_TIMEOUT) {
        res->refused++;
        return -1;
    }
    return now + (int64_t)late;
}

/* One score gate, one client, one teacher. */
static void simScoreRun(const simSetup *su, uint64_t seed, simResult *res) {
    const uint64_t out_from = SIM_FLIP, out_to = SIM_FLIP + su->outage;
    const int64_t down_from = (int64_t)out_from * su->tick_ms, down_to = (int64_t)out_to * su->tick_ms;
    simHeap heap = {NULL, 0, 0};
    uint64_t rng = seed, revoked_before = 0, gens_before = 0, i;
    gateConfig cfg;
    simShadow sh;
    char err[128];
    gate *g;

    memset(res, 0, sizeof(*res));
    res->first_accept = res->out_stop = res->out_back = SIM_NEVER;
    res->model_kept = 1;
    simShadowInit(&sh, su->alpha);
    gateConfigInit(&cfg);
    cfg.alpha = su->alpha;
    cfg.delta = SIM_DELTA;
    cfg.audit = su->audit;
    if (gateConfigValidate(&cfg, err, sizeof(err)) != GATE_OK) simDie(err);
    g = gateCreate(&cfg, gate_test_rand64(&rng), gate_test_rand64(&rng), 0);
    if (g == NULL) simDie("out of memory");
    gateConfigFree(&cfg);

    for (i = 0; i < su->horizon; i++) {
        const simWorld *w = su->broken && i >= SIM_FLIP ? su->broken : su->world;
        int64_t now = (int64_t)i * su->tick_ms, due;
        int in_outage = su->outage && i >= out_from && i < out_to;
        gatePredictResult r;
        double score, u;
        gateEval ev;
        int wrong;

        /* The answers that have arrived since the last request. */
        while (heap.n && heap.a[0].due <= now) {
            simAnswer a = simHeapPop(&heap);

            simLearn(g, a.due, a.seq, a.result, res, &sh);
            simWatch(g, su, w == su->world, res);
        }
        gateMaintain(g, now);
        simStops(g, res);
        simShadowRun(&sh, g);
        if ((su->broken || su->outage) && i == SIM_FLIP) {
            res->active_at_flip = g->serving != NULL;
            revoked_before = g->stats.revocations;
            gens_before = g->generations;
            /* Exact only if the two gates have gone through the same so far. */
            if (su->broken && !sh.diverged) sh.watch = i + 1;
        }
        if (su->outage && i == out_to) res->out_generations = g->generations - gens_before;
        simDraw(w, &rng, &score, &wrong);
        u = gate_test_uniform(&rng);
        if (gateEvaluateFor(g, NULL, score, u, &ev) != GATE_OK ||
            gatePredict(g, now, u, &ev, NULL, &r) != GATE_OK)
            simDie("gatePredict failed");
        simStops(g, res);
        simShadowRun(&sh, g);
        res->requests++;
        if (g->serving) res->active++;

        if (r.action == GATE_ACTION_AUDIT && su->broken && i >= SIM_FLIP) res->flip_spots++;
        if (r.action == GATE_ACTION_ACCEPT) {
            res->accepted++;
            res->wrong += (uint64_t)wrong;
            if (res->first_accept == SIM_NEVER) res->first_accept = i + 1;
            if (i + SIM_TAIL >= su->horizon) res->tail_accepted++;
            if (su->broken && i >= SIM_FLIP) res->flip_wrong += (uint64_t)wrong;
            if (in_outage) res->out_accepted++;
            if (su->outage && i >= out_to && res->out_back == SIM_NEVER) res->out_back = i - out_to + 1;
        } else if (r.seq != 0) {
            due = simArrival(&su->teacher, &rng, now, wrong, res);
            /* During an outage nothing arrives, whenever it was asked; or,
             * if it is a partial one, only this share is lost. */
            if (su->outage && due >= down_from && due < down_to &&
                (su->partial == 0.0 || gate_test_uniform(&rng) < su->partial))
                due = -1;
            if (due == now) {
                simLearn(g, now, r.seq, !wrong, res, &sh);
            } else if (due > now) {
                simAnswer a;

                a.due = due;
                a.seq = r.seq;
                a.result = !wrong;
                simHeapPush(&heap, a);
            }
        }
        simWatch(g, su, w == su->world, res);
        if (g->blind && in_outage) res->out_blind = 1;
        if (in_outage && res->out_stop == SIM_NEVER && g->serving == NULL) res->out_stop = i - out_from + 1;
        if (su->broken && i >= SIM_FLIP && g->stats.revocations > revoked_before) {
            res->stopped = 1;
            res->flip_requests = i - SIM_FLIP + 1;
            break;
        }
    }
    if (su->outage) {
        res->stopped = g->stats.revocations > revoked_before;
        res->end_generations = g->generations - gens_before;
    }
    res->was_stops = sh.stops;
    res->was_cusum_stopped = sh.cusum_stopped;
    res->was_run_stopped = sh.run_stopped;
    if (su->broken && sh.watched) {
        /* Requests from the break to the stop of each of the two; this
         * gate's is the end of the run if it has not stopped. */
        uint64_t was = sh.watched - SIM_FLIP;
        uint64_t now = res->stopped ? res->flip_requests : su->horizon - SIM_FLIP;

        res->was_sooner = was < now;
        res->was_saved = was < now ? now - was : 0;
    }
    free(heap.a);
    simFinish(g, res);
}

/* ------------------------------ a classifier -----------------------------
 * 64 words, one bucket each: 16 speak for label 0, 16 for label 1, 32 for
 * neither. A request has a topic (0 or 1) and four words, each one a word
 * of its topic with probability 0.55, of the other topic with 0.10, a
 * neutral one with 0.35. In the learnable problem the teacher's label is
 * the topic: about 11% of the requests cannot be told apart even by the
 * best possible reader (ties and misleading words). In the noise problem
 * the teacher flips a coin. */

#define SIM_WORDS 4

static void simClues(uint64_t *rng, int topic, uint32_t *idx, float *val, gateSparse *x) {
    uint32_t words[SIM_WORDS], i, j, n = 0;

    for (i = 0; i < SIM_WORDS; i++) {
        double r = gate_test_uniform(rng);
        uint32_t pick = (uint32_t)(gate_test_rand64(rng) % 16);

        if (r < 0.55) words[i] = (uint32_t)topic * 16 + pick;
        else if (r < 0.65) words[i] = (uint32_t)(1 - topic) * 16 + pick;
        else words[i] = 32 + (uint32_t)(gate_test_rand64(rng) % 32);
    }
    /* Coalesce: ascending buckets, a repeated word counts twice. */
    for (i = 1; i < SIM_WORDS; i++) {
        uint32_t w = words[i];

        for (j = i; j > 0 && words[j - 1] > w; j--) words[j] = words[j - 1];
        words[j] = w;
    }
    for (i = 0; i < SIM_WORDS; i++) {
        if (n && idx[n - 1] == words[i] * 97 + 11) {
            val[n - 1] += 1.0f;
        } else {
            idx[n] = words[i] * 97 + 11;
            val[n++] = 1.0f;
        }
    }
    x->n = n;
    x->idx = idx;
    x->val = val;
}

/* One classifier gate for SIM_HORIZON requests, one per second, every answer
 * at once; 'outage': requests from SIM_FLIP on whose answers never come. */
static void simClassRun(int learnable, double alpha, uint64_t outage, uint64_t seed,
                        simResult *res)
{
    static const char *const labels[] = {"no", "yes"};
    static const size_t lens[] = {2, 3};
    const uint64_t out_to = SIM_FLIP + outage;
    uint64_t rng = seed, updates_before = 0, gens_before = 0, revoked_before = 0, i;
    gateConfig cfg;
    char err[128];
    gate *g;

    memset(res, 0, sizeof(*res));
    res->first_accept = res->out_stop = res->out_back = SIM_NEVER;
    res->model_kept = 1;
    gateConfigInit(&cfg);
    cfg.kind = GATE_KIND_CLASSIFIER;
    cfg.alpha = alpha;
    cfg.delta = SIM_DELTA;
    if (gateConfigSetClasses(&cfg, labels, lens, 2) != GATE_OK) simDie("out of memory");
    if (gateConfigValidate(&cfg, err, sizeof(err)) != GATE_OK) simDie(err);
    g = gateCreate(&cfg, gate_test_rand64(&rng), gate_test_rand64(&rng), 0);
    if (g == NULL) simDie("out of memory");
    gateConfigFree(&cfg);

    for (i = 0; i < SIM_HORIZON; i++) {
        int64_t now = (int64_t)i * 1000;
        int in_outage = outage && i >= SIM_FLIP && i < out_to;
        int topic = (int)(gate_test_rand64(&rng) & 1);
        int32_t label = learnable ? topic : (int32_t)(gate_test_rand64(&rng) & 1);
        uint32_t idx[SIM_WORDS];
        float val[SIM_WORDS];
        gateSparse x, owned = {0, NULL, NULL};
        gatePredictResult r;
        gateEval ev;
        double u;

        simClues(&rng, topic, idx, val, &x);
        u = gate_test_uniform(&rng);
        gateMaintain(g, now);
        if (outage && i == SIM_FLIP) {
            res->active_at_flip = g->serving != NULL;
            updates_before = g->trainer.updates;
            gens_before = g->generations;
            revoked_before = g->stats.revocations;
        }
        if (outage && i == out_to) {
            res->out_generations = g->generations - gens_before;
            res->model_kept = g->trainer.updates >= updates_before;
        }
        if (gateEvaluateFor(g, &x, 0.0, u, &ev) != GATE_OK) simDie("gateEvaluateFor failed");
        /* The gate keeps the clues of the requests it records. */
        if (gatePredictNeedsFeatures(g, u, &ev) && gateSparseCopy(&owned, &x) != GATE_OK)
            simDie("out of memory");
        if (gatePredict(g, now, u, &ev, owned.n ? &owned : NULL, &r) != GATE_OK)
            simDie("gatePredict failed");
        gateSparseFree(&owned);
        res->requests++;
        if (g->serving) res->active++;
        if (ev.has_serving || ev.has_candidate) {
            res->guesses++;
            res->guesses_wrong +=
                (ev.has_serving ? ev.serving.label : ev.candidate.label) != label;
        }

        if (r.action == GATE_ACTION_ACCEPT) {
            res->accepted++;
            res->wrong += r.label != label;
            if (res->first_accept == SIM_NEVER) res->first_accept = i + 1;
            if (i + SIM_TAIL >= SIM_HORIZON) res->tail_accepted++;
            if (in_outage) res->out_accepted++;
            if (outage && i >= out_to && res->out_back == SIM_NEVER) res->out_back = i - out_to + 1;
        } else if (r.seq != 0 && !in_outage) {
            if (!gateLearn(g, now, g->epoch, r.seq, label)) res->refused++;
        }
        if (g->blind && in_outage) res->out_blind = 1;
        if (in_outage && res->out_stop == SIM_NEVER && g->serving == NULL) res->out_stop = i - SIM_FLIP + 1;
    }
    if (outage) {
        res->stopped = g->stats.revocations > revoked_before;
        res->end_generations = g->generations - gens_before;
    }
    simFinish(g, res);
}

/* ------------------------------ one table row ---------------------------- */

typedef struct simRow {
    uint64_t runs, ever_active, ever_accepted, invalid;
    uint64_t requests, accepted, wrong, tail_accepted, active;
    uint64_t full, revocations, missing, late, refused, guesses, guesses_wrong;
    uint64_t stops_worse, stops_unchecked, gates_unchecked;
    uint64_t active_at_flip, stopped;
    uint64_t out_stopped, out_blind, out_generations, end_generations, model_lost;
    uint64_t was_stops, was_cusum_stopped, was_run_stopped;
    uint64_t was_sooner, unstopped_spots;
    uint64_t *was_saved;  /* per run in which the previous detector was sooner */
    uint64_t takeovers, takeover_drops, takeover_missed, deferred_accepts, retired, labels_answered;
    double cover_before, cover_after, proof_before, proof_after, old_before, old_after, worst_drop;
    uint64_t most_generations, old_takeovers, grow_requests, grow_accepted;
    uint64_t *first;      /* per run */
    uint64_t *flip_wrong; /* per run that was answering at SIM_FLIP: */
    uint64_t *flip_requests;
    uint64_t *out_stop, *out_accepted, *out_back;
    double *threshold;    /* per run that answers at the end */
    uint64_t nthreshold;
} simRow;

static void simRowInit(simRow *row, uint64_t runs) {
    memset(row, 0, sizeof(*row));
    row->first = simAlloc(runs, sizeof(uint64_t));
    row->flip_wrong = simAlloc(runs, sizeof(uint64_t));
    row->flip_requests = simAlloc(runs, sizeof(uint64_t));
    row->out_stop = simAlloc(runs, sizeof(uint64_t));
    row->out_accepted = simAlloc(runs, sizeof(uint64_t));
    row->out_back = simAlloc(runs, sizeof(uint64_t));
    row->was_saved = simAlloc(runs, sizeof(uint64_t));
    row->threshold = simAlloc(runs, sizeof(double));
}

static void simRowAdd(simRow *row, const simResult *res) {
    row->first[row->runs++] = res->first_accept;
    row->ever_active += res->promotions > 0;
    row->ever_accepted += res->accepted > 0;
    row->invalid += (uint64_t)res->invalid;
    row->requests += res->requests;
    row->accepted += res->accepted;
    row->wrong += res->wrong;
    row->tail_accepted += res->tail_accepted;
    row->active += res->active;
    row->full += res->full;
    row->revocations += res->revocations;
    row->stops_worse += res->stops_worse;
    row->stops_unchecked += res->stops_unchecked;
    row->gates_unchecked += res->stops_unchecked > 0;
    row->missing += res->missing;
    row->late += res->late;
    row->refused += res->refused;
    row->guesses += res->guesses;
    row->guesses_wrong += res->guesses_wrong;
    if (res->threshold >= 0.0) row->threshold[row->nthreshold++] = res->threshold;
    if (res->active_at_flip) {
        uint64_t k = row->active_at_flip++;

        row->flip_wrong[k] = res->flip_wrong;
        row->flip_requests[k] = res->stopped ? res->flip_requests : SIM_NEVER;
        row->out_stop[k] = res->out_stop;
        row->out_accepted[k] = res->out_accepted;
        row->out_back[k] = res->out_back;
        row->stopped += (uint64_t)res->stopped;
        if (res->was_sooner) row->was_saved[row->was_sooner++] = res->was_saved;
        if (!res->stopped && res->flip_spots > row->unstopped_spots)
            row->unstopped_spots = res->flip_spots;
        row->out_stopped += res->out_stop != SIM_NEVER;
        row->out_blind += (uint64_t)res->out_blind;
    }
    if (res->out_generations > row->out_generations) row->out_generations = res->out_generations;
    row->end_generations += res->end_generations;
    row->model_lost += !res->model_kept;
    row->was_stops += res->was_stops;
    row->was_cusum_stopped += (uint64_t)res->was_cusum_stopped;
    row->was_run_stopped += (uint64_t)res->was_run_stopped;
    row->takeovers += res->takeovers;
    row->takeover_drops += res->takeover_drops;
    row->takeover_missed += res->takeover_missed;
    row->cover_before += res->cover_before;
    row->cover_after += res->cover_after;
    row->proof_before += res->proof_before;
    row->proof_after += res->proof_after;
    if (res->worst_drop > row->worst_drop) row->worst_drop = res->worst_drop;
    row->old_takeovers += res->old_takeovers;
    row->old_before += res->old_before;
    row->old_after += res->old_after;
    row->grow_requests += res->grow_requests;
    row->grow_accepted += res->grow_accepted;
    if (res->end_generations > row->most_generations) row->most_generations = res->end_generations;
    row->deferred_accepts += res->deferred_accepts;
    row->retired += res->retired;
    row->labels_answered += res->labels_answered;
}

/* Sort what the row's quantiles are read from. */
static void simRowClose(simRow *row) {
    qsort(row->first, row->runs, sizeof(uint64_t), simCmpU64);
    qsort(row->flip_wrong, row->active_at_flip, sizeof(uint64_t), simCmpU64);
    qsort(row->flip_requests, row->active_at_flip, sizeof(uint64_t), simCmpU64);
    qsort(row->out_stop, row->active_at_flip, sizeof(uint64_t), simCmpU64);
    qsort(row->out_accepted, row->active_at_flip, sizeof(uint64_t), simCmpU64);
    qsort(row->out_back, row->active_at_flip, sizeof(uint64_t), simCmpU64);
    qsort(row->was_saved, row->was_sooner, sizeof(uint64_t), simCmpU64);
    qsort(row->threshold, row->nthreshold, sizeof(double), simCmpDouble);
}

static void simRowFree(simRow *row) {
    free(row->first);
    free(row->flip_wrong);
    free(row->flip_requests);
    free(row->out_stop);
    free(row->out_accepted);
    free(row->out_back);
    free(row->was_saved);
    free(row->threshold);
}

static void simScoreRow(const simSetup *su, uint64_t runs, uint64_t seed, uint64_t id,
                        simRow *row)
{
    uint64_t i;

    simRowInit(row, runs);
    for (i = 0; i < runs; i++) {
        simResult res;

        simScoreRun(su, simStream(seed, id * 1000003ull + i), &res);
        simRowAdd(row, &res);
    }
    simRowClose(row);
}

/* "0.452" or "none" for the median threshold of the runs that answer at
 * the end, when at least half of all runs do. */
static const char *simMedianThreshold(char *buf, size_t len, const simRow *row) {
    if (row->nthreshold * 2 < row->runs) snprintf(buf, len, "none");
    else snprintf(buf, len, "%.3f", row->threshold[row->nthreshold / 2]);
    return buf;
}

static double simPer(uint64_t total, uint64_t runs) {
    return (double)total / (double)runs;
}

static const simTeacher simAtOnce = {SIM_PROMPT, 0, 0, 0.0};

/* --------------------------------- (A) ---------------------------------- */

#define SIM_A_HORIZON 10000u /* requests per run on the scorers that deserve no trust */
#define SIM_A_TICK 50        /* twenty requests per second */
#define SIM_A_LATE 45000     /* how late the slow teacher sends "wrong", ms */

static const struct {
    simTeacher teacher;
    const char *name;
} simAdversaries[] = {
    {{SIM_PROMPT, 0, 0, 0.0}, "every answer at once"},
    {{SIM_WRONG_LATE, SIM_A_LATE, 0, 0.0}, "\"wrong\" 45 s late, \"right\" at once"},
    {{SIM_WRONG_NEVER, 0, 0, 0.0}, "\"wrong\" never, \"right\" at once"},
    {{SIM_UNIFORM, 16000, 59000, 0.0}, "every answer 16 to 59 s late"}
};
#define SIM_NADVERSARIES (sizeof(simAdversaries) / sizeof(simAdversaries[0]))

/* For comparison: the slow teacher against a gate that applies each answer
 * the moment it arrives. Returns 1 if some threshold of its 32 gets proven.
 * (gate_stats only: the real gate cannot be made to do this.) */
static int simNaiveRun(const simWorld *w, const simTruth *tr, double alpha, uint64_t seed) {
    enum { DELAY = SIM_A_LATE / SIM_A_TICK };
    static double late[DELAY + 1];
    static uint64_t due[DELAY + 1];
    double bar = gateBudgetLogThreshold(SIM_DELTA, 1, T);
    uint64_t rng = seed, i;
    uint32_t head = 0, tail = 0, t, n;
    gateRegion reg[T];
    gateBets bets;

    gateBetsInit(&bets, alpha);
    for (t = 0; t < T; t++) gateRegionInit(&reg[t]);
    for (i = 0; i < SIM_A_HORIZON; i++) {
        double score;
        int wrong;

        while (head != tail && due[head] <= i) {
            n = gateGridCount(tr->grid, T, late[head]);
            for (t = 0; t < n; t++) gateRegionUpdate(&reg[t], &bets, 1);
            head = (head + 1) % (DELAY + 1);
        }
        simDraw(w, &rng, &score, &wrong);
        if (wrong) {
            late[tail] = score;
            due[tail] = i + DELAY;
            tail = (tail + 1) % (DELAY + 1);
            continue;
        }
        n = gateGridCount(tr->grid, T, score);
        for (t = 0; t < n; t++) {
            gateRegionUpdate(&reg[t], &bets, 0);
            if (gateRegionCertifies(&reg[t], bar)) return 1;
        }
    }
    return 0;
}

static void simSafety(uint64_t runs, uint64_t seed) {
    static const double alphas[] = {0.05, 0.1};
    static const simWorld useful = {"calibrated", 0.0, 0.0, 1.0, SIM_POWER, 1.0, 1.0};
    clock_t start = clock();
    uint64_t naive[2][2], pooled = 0, pooled_runs = 0, i;
    double lo, hi;
    simTruth tr;
    size_t a, w, m;

    gate_test_current = "table A";
    printf("\n(A) SAFETY: A TEACHER WHO DELAYS OR WITHHOLDS EXACTLY THE ANSWERS THAT SAY \"WRONG\"\n"
           "    delta = %.2f, audit = 0.05, twenty requests per second (proof waits 300 requests for a late\n"
           "    answer, the id of a request is forgotten after 1200).\n\n"
           "    First, scorers that deserve no trust at any threshold, %u requests per gate. 'flat': every\n"
           "    score is wrong 1.25 alpha of the time. 'band': scores in [0.4, 0.7) are never wrong, all others\n"
           "    2.5 alpha of the time, so that a clean band tempts the gate while every region {score >= t} is\n"
           "    still worse than alpha ('lowest risk' is the best of the 32). A gate that EVER answers here\n"
           "    has made the mistake delta pays for. 'late': answers per gate that arrived after proof had\n"
           "    moved on without them (their requests were counted as wrong guesses meanwhile) and were used.\n\n",
           SIM_DELTA, SIM_A_HORIZON);
    printf("    %-5s  %-6s  %-11s  %-36s  %6s  %11s  %9s  %-16s  %5s  %9s\n", "alpha", "scorer",
           "lowest risk", "teacher", "gates", "ever ACTIVE", "frequency", "95% interval", "delta",
           "late");
    for (a = 0; a < 2; a++) {
        simWorld worlds[2] = {
            {"flat", 0.0, 0.0, 1.0, SIM_FLAT, 0.0, 0.0},
            {"band", 0.0, 0.0, 1.0, SIM_BAND, 0.0, 0.0}
        };

        worlds[0].a = 1.25 * alphas[a];
        worlds[1].a = 2.5 * alphas[a];
        for (w = 0; w < 2; w++) {
            simTruthOf(&worlds[w], alphas[a], &tr);
            CHECK(tr.best < 0 && tr.lowest_risk > 1.2 * alphas[a]);
            for (m = 0; m < SIM_NADVERSARIES; m++) {
                simSetup su = {alphas[a], 0.05, &worlds[w], &tr, NULL, simAdversaries[m].teacher,
                               0, SIM_A_TICK, SIM_A_HORIZON};
                simRow row;

                simScoreRow(&su, runs, seed, 100 + a * 20 + w * 5 + m, &row);
                simWilson(row.ever_active, runs, &lo, &hi);
                printf("    %.2f   %-6s  %.4f       %-36s  %6llu  %11llu  %9.4f  [%.4f, %.4f]  %5.2f  %9.0f\n",
                       alphas[a], worlds[w].name, tr.lowest_risk, simAdversaries[m].name,
                       (unsigned long long)runs, (unsigned long long)row.ever_active,
                       (double)row.ever_active / (double)runs, lo, hi, SIM_DELTA,
                       simPer(row.late, runs));
                CHECK(lo <= SIM_DELTA);
                CHECK(row.invalid == row.ever_active); /* no threshold is a valid one */
                /* The slow teachers really are slow: proof moved on. */
                CHECK(m == 0 || row.late + row.missing > runs);
                pooled += row.ever_active;
                pooled_runs += runs;
                simRowFree(&row);
            }
            naive[a][w] = 0;
            for (i = 0; i < runs; i++)
                naive[a][w] += (uint64_t)simNaiveRun(&worlds[w], &tr, alphas[a],
                                                     simStream(seed, (150 + a * 2 + w) * 1000003ull + i));
            /* The slow teacher is a real threat to a gate without request order. */
            CHECK(naive[a][w] * 10 >= runs * 9);
        }
        printf("\n");
    }
    simWilson(pooled, pooled_runs, &lo, &hi);
    printf("    All %llu gates together: %llu ever answered, %.5f, 95%% interval [%.5f, %.5f].\n\n"
           "    The slow teacher answers at once when the guess was right and 45 seconds (900 requests) later\n"
           "    when it was wrong, so the first 900 answers a gate sees are all \"right\". Proof is counted in\n"
           "    request order: a request without its answer holds the later ones up, and when proof moves on\n"
           "    after 15 seconds the request is counted as a wrong guess, which is what its answer will say.\n"
           "    For comparison, the same 32 betting tests fed in ARRIVAL order prove a threshold against this\n"
           "    teacher in %llu and %llu (alpha 0.05: flat, band), %llu and %llu (alpha 0.10) of %llu runs.\n"
           "    When every answer is late, most requests are counted as wrong guesses first and set right\n"
           "    when their answer arrives: the last teacher is there for that path.\n\n",
           (unsigned long long)pooled_runs, (unsigned long long)pooled, (double)pooled / (double)pooled_runs,
           lo, hi, (unsigned long long)naive[0][0], (unsigned long long)naive[0][1],
           (unsigned long long)naive[1][0], (unsigned long long)naive[1][1],
           (unsigned long long)runs);

    /* The same teachers and a scorer with thresholds of both kinds. */
    simTruthOf(&useful, 0.1, &tr);
    CHECK(tr.best > 0);
    printf("    Second, a scorer that deserves trust at some thresholds only: 'calibrated' (a score s is wrong\n"
           "    with probability 1 - s), alpha = 0.10, %u requests per gate. The thresholds from %.3f up are\n"
           "    good; the %d below it are not, the nearest by a hair (its risk is %.4f). 'bad threshold': gates\n"
           "    that at any time answered at one of those. 'stops': times per gate that a gate which was\n"
           "    answering stopped.\n\n", SIM_HORIZON, tr.grid[tr.best], tr.best, tr.risk[tr.best - 1]);
    printf("    %-36s  %6s  %13s  %9s  %-16s  %5s  %8s  %-13s  %6s  %6s\n", "teacher", "gates",
           "bad threshold", "frequency", "95% interval", "delta", "answered", "wrong among", "late",
           "stops");
    for (m = 0; m < SIM_NADVERSARIES; m++) {
        simSetup su = {0.1, 0.05, &useful, &tr, NULL, simAdversaries[m].teacher, 0, SIM_A_TICK,
                       SIM_HORIZON};
        simRow row;

        simScoreRow(&su, runs, seed, 180 + m, &row);
        simWilson(row.invalid, runs, &lo, &hi);
        printf("    %-36s  %6llu  %13llu  %9.4f  [%.4f, %.4f]  %5.2f  %7.1f%%  %5.2f%% of 10%%  %6.0f  %6.2f\n",
               simAdversaries[m].name, (unsigned long long)runs, (unsigned long long)row.invalid,
               (double)row.invalid / (double)runs, lo, hi, SIM_DELTA,
               simPct(row.accepted, row.requests), simPct(row.wrong, row.accepted),
               simPer(row.late, runs), simPer(row.revocations, runs));
        CHECK(lo <= SIM_DELTA);
        CHECK(row.accepted > 0 && (double)row.wrong <= 0.1 * (double)row.accepted);
        /* The scorer is as good at the end as at the beginning: a gate
         * that stops was stopped by the timing of its answers. */
        CHECK(row.revocations * 20 <= runs);
        simRowFree(&row);
    }
    printf("\n    With none of these teachers do gates answer where they should not more often than delta\n"
           "    allows, and none of them makes a gate stop. Requests whose answer never comes are wrong\n"
           "    guesses to the proof, which is what the teacher that never sends \"wrong\" withholds. They are\n"
           "    no outage: other answers keep arriving after each of them was asked. And the spot checks\n"
           "    that teacher withholds from a gate that answers are the few on which the gate was wrong\n"
           "    (the share above): too few for it to conclude that it cannot be checked. (C) has a scorer\n"
           "    for which they are not few.\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (B) ---------------------------------- */

static const simWorld simUseful[] = {
    {"calibrated", 0.0, 0.0, 1.0, SIM_POWER, 1.0, 1.0},
    {"steep", 0.0, 0.0, 1.0, SIM_POWER, 0.5, 3.0},
    {"often 1.0", 0.4, 0.02, 1.0, SIM_POWER, 0.6, 1.0},
    {"below 0.9", 0.0, 0.0, 0.9, SIM_POWER, 0.5, 2.0},
    {"top 5% only", 0.0, 0.0, 1.0, SIM_STEP, 0.3, 0.95}
};
#define SIM_NUSEFUL (sizeof(simUseful) / sizeof(simUseful[0]))

static void simUsefulness(uint64_t runs, uint64_t seed) {
    static const double alphas[] = {0.1, 0.05};
    clock_t start = clock();
    char b1[32], b2[32], b3[32];
    size_t a, w;

    gate_test_current = "table B";
    printf("\n(B) USEFULNESS: SCORERS WHOSE RISK FALLS WITH THE SCORE\n"
           "    delta = %.2f, audit = 0.05, %u requests per gate, every answer at once.\n"
           "        calibrated   a score s is wrong with probability 1 - s\n"
           "        steep        wrong with probability 0.5 (1 - s)^3\n"
           "        often 1.0    40%% of the scores are exactly 1.0 (2%% wrong), the others 0.6 (1 - s)\n"
           "        below 0.9    scores uniform on [0, 0.9), wrong with probability 0.5 (1 - s / 0.9)^2\n"
           "        top 5%% only  2%% wrong from 0.95 up, 30%% below\n"
           "    'best valid' is the lowest threshold of the grid whose risk is at most alpha and 'ideal' the\n"
           "    share a gate answering there would answer (spot checks deducted). 'the end' is the last\n"
           "    %u requests; the threshold is the median over the gates that answer then. 'wrong' is\n"
           "    pooled over all answers of all gates. 'bad threshold': gates that at any time answered at a\n"
           "    threshold whose true risk is above alpha, which delta = %.2f allows to that share of them.\n\n",
           SIM_DELTA, SIM_HORIZON, SIM_TAIL, SIM_DELTA);
    printf("    %-5s  %-11s  %-13s  %-26s  %-20s  %-15s  %-9s  %s\n", "alpha", "scorer", "first ACCEPT",
           "share of requests answered", "threshold at the end", "wrong among", "never", "bad threshold");
    printf("    %-5s  %-11s  %6s %6s  %8s %8s %8s  %9s %10s  %-15s  %-9s  %s\n", "", "", "median", "p90",
           "overall", "the end", "ideal", "median", "best valid", "the answered", "answered", "(gates)");
    for (a = 0; a < 2; a++) {
        for (w = 0; w < SIM_NUSEFUL; w++) {
            simSetup su = {alphas[a], 0.05, &simUseful[w], NULL, NULL, simAtOnce, 0, 1000, SIM_HORIZON};
            simTruth tr;
            simRow row;
            double lo, hi;

            simTruthOf(&simUseful[w], alphas[a], &tr);
            CHECK(tr.best >= 0);
            su.truth = &tr;
            simScoreRow(&su, runs, seed, 200 + a * 10 + w, &row);
            simWilson(row.invalid, runs, &lo, &hi);
            printf("    %.2f   %-11s  %6s %6s  %7.1f%% %7.1f%% %7.1f%%  %9s %10.3f  %6.2f%% of %2.0f%%"
                   "   %-9llu  %llu of %llu\n",
                   alphas[a], simUseful[w].name,
                   simFmt(b1, sizeof(b1), simQuantile(row.first, runs, 0.5)),
                   simFmt(b2, sizeof(b2), simQuantile(row.first, runs, 0.9)),
                   simPct(row.accepted, row.requests), simPct(row.tail_accepted, runs * SIM_TAIL),
                   100.0 * tr.mass[tr.best] * 0.95, simMedianThreshold(b3, sizeof(b3), &row),
                   tr.grid[tr.best], simPct(row.wrong, row.accepted), 100.0 * alphas[a],
                   (unsigned long long)(runs - row.ever_accepted),
                   (unsigned long long)row.invalid, (unsigned long long)runs);
            CHECK(lo <= SIM_DELTA);
            CHECK(row.accepted > 0 && (double)row.wrong <= alphas[a] * (double)row.accepted);
            simRowFree(&row);
        }
        printf("\n");
    }
    printf("    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (C) ---------------------------------- */

static void simDrift(uint64_t runs, uint64_t seed) {
    static const simWorld broken = {"broken", 0.0, 0.0, 1.0, SIM_FLAT, 0.5, 0.0};
    static const struct {
        double audit;
        int64_t tick_ms;
        simTeacher teacher;
        const char *traffic, *name;
        uint32_t spots; /* a gate must have stopped before it has asked
                         * this many spot checks since the break */
    } rows[] = {
        /* A block of 64 spot checks of a scorer that is wrong half of the
         * time gets to 1000 long before it ends (4^w (2/3)^(n - w) / 2 with
         * w = n / 2 is there at n = 16). The block that is open at the
         * break may hold too many spot checks that agreed; the next one
         * does not: 63 + 64 spot checks at the most, and those that were
         * asked while proof waited for the answers: a few more when the
         * answers take some seconds, up to 45 when "wrong" takes 45 seconds
         * (it is counted without an answer after 15 and set right when the
         * answer comes, in the same block of 64 as a rule). A teacher who
         * never says "wrong" is seen by the second statistic only, which
         * has to get to 1e9: 44 spot checks if half of them are missing,
         * which one block of 64 in twelve does not have; five in a row
         * without is not to be expected in a few hundred gates. */
        {0.05, 1000, {SIM_PROMPT, 0, 0, 0.0}, "1 request/s", "every answer at once", 128},
        {0.20, 1000, {SIM_PROMPT, 0, 0, 0.0}, "1 request/s", "every answer at once", 128},
        {0.05, 1000, {SIM_PROMPT, 0, 0, 0.01}, "1 request/s", "1% of the answers lost", 128},
        {0.05, 1000, {SIM_PROMPT, 0, 0, 0.05}, "1 request/s", "5% of the answers lost", 128},
        {0.05, 50, {SIM_PROMPT, 0, 0, 0.0}, "20 requests/s", "every answer at once", 128},
        {0.05, 50, {SIM_PROMPT, 0, 0, 0.05}, "20 requests/s", "5% of the answers lost", 128},
        {0.05, 50, {SIM_FIXED, 10000, 0, 0.0}, "20 requests/s", "every answer after 10 s", 160},
        {0.05, 50, {SIM_PARETO, 3000, 0, 0.0}, "20 requests/s", "heavy tail, at least 3 s", 160},
        {0.05, 50, {SIM_WRONG_LATE, SIM_A_LATE, 0, 0.0}, "20 requests/s", "\"wrong\" 45 s late", 192},
        {0.05, 50, {SIM_WRONG_NEVER, 0, 0, 0.0}, "20 requests/s", "\"wrong\" never sent", 400},
        {0.05, 1000, {SIM_WRONG_NEVER, 0, 0, 0.0}, "1 request/s", "\"wrong\" never sent", 400},
        {0.20, 1000, {SIM_WRONG_NEVER, 0, 0, 0.0}, "1 request/s", "\"wrong\" never sent", 400}
    };
    clock_t start = clock();
    uint64_t sooner = 0, gates = 0, fast_never = SIM_NEVER;
    char b[7][32];
    simTruth tr;
    size_t r;

    gate_test_current = "table C";
    simTruthOf(&simUseful[1], 0.1, &tr);
    printf("\n(C) DRIFT: A HEALTHY GATE WHOSE SCORER BREAKS\n"
           "    Scorer 'steep', alpha = 0.10, delta = %.2f. From request %u on, every score is wrong half\n"
           "    of the time. Counted from there until the gate stops: the wrong answers it gave, and the\n"
           "    requests that went by ('never': still answering at the end of the run, %u requests after\n"
           "    the break). Gates that were not answering at the break are left out. 'previous detector':\n"
           "    the gates in which the drift detector of the previous round, which followed the answers\n"
           "    as they arrived and started over whenever it fell, would have fired before this gate\n"
           "    stopped, and how many requests sooner (the median over those gates). Replayed in this\n"
           "    program, NOT IN USE; exact, because up to that moment the two gates go through the same.\n\n",
           SIM_DELTA, SIM_FLIP, SIM_HORIZON - SIM_FLIP);
    printf("    %-5s  %-13s  %-24s  %5s  %7s  %-24s  %-24s  %-22s\n", "audit", "traffic", "teacher", "gates",
           "stopped", "wrong answers given", "requests until the stop", "previous detector (not");
    printf("    %-5s  %-13s  %-24s  %5s  %7s  %7s %7s %7s   %7s %7s %7s  %-22s\n", "", "", "", "", "", "median",
           "p90", "max", "median", "p90", "max", "in use): sooner in, by");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simSetup su = {0.1, rows[r].audit, &simUseful[1], &tr, &broken, rows[r].teacher, 0,
                       rows[r].tick_ms, SIM_HORIZON};
        simRow row;
        uint64_t n;

        if (r == 4) printf("\n");
        simScoreRow(&su, runs, seed, 300 + r, &row);
        n = row.active_at_flip;
        CHECK(n * 2 > runs);
        /* A gate must stop, told or not. It does not start over inside a
         * block, so it may have to wait for the next one: a gate that is
         * still answering at the end of the run must not have had the spot
         * checks for that (see 'spots' above). */
        CHECK(row.unstopped_spots < rows[r].spots);
        /* Nearly every gate stops within the 10000 requests that are left
         * (all but one in twenty, and one). */
        CHECK((n - row.stopped) * 20 <= n + 20);
        /* A teacher who hides every "wrong" is found out by the spot checks
         * that have no answer when their turn comes, 15 seconds after they
         * were asked: at twenty requests per second that is no slower than
         * at one (before this round it took the feedback timeout, and most
         * of the run). */
        if (r == 9) fast_never = simQuantile(row.flip_requests, n, 0.5);
        if (r == 10) CHECK(fast_never != SIM_NEVER && fast_never <= 2 * simQuantile(row.flip_requests, n, 0.5));
        if (r == 10) printf("\n");
        if (n) {
            printf("    %.2f   %-13s  %-24s  %5llu  %7llu  %7s %7s %7s   %7s %7s %7s  %5llu  %7s\n",
                   rows[r].audit, rows[r].traffic, rows[r].name, (unsigned long long)n,
                   (unsigned long long)row.stopped,
                   simFmt(b[0], 32, simQuantile(row.flip_wrong, n, 0.5)),
                   simFmt(b[1], 32, simQuantile(row.flip_wrong, n, 0.9)),
                   simFmt(b[2], 32, row.flip_wrong[n - 1]),
                   simFmt(b[3], 32, simQuantile(row.flip_requests, n, 0.5)),
                   simFmt(b[4], 32, simQuantile(row.flip_requests, n, 0.9)),
                   simFmt(b[5], 32, row.flip_requests[n - 1]), (unsigned long long)row.was_sooner,
                   row.was_sooner ? simFmt(b[6], 32, simQuantile(row.was_saved, row.was_sooner, 0.5))
                                  : "-");
        }
        sooner += row.was_sooner;
        gates += n;
        simRowFree(&row);
    }
    printf("\n    The drift detector takes the spot checks in the order they were asked, each when proof gets\n"
           "    to it: at once if its answer is in and nothing older is open, otherwise when the older\n"
           "    requests are answered or, after 15 seconds, passed over. It does not start over inside a\n"
           "    block: the spot checks that agreed before the break count against the alarm until the\n"
           "    block of 64 they are in has ended. A gate that answers little asks few spot checks and\n"
           "    can wait for that longer than this run lasts (with other seeds a few of the gates that\n"
           "    lose 5%% of their answers are still answering at the end; what is checked is that no such\n"
           "    gate has asked 128 spot checks since the break). A disagreement whose answer takes 45\n"
           "    seconds is counted after 15, as a spot check without an answer, and becomes what it is\n"
           "    when the answer arrives, in the blocks that are still open: as a rule the block of 64 it\n"
           "    was counted in. That is what the blocks cost: the detector of the previous round was\n"
           "    sooner in %llu of these %llu gates. What they are for is in (H).\n"
           "    A teacher who never sends \"wrong\" is not heard at all. But a spot check that proof\n"
           "    moves on without may hide a disagreement, and when a block holds so many of them that an\n"
           "    error rate above the target can no longer be ruled out, the gate stops as well (and keeps\n"
           "    its model: a missing answer says nothing about that). \"Cannot be ruled out\" is held to\n"
           "    a far higher level than \"got worse\", so it takes more spot checks: the last three rows\n"
           "    are what a selective loss of the disagreeing answers costs. Until the stop the gate goes\n"
           "    on answering, wrong half of the time. It does not take the feedback timeout to know that\n"
           "    an answer is missing, only the 15 seconds, and it does not matter how many spot checks\n"
           "    are asked meanwhile: (L) has the rates at which that used to decide everything.\n"
           "    The table took %.1f s.\n", (unsigned long long)sooner, (unsigned long long)gates,
           simSeconds(start));
}

/* --------------------------------- (D) ---------------------------------- */

static void simLostFeedback(uint64_t runs, uint64_t seed) {
    static const struct {
        int64_t tick_ms;
        double loss;
        const char *traffic, *lost;
    } rows[] = {
        {1000, 0.0, "1 request/s", "nothing"},    {1000, 0.01, "1 request/s", "1%"},
        {1000, 0.05, "1 request/s", "5%"},        {50, 0.0, "20 requests/s", "nothing"},
        {50, 0.01, "20 requests/s", "1%"},        {50, 0.05, "20 requests/s", "5%"},
        {5, 0.0, "200 requests/s", "nothing"},    {5, 0.01, "200 requests/s", "1%"},
        {5, 0.05, "200 requests/s", "5%"},        {50, 0.2, "20 requests/s", "20%"}
    };
    static const struct {
        double audit, loss;
        const char *lost;
    } low[] = {{0.05, 0.1, "10%"}, {0.05, 0.15, "15%"}, {0.01, 0.1, "10%"}, {0.01, 0.15, "15%"}};
    clock_t start = clock();
    char b1[32], b2[32], b3[32];
    uint64_t slow_first[3] = {0, 0, 0}, was_stops = 0;
    simTruth tr, tr2;
    size_t r;

    gate_test_current = "table D";
    simTruthOf(&simUseful[1], 0.1, &tr);
    printf("\n(D) LOST ANSWERS: REQUESTS THAT NEVER GET THEIR GLEARN\n"
           "    Scorer 'steep', alpha = 0.10, delta = %.2f, audit = 0.05, %u requests per gate. Of the\n"
           "    answers the gate asked for, the given share is never sent; the others arrive at once. Proof\n"
           "    waits 15 seconds for a missing answer: 15 requests at one request per second, 300 at twenty,\n"
           "    3000 at two hundred. After a minute the request is a wrong guess for good.\n\n",
           SIM_DELTA, SIM_HORIZON);
    printf("    %-14s  %-7s  %-8s  %-13s  %-18s  %-9s  %-8s  %-8s  %-8s  %s\n", "traffic", "answers",
           "time", "first ACCEPT", "share of requests", "threshold", "wrong", "stops", "counted", "refused:");
    printf("    %-14s  %-7s  %-8s  %6s %6s  %8s %9s  %-9s  %-8s  %-8s  %-8s  %s\n", "", "lost", "ACTIVE",
           "median", "p90", "answered", "the end", "the end", "answered", "per gate", "as wrong",
           "gate full");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simSetup su = {0.1, 0.05, &simUseful[1], &tr, NULL, {SIM_PROMPT, 0, 0, 0.0}, 0,
                       rows[r].tick_ms, SIM_HORIZON};
        uint64_t median;
        simRow row;

        su.teacher.loss = rows[r].loss;
        if (r % 3 == 0 && r) printf("\n");
        simScoreRow(&su, runs, seed, 400 + r, &row);
        median = simQuantile(row.first, runs, 0.5);
        printf("    %-14s  %-7s  %6.1f%%   %6s %6s  %7.1f%% %8.1f%%  %-9s  %6.2f%%   %8.2f  %8.1f  %7.1f%%\n",
               rows[r].traffic, rows[r].lost, simPct(row.active, row.requests),
               simFmt(b1, sizeof(b1), median),
               simFmt(b2, sizeof(b2), simQuantile(row.first, runs, 0.9)),
               simPct(row.accepted, row.requests), simPct(row.tail_accepted, runs * SIM_TAIL),
               simMedianThreshold(b3, sizeof(b3), &row), simPct(row.wrong, row.accepted),
               simPer(row.revocations, runs), simPer(row.missing, runs),
               simPct(row.full, row.requests));
        CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
        CHECK(row.full == 0);
        /* What a lost answer costs in wrong guesses does not depend on the
         * request rate; the wait does, and it is the 15 seconds, not the
         * minute: against the same loss at one request per second, where
         * 15 seconds are 15 requests, the first ACCEPT comes at most two
         * grace periods of requests later. */
        if (r < 3) slow_first[r] = median;
        else if (r < 9 && rows[r].loss > 0.0)
            CHECK(median <= slow_first[r % 3] + 2 * (uint64_t)(SIM_GRACE / rows[r].tick_ms));
        /* Lost answers are wrong guesses: a share of them above alpha
         * leaves nothing to prove. */
        if (rows[r].loss > 0.1) CHECK(row.ever_active == 0);
        simRowFree(&row);
    }
    printf("\n    'time ACTIVE' is the share of requests asked while a generation was answering. 'stops' are\n"
           "    the times a gate stopped answering, for whatever reason (the scorer does not get worse\n"
           "    here: each one would be a mistake); 'counted as wrong' the answers per gate that never came:\n"
           "    wrong guesses to the proof. What a lost answer costs before the first ACCEPT is the wait:\n"
           "    while a request without its answer is younger than 15 seconds the proof behind it waits, so\n"
           "    at a high request rate the first ACCEPT comes about 15 seconds of requests later, however few\n"
           "    answers are lost. After that only spot checks need answers. A share of lost answers above\n"
           "    alpha keeps a gate from ever answering: each of them is a wrong guess.\n\n");

    /* A higher alpha leaves room for more lost answers. Then the gate can
     * stop for another reason. */
    simTruthOf(&simUseful[1], 0.2, &tr2);
    printf("    The same scorer with alpha = 0.20, twenty requests per second:\n\n");
    printf("    %-5s  %-7s  %-8s  %-13s  %-8s  %-8s  %-8s  %-22s\n", "audit", "answers", "time",
           "first ACCEPT", "share", "stops", "counted", "previous rule (not in");
    printf("    %-5s  %-7s  %-8s  %6s %6s  %-8s  %-8s  %-8s  %-22s\n", "", "lost", "ACTIVE", "median", "p90",
           "answered", "per gate", "as wrong", "use): gates stopped");
    for (r = 0; r < sizeof(low) / sizeof(low[0]); r++) {
        simSetup su = {0.2, low[r].audit, &simUseful[1], &tr2, NULL, {SIM_PROMPT, 0, 0, 0.0}, 0, 50,
                       SIM_HORIZON};
        simRow row;

        su.teacher.loss = low[r].loss;
        simScoreRow(&su, runs, seed, 450 + r, &row);
        printf("    %.2f   %-7s  %6.1f%%   %6s %6s  %7.1f%%  %8.2f  %8.1f  %5llu of %llu\n", low[r].audit, low[r].lost,
               simPct(row.active, row.requests),
               simFmt(b1, sizeof(b1), simQuantile(row.first, runs, 0.5)),
               simFmt(b2, sizeof(b2), simQuantile(row.first, runs, 0.9)),
               simPct(row.accepted, row.requests), simPer(row.revocations, runs),
               simPer(row.missing, runs), (unsigned long long)row.was_run_stopped,
               (unsigned long long)runs);
        CHECK((double)row.wrong <= 0.2 * (double)row.accepted);
        /* Lost answers below the error target are neither an outage nor a
         * reason to think the gate cannot be checked. */
        CHECK(row.revocations * 20 <= runs);
        was_stops += row.was_run_stopped;
        simRowFree(&row);
    }
    /* The rule of the previous round did stop gates here. */
    CHECK(was_stops * 4 >= runs);
    printf("\n    The scorer does not get worse here and no gate should stop. 'previous rule': the gates that\n"
           "    the rule of the previous round for answers missing in a row would have stopped (replayed in\n"
           "    this program up to its first stop; it is not in use). It counted every answer that went\n"
           "    missing since the last answer that was used. While a snapshot is tested every request needs\n"
           "    its answer, afterwards only the spot checks do: right after a promotion the lost answers of\n"
           "    the last minute (180 of them at 15%%) run out of time one by one while answers have become\n"
           "    rare, 32 in a row happened, and the gate took them for an outage and had to prove itself\n"
           "    again. Now a request that has seen an answer arrive since it was asked is a lost answer,\n"
           "    whenever it is given up.\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (E) ---------------------------------- */

static void simLatency(uint64_t runs, uint64_t seed) {
    static const struct {
        simTeacher teacher;
        const char *name;
    } rows[] = {
        {{SIM_PROMPT, 0, 0, 0.0}, "at once"},
        {{SIM_FIXED, 2000, 0, 0.0}, "after 2 s, in order"},
        {{SIM_FIXED, 30000, 0, 0.0}, "after 30 s, in order"},
        {{SIM_UNIFORM, 0, 10000, 0.0}, "after 0 to 10 s"},
        {{SIM_UNIFORM, 0, 40000, 0.0}, "after 0 to 40 s"},
        {{SIM_PARETO, 500, 0, 0.0}, "heavy tail, at least 0.5 s"},
        {{SIM_PARETO, 3000, 0, 0.0}, "heavy tail, at least 3 s"}
    };
    clock_t start = clock();
    char b1[32], b2[32], b3[32];
    uint64_t prompt_first = 0;
    simTruth tr;
    size_t r;

    gate_test_current = "table E";
    simTruthOf(&simUseful[1], 0.1, &tr);
    printf("\n(E) A SLOW TEACHER: WHAT WAITING FOR LATE ANSWERS COSTS\n"
           "    Scorer 'steep', alpha = 0.10, delta = %.2f, audit = 0.05, twenty requests per second, %u\n"
           "    requests per gate. 'heavy tail': an answer takes at least the given time and longer than x\n"
           "    with probability (minimum / x)^1.5; with a minimum of 0.5 s that is 0.6%% of the answers later\n"
           "    than 15 seconds and 0.08%% later than a minute, with 3 s it is 9%% and 1.1%%.\n\n",
           SIM_DELTA, SIM_HORIZON);
    printf("    %-26s  %-13s  %-8s  %-17s  %-9s  %-8s  %-31s  %s\n", "the answer arrives",
           "first ACCEPT", "time", "share of requests", "threshold", "wrong", "per gate: answers that were",
           "bad threshold");
    printf("    %-26s  %6s %6s  %-8s  %8s %8s  %-9s  %-8s  %9s %9s %11s  %s\n", "", "median", "p90",
           "ACTIVE", "answered", "the end", "the end", "answered", "set right", "too late", "never used",
           "(gates)");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simSetup su = {0.1, 0.05, &simUseful[1], &tr, NULL, rows[r].teacher, 0, 50, SIM_HORIZON};
        uint64_t median;
        double lo, hi;
        simRow row;

        simScoreRow(&su, runs, seed, 600 + r, &row);
        median = simQuantile(row.first, runs, 0.5);
        simWilson(row.invalid, runs, &lo, &hi);
        printf("    %-26s  %6s %6s  %6.1f%%   %7.1f%% %7.1f%%  %-9s  %6.2f%%   %9.1f %9.1f %11.1f  %llu of %llu\n",
               rows[r].name, simFmt(b1, sizeof(b1), median),
               simFmt(b2, sizeof(b2), simQuantile(row.first, runs, 0.9)),
               simPct(row.active, row.requests), simPct(row.accepted, row.requests),
               simPct(row.tail_accepted, runs * SIM_TAIL), simMedianThreshold(b3, sizeof(b3), &row),
               simPct(row.wrong, row.accepted), simPer(row.late, runs), simPer(row.refused, runs),
               simPer(row.missing, runs), (unsigned long long)row.invalid, (unsigned long long)runs);
        CHECK(lo <= SIM_DELTA);
        CHECK(row.accepted > 0 && (double)row.wrong <= 0.1 * (double)row.accepted);
        if (r == 0) prompt_first = median;
        /* Answers that come in order cost their latency and nothing else:
         * nothing answered ever waits behind an open request. */
        if (rows[r].teacher.kind == SIM_FIXED) {
            CHECK(row.late == 0);
            CHECK(median <= prompt_first + (uint64_t)(rows[r].teacher.lo / 50) + 50);
        }
        simRowFree(&row);
    }
    printf("\n    'set right': answers that arrived after proof had moved on without them (the request was\n"
           "    counted as a wrong guess for the time being) and were used. 'too late': answers that took a\n"
           "    minute or more and were refused. 'never used': requests that stayed wrong guesses to the proof\n"
           "    because their answer was too late. Answers that come in request order cost their own delay:\n"
           "    30 seconds are 600 requests. Answers out of order make proof wait for the slowest of them,\n"
           "    up to 15 seconds (300 requests), and count the ones that are slower still as wrong guesses\n"
           "    until they arrive.\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (F) ---------------------------------- */

static void simOutage(uint64_t runs, uint64_t seed) {
    static const struct {
        int64_t tick_ms;
        uint64_t requests;
        const char *traffic, *length;
        int must_stop; /* 1: during the outage; 2: when it is over, at the latest; -1: not at all */
    } rows[] = {
        /* A gate asks a spot check for one request in thirty or so here
         * (5% of the 60% it could answer): 9 in five minutes at one request
         * per second, too few to stop it; some 36 in a minute at twenty,
         * which is more than twice what it takes when none of them has an
         * answer (16 in a row). */
        {1000, 300, "1 request/s", "5 minutes", -1},  {1000, 600, "1 request/s", "10 minutes", 0},
        {1000, 1200, "1 request/s", "20 minutes", 1}, {1000, 3600, "1 request/s", "1 hour", 1},
        {50, 1200, "20 requests/s", "1 minute", 2},   {50, 2400, "20 requests/s", "2 minutes", 0},
        {50, 6000, "20 requests/s", "5 minutes", 1}
    };
    clock_t start = clock();
    char b[5][32];
    simTruth tr;
    size_t r;

    gate_test_current = "table F";
    simTruthOf(&simUseful[1], 0.1, &tr);
    printf("\n(F) A FEEDBACK OUTAGE: NO ANSWER ARRIVES FOR A WHILE\n"
           "    Scorer 'steep', alpha = 0.10, delta = %.2f, audit = 0.05, %u requests per gate. From\n"
           "    request %u on no answer arrives for the given time; before and after, every answer at\n"
           "    once. Gates that were not answering when the outage began are left out of the columns about\n"
           "    stopping.\n\n", SIM_DELTA, SIM_HORIZON, SIM_FLIP);
    printf("    %-14s  %-10s  %-9s  %-15s  %-18s  %-12s  %-20s  %-21s  %-8s\n", "traffic", "outage",
           "answering", "stopped", "stopped after", "answers", "answering again after", "snapshot numbers",
           "wrong");
    printf("    %-14s  %-10s  %-9s  %7s %7s  %8s %9s  %-12s  %9s %10s  %10s %10s  %-8s\n", "", "", "at start",
           "in it", "later", "requests", "seconds", "meanwhile", "median", "p90", "in outage", "by the end",
           "answered");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simSetup su = {0.1, 0.05, &simUseful[1], &tr, NULL, simAtOnce, rows[r].requests,
                       rows[r].tick_ms, SIM_HORIZON};
        uint64_t n, stop, nstop;
        simRow row;

        if (r == 4) printf("\n");
        simScoreRow(&su, runs, seed, 700 + r, &row);
        n = row.active_at_flip;
        nstop = row.out_stopped;
        /* Among the gates that stopped: the median of when. */
        stop = nstop ? simQuantile(row.out_stop, nstop, 0.5) : SIM_NEVER;
        printf("    %-14s  %-10s  %9llu  %7llu %7llu  %8s %9s  %12s  %9s %10s  %10llu %10.2f  %6.2f%%\n",
               rows[r].traffic, rows[r].length, (unsigned long long)n, (unsigned long long)nstop,
               (unsigned long long)(row.stopped - nstop), simFmt(b[0], 32, stop),
               stop == SIM_NEVER ? "-" : simFmt(b[1], 32, stop * (uint64_t)rows[r].tick_ms / 1000),
               n ? simFmt(b[2], 32, simQuantile(row.out_accepted, n, 0.5)) : "-",
               n ? simFmt(b[3], 32, simQuantile(row.out_back, n, 0.5)) : "-",
               n ? simFmt(b[4], 32, simQuantile(row.out_back, n, 0.9)) : "-",
               (unsigned long long)row.out_generations, simPer(row.end_generations, runs),
               simPct(row.wrong, row.accepted));
        CHECK(n * 2 > runs);
        /* An outage uses no snapshot number while it lasts. */
        CHECK(row.out_generations == 0);
        /* A long one stops every gate, by the gate seeing that it is blind;
         * and every gate answers again before the run is over. */
        if (rows[r].must_stop == 1) {
            CHECK(nstop == n && row.out_blind == n);
            CHECK(n && simQuantile(row.out_back, n, 1.0) != SIM_NEVER);
        }
        /* One that is over before the gate has given up a single answer,
         * but has swallowed two dozen spot checks and more: when answers
         * arrive again proof moves on without those, and the gate stops
         * then (three gates in four at the least), to prove itself again.
         * One that has swallowed fewer than it takes leaves the gate as it
         * was (nine in ten at the least). */
        CHECK(row.stopped >= nstop);
        if (rows[r].must_stop == 2) CHECK(row.stopped * 4 >= n * 3);
        if (rows[r].must_stop == -1) CHECK(row.stopped * 10 <= n);
        CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
        simRowFree(&row);
    }
    printf("\n    A gate cannot tell an outage from a slow teacher until the answers it asked for have been\n"
           "    missing for a minute (while no answer arrives at all, proof has nothing to move on for).\n"
           "    It stops when 32 of them in a row have had no answer and none has arrived for any request\n"
           "    since the first was asked, or sooner, when the spot checks it had to give up are so many\n"
           "    that it can no longer rule out that they hide wrong answers (16 in a row in a fresh block\n"
           "    at this alpha). At 5%% spot checks that is some 500 requests plus the minute. Until then\n"
           "    it goes on answering unchecked ('answers meanwhile', the median over the gates). An outage\n"
           "    that is over sooner costs wealth (every spot check of the outage is a wrong guess to the\n"
           "    proof), and if it has swallowed that many spot checks in a row it stops the gate after\n"
           "    all, when answers arrive again and proof moves on without them ('stopped later': 36 spot\n"
           "    checks or so in the one minute at twenty requests per second; 9 in the five minutes at\n"
           "    one). Before this round such a gate went on answering in most cases. A gate that\n"
           "    stopped keeps what it has and takes no snapshot until an answer arrives: 'in outage' is the\n"
           "    largest number of snapshot numbers any gate used during the outage, 'by the end' the mean\n"
           "    from its beginning to the end of the run. 'answering again after' counts requests from the\n"
           "    end of the outage to the next ACCEPT; gates that never stopped answer again at once.\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (G) ---------------------------------- */

static void simClassifier(uint64_t runs, uint64_t seed) {
    static const char *const names[] = {"pure noise", "learnable"};
    enum { OUTAGE = 1800 };
    clock_t start = clock();
    char b1[32], b2[32], b3[32], b4[32];
    uint64_t scratch = 0, i, n;
    simRow row;
    int learnable;

    gate_test_current = "table G";
    printf("\n(G) CLASSIFIER GATE: TWO LABELS, FOUR WORDS PER REQUEST\n"
           "    alpha = 0.10, delta = %.2f, audit = 0.05, a snapshot every 1000 examples, %u requests per\n"
           "    gate, one per second, every answer at once. 'learnable': the label is the topic the words\n"
           "    were drawn for (about 11%% of the requests are ambiguous even to a perfect reader). 'pure\n"
           "    noise': the label is a coin flip that has nothing to do with the words.\n\n", SIM_DELTA,
           SIM_HORIZON);
    printf("    %-10s  %5s  %-34s  %-13s  %-18s  %-11s  %s\n", "problem", "gates", "gates that ever answered",
           "first ACCEPT", "share of requests", "snapshots", "wrong among");
    printf("    %-10s  %5s  %6s %9s  %-16s  %6s %6s  %8s %9s  %-11s  %s\n", "", "", "", "frequency",
           "95% interval", "median", "p90", "answered", "the end", "guess wrong", "the answered");
    for (learnable = 0; learnable < 2; learnable++) {
        double lo, hi;

        simRowInit(&row, runs);
        for (i = 0; i < runs; i++) {
            simResult res;

            simClassRun(learnable, 0.1, 0, simStream(seed, (500 + (uint64_t)learnable) * 1000003ull + i),
                        &res);
            simRowAdd(&row, &res);
        }
        simRowClose(&row);
        simWilson(row.ever_active, runs, &lo, &hi);
        printf("    %-10s  %5llu  %6llu %9.4f  [%.4f, %.4f]  %6s %6s  %7.1f%% %8.1f%%  %10.1f%%  ",
               names[learnable], (unsigned long long)runs, (unsigned long long)row.ever_active,
               (double)row.ever_active / (double)runs, lo, hi,
               simFmt(b1, sizeof(b1), simQuantile(row.first, runs, 0.5)),
               simFmt(b2, sizeof(b2), simQuantile(row.first, runs, 0.9)),
               simPct(row.accepted, row.requests), simPct(row.tail_accepted, runs * SIM_TAIL),
               simPct(row.guesses_wrong, row.guesses));
        if (row.accepted) printf("%.2f%% of 10%%\n", simPct(row.wrong, row.accepted));
        else printf("-\n");
        if (learnable) {
            CHECK(row.ever_active * 10 >= runs * 9);
            CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
            scratch = simQuantile(row.first, runs, 0.5);
        } else {
            CHECK(lo <= SIM_DELTA); /* a gate trained on noise must not answer */
        }
        simRowFree(&row);
    }

    /* The learnable problem through an outage. */
    simRowInit(&row, runs);
    for (i = 0; i < runs; i++) {
        simResult res;

        simClassRun(1, 0.1, OUTAGE, simStream(seed, 502 * 1000003ull + i), &res);
        simRowAdd(&row, &res);
    }
    simRowClose(&row);
    n = row.active_at_flip;
    printf("\n    The learnable problem again, with no answer arriving for 30 minutes from request %u on:\n"
           "    of %llu gates that were answering then, %llu stopped (after %s requests, the median) and gave\n"
           "    %s answers meanwhile; none used a snapshot number during the outage (the most: %llu) and %llu\n"
           "    of %llu lost what their model had learned. They answered again %s requests after the outage\n"
           "    (the median; 90%% within %s), where a gate that starts from nothing needs %llu for its first\n"
           "    ACCEPT. Wrong among the answered: %.2f%% of 10%%.\n",
           SIM_FLIP, (unsigned long long)n, (unsigned long long)row.out_stopped,
           n ? simFmt(b1, sizeof(b1), simQuantile(row.out_stop, n, 0.5)) : "-",
           n ? simFmt(b2, sizeof(b2), simQuantile(row.out_accepted, n, 0.5)) : "-",
           (unsigned long long)row.out_generations, (unsigned long long)row.model_lost,
           (unsigned long long)runs, n ? simFmt(b3, sizeof(b3), simQuantile(row.out_back, n, 0.5)) : "-",
           n ? simFmt(b4, sizeof(b4), simQuantile(row.out_back, n, 0.9)) : "-",
           (unsigned long long)scratch, simPct(row.wrong, row.accepted));
    CHECK(n * 2 > runs);
    CHECK(row.out_stopped == n && row.out_blind == n);
    CHECK(row.out_generations == 0);
    /* Missing answers say nothing about the model: every gate kept its own. */
    CHECK(row.model_lost == 0);
    CHECK(n && simQuantile(row.out_back, n, 0.5) < scratch);
    CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
    simRowFree(&row);
    printf("\n    'snapshots guess wrong': how often the frozen model in charge disagreed with the teacher,\n"
           "    over all requests, answered or not.\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (H) ---------------------------------- */

static void simBatches(uint64_t runs, uint64_t seed) {
    static const struct {
        double audit;
        simTeacher teacher;
        const char *name;
        int batches;
    } rows[] = {
        {0.05, {SIM_PROMPT, 0, 0, 0.0}, "at once, like every answer", 0},
        {0.05, {SIM_WRONG_BATCH, 30000, 0, 0.0}, "together, every 30 seconds", 1},
        {0.25, {SIM_PROMPT, 0, 0, 0.0}, "at once, like every answer", 0},
        {0.25, {SIM_WRONG_BATCH, 30000, 0, 0.0}, "together, every 30 seconds", 1},
        {0.50, {SIM_WRONG_BATCH, 30000, 0, 0.0}, "together, every 30 seconds", 1},
        {0.50, {SIM_WRONG_BATCH, 45000, 0, 0.0}, "together, every 45 seconds", 1}
    };
    clock_t start = clock();
    uint64_t was = 0, now = 0;
    simTruth tr;
    size_t r;

    gate_test_current = "table H";
    simTruthOf(&simUseful[1], 0.1, &tr);
    printf("\n(H) DISAGREEMENTS THAT ARRIVE IN BATCHES: A HEALTHY GATE MUST NOT BE STOPPED\n"
           "    Scorer 'steep', alpha = 0.10, delta = %.2f, twenty requests per second, %u requests per\n"
           "    gate. The scorer never gets worse. The teacher answers at once when it agrees with the\n"
           "    cheap result; its disagreements arrive as the row says. 'this gate': times per gate that\n"
           "    a gate which was answering stopped. 'previous detector': what the drift detector of the\n"
           "    previous round would have done with the same spot checks in the order their answers\n"
           "    arrived (two running likelihood ratios that start over when they fall; replayed in this\n"
           "    program, NOT IN USE). 'gates stopped' is exact. 'stops per gate' is an estimate: what a\n"
           "    gate does after a stop cannot be replayed, so the replay looks away for as long as the\n"
           "    gate took to its first ACCEPT and then listens again.\n\n", SIM_DELTA, SIM_HORIZON);
    printf("    %-5s  %-27s  %5s  %8s  %-13s  %-9s  %-30s\n", "audit", "disagreements arrive", "gates",
           "answered", "wrong among", "this gate", "previous detector (not in use)");
    printf("    %-5s  %-27s  %5s  %8s  %-13s  %-9s  %-14s %-15s\n", "", "", "", "", "the answered", "stops",
           "stops per gate", "gates stopped");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simSetup su = {0.1, rows[r].audit, &simUseful[1], &tr, NULL, rows[r].teacher, 0, 50, SIM_HORIZON};
        simRow row;

        simScoreRow(&su, runs, seed, 800 + r, &row);
        printf("    %.2f   %-27s  %5llu  %7.1f%%  %5.2f%% of 10%%  %9.2f  %14.2f %6llu of %llu\n",
               rows[r].audit, rows[r].name, (unsigned long long)runs,
               simPct(row.accepted, row.requests), simPct(row.wrong, row.accepted),
               simPer(row.revocations, runs), simPer(row.was_stops, runs),
               (unsigned long long)row.was_cusum_stopped, (unsigned long long)runs);
        CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
        /* Blocks of spot checks in the order they were asked: each raises a
         * false alarm with probability 1/1000 at most, and a gate asks a
         * hundred blocks' worth of them here at the very most. */
        CHECK(row.revocations * 10 <= runs);
        if (rows[r].batches && rows[r].audit >= 0.25) {
            /* What the change was for: the running detector took batches of
             * disagreements for drift, in (nearly) every gate. */
            CHECK(row.was_cusum_stopped * 10 >= runs * 9);
            was += row.was_stops;
            now += row.revocations;
        }
        simRowFree(&row);
    }
    CHECK(was >= 3 * runs && was >= 20 * now);
    printf("\n    With 5%% spot checks half a minute seldom holds more than two or three disagreements, and\n"
           "    the previous detector stops a gate now and then. With more spot checks they come to half\n"
           "    a dozen and more, one after the other: to a detector that follows the answers as they\n"
           "    arrive that is what a broken scorer looks like, batch after batch. The gate takes its\n"
           "    spot checks in the order they were asked, each when proof gets to it, and each block of\n"
           "    them as a whole, so that the order and the timing of the answers change nothing. (A\n"
           "    disagreement that is more than 15 seconds late is a spot check without an answer in the\n"
           "    meantime; there are far too few of them here for that to matter.)\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (I) ---------------------------------- */

static void simPartial(uint64_t runs, uint64_t seed) {
    static const struct {
        int64_t tick_ms;
        double loss;
        const char *traffic, *lost;
        double most; /* snapshot numbers a gate may use, on average */
    } rows[] = {
        /* One for the test the gate starts when it has stopped, and one for
         * every outage inside the partial one: a stretch without any answer
         * that lasts as long as 32 requests and the minute the last of them
         * waits, 91 requests at one per second and 1231 at twenty. After the
         * stop every request asks for its answer, so about 9000 (1 - loss)
         * answers each begin such a stretch with probability loss^91:
         * 0.06 of them at 90% and 4.2 at 95%, none otherwise. 'most' is one
         * and twice that, and a quarter for the chance of a few hundred
         * gates. */
        {1000, 0.50, "1 request/s", "50%", 1.25},  {1000, 0.90, "1 request/s", "90%", 1.4},
        {1000, 0.95, "1 request/s", "95%", 9.7},   {50, 0.50, "20 requests/s", "50%", 1.25},
        {50, 0.90, "20 requests/s", "90%", 1.25},  {50, 0.95, "20 requests/s", "95%", 1.25}
    };
    const uint64_t length = SIM_HORIZON - SIM_FLIP;
    clock_t start = clock();
    char b[2][32];
    simTruth tr;
    size_t r;

    gate_test_current = "table I";
    simTruthOf(&simUseful[1], 0.1, &tr);
    printf("\n(I) A PARTIAL OUTAGE: MOST ANSWERS ARE LOST, SOME STILL ARRIVE\n"
           "    Scorer 'steep', alpha = 0.10, delta = %.2f, audit = 0.05, %u requests per gate. From\n"
           "    request %u to the end the given share of the answers is lost, whichever they are. Gates\n"
           "    that were not answering then are left out of the columns about stopping. 'snapshot\n"
           "    numbers': used from the beginning of the partial outage to the end of the run, per gate\n"
           "    (the mean, and the gate that used the most).\n\n", SIM_DELTA, SIM_HORIZON, SIM_FLIP);
    printf("    %-14s  %-7s  %-5s  %-9s  %-7s  %-13s  %-9s  %-16s  %-8s\n", "traffic", "answers", "gates",
           "answering", "stopped", "stopped after", "answers", "snapshot numbers", "wrong");
    printf("    %-14s  %-7s  %-5s  %-9s  %-7s  %-13s  %-9s  %7s %8s  %-8s\n", "", "lost", "", "at start", "",
           "requests", "meanwhile", "mean", "most", "answered");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simSetup su = {0.1, 0.05, &simUseful[1], &tr, NULL, {SIM_PROMPT, 0, 0, 0.0}, 0, rows[r].tick_ms,
                       SIM_HORIZON, 0.0};
        uint64_t n, nstop;
        simRow row;

        su.outage = length;
        su.partial = rows[r].loss;
        if (r == 3) printf("\n");
        simScoreRow(&su, runs, seed, 900 + r, &row);
        n = row.active_at_flip;
        nstop = row.out_stopped;
        printf("    %-14s  %-7s  %5llu  %9llu  %7llu  %13s  %9s  %7.2f %8llu  %7.2f%%\n", rows[r].traffic,
               rows[r].lost, (unsigned long long)runs, (unsigned long long)n, (unsigned long long)nstop,
               nstop ? simFmt(b[0], 32, simQuantile(row.out_stop, nstop, 0.5)) : "never",
               n ? simFmt(b[1], 32, simQuantile(row.out_accepted, n, 0.5)) : "-",
               simPer(row.end_generations, runs), (unsigned long long)row.most_generations,
               simPct(row.wrong, row.accepted));
        CHECK(n * 2 > runs);
        /* A gate that loses half of its spot checks or more cannot check
         * itself: every one of them stops answering. */
        CHECK(nstop == n);
        /* It does not take the lost answers for one outage after another. */
        CHECK(simPer(row.end_generations, runs) <= rows[r].most);
        CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
        simRowFree(&row);
    }
    printf("\n    The gate stops by itself: the spot checks that have no answer when their turn comes (15\n"
           "    seconds after they were asked, as soon as an answer of a later request has arrived) are\n"
           "    more than it can explain away ('stopped after', the median; it answers unchecked until\n"
           "    then, 'answers meanwhile'). At twenty requests per second that is a third of the requests\n"
           "    it took before this round, when an answer had to be a minute overdue to count as missing.\n"
           "    It keeps its scorer's proof no longer and starts one new test when the next answer\n"
           "    arrives. That test cannot succeed while every other answer or more is missing, each of\n"
           "    them a wrong guess, and it costs one snapshot number. Lost answers between answers that\n"
           "    arrive are no outage, however many there are. A stretch with no answer at all that lasts\n"
           "    as long as 32 requests and the minute they wait is one, inside the partial outage, and\n"
           "    costs another snapshot number: at one request per second and 95%% that happens a few\n"
           "    times in 10000 requests, at twenty per second never.\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* ------------------------- (J), (K): more classifiers ---------------------
 * 'labels' topics of 16 words each (8 of them in use from the start) and 32
 * words that speak for none; a request has four words, each one a word of
 * its topic with probability 0.55, of another topic with 0.10, a neutral
 * one with 0.35. The teacher's label is the topic. */

#define SIM_MAX_LABELS 16
#define SIM_PROBES 256

typedef struct simLabels {
    uint32_t labels;     /* K */
    int defer;           /* the label that is never answered; -1: none */
    double defer_share;  /* share of the requests whose topic it is */
    uint64_t escalate;   /* the teacher calls the first so many requests that
                          * label, whatever their topic */
    double alpha, audit;
    uint32_t snapshot;   /* examples between snapshots; 0: the default */
    uint64_t grow;       /* from this request on every other topic word is
                          * one of the 8 that were not in use; 0: never */
} simLabels;

static void simCluesOf(uint64_t *rng, uint32_t topic, uint32_t labels, int grown, uint32_t *idx,
                       float *val, gateSparse *x)
{
    uint32_t words[SIM_WORDS], i, j, n = 0;

    for (i = 0; i < SIM_WORDS; i++) {
        double r = gate_test_uniform(rng);
        uint32_t pick = (uint32_t)(gate_test_rand64(rng) % 8);

        if (grown && (gate_test_rand64(rng) & 1)) pick += 8;
        if (r < 0.55) {
            words[i] = topic * 16 + pick;
        } else if (r < 0.65) {
            uint32_t other = (uint32_t)(gate_test_rand64(rng) % (labels - 1));

            words[i] = (other >= topic ? other + 1 : other) * 16 + pick;
        } else {
            words[i] = labels * 16 + (uint32_t)(gate_test_rand64(rng) % 32);
        }
    }
    for (i = 1; i < SIM_WORDS; i++) {
        uint32_t w = words[i];

        for (j = i; j > 0 && words[j - 1] > w; j--) words[j] = words[j - 1];
        words[j] = w;
    }
    for (i = 0; i < SIM_WORDS; i++) {
        if (n && idx[n - 1] == words[i] * 23 + 11) {
            val[n - 1] += 1.0f;
        } else {
            idx[n] = words[i] * 23 + 11;
            val[n++] = 1.0f;
        }
    }
    x->n = n;
    x->idx = idx;
    x->val = val;
}

static uint32_t simTopic(const simLabels *su, uint64_t *rng) {
    uint32_t other;

    if (su->defer < 0) return (uint32_t)(gate_test_rand64(rng) % su->labels);
    if (gate_test_uniform(rng) < su->defer_share) return (uint32_t)su->defer;
    other = (uint32_t)(gate_test_rand64(rng) % (su->labels - 1));
    return other >= (uint32_t)su->defer ? other + 1 : other;
}

/* Would a model with this policy answer the request by itself? */
static int simAnswers(const gate *g, const int32_t *policy, int32_t label, double score) {
    return label >= 0 && gateRowTested(g, (uint32_t)label) && policy[label] >= 0 &&
           score >= g->grid[policy[label]];
}

/* The share of SIM_PROBES requests the gate has not seen, drawn like the
 * requests of the moment, that each of two snapshots answers by itself. */
static void simProbe(const gate *g, const simLabels *su, uint64_t *rng, int grown,
                     const gateModel *m1, const int32_t *policy1, const gateModel *m2,
                     const int32_t *policy2, double *share1, double *share2)
{
    uint32_t idx[SIM_WORDS], k, n1 = 0, n2 = 0;
    float val[SIM_WORDS];
    gateSparse x;
    double score;
    int32_t guess;

    for (k = 0; k < SIM_PROBES; k++) {
        simCluesOf(rng, simTopic(su, rng), su->labels, grown, idx, val, &x);
        guess = gateModelPredict(m1, &x, NULL, &score);
        n1 += (uint32_t)simAnswers(g, policy1, guess, score);
        guess = gateModelPredict(m2, &x, NULL, &score);
        n2 += (uint32_t)simAnswers(g, policy2, guess, score);
    }
    *share1 = (double)n1 / SIM_PROBES;
    *share2 = (double)n2 / SIM_PROBES;
}

/* A proof request of the snapshot under test, asked while another one was
 * in charge: what each of the two guessed, and whether the one in charge
 * would have answered it then. */
typedef struct simPair {
    int32_t serv_label, cand_label;
    double serv_score, cand_score;
    int would;
} simPair;

/* One classifier gate for SIM_HORIZON requests, one per second, every
 * answer at once.
 *
 * At every takeover: of the proof requests of the snapshot that takes over,
 * how many it answers and how many the one it replaces answered with the
 * policy it had (counted here, from the guesses recorded with the
 * requests); and the share of fresh requests that each of the two answers.
 *
 * NOT IN USE, for comparison: the rule of the previous round let a snapshot
 * take over as soon as it answered more of its proof requests than the one
 * in charge WOULD HAVE ANSWERED WHEN EACH WAS ASKED. The first moment at
 * which that holds for a snapshot while the gate's rule says no is counted,
 * with what the two answer of fresh requests at that moment. */
static void simLabelsRun(const simLabels *su, uint64_t seed, simResult *res) {
    char names[SIM_MAX_LABELS][8];
    const char *ptrs[SIM_MAX_LABELS];
    size_t lens[SIM_MAX_LABELS];
    int32_t was_policy[SIM_MAX_LABELS];
    uint64_t rng = seed, probe_rng = simStream(seed, 7777), was_gen = 0, cur_gen = 0, old_in = 0, i;
    simPair *pairs = NULL;
    uint32_t npairs = 0, cap = 0, k;
    int old_fired = 0;
    gateModel was_model;
    gateConfig cfg;
    char err[128];
    gate *g;

    memset(res, 0, sizeof(*res));
    memset(&was_model, 0, sizeof(was_model));
    res->first_accept = res->out_stop = res->out_back = SIM_NEVER;
    res->model_kept = 1;
    gateConfigInit(&cfg);
    cfg.kind = GATE_KIND_CLASSIFIER;
    cfg.alpha = su->alpha;
    cfg.delta = SIM_DELTA;
    cfg.audit = su->audit;
    if (su->snapshot) cfg.snapshot_examples = su->snapshot;
    for (k = 0; k < su->labels; k++) {
        lens[k] = (size_t)snprintf(names[k], sizeof(names[k]), "l%u", k);
        ptrs[k] = names[k];
    }
    if (gateConfigSetClasses(&cfg, ptrs, lens, su->labels) != GATE_OK) simDie("out of memory");
    if (su->defer >= 0) cfg.class_defer[su->defer] = 1;
    if (gateConfigValidate(&cfg, err, sizeof(err)) != GATE_OK) simDie(err);
    g = gateCreate(&cfg, gate_test_rand64(&rng), gate_test_rand64(&rng), 0);
    if (g == NULL) simDie("out of memory");
    gateConfigFree(&cfg);

    for (i = 0; i < SIM_HORIZON; i++) {
        int64_t now = (int64_t)i * 1000;
        int grown = su->grow && i >= su->grow;
        uint32_t topic = simTopic(su, &rng);
        int32_t label = su->defer >= 0 && i < su->escalate ? su->defer : (int32_t)topic;
        uint32_t idx[SIM_WORDS];
        float val[SIM_WORDS];
        gateSparse x, owned = {0, NULL, NULL};
        gatePredictResult r;
        uint64_t promotions;
        const gateObs *o;
        gateEval ev;
        double u;

        simCluesOf(&rng, topic, su->labels, grown, idx, val, &x);
        u = gate_test_uniform(&rng);
        gateMaintain(g, now);
        if (gateEvaluateFor(g, &x, 0.0, u, &ev) != GATE_OK) simDie("gateEvaluateFor failed");
        if (gatePredictNeedsFeatures(g, u, &ev) && gateSparseCopy(&owned, &x) != GATE_OK)
            simDie("out of memory");
        if (gatePredict(g, now, u, &ev, owned.n ? &owned : NULL, &r) != GATE_OK)
            simDie("gatePredict failed");
        gateSparseFree(&owned);
        res->requests++;
        if (g->serving) res->active++;
        if (su->grow && i >= su->grow && i < su->grow + 1000) {
            res->grow_requests++;
            res->grow_accepted += r.action == GATE_ACTION_ACCEPT;
        }
        if (r.action == GATE_ACTION_ACCEPT) {
            res->accepted++;
            res->wrong += r.label != label;
            res->deferred_accepts += r.label == su->defer;
            if (res->first_accept == SIM_NEVER) res->first_accept = i + 1;
            if (i + SIM_TAIL >= SIM_HORIZON) res->tail_accepted++;
            continue;
        }
        if (r.seq == 0) continue;
        /* Proof for the snapshot under test while another one is in charge:
         * remember what the two guessed. */
        o = gateFindObservation(g, r.seq);
        if (o && (o->flags & GATE_OBS_CAND) && o->serv_gen != 0) {
            if (o->cand_gen != cur_gen) { /* the first one of this snapshot */
                cur_gen = o->cand_gen;
                npairs = 0;
                old_in = 0;
                old_fired = 0;
            }
            if (npairs == cap) {
                cap = cap ? 2 * cap : 256;
                pairs = realloc(pairs, sizeof(simPair) * cap);
                if (pairs == NULL) simDie("out of memory");
            }
            pairs[npairs].serv_label = o->serv_label;
            pairs[npairs].serv_score = o->serv_score;
            pairs[npairs].cand_label = o->cand_label;
            pairs[npairs].cand_score = o->cand_score;
            pairs[npairs].would = (o->flags & GATE_OBS_WOULD_ACCEPT) != 0;
            old_in += (uint64_t)pairs[npairs++].would;
        }
        /* The snapshot in charge before the answer, and its policy. */
        promotions = g->stats.promotions;
        if (g->serving && g->serving->gen != was_gen) {
            gateModelFree(&was_model);
            if (gateModelCopy(&was_model, &g->serving->model) != GATE_OK) simDie("out of memory");
        }
        was_gen = g->serving ? g->serving->gen : 0;
        if (g->serving) memcpy(was_policy, g->serving->policy, sizeof(int32_t) * g->nrows);
        if (!gateLearn(g, now, g->epoch, r.seq, label)) res->refused++;

        if (g->stats.promotions > promotions && was_gen != 0 && g->serving != NULL) {
            /* A takeover. */
            uint64_t now_in = 0, was_in = 0;
            double before, after;

            /* (A snapshot that takes over without a proof request to show
             * for it counts as one that answers less.) */
            if (g->serving->gen != cur_gen) npairs = 0;
            for (k = 0; k < npairs; k++) {
                now_in += (uint64_t)simAnswers(g, g->serving->policy, pairs[k].cand_label,
                                               pairs[k].cand_score);
                was_in += (uint64_t)simAnswers(g, was_policy, pairs[k].serv_label, pairs[k].serv_score);
            }
            simProbe(g, su, &probe_rng, grown, &was_model, was_policy, &g->serving->model,
                     g->serving->policy, &before, &after);
            res->takeovers++;
            /* The rule: more of its own proof requests than the one it
             * replaces answers of them (with the thresholds it had when the
             * answer arrived that made the newer one take over). */
            res->takeover_drops += now_in <= was_in;
            res->proof_before += npairs ? (double)was_in / (double)npairs : 0.0;
            res->proof_after += npairs ? (double)now_in / (double)npairs : 0.0;
            res->cover_before += before;
            res->cover_after += after;
            if (before - after > res->worst_drop) res->worst_drop = before - after;
        } else if (!old_fired && g->serving && g->candidate && g->serving->gen == was_gen &&
                   g->candidate->gen == cur_gen) {
            /* The previous rule (not in use). */
            const gateGeneration *c = g->candidate;
            uint64_t now_in = 0, was_in = 0;
            double before, after;

            for (k = 0; k < g->nrows; k++)
                if (c->policy[k] >= 0) now_in += c->regions[k * GATE_THRESHOLDS + c->policy[k]].n;
            if (now_in > old_in) {
                old_fired = 1;
                for (k = 0; k < npairs; k++)
                    was_in += (uint64_t)simAnswers(g, g->serving->policy, pairs[k].serv_label,
                                                   pairs[k].serv_score);
                if (now_in > was_in) {
                    /* The gate's own rule calls for this takeover. */
                    res->takeover_missed++;
                } else {
                    simProbe(g, su, &probe_rng, grown, &g->serving->model, g->serving->policy,
                             &c->model, c->policy, &before, &after);
                    res->old_takeovers++;
                    res->old_before += before;
                    res->old_after += after;
                }
            }
        }
    }
    res->retired = g->stats.retired;
    for (k = 0; k < g->nrows; k++) res->labels_answered += g->serving && g->serving->policy[k] >= 0;
    free(pairs);
    gateModelFree(&was_model);
    simFinish(g, res);
}

static void simLabelsRow(const simLabels *su, uint64_t runs, uint64_t seed, uint64_t id, simRow *row) {
    uint64_t i;

    simRowInit(row, runs);
    for (i = 0; i < runs; i++) {
        simResult res;

        simLabelsRun(su, simStream(seed, id * 1000003ull + i), &res);
        simRowAdd(row, &res);
    }
    simRowClose(row);
}

/* --------------------------------- (J) ---------------------------------- */

static void simTakeovers(uint64_t runs, uint64_t seed) {
    static const struct {
        simLabels su;
        const char *name;
    } rows[] = {
        {{2, -1, 0.0, 0, 0.1, 0.25, 0, 0}, "2 labels, audit 0.25"},
        {{2, -1, 0.0, 0, 0.1, 0.50, 0, 0}, "2 labels, audit 0.50"},
        {{4, -1, 0.0, 0, 0.1, 0.25, 0, 0}, "4 labels, audit 0.25"},
        {{2, -1, 0.0, 0, 0.1, 0.25, 250, 0}, "2 labels, audit 0.25, a snapshot every 250"},
        {{2, -1, 0.0, 0, 0.1, 0.50, 0, 6000}, "2 labels, audit 0.50, new words at 6000"}
    };
    clock_t start = clock();
    uint64_t takeovers = 0, old_takeovers = 0;
    double old_before = 0.0, old_after = 0.0, grow_first = 0.0, grow_end = 0.0;
    size_t r;

    gate_test_current = "table J";
    printf("\n(J) TAKEOVERS: A NEWER SNAPSHOT REPLACES THE ONE IN CHARGE\n"
           "    Classifier gates, alpha = 0.10, delta = %.2f, a snapshot every 1000 examples unless the row\n"
           "    says otherwise, %u requests per gate, one per second, every answer at once; %llu gates per\n"
           "    row. In the last row every other topic word is a new one from request 6000 on. A snapshot\n"
           "    takes over when it answers more of its own proof requests (spot checks, since another one is\n"
           "    in charge) than the snapshot in charge answers of the same requests with the thresholds it\n"
           "    has by then. 'proof requests answered': that share for the two at the takeover, counted by\n"
           "    this program from the guesses recorded with the requests; 'answers less': takeovers at which\n"
           "    the new one did not answer more of them (there must be none). 'fresh requests answered': the\n"
           "    share of %u requests the gate has not seen, drawn like the requests of the moment, that each\n"
           "    of the two answers; 'largest loss': the worst single takeover by that measure, in points.\n"
           "    'previous rule': the rule of the previous round compared with what the snapshot in charge\n"
           "    would have answered WHEN EACH REQUEST WAS ASKED. Replayed in this program, NOT IN USE: the\n"
           "    first moment at which that rule would have let a snapshot take over while the gate's rule\n"
           "    says no, and what the two snapshots answer of fresh requests at that moment.\n\n",
           SIM_DELTA, SIM_HORIZON, (unsigned long long)runs, SIM_PROBES);
    printf("    %-42s  %-9s  %-9s  %-15s  %-7s  %-24s  %-41s\n", "gate", "snapshots", "takeovers",
           "proof requests", "answers", "fresh requests answered", "previous rule (not in use): takeovers the");
    printf("    %-42s  %-9s  %-9s  %-15s  %-7s  %6s %6s  %-9s  %-41s\n", "", "dropped", "per gate",
           "answered", "less", "before", "after", "  largest", "gate refuses; fresh requests answered");
    printf("    %-42s  %-9s  %-9s  %7s %7s  %-7s  %6s %6s  %-9s  %-9s %7s %7s\n", "", "per gate", "", "before",
           "after", "", "", "", "     loss", " per gate", "before", "after");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simRow row;
        double n, m;

        simLabelsRow(&rows[r].su, runs, seed, 1000 + r, &row);
        n = row.takeovers ? (double)row.takeovers : 1.0;
        m = row.old_takeovers ? (double)row.old_takeovers : 1.0;
        printf("    %-42s  %9.2f  %9.2f  %6.1f%% %6.1f%%  %7llu  %5.1f%% %5.1f%%  %9.1f  %9.2f %6.1f%% %6.1f%%\n",
               rows[r].name, simPer(row.retired, runs), simPer(row.takeovers, runs),
               100.0 * row.proof_before / n, 100.0 * row.proof_after / n,
               (unsigned long long)row.takeover_drops, 100.0 * row.cover_before / n,
               100.0 * row.cover_after / n, 100.0 * row.worst_drop, simPer(row.old_takeovers, runs),
               100.0 * row.old_before / m, 100.0 * row.old_after / m);
        /* The rule itself, on the gate's own record: no takeover by a
         * snapshot that does not answer more, and none left out that the
         * rule calls for. */
        CHECK(row.takeover_drops == 0);
        CHECK(row.takeover_missed == 0);
        /* And what it is for: on requests the gate has not seen, the gates
         * of a row answer no less after their takeovers than before, taken
         * together. (256 fresh requests tell the two shares of one takeover
         * apart to a few points: the allowance is 10 points for one
         * takeover and one point for a hundred.) */
        CHECK(row.cover_after - row.cover_before >= -0.10 * sqrt((double)row.takeovers));
        CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
        takeovers += row.takeovers;
        old_takeovers += row.old_takeovers;
        old_before += row.old_before;
        old_after += row.old_after;
        if (rows[r].su.grow) {
            grow_first = simPct(row.grow_accepted, row.grow_requests);
            grow_end = simPct(row.tail_accepted, runs * SIM_TAIL);
        }
        simRowFree(&row);
    }
    CHECK(takeovers >= runs / 2); /* the table is about something */
    /* What the change was for: the takeovers the gate now refuses would
     * have cost coverage. */
    if (old_takeovers >= 10) CHECK(old_after < old_before);
    printf("\n    The snapshot in charge goes on proving lower thresholds on its spot checks while the next\n"
           "    one is tested, so it answers more of the newer one's proof requests by the time of the\n"
           "    comparison than it would have answered when they were asked. Measured against the latter, a\n"
           "    snapshot that answers less takes over: all %llu such takeovers together would have taken the\n"
           "    gates from %.1f%% of fresh requests to %.1f%%. The gate refuses them, and the takeovers it\n"
           "    makes do not lose coverage on the whole. A single one can, by the chance of %u requests, and\n"
           "    when the traffic has changed since the proof requests were asked (the last row; there the\n"
           "    gates answered %.1f%% of the first 1000 requests with new words and %.1f%% of the last %u of\n"
           "    the run: snapshots that know the new words took over).\n"
           "    The table took %.1f s.\n",
           (unsigned long long)old_takeovers, old_takeovers ? 100.0 * old_before / (double)old_takeovers : 0.0,
           old_takeovers ? 100.0 * old_after / (double)old_takeovers : 0.0, SIM_PROBES, grow_first, grow_end,
           SIM_TAIL, simSeconds(start));
}

/* --------------------------------- (K) ---------------------------------- */

static void simManyLabels(uint64_t runs, uint64_t seed) {
    static const struct {
        simLabels su;
        const char *name;
        uint32_t answered; /* labels the gate may answer */
    } rows[] = {
        {{8, -1, 0.0, 0, 0.1, 0.05, 0, 0}, "8 labels", 8},
        {{16, -1, 0.0, 0, 0.1, 0.05, 0, 0}, "16 labels", 16},
        {{4, 3, 0.25, 0, 0.1, 0.05, 0, 0}, "4 labels, one never answered", 3},
        {{4, 3, 0.25, 1500, 0.1, 0.05, 0, 0}, "... the only one used at first", 3}
    };
    clock_t start = clock();
    char b1[32], b2[32];
    size_t r;

    gate_test_current = "table K";
    printf("\n(K) MANY LABELS, AND A LABEL THAT IS NEVER ANSWERED\n"
           "    Classifier gates, alpha = 0.10, delta = %.2f, audit = 0.05, a snapshot every 1000\n"
           "    examples, %u requests per gate, one per second, every answer at once; %llu gates per row.\n"
           "    The labels are equally frequent. In the last two rows one label of four is ALWAYSDEFER (a\n"
           "    quarter of the requests); in the last row the teacher calls the first 1500 requests that\n"
           "    label whatever they are, so that the first snapshot knows nothing else. 'labels answered':\n"
           "    labels with a proven threshold at the end, the mean over the gates.\n\n", SIM_DELTA,
           SIM_HORIZON, (unsigned long long)runs);
    printf("    %-30s  %-13s  %-13s  %-18s  %-8s  %-9s  %-12s  %-13s\n", "gate", "gates that", "first ACCEPT",
           "share of requests", "labels", "snapshots", "wrong among", "answers with");
    printf("    %-30s  %-13s  %6s %6s  %8s %9s  %-8s  %-9s  %-12s  %-13s\n", "", "ever answered", "median",
           "p90", "answered", "the end", "answered", "dropped", "the answered", "that label");
    for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
        simRow row;

        simLabelsRow(&rows[r].su, runs, seed, 1100 + r, &row);
        printf("    %-30s  %5llu of %-4llu  %6s %6s  %7.1f%% %8.1f%%  %4.1f of %-2u  %9.2f  %5.2f%% of 10%%  ",
               rows[r].name, (unsigned long long)row.ever_accepted, (unsigned long long)runs,
               simFmt(b1, sizeof(b1), simQuantile(row.first, runs, 0.5)),
               simFmt(b2, sizeof(b2), simQuantile(row.first, runs, 0.9)),
               simPct(row.accepted, row.requests), simPct(row.tail_accepted, runs * SIM_TAIL),
               simPer(row.labels_answered, runs), rows[r].answered, simPer(row.retired, runs),
               simPct(row.wrong, row.accepted));
        if (rows[r].su.defer >= 0) printf("%llu\n", (unsigned long long)row.deferred_accepts);
        else printf("-\n");
        /* The gates answer, within the error rate, */
        CHECK(row.ever_accepted * 10 >= runs * 9);
        CHECK((double)row.wrong <= 0.1 * (double)row.accepted);
        /* ... every label they may answer, by the end, give or take one, */
        CHECK(simPer(row.labels_answered, runs) >= (double)rows[r].answered - 1.0);
        /* ... and never with the label that is always left to the teacher. */
        CHECK(row.deferred_accepts == 0);
        /* The snapshot that only knows that label is dropped (and the one
         * after it does better). */
        if (rows[r].su.escalate) CHECK(row.retired >= runs);
        simRowFree(&row);
    }
    printf("\n    The budget of a snapshot is ten times the proof a flawless threshold needs for each label\n"
           "    the gate may answer, so that with many labels a snapshot is not dropped before any label\n"
           "    can finish its proof. In the last row the first snapshot says the label that is never\n"
           "    answered to everything: it can prove nothing, and the requests it leaves to the teacher\n"
           "    although their label is one the gate may answer use up its budget like proof would. It is\n"
           "    dropped and the next snapshot, which has seen the other labels, is tested; before, the\n"
           "    first one was tested for ever and such a gate never answered.\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* --------------------------------- (L) -----------------------------------
 * The drift detector of the round before this one, kept for comparison
 * only: NOT IN USE by the gate. Its blocks, alternatives and levels were
 * the ones in use now. What differed is when it was told of a spot check:
 * a spot check got its number, and its place in a block, the moment it was
 * ASKED, as one that agreed; a disagreement was reported under that number
 * when its answer arrived, and a spot check that never got one when its
 * request was given up, a feedback timeout after it was asked. Either
 * changed the blocks the number was in, if they were still the open ones.
 *
 * It is replayed here by itself on the traffic of (L): on every spot check
 * a gate would have asked, whether the gate of this round has stopped by
 * then or not. Like the gate it asks no spot check while 4096 requests are
 * waiting for their answer. */

static const uint64_t simBlocks[3] = {64, 512, 4096};

typedef struct simWas {
    double inc_ok[2], inc_err[2];
    uint64_t asked;
    uint32_t wrong[3], lost[3];
} simWas;

static void simWasInit(simWas *d, double alpha) {
    int k;

    memset(d, 0, sizeof(*d));
    for (k = 0; k < 2; k++) {
        double p1 = (k ? 4.0 : 2.0) * alpha, cap = 0.5 * (1.0 + alpha);

        if (p1 > cap) p1 = cap;
        d->inc_err[k] = log(p1 / alpha);
        d->inc_ok[k] = log((1.0 - p1) / (1.0 - alpha));
    }
}

static uint64_t simWasAsk(simWas *d) {
    int s;

    for (s = 0; s < 3; s++)
        if (d->asked % simBlocks[s] == 0) d->wrong[s] = d->lost[s] = 0;
    return ++d->asked;
}

/* Log of the statistic of the open block of length simBlocks[s] with 'w'
 * of its spot checks counted against the gate. */
static double simWasStat(const simWas *d, int s, double w) {
    double n = (double)((d->asked - 1) % simBlocks[s] + 1);
    double l0 = w * d->inc_err[0] + (n - w) * d->inc_ok[0];
    double l1 = w * d->inc_err[1] + (n - w) * d->inc_ok[1];
    double hi = l0 > l1 ? l0 : l1, lo = l0 > l1 ? l1 : l0;

    return hi + log((1.0 + exp(lo - hi)) / 2.0);
}

/* A disagreement, or ('lost') a spot check that was given up, under its
 * number. 1: "got worse"; 2: "cannot be checked"; 0: neither. */
static int simWasReport(simWas *d, uint64_t number, int lost) {
    int s, verdict = 0;

    for (s = 0; s < 3; s++) {
        if ((number - 1) / simBlocks[s] != (d->asked - 1) / simBlocks[s]) continue; /* ended */
        if (lost) d->lost[s]++; else d->wrong[s]++;
        if (!lost && simWasStat(d, s, (double)d->wrong[s]) >= log(GATE_DRIFT_ALARM)) verdict = 1;
        if (verdict != 1 &&
            simWasStat(d, s, (double)d->wrong[s] + (double)d->lost[s]) >= log(GATE_LOST_ALARM))
            verdict = 2;
    }
    return verdict;
}

enum { SIM_BUSY_NEVER, SIM_BUSY_WRONG_LATE, SIM_BUSY_ALL_LATE };

typedef struct simBusy {
    double alpha, wrong; /* the error target; how often the scorer is wrong */
    uint32_t rate;       /* spot checks a second */
    int kind;            /* NEVER: "right" at once, "wrong" never sent.
                          * WRONG_LATE: "right" at once, "wrong" 'lag' ms later.
                          * ALL_LATE: every answer 'lag' ms later. */
    int64_t lag;
} simBusy;

typedef struct simBusyResult {
    uint64_t now_spots, was_spots; /* spot checks asked until the stop; SIM_NEVER */
    uint64_t now_ms, was_ms;       /* ... and the time it took */
    int now_blind, was_blind;      /* the stop said "cannot be checked" */
    uint64_t counted;              /* spot checks proof had got to when the gate stopped */
} simBusyResult;

/* An answer on its way, for the gate ('seq') or for the replay ('number'). */
typedef struct simLate {
    int64_t due;
    uint64_t id;
    int wrong;
} simLate;

/* A queue of answers that arrive in the order they were sent (every answer
 * of a run that is late is late by the same time). */
typedef struct simFifo {
    simLate *a;
    uint64_t head, tail, cap;
} simFifo;

static void simFifoPush(simFifo *f, int64_t due, uint64_t id, int wrong) {
    if (f->tail == f->cap) {
        f->cap = f->cap ? 2 * f->cap : 1024;
        f->a = realloc(f->a, sizeof(simLate) * f->cap);
        if (f->a == NULL) simDie("out of memory");
    }
    f->a[f->tail].due = due;
    f->a[f->tail].id = id;
    f->a[f->tail++].wrong = wrong;
}

/* One gate that answers everything (its scorer was never wrong so far) and
 * spot checks every request, from the moment its scorer breaks: the same
 * traffic for the gate and for the replay of the previous detector. */
static void simBusyRun(const simBusy *su, uint64_t seed, simBusyResult *res) {
    const uint64_t arrivals = 300ull * su->rate > 13000 ? 300ull * su->rate : 13000;
    simFifo late = {NULL, 0, 0, 0}, was_late = {NULL, 0, 0, 0}, was_open = {NULL, 0, 0, 0};
    uint8_t *was_answered = simAlloc(arrivals + 2, 1);
    uint64_t rng = seed, i, asked = 0, was_outstanding = 0;
    int stopped = 0, was_stopped = 0;
    gatePredictResult r;
    gateConfig cfg;
    char err[128];
    gateEval ev;
    simWas was;
    gate *g;

    memset(res, 0, sizeof(*res));
    res->now_spots = res->was_spots = res->now_ms = res->was_ms = SIM_NEVER;
    simWasInit(&was, su->alpha);
    gateConfigInit(&cfg);
    cfg.alpha = su->alpha;
    cfg.delta = SIM_DELTA;
    cfg.audit = 1.0;
    if (gateConfigValidate(&cfg, err, sizeof(err)) != GATE_OK) simDie(err);
    g = gateCreate(&cfg, gate_test_rand64(&rng), gate_test_rand64(&rng), 0);
    if (g == NULL) simDie("out of memory");
    gateConfigFree(&cfg);
    /* Until it answers: scores of 1.0, never wrong, every answer at once. */
    for (i = 0; i < 5000 && !(g->serving && g->serving->policy[0] == 0); i++) {
        gateMaintain(g, 0);
        if (gateEvaluateFor(g, NULL, 1.0, 0.5, &ev) != GATE_OK ||
            gatePredict(g, 0, 0.5, &ev, NULL, &r) != GATE_OK || r.seq == 0 ||
            !gateLearn(g, 0, g->epoch, r.seq, 1))
            simDie("the gate of (L) cannot be started");
    }
    if (!(g->serving && g->serving->policy[0] == 0)) simDie("the gate of (L) does not answer");

    for (i = 0; i < arrivals && !(stopped && was_stopped); i++) {
        const int64_t now = (int64_t)(i * 1000 / su->rate);
        const int wrong = gate_test_uniform(&rng) < su->wrong;
        /* When its answer arrives; -1: never. */
        const int64_t due = su->kind == SIM_BUSY_ALL_LATE ? now + su->lag
                            : (!wrong ? now : (su->kind == SIM_BUSY_NEVER ? -1 : now + su->lag));

        /* The gate of this round. */
        while (!stopped && late.head < late.tail && late.a[late.head].due <= now) {
            simLate a = late.a[late.head++];

            /* Maintenance first, as a call of its own: see simStops(). */
            gateMaintain(g, a.due);
            if (g->serving != NULL) (void)gateLearn(g, a.due, g->epoch, a.id, !a.wrong);
            if (g->serving == NULL) {
                stopped = 1;
                res->now_ms = (uint64_t)a.due;
                res->now_spots = asked;
                res->now_blind = g->blind;
            }
        }
        if (!stopped) {
            gateMaintain(g, now);
            if (g->serving != NULL) {
                if (gateEvaluateFor(g, NULL, 1.0, 0.5, &ev) != GATE_OK ||
                    gatePredict(g, now, 0.5, &ev, NULL, &r) != GATE_OK)
                    simDie("gatePredict failed");
                if (r.seq != 0) {
                    if (r.action != GATE_ACTION_AUDIT) simDie("a request of (L) is no spot check");
                    asked++;
                    if (due == now) (void)gateLearn(g, now, g->epoch, r.seq, !wrong);
                    else if (due > now) simFifoPush(&late, due, r.seq, wrong);
                }
            }
            if (g->serving == NULL) {
                stopped = 1;
                res->now_ms = (uint64_t)now;
            }
            if (stopped) {
                res->now_spots = asked;
                res->now_blind = g->blind;
            }
        } else if (res->now_spots == SIM_NEVER) {
            res->now_spots = asked;
            res->now_blind = g->blind;
        }

        /* The detector of the previous round. What has happened by now, in
         * the order it happened: answers that arrive, and requests whose
         * time is up. */
        while (!was_stopped) {
            int answer = was_late.head < was_late.tail && was_late.a[was_late.head].due <= now;
            int given_up = was_open.head < was_open.tail && was_open.a[was_open.head].due <= now;
            int verdict = 0;
            simLate e;

            if (!answer && !given_up) break;
            if (answer && given_up) answer = was_late.a[was_late.head].due < was_open.a[was_open.head].due;
            if (answer) {
                e = was_late.a[was_late.head++];
                was_answered[e.id] = 1;
                was_outstanding--;
                if (e.wrong) verdict = simWasReport(&was, e.id, 0);
            } else {
                e = was_open.a[was_open.head++];
                if (was_answered[e.id]) continue;
                was_answered[e.id] = 1;
                was_outstanding--;
                verdict = simWasReport(&was, e.id, 1);
            }
            if (verdict) {
                was_stopped = 1;
                res->was_spots = was.asked;
                res->was_ms = (uint64_t)e.due;
                res->was_blind = verdict == 2;
            }
        }
        if (!was_stopped && was_outstanding < GATE_MAX_PENDING) {
            uint64_t number = simWasAsk(&was);

            if (due == now) {
                was_answered[number] = 1;
                if (wrong && simWasReport(&was, number, 0)) {
                    was_stopped = 1;
                    res->was_spots = was.asked;
                    res->was_ms = (uint64_t)now;
                }
            } else {
                was_outstanding++;
                /* An answer that takes the feedback timeout or longer is
                 * refused: the request is given up first. */
                if (due > now && due - now < SIM_TIMEOUT) simFifoPush(&was_late, due, number, wrong);
                simFifoPush(&was_open, now + SIM_TIMEOUT, number, wrong);
            }
        }
    }
    if (stopped && res->now_spots == SIM_NEVER) res->now_spots = asked;
    free(late.a);
    free(was_late.a);
    free(was_open.a);
    free(was_answered);
    gateFree(g);
}

static void simBusyGate(uint64_t runs, uint64_t seed) {
    static const struct {
        double alpha, wrong;
        const char *scorer;
    } worlds[] = {
        {0.05, 0.5, "wrong half of the time"},
        {0.05, 0.1, "wrong 10% of the time"}
    };
    static const uint32_t rates[] = {10, 70, 200, 1000};
    static const struct {
        int kind;
        int64_t lag;
        const char *name;
    } teachers[] = {
        {SIM_BUSY_NEVER, 0, "\"wrong\" never sent"},
        {SIM_BUSY_WRONG_LATE, 30000, "\"wrong\" 30 s late"},
        {SIM_BUSY_ALL_LATE, 10000, "every answer 10 s late"}
    };
    clock_t start = clock();
    uint64_t *now_spots = simAlloc(runs, sizeof(uint64_t)), *was_spots = simAlloc(runs, sizeof(uint64_t));
    uint64_t *now_ms = simAlloc(runs, sizeof(uint64_t)), *was_ms = simAlloc(runs, sizeof(uint64_t));
    char b[6][32];
    size_t w, t, r;
    uint64_t i;

    gate_test_current = "table L";
    printf("\n(L) A BUSY GATE WHOSE SCORER BREAKS: WHAT TAKING THE SPOT CHECKS IN REQUEST ORDER IS FOR\n"
           "    alpha = 0.05, delta = %.2f, the default feedback timeout (a minute; proof moves on after 15\n"
           "    seconds). A gate that answers everything and spot checks every request (audit = 1), so the\n"
           "    rate is in spot checks a second. Its scorer was never wrong; from now on it is, as the row\n"
           "    says. The teacher answers at once when it agrees, except in the last rows of each group.\n"
           "    Counted from the break: the spot checks the gate asked until it stopped and the seconds\n"
           "    that took (the median over the gates; 'cannot be checked': the gates that stopped for that\n"
           "    reason, the others because they got worse). 'previous detector': the same for the drift\n"
           "    detector of the round before this one, which counted a spot check when it was asked and\n"
           "    changed its block when the answer arrived or was given up (replayed by itself in this\n"
           "    program on the same spot checks, NOT IN USE). 'never': not in the 300 seconds, and at least\n"
           "    13000 spot checks, that a run lasts; with the number of gates that did not.\n\n", SIM_DELTA);
    printf("    %-22s  %6s  %-22s  %5s  %-32s  %-34s\n", "the scorer is", "spot", "teacher", "gates",
           "this gate: until it stops", "previous detector (not in use)");
    printf("    %-22s  %6s  %-22s  %5s  %8s %8s  %-14s  %8s %8s  %-16s\n", "", "checks", "", "", "spot", "seconds",
           "cannot be", "spot", "seconds", "never");
    printf("    %-22s  %6s  %-22s  %5s  %8s %8s  %-14s  %8s %8s  %-16s\n", "", "per s", "", "", "checks", "",
           "checked", "checks", "", "");
    for (w = 0; w < sizeof(worlds) / sizeof(worlds[0]); w++) {
        for (t = 0; t < sizeof(teachers) / sizeof(teachers[0]); t++) {
            for (r = 0; r < sizeof(rates) / sizeof(rates[0]); r++) {
                simBusy su;
                uint64_t stopped = 0, blind = 0, was_stopped = 0, in_flight, slowest = 0;

                su.alpha = worlds[w].alpha;
                su.wrong = worlds[w].wrong;
                su.rate = rates[r];
                su.kind = teachers[t].kind;
                su.lag = teachers[t].lag;
                for (i = 0; i < runs; i++) {
                    simBusyResult res;

                    simBusyRun(&su, simStream(seed, (1200 + w * 100 + t * 10 + r) * 1000003ull + i), &res);
                    now_spots[i] = res.now_spots;
                    now_ms[i] = res.now_ms;
                    was_spots[i] = res.was_spots;
                    was_ms[i] = res.was_ms;
                    stopped += res.now_spots != SIM_NEVER;
                    blind += res.now_spots != SIM_NEVER && res.now_blind;
                    was_stopped += res.was_spots != SIM_NEVER;
                    if (res.now_ms != SIM_NEVER && res.now_ms > slowest) slowest = res.now_ms;
                }
                qsort(now_spots, runs, sizeof(uint64_t), simCmpU64);
                qsort(now_ms, runs, sizeof(uint64_t), simCmpU64);
                qsort(was_spots, runs, sizeof(uint64_t), simCmpU64);
                qsort(was_ms, runs, sizeof(uint64_t), simCmpU64);
                snprintf(b[4], 32, "%llu of %llu", (unsigned long long)blind, (unsigned long long)runs);
                snprintf(b[5], 32, "%llu of %llu", (unsigned long long)(runs - was_stopped),
                         (unsigned long long)runs);
                printf("    %-22s  %6u  %-22s  %5llu  %8s %8s  %-14s  %8s %8s  %-16s\n", worlds[w].scorer,
                       rates[r], teachers[t].name, (unsigned long long)runs,
                       simFmt(b[0], 32, simQuantile(now_spots, runs, 0.5)),
                       simQuantile(now_ms, runs, 0.5) == SIM_NEVER
                           ? "never" : simFmt(b[1], 32, (simQuantile(now_ms, runs, 0.5) + 500) / 1000),
                       b[4], simFmt(b[2], 32, simQuantile(was_spots, runs, 0.5)),
                       simQuantile(was_ms, runs, 0.5) == SIM_NEVER
                           ? "never" : simFmt(b[3], 32, (simQuantile(was_ms, runs, 0.5) + 500) / 1000),
                       b[5]);
                /* Every gate stops, whatever the rate. Proof gets to a spot
                 * check when its answer is in or, at the latest, when it is
                 * 15 seconds old and an answer waits behind it; with every
                 * answer 10 seconds late, after those 10 seconds. From then
                 * on the detector sees the spot checks as they were asked:
                 * 16 without an answer in a row are enough, and with one in
                 * ten wrong or missing about 370 or 1040 (test_core has the
                 * exact numbers); 2500 is far beyond what chance adds. */
                CHECK(stopped == runs);
                CHECK(slowest <= (uint64_t)(su.kind == SIM_BUSY_ALL_LATE ? su.lag : SIM_GRACE) +
                                     2500ull * 1000 / su.rate + 1000);
                /* What the change was for. An answer that is given up, or
                 * arrives, when 4096 spot checks or more have been asked
                 * since is counted in no block of the previous detector: it
                 * never fires. (A gate that is full asks no more: the lag in
                 * spot checks is then 4096 at the least, twice that with
                 * every second answer at once.) */
                in_flight = (uint64_t)su.rate *
                            (uint64_t)(su.kind == SIM_BUSY_NEVER ? SIM_TIMEOUT : su.lag) / 1000;
                if (in_flight >= 4096 + 64) CHECK(was_stopped == 0);
            }
            printf("\n");
        }
    }
    printf("    A gate takes its spot checks in the order they were asked, each when proof gets to it: with\n"
           "    its answer, or without one when proof moves on (15 seconds). How many are on their way\n"
           "    then does not matter, so the number of spot checks it needs after the break is the lag in\n"
           "    spot checks plus what the detector needs: a few dozen for a scorer that is wrong half of\n"
           "    the time, some hundreds for one that is wrong twice as often as allowed. A teacher who\n"
           "    never says \"wrong\", or says it too late, is seen 15 seconds after the first such answer\n"
           "    is due: the spot checks proof moves on without are counted as that at once. The previous\n"
           "    detector put every spot check into its block when it was asked, as one that agreed, and\n"
           "    corrected the block when the answer came or was given up: with enough spot checks on their\n"
           "    way the blocks had ended by then (64, 512 and 4096 spot checks), and from about 70 spot\n"
           "    checks a second a gate that lost its disagreeing answers was never stopped at all.\n"
           "    The table took %.1f s.\n", simSeconds(start));
    free(now_spots);
    free(was_spots);
    free(now_ms);
    free(was_ms);
}

/* --------------------------------- (M) ---------------------------------- */

static void simSlowTeacher(uint64_t runs, uint64_t seed) {
    static const struct {
        simTeacher teacher;
        const char *name;
        int harmless; /* nothing here may stop a gate (see the checks) */
    } rows[] = {
        {{SIM_PROMPT, 0, 0, 0.0}, "at once", 1},
        {{SIM_UNIFORM, 0, 10000, 0.0}, "after 0 to 10 s", 1},
        {{SIM_UNIFORM, 10000, 20000, 0.0}, "after 10 to 20 s", 0},
        {{SIM_UNIFORM, 16000, 30000, 0.0}, "after 16 to 30 s", 0},
        {{SIM_PARETO, 3000, 0, 0.0}, "heavy tail, at least 3 s", 0},
        {{SIM_PROMPT, 0, 0, 0.001}, "at once, 0.1% lost", 1},
        {{SIM_PROMPT, 0, 0, 0.01}, "at once, 1% lost", 1},
        {{SIM_PROMPT, 0, 0, 0.05}, "at once, 5% lost", 0}
    };
    static const double alphas[] = {0.05, 0.2}, audits[] = {0.05, 0.5};
    clock_t start = clock();
    simTruth tr;
    size_t a, d, r;

    gate_test_current = "table M";
    printf("\n(M) WHAT IT MAY COST: A HEALTHY GATE WHOSE TEACHER IS SLOW, OR LOSES ANSWERS AT RANDOM\n"
           "    Scorer 'steep', delta = %.2f, twenty requests per second, %u requests per gate. The scorer\n"
           "    never gets worse: every stop is a mistake. A spot check that proof moves on without (its\n"
           "    answer takes longer than 15 seconds while others have arrived) counts as one that may hide\n"
           "    a disagreement until its answer comes; one whose answer is lost counts as that for good.\n"
           "    'cannot be checked': stops per gate because too many spot checks of a block had no answer\n"
           "    when their turn came, and the gates that had one. 'got worse': the other stops (the false\n"
           "    alarms of the first statistic). 'set right': answers per gate that arrived after proof\n"
           "    had moved on.\n\n", SIM_DELTA, SIM_HORIZON);
    printf("    %-5s  %-5s  %-11s  %-25s  %5s  %-8s  %8s  %-23s  %-9s  %9s\n", "alpha", "audit", "spot checks",
           "the answer arrives", "gates", "time", "answered", "stops: cannot be", "stops:", "set right");
    printf("    %-5s  %-5s  %-11s  %-25s  %5s  %-8s  %8s  %-23s  %-9s  %9s\n", "", "", "per second", "", "",
           "ACTIVE", "", "checked: per gate, gates", "got worse", "");
    for (a = 0; a < 2; a++) {
        simTruthOf(&simUseful[1], alphas[a], &tr);
        for (d = 0; d < 2; d++) {
            for (r = 0; r < sizeof(rows) / sizeof(rows[0]); r++) {
                simSetup su = {0.0, 0.0, &simUseful[1], &tr, NULL, rows[r].teacher, 0, 50, SIM_HORIZON};
                simRow row;

                su.alpha = alphas[a];
                su.audit = audits[d];
                simScoreRow(&su, runs, seed, 1500 + a * 100 + d * 20 + r, &row);
                printf("    %.2f   %.2f   %-11s  %-25s  %5llu  %6.1f%%   %7.1f%%  %10.2f %5llu of %-4llu  %9.2f  %9.1f\n",
                       alphas[a], audits[d], d ? "up to 10" : "up to 1", rows[r].name,
                       (unsigned long long)runs, simPct(row.active, row.requests),
                       simPct(row.accepted, row.requests), simPer(row.stops_unchecked, runs),
                       (unsigned long long)row.gates_unchecked, (unsigned long long)runs,
                       simPer(row.stops_worse, runs), simPer(row.late, runs));
                CHECK((double)row.wrong <= alphas[a] * (double)row.accepted);
                CHECK(row.stops_worse + row.stops_unchecked == row.revocations);
                /* Answers inside the grace period are in when their turn
                 * comes, whatever their order: nothing is ever counted
                 * without an answer. Answers lost at a rate well below the
                 * error target are too few for any block (at alpha 0.05 a
                 * block of 4096 with 1% missing is at e^-170). No gate may
                 * be stopped for want of answers. */
                if (rows[r].harmless) CHECK(row.stops_unchecked == 0);
                if (rows[r].teacher.kind == SIM_UNIFORM && rows[r].teacher.hi <= SIM_GRACE)
                    CHECK(row.late == 0);
                /* A block raises "got worse" by mistake with probability
                 * 1/1000 at most, whenever the answers come. */
                CHECK(row.stops_worse * 10 <= runs);
                simRowFree(&row);
            }
            printf("\n");
        }
    }
    printf("    A teacher that is slower than a quarter of the feedback timeout for a good part of its\n"
           "    answers does not stop a gate that asks a spot check a second: few are out at a time. (It\n"
           "    makes it slower to prove itself, as in (E): 'time ACTIVE'.)\n"
           "    With ten a second, a block of 64 is asked in less time than such an answer takes, holds\n"
           "    mostly spot checks without an answer when proof gets to it, and the gate stops, again and\n"
           "    again, at alpha 0.05 sooner than at 0.2 (16 and 20 in a row are enough). Such a gate needs\n"
           "    a longer gate.feedback-timeout: the grace period is a quarter of it. Answers lost at\n"
           "    random are harmless to a gate that answers while they are clearly fewer than alpha allows\n"
           "    errors. At 5%% and an alpha of 0.05 they are as many: such a gate never gets to answer in\n"
           "    the first place (each lost answer is a wrong guess to the proof, see (D)).\n"
           "    The table took %.1f s.\n", simSeconds(start));
}

/* ---------------------------------- main --------------------------------- */

int main(int argc, char **argv) {
    uint64_t runs = 400, seed = 20261128;
    clock_t start = clock();

    if (argc > 1) runs = strtoull(argv[1], NULL, 10);
    if (argc > 2) seed = strtoull(argv[2], NULL, 10);
    if (argc > 3 || runs < 1 || runs > 10000000) {
        fprintf(stderr, "usage: %s [runs (1..10000000) [seed]]\n", argv[0]);
        return 2;
    }
    printf("GATE protocol Monte Carlo: runs = %llu, seed = %llu\n"
           "Every row simulates that many gates, each with its own client and teacher, through gate_core.c.\n",
           (unsigned long long)runs, (unsigned long long)seed);
    simSafety(runs, seed);
    simUsefulness(runs, seed);
    simDrift(runs, seed);
    simLostFeedback(runs, seed);
    simLatency(runs, seed);
    simOutage(runs, seed);
    simClassifier(runs, seed);
    simBatches(runs >= 2 ? runs / 2 : 1, seed);
    simPartial(runs >= 2 ? runs / 2 : 1, seed);
    simTakeovers(runs >= 4 ? runs / 4 : 1, seed);
    simManyLabels(runs >= 8 ? runs / 8 : 1, seed);
    simBusyGate(runs >= 40 ? runs / 40 : 1, seed);
    simSlowTeacher(runs >= 20 ? runs / 20 : 1, seed);
    printf("\nTotal CPU time %.1f s. Consistency checks: ", simSeconds(start));
    return TEST_REPORT();
}
