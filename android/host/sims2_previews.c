/* The original thumbnail generators draw using the guest scene. Start them
 * from the owning game's message pump after the window has had a frame to
 * show its empty thumbnail slot. */
#include "host.h"
#include <stdint.h>
#include <stdlib.h>
#ifdef __ANDROID__
#include <time.h>
void s2_bc1_counts(uint64_t *native, uint64_t *lifted);
void d3d_rt_wait_stats(uint64_t *syncs, uint64_t *waited_ns);
typedef struct { uint64_t cpu, native, lifted, syncs, wait; } preview_cost;
static preview_cost preview_cost_now(void)
{
    preview_cost cost;
    struct timespec ts;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts);
    cost.cpu = (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
    s2_bc1_counts(&cost.native, &cost.lifted);
    d3d_rt_wait_stats(&cost.syncs, &cost.wait);
    return cost;
}

static int cas_cost_verbose(void)
{
    const char *profile = void_data_dir();
    return profile && strstr(profile, "userdata-qa-") != NULL;
}
#endif

int void_is_main_guest_thread(void);
#ifdef VOID_ANDROID_APP
uint64_t void_android_preview_idle_ns(void);
/* Cold family rendering is indivisible. Keep it outside a touch interaction,
 * including the gaps between repeated taps, and admit one per quiet interval. */
#define PREVIEW_TOUCH_QUIET_NS UINT64_C(2000000000)
#endif
#define PREVIEW_MAX_WAIT_NS UINT64_C(1000000000)

enum { FAMILY_THUMBNAIL, LOT_THUMBNAIL };
typedef struct {
    uint32_t owner, key, bitmap, posted_frame;
    unsigned kind;
    int ready;   /* stored in its package: a load, not a scene render */
} preview_job;

static preview_job *jobs;
static unsigned job_count, job_cap;
static uint32_t submitted_frame, processed_frame, active_owner;
static uint32_t cas_budget_frame;
static unsigned cas_budget_seen;
/* Guest scene rendering cannot safely run concurrently with the live scene.
 * Start queued work only after input has drained, and give the game a useful
 * interactive interval after a slow callback instead of consuming every frame. */
static uint64_t preview_input_ns, preview_resume_ns;
static uint64_t preview_wait_ns, last_slow_job_end_ns;
#ifdef VOID_ANDROID_APP
static unsigned preview_starved_logs;
#endif
static uint64_t cas_wait_ns;
static uint32_t cas_input_frame;
static unsigned cas_input_seen;
static int cas_input_quiet = 1;

void s2_cas_input_quiet_enable(int enabled)
{
    cas_input_quiet = enabled != 0;
    void_log("[cas-input] quiet=%d", cas_input_quiet);
}

/* A tab click must paint before an indivisible cold CAS render can run.
 * Counted work is optional in the original queue, so retain its preamble
 * and postpone only thumbnail admission until the touch has settled. */
static int cas_input_ready(int pending)
{
    if (!cas_input_quiet) {
        if (pending) cas_wait_ns = 0;
        return 1;
    }
    uint64_t now = void_monotonic_ns();
    if (!pending) cas_wait_ns = 0;
    int allow = !(cas_input_seen && cas_input_frame == submitted_frame);
#ifdef VOID_ANDROID_APP
    uint64_t touch_idle = void_android_preview_idle_ns();
    if (!touch_idle) allow = 0;
#endif
    if (allow) {
        if (pending) cas_wait_ns = 0;
        return 1;
    }
    if (pending && !cas_wait_ns) cas_wait_ns = now;
    if (pending && cas_wait_ns && now - cas_wait_ns >= PREVIEW_MAX_WAIT_NS) {
#ifdef VOID_ANDROID_APP
        if (touch_idle) {
            cas_wait_ns = 0;
            return 1;
        }
#else
        cas_wait_ns = 0;
        return 1;
#endif
    }
    return 0;
}

/* A lot-card bitmap has its own interface owner, rather than a family-bin
 * setter. It uses this same admission gate and submitted-frame budget. */
static void (*preview_idle_job)(void);
static uint32_t preview_idle_frame;

void s2_preview_idle_callback(void (*callback)(void))
{
    int had_work = job_count != 0 || preview_idle_job != NULL;
    preview_idle_job = callback;
    if (!had_work && callback) preview_wait_ns = void_monotonic_ns();
    if (!job_count && !preview_idle_job) preview_wait_ns = 0;
    if (callback) {
        preview_idle_frame = submitted_frame;
        preview_input_ns = void_monotonic_ns();
    }
}


int s2_preview_pending(void)
{
    return (job_count != 0 || preview_idle_job) && !active_owner;
}

void s2_preview_input_pending(void)
{
    if (void_is_main_guest_thread()) {
        preview_input_ns = void_monotonic_ns();
        cas_input_frame = submitted_frame;
        cas_input_seen = 1;
    }
}

#ifndef S2_PREVIEW_REALLOC
#define S2_PREVIEW_REALLOC realloc
#endif

static uint32_t preview_key_offset(unsigned kind)
{
    return kind == FAMILY_THUMBNAIL ? 4 : 36;
}

/* Which entry each slot's bitmap belongs to. The lists reuse their rows, so
 * a slot asked to show another entry must not keep the previous picture while
 * the new one waits in the queue. */
static struct { uint32_t owner, bitmap, key; } *shown;
static unsigned shown_count, shown_cap;

static void shown_forget(uint32_t owner)
{
    for (unsigned i = 0; i < shown_count; ++i)
        if (shown[i].owner == owner) { shown[i] = shown[--shown_count]; return; }
}

static void shown_set(uint32_t owner, uint32_t bitmap, uint32_t key)
{
    shown_forget(owner);
    if (shown_count == shown_cap) {
        unsigned next = shown_cap ? shown_cap * 2 : 64;
        void *grown = realloc(shown, next * sizeof shown[0]);
        if (!grown) return;
        shown = grown; shown_cap = next;
    }
    shown[shown_count].owner = owner; shown[shown_count].bitmap = bitmap;
    shown[shown_count++].key = key;
}

static int shown_matches(uint32_t owner, uint32_t bitmap, uint32_t key)
{
    for (unsigned i = 0; i < shown_count; ++i)
        if (shown[i].owner == owner) return shown[i].bitmap == bitmap && shown[i].key == key;
    return 0;
}

/* A072A65B is the thumbnail manager's single request: it looks the key
 * {type, group, instance, instance2} up in the open packages and, when there
 * is no usable record, renders the picture and writes it to the one package
 * that accepts the key. Probe the lookup, so that every render is logged
 * together with the reason why it was needed and whether it was stored. */
static int thumb_peek, thumb_found;

static int thumb_lookup(uint32_t key, int *segments)
{
    int found = 0;
    if (segments) *segments = -1;
    if (!void_vm_readable(key, 16) || g_esp < 64 || !void_vm_writable(g_esp - 64, 64)) return 0;
    void_regs saved;
    void_regs_save(&saved);
    uint32_t words[4]; for (unsigned i = 0; i < 4; ++i) words[i] = MEM32(key + 4 * i);
    uint32_t frame = g_esp - 48, args[4];
    g_esp = frame;
    uint32_t system = void_call_guest_this(0xA0B390C0u, 0, 0, NULL);
    uint32_t packages = system && void_vm_readable(system, 4) ?
        void_call_guest_this(MEM32(MEM32(system) + 12), system, 0, NULL) : 0;
    for (unsigned pass = 0; packages && pass < (words[3] ? 2u : 1u) && !found; ++pass) {
        for (unsigned i = 0; i < 3; ++i) MEM32(frame + 4 * i) = words[i];
        MEM32(frame + 12) = pass ? words[3] : 0;
        MEM32(frame + 16) = 0;
        args[0] = frame; args[1] = frame + 16;
        found = (void_call_guest_this(MEM32(MEM32(packages) + 136), packages, 2, args) & 0xFF) != 0;
        uint32_t segment = MEM32(frame + 16);
        if (segment) void_call_guest_this(MEM32(MEM32(segment) + 8), segment, 0, NULL);
        else found = 0;
    }
    if (segments && system) {
        /* The store step needs exactly one writable package for the key. */
        for (unsigned i = 0; i < 4; ++i) MEM32(frame + 4 * i) = words[i];
        MEM32(frame + 16) = 0;
        args[0] = frame; args[1] = 0x3B2246FBu; args[2] = frame + 16;
        uint32_t ok = void_call_guest_this(MEM32(MEM32(system) + 136), system, 3, args) & 0xFF;
        uint32_t list = MEM32(frame + 16);
        *segments = ok && list ? (int)void_call_guest_this(MEM32(MEM32(list) + 24), list, 0, NULL) : 0;
        if (list) void_call_guest_this(MEM32(MEM32(list) + 8), list, 0, NULL);
    }
    void_regs_load(&saved);
    return found;
}

void sub_A072A65B_lifted(void);
void sub_A072A65B(void)
{
    uint32_t key = void_vm_readable(g_esp, 28) ? MEM32(g_esp + 4) : 0;
    if (!key || !void_is_main_guest_thread()) { sub_A072A65B_lifted(); return; }
    if (thumb_peek) {
        thumb_peek = 0;
        thumb_found = thumb_lookup(key, NULL);
        g_eax = 0;
        g_esp += 28;   /* return address and six arguments */
        return;
    }
    static unsigned renders, loads;
    if (renders >= 400) { sub_A072A65B_lifted(); return; }
    uint32_t words[4]; for (unsigned i = 0; i < 4; ++i) words[i] = MEM32(key + 4 * i);
    int force = MEM8(g_esp + 24) != 0, before = thumb_lookup(key, NULL);
    uint64_t start = void_monotonic_ns();
    sub_A072A65B_lifted();
    uint64_t end = void_monotonic_ns();
    if (before && !force && end - start < 250000000ull) { ++loads; return; }
    if (++renders > 400) return;
    uint32_t result = g_eax;
    int segments = -1, after = 0;
    /* The caller's key can live in a dead stack slot by now: rebuild it. */
    void_regs saved;
    void_regs_save(&saved);
    uint32_t copy = g_esp - 16;
    if (void_vm_writable(copy, 16)) {
        g_esp = copy;
        for (unsigned i = 0; i < 4; ++i) MEM32(copy + 4 * i) = words[i];
        after = thumb_lookup(copy, &segments);
    }
    void_regs_load(&saved);
    void_log("[thumb] render type=%08X group=%08X id=%08X.%08X %.1f ms result=%u reason=%s stored=%d packages=%d loads=%u",
        words[0], words[1], words[2], words[3], (end - start) / 1e6, result & 0xFF,
        force ? "forced" : before ? "record unusable" : "no record", after, segments, loads);
}

/* Family pictures of unchanged families come from N00x_FamilyThumbnails. */
static int family_preview_stored(uint32_t manager, uint32_t id)
{
    if (!void_vm_readable(manager, 4) || MEM32(manager) != 0xA0DF3858u ||
        !void_vm_writable(g_esp - 4, 4)) return 0;
    void_regs saved;
    void_regs_save(&saved);
    uint32_t slot = g_esp - 4, args[3] = {id, 0x20732180u, slot};
    g_esp = slot;
    MEM32(slot) = 0;
    thumb_peek = 1; thumb_found = 0;
    void_call_guest_this(0xA0726A3Fu, manager, 3, args);
    thumb_peek = 0;
    void_regs_load(&saved);
    return thumb_found;
}

static void remove_preview(unsigned index)
{
    --job_count;
    memmove(&jobs[index], &jobs[index + 1], (job_count - index) * sizeof jobs[0]);
    if (!job_count && !preview_idle_job) preview_wait_ns = 0;
}

static int grow_preview_queue(void)
{
    if (job_count < job_cap) return 1;
    if (job_cap > (unsigned)-1 / 2) return 0;
    unsigned next = job_cap ? job_cap * 2 : 64;
    size_t bytes = (size_t)next * sizeof(preview_job);
    if (bytes / sizeof(preview_job) != next) return 0;
    preview_job *grown = S2_PREVIEW_REALLOC(jobs, bytes);
    if (!grown) return 0;
    jobs = grown;
    job_cap = next;
    return 1;
}

static int queue_preview(uint32_t owner, unsigned kind, int ready)
{
    if (!void_is_main_guest_thread() || owner == active_owner) return 0;
    uint32_t expected = kind == FAMILY_THUMBNAIL ? 0xA0DDB040u : 0xA0DDB444u;
    if (!void_vm_readable(owner, 40) || MEM32(owner) != expected) return 0;
    uint32_t bitmap = MEM32(owner + 20);
    if (!void_vm_readable(bitmap, 8)) return 0;
    uint32_t table = MEM32(bitmap);
    if (table != 0xA0E54460u && table != 0xA0DE3220u) return 0;

    uint32_t key = MEM32(owner + preview_key_offset(kind));
    unsigned index = 0;
    while (index < job_count && jobs[index].owner != owner) ++index;
    if (index == job_count && !grow_preview_queue()) return 0;
    if (index < job_count && jobs[index].key == key && jobs[index].bitmap == bitmap) return 1;
    int had_work = job_count != 0 || preview_idle_job != NULL;

    void_regs saved;
    void_regs_save(&saved);
    if (index == job_count) {
        void_call_guest_this(0xA0146A55u, owner, 0, NULL); /* Secondary interface AddRef */
        ++job_count;
        if (!had_work) preview_wait_ns = void_monotonic_ns();
    }
    /* Slot +0x10 is SetImage. A refresh of the same entry keeps its picture
     * until the replay; a reused slot is emptied now. */
    if (!shown_matches(owner, bitmap, key)) {
        uint32_t empty = 0;
        void_call_guest_this(MEM32(table + 16), bitmap, 1, &empty);
        shown_forget(owner);
    }
    jobs[index] = (preview_job){owner, key, bitmap, submitted_frame, kind, ready};
    /* The opening click may already have been dispatched before these jobs
     * exist. Give that first visible frame the same input grace period. */
    preview_input_ns = void_monotonic_ns();
    void_regs_load(&saved);
    return 1;
}

void s2_defer_family_preview(void)
{
    if (queue_preview(g_edi, FAMILY_THUMBNAIL, family_preview_stored(g_ecx, MEM32(g_esp + 4)))) {
        g_eax = 0;
        g_esp += 24; /* Return address, ID, width, height, image IID and output */
    } else {
        void_resolve(MEM32(g_esi + 24))();
    }
}

void sub_A07444D5(void);
void s2_defer_lot_preview(void)
{
    if (queue_preview(g_ebx, LOT_THUMBNAIL, 1)) {
        g_eax = 0;
        g_esp += 4; /* cdecl: the caller removes the arguments */
    } else {
        sub_A07444D5();
    }
}

static void cancel_preview(uint32_t owner)
{
    shown_forget(owner);
    for (unsigned index = 0; index < job_count; ++index) {
        if (jobs[index].owner != owner) continue;
        remove_preview(index);
        void_regs saved;
        void_regs_save(&saved);
        void_call_guest_this(0xA05BDFC7u, owner, 0, NULL);
        void_regs_load(&saved);
        return;
    }
}

void sub_A05D8ED0_lifted(void);
void sub_A05D8ED0(void)
{
    cancel_preview(g_ecx + 8);
    sub_A05D8ED0_lifted();
}

void sub_A05DBD1C_lifted(void);
void sub_A05DBD1C(void)
{
    cancel_preview(g_ecx + 8);
    sub_A05DBD1C_lifted();
}

void s2_preview_frame_submitted(void)
{
    if (void_is_main_guest_thread()) ++submitted_frame;
}

/* A shorter page of the family list only hides the slots it does not use
 * (A074704A), their family ids stay. Replaying the setter would show such a
 * slot again with a family of the previous page, so its job waits until the
 * slot is shown (a refill replaces the job when the entry is another one).
 * Slot +0x0C is the slot's own window; closing the panel does not hide it. */
static int preview_held(const preview_job *job)
{
    uint32_t window = MEM32(job->owner + 12);
    return window && MEM32(job->owner + 20) == job->bitmap &&
        MEM32(job->owner + preview_key_offset(job->kind)) == job->key &&
        void_vm_readable(window, 0xEC) && !(MEM32(window + 0xE8) & 1);
}

static int preview_step(int loads_only)
{
    if (!void_is_main_guest_thread()) return 0;
    if ((!job_count && !preview_idle_job) || active_owner ||
        (!loads_only && submitted_frame == processed_frame)) return 0;
    uint64_t now = void_monotonic_ns();
    /* Stored pictures only load: fill them as soon as the finger is up,
     * ahead of the renders. */
    unsigned next = 0;
    int ready = 0;
    while (next < job_count && preview_held(&jobs[next])) ++next;
    if (next == job_count && !preview_idle_job) {
        preview_wait_ns = 0;
        return 0;
    }
    if (!preview_wait_ns) preview_wait_ns = now;
    if (!preview_input_ns || now - preview_input_ns >= 50000000ull)
        for (unsigned i = 0; i < job_count && !ready; ++i)
            if (jobs[i].ready && jobs[i].posted_frame != submitted_frame && !preview_held(&jobs[i])) {
                next = i; ready = 1;
            }
    if (loads_only && !ready) return 0;
    if (!ready && (preview_idle_job ? submitted_frame == preview_idle_frame :
        submitted_frame == jobs[next].posted_frame)) return 0;
    int starved = preview_wait_ns && now - preview_wait_ns >= PREVIEW_MAX_WAIT_NS;
    if (!ready && !starved && ((preview_input_ns && now - preview_input_ns < 300000000ull) ||
        now < preview_resume_ns)) return 0;
    if (!ready && starved && last_slow_job_end_ns && now < last_slow_job_end_ns + 250000000ull) return 0;
#ifdef VOID_ANDROID_APP
    uint64_t touch_idle = void_android_preview_idle_ns();
    if (ready) {
        starved = 0;
    } else if (starved) {
        if (!touch_idle) return 0;
    } else if (touch_idle < PREVIEW_TOUCH_QUIET_NS) return 0;
#endif

    if (preview_idle_job && !ready) {
        void (*callback)(void) = preview_idle_job;
        preview_idle_job = NULL;
        processed_frame = submitted_frame;
        active_owner = UINT32_MAX;
        void_regs saved;
        void_regs_save(&saved);
        uint64_t start = void_monotonic_ns();
#ifdef VOID_ANDROID_APP
        if (starved && preview_starved_logs < 64) {
            void_log("[preview-starved] waited_ms=%llu", (unsigned long long)((now - preview_wait_ns) / 1000000ull));
            ++preview_starved_logs;
        }
        void_log("[preview-idle-admit] mono=%llu touch_idle_ms=%llu",
            (unsigned long long)start, (unsigned long long)(touch_idle / 1000000ull));
#endif
#ifdef __ANDROID__
        preview_cost before = preview_cost_now();
#endif
        callback();
        uint64_t end = void_monotonic_ns();
        if (end - start >= 12000000ull) {
            last_slow_job_end_ns = end;
            preview_resume_ns = end + 100000000ull;
#ifdef VOID_ANDROID_APP
            if (touch_idle != UINT64_MAX) preview_resume_ns = end + PREVIEW_TOUCH_QUIET_NS;
#endif
#ifdef __ANDROID__
            preview_cost after = preview_cost_now();
            void_log("[preview-idle-cost] wall_us=%llu cpu_us=%llu rt_wait_us=%llu syncs=%llu bc1=%llu",
                (unsigned long long)((end - start) / 1000),
                (unsigned long long)((after.cpu - before.cpu) / 1000),
                (unsigned long long)((after.wait - before.wait) / 1000),
                (unsigned long long)(after.syncs - before.syncs),
                (unsigned long long)(after.native - before.native));
#endif
        }
        void_regs_load(&saved);
        active_owner = 0;
        preview_wait_ns = job_count || preview_idle_job ? end : 0;
        return 0;
    }

#ifdef VOID_ANDROID_APP
    uint64_t waited_ns = preview_wait_ns;
#endif
    preview_job job = jobs[next];
    remove_preview(next);
    processed_frame = submitted_frame;
    active_owner = job.owner;
    void_regs saved;
    void_regs_save(&saved);
#ifdef VOID_ANDROID_APP
    if (starved && preview_starved_logs < 64) {
        void_log("[preview-starved] waited_ms=%llu", (unsigned long long)((now - waited_ns) / 1000000ull));
        ++preview_starved_logs;
    }
#endif
    if (MEM32(job.owner + 12) && MEM32(job.owner + 20) == job.bitmap &&
        MEM32(job.owner + preview_key_offset(job.kind)) == job.key) {
        uint64_t start = void_monotonic_ns();
#ifdef VOID_ANDROID_APP
        void_log("[preview-admit] key=%08X mono=%llu touch_idle_ms=%llu", job.key,
            (unsigned long long)start, (unsigned long long)(touch_idle / 1000000ull));
#endif
#ifdef __ANDROID__
        preview_cost before = preview_cost_now();
#endif
        if (job.kind == FAMILY_THUMBNAIL) {
            void_call_guest_this(0xA05D8015u, job.owner, 1, &job.key);
        } else {
            void_call_guest_this(0xA05DA671u, job.owner, 0, NULL);
        }
        shown_set(job.owner, job.bitmap, job.key);
        uint64_t end = void_monotonic_ns();
        double ms = (end - start) / 1e6;
        if (ready) {
            static unsigned ready_logs;
            if (ready_logs++ < 200) void_log("[preview] %s loaded in %.1f ms (key=%08X, remaining=%u)",
                job.kind == FAMILY_THUMBNAIL ? "family" : "lot", ms, job.key, job_count);
        } else if (ms >= 12) {
            last_slow_job_end_ns = end;
#ifdef __ANDROID__
            preview_cost after = preview_cost_now();
#endif
            /* At least 100 ms of guest frames/input between expensive jobs.
             * This bounds queue duty, not the indivisible render callback. */
            preview_resume_ns = end + 100000000ull;
#ifdef VOID_ANDROID_APP
            if (touch_idle != UINT64_MAX)
                preview_resume_ns = end + PREVIEW_TOUCH_QUIET_NS;
#endif
            void_log("[preview] %s took %.1f ms (key=%08X, queued=%u frames, remaining=%u)",
                job.kind == FAMILY_THUMBNAIL ? "family" : "lot", ms, job.key,
                submitted_frame - job.posted_frame, job_count);
#ifdef __ANDROID__
            void_log("[preview-cost] key=%08X cpu=%.1f ms rt_wait=%.1f ms syncs=%llu bc1=%llu lifted=%llu",
                job.key, (after.cpu - before.cpu) / 1e6, (after.wait - before.wait) / 1e6,
                (unsigned long long)(after.syncs - before.syncs),
                (unsigned long long)(after.native - before.native),
                (unsigned long long)(after.lifted - before.lifted));
#endif
        }
    }
    void_call_guest_this(0xA05BDFC7u, job.owner, 0, NULL);
    void_regs_load(&saved);
    active_owner = 0;
    preview_wait_ns = job_count || preview_idle_job ? void_monotonic_ns() : 0;
    return ready;
}

void s2_preview_tick(void)
{
    /* A list of unchanged entries comes back within a few frames: load stored
     * pictures for up to 30 ms per frame. Renders stay one per frame. */
    uint64_t start = void_monotonic_ns();
    for (int loaded = preview_step(0); loaded && void_monotonic_ns() - start < 30000000ull; )
        loaded = preview_step(1);
}

/* Original CAS update drains every pending head while processed < this+0x64.
 * The constructor sets that cap to 0xFFFFFFFF. Clamp it for this call only. */
void sub_A07588F7_lifted(void);
void sub_A07588F7(void)
{
    uint32_t owner = g_ecx;
    int clamp = void_is_main_guest_thread() && owner && void_vm_readable(owner, 0x68);
    uint32_t saved = 0;
    if (clamp) {
        saved = MEM32(owner + 0x64);
        uint32_t pending = MEM32(owner + 0x24);
        unsigned input_ready = cas_input_ready(saved != 0 && pending != 0);
        unsigned allow = (!cas_budget_seen || cas_budget_frame != submitted_frame) && input_ready;
        if (saved != 0 && pending != 0) {
            uint32_t cap = allow ? 1u : 0u;
            if (allow) {
                cas_budget_frame = submitted_frame;
                cas_budget_seen = 1;
            }
            if (saved > cap) MEM32(owner + 0x64) = cap;
        }
    }
#ifdef __ANDROID__
    uint64_t start = void_monotonic_ns();
    int measure = clamp && MEM32(owner + 0x24) && MEM32(owner + 0x64);
    preview_cost before = {0};
    if (measure) before = preview_cost_now();
#endif
    sub_A07588F7_lifted();
#ifdef __ANDROID__
    uint64_t elapsed = void_monotonic_ns() - start;
    if (measure && (elapsed >= 12000000ull || cas_cost_verbose())) {
        preview_cost after = preview_cost_now();
        void_log("[cas-cost] Base frame=%u mono=%llu wall=%.1f cpu=%.1f wait=%.1f sync=%llu bc1=%llu/%llu pending=%u",
            submitted_frame, (unsigned long long)start, elapsed / 1e6, (after.cpu-before.cpu) / 1e6, (after.wait-before.wait) / 1e6,
            (unsigned long long)(after.syncs-before.syncs), (unsigned long long)(after.native-before.native),
            (unsigned long long)(after.lifted-before.lifted), clamp ? MEM32(owner+0x24) : 0);
    }
#endif
    if (clamp) MEM32(owner + 0x64) = saved;
}

#ifdef VOID_HAS_CASTAWAY
#include "sims2_cs_native_trace.h"

void sub_0062145A_lifted(void);
void sub_0062145A(void)
{
    static unsigned hits;
    uint32_t owner = g_ecx;
    if (!void_is_main_guest_thread() || !void_vm_readable(owner, 0x50) ||
        MEM32(g_esp) != RECOMP_RETADDR) goto original;
    uint32_t head = MEM32(owner + 0x18);
    if (!void_vm_readable(head, 4)) goto original;
    uint32_t saved = MEM32(owner + 0x4C);
    if (!saved) goto original;
    /* Preamble callbacks can populate an initially empty list. Defer those
     * new heads without reserving the frame for this owner. */
    unsigned has_pending = MEM32(head) != head;
    unsigned input_ready = cas_input_ready(has_pending);
    unsigned allow = has_pending && (!cas_budget_seen || cas_budget_frame != submitted_frame) && input_ready;
    if (allow) {
        cas_budget_seen = 1;
        cas_budget_frame = submitted_frame;
        cs_native_active(&hits, "cas preview budget");
    }
    MEM32(owner + 0x4C) = allow ? 1u : 0u;
#ifdef __ANDROID__
    uint64_t start = void_monotonic_ns();
    preview_cost before = {0};
    if (allow) before = preview_cost_now();
#endif
    sub_0062145A_lifted();
#ifdef __ANDROID__
    uint64_t elapsed = void_monotonic_ns() - start;
    if (allow && (elapsed >= 12000000ull || cas_cost_verbose())) {
        preview_cost after = preview_cost_now();
        void_log("[cas-cost] CS frame=%u mono=%llu wall=%.1f cpu=%.1f wait=%.1f sync=%llu bc1=%llu/%llu pending=%u",
            submitted_frame, (unsigned long long)start, elapsed / 1e6, (after.cpu-before.cpu) / 1e6, (after.wait-before.wait) / 1e6,
            (unsigned long long)(after.syncs-before.syncs), (unsigned long long)(after.native-before.native),
            (unsigned long long)(after.lifted-before.lifted), MEM32(head) != head);
    }
#endif
    MEM32(owner + 0x4C) = saved;
    return;
original:
    sub_0062145A_lifted();
}
#endif
