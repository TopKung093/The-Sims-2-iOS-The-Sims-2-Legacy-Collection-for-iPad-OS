/* Read-only UI picks and explicit native commands on the game's pump thread. */
#include "host.h"
#include "input.h"
#include "sims2_settings.h"
#include "sims2_extender.h"
#include "sims2_cheats.h"
#ifdef VOID_HAS_CASTAWAY
#include "sims2_cs_drag.h"
#endif
#include <time.h>
#include <stdatomic.h>
#include <math.h>
#ifdef __APPLE__
#include "../../ios/ios_release_core.h"
#endif

/* Production Castaway builds ship the camera adapter. Host review fixtures
 * define S2_CS_CAMERA_REVIEW themselves and keep the closed grant. */
#if defined(VOID_HAS_CASTAWAY) && defined(VOID_ANDROID_APP)
#ifndef S2_CS_CAMERA_REVIEW
#define S2_CS_CAMERA_REVIEW 1
#endif
#endif

enum { TOUCH_DRAG_FILTER = 1 << 17, TOUCH_DRAG_STEP_SHIFT = 18 };

uint32_t s2_reward_thumbnail(uint32_t window, uint32_t manager);
int s2_reward_info(uint32_t thumbnail, uint32_t manager);
void s2_reward_track(uint32_t thumbnail);
#ifdef VOID_HAS_CASTAWAY
void s2_cs_card_track(uint32_t button, uint32_t manager, uint32_t root, unsigned epoch);
#endif

/* Legacy-only: callers of s2_touch_owner_manager() use Legacy offsets. */
static uint32_t win_manager;
static uint32_t win_manager_thread;
static uint32_t scene_owner, scene_window;
static pthread_mutex_t pick_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pick_ready = PTHREAD_COND_INITIALIZER;
static int pick_x, pick_y, pick_pending, pick_diagnostic, pick_result;
static int pick_radius;
static uint64_t pick_point;
static uint64_t pick_world_key;
static s2_world_targets pick_world;
static unsigned pick_serial, pick_done;

#ifdef VOID_HAS_CASTAWAY
/* CS state is separate from all Legacy object/command state. pick_lock
 * protects publication and the shared query slot. Guest memory is only read
 * with the machine claimed, never on the JNI producer. */
struct cs_modal_scope {
    const struct cs_modal_scope *previous;
    uint32_t window;
    unsigned depth;
};
static struct {
    uint32_t manager, thread, root;
    unsigned lifetime;
    const struct cs_modal_scope *modal;
    int waiting, running, width, height;
} cs_touch;
static _Atomic int cs_modal_active;
static _Atomic unsigned cs_packet_context, cs_ui_context, cs_lot_context;
static _Atomic unsigned cs_caf_context;
static uint32_t cs_caf_owner;
static struct cs_reward_snapshot {
    uint32_t thumbnail, manager, root, product, cell;
    unsigned epoch;
    uint64_t size;
    int x, y;
} cs_reward_offer, cs_catalog_offer;
static unsigned cs_catalog_context;
static struct cs_packet_world cs_packet_world;
static struct {
    struct cs_packet_world world;
    unsigned serial, epoch;
    uint64_t physical, expires;
    int x, y, width, height, detents, queued, shift;
} cs_packet;
static unsigned cs_packet_serial;
static struct {
    unsigned marker, kind, request;
    struct timespec expiry;
} cs_text_command;
enum { CS_MENU_SCROLL = 0x4353, CS_CHEAT_COMMAND = 7, CS_SCALE_COMMAND = 1, CS_TARGET_COMMAND = 9, CS_REWARD_INFO_COMMAND = 0x5249, CS_CATALOG_INFO_COMMAND = 0x4349 };
int s2_cs_catalog_info(uint32_t button) __attribute__((weak));
void s2_cs_targets_owner(unsigned serial, uint32_t manager) __attribute__((weak));
int s2_ui_scale_apply(int scale) __attribute__((weak));
unsigned s2_cs_controls_context(uint32_t manager, uint32_t root) __attribute__((weak));
void s2_cheats_owner(unsigned serial, uint32_t manager) __attribute__((weak));
int s2_cheats_testing_shift(void) __attribute__((weak));
static struct { int x, y, amount; unsigned epoch; } cs_menu_scroll;
int s2_cs_menu_scroll(uint32_t manager, uint32_t root, int x, int y, int amount) __attribute__((weak));
int s2_cs_menu_kind(uint32_t hit, uint32_t manager, uint32_t root) __attribute__((weak));
int s2_cs_scroll_hit(uint32_t hit, uint32_t manager, uint32_t root, uint32_t modal) __attribute__((weak));
int s2_cs_scroll_near(uint32_t hit, uint32_t manager, uint32_t root, uint32_t modal, int x, int y, uint32_t *editor) __attribute__((weak));
int s2_touch_time_index(void) __attribute__((weak));
static int __attribute__((unused)) cs_menu_queue(int x, int y, int amount, unsigned context, uint64_t size, unsigned epoch);
static int cs_text_running;
static _Atomic unsigned cs_text_native_epoch;
static struct {
    s2_cs_text_scope scope;
    uint32_t field, primary;
    unsigned serial, stage, native_epoch;
    int x, y;
    uint64_t expires;
} cs_text_offer;

/* Lifted post-assignment site: no guest calls or modification of register state. */
void s2_cs_text_native_changed(void) { atomic_fetch_add(&cs_text_native_epoch, 1); }
unsigned s2_cs_text_native_epoch(void) { return atomic_load(&cs_text_native_epoch); }

static int cs_text_command_expire(void)
{
    struct timespec now;
    if (cs_text_command.marker && (clock_gettime(CLOCK_MONOTONIC, &now) ||
        now.tv_sec > cs_text_command.expiry.tv_sec || (now.tv_sec == cs_text_command.expiry.tv_sec &&
        now.tv_nsec >= cs_text_command.expiry.tv_nsec))) cs_text_command.marker = 0;
    return cs_text_command.marker != 0;
}

unsigned s2_touch_cs_world_context(void) { return atomic_load(&cs_packet_context); }
/* CAF is a Java gesture context. Native CS packet/picker guards retain their
 * zero-context contract; all guest identity reads stay on the owner thread. */
unsigned s2_touch_cs_ui_context(void) { return atomic_load(&cs_ui_context) | atomic_load(&cs_caf_context); }
unsigned s2_touch_cs_lot_context(void) { return atomic_load(&cs_lot_context); }
#ifdef S2_CS_CAMERA_REVIEW
static void cs_camera_cancel(void); /* pick_lock held */
static void cs_camera_forget_scope(void);
static int cs_camera_queue(float dx, float dy, float yaw, float zoom, float pitch, const float *pose);
static int cs_cam_px = -1, cs_cam_py = -1; /* game pixels for the scene hit, or -1 for the view centre */
unsigned s2_cs_tracked_mode(uint32_t owner);
#endif

int s2_touch_cs_modal_active(void) { return atomic_load(&cs_modal_active); }

/* Caller holds pick_lock. Complete the matching waiter only. A transition
 * may replace an unconsumed success with a miss. */
static void cs_finish_pick(unsigned serial, int result)
{
    if (!cs_touch.waiting || serial != pick_serial) return;
    pick_pending = 0;
    pick_done = serial;
    pick_result = result;
    pick_point = (uint64_t)(uint32_t)pick_y << 32 | (uint32_t)pick_x;
    pthread_cond_broadcast(&pick_ready);
}
#endif
static unsigned query_zero_logs, slider_reject_logs, pick_owner_context;
static unsigned target_logs;
/* Guest-owner-only QA switch. Keep editing tools on their original sampler. */
static int target_scan_sparse = 1;
int s2_touch_target_scan_mode(void) { return target_scan_sparse; }
void s2_touch_target_sampling(int enabled)
{
    extern void s2_cs_targets_reset_cost(void) __attribute__((weak));
    target_scan_sparse = enabled != 0;
    target_logs = 0;
    if (s2_cs_targets_reset_cost) s2_cs_targets_reset_cost();
}
static unsigned ui_target_logs, fling_logs;
static uint32_t pick_owner_root, pick_owner_hit;
enum { SLIDER_IDLE, SLIDER_QUEUED, SLIDER_STARTED, SLIDER_DONE, SLIDER_CANCELLED };
static unsigned slider_serial, slider_state;
static int slider_delta, slider_result, slider_before, slider_after;
static struct timespec slider_expiry;
static struct {
    uint64_t tool, size;
    unsigned context, epoch;
} rotate_request;
static uint32_t tool_handler;
static unsigned last_world_context;
static uint32_t town_camera, lot_camera, last_clamp_camera, last_clamp_vtable;
static uint32_t camera_view, camera_view_owner;
static _Atomic uint64_t shown_tool;
static _Atomic uint64_t shown_height_tool;
static _Atomic unsigned shown_fill_kind;
static _Atomic int shown_cost = -1;
static _Atomic uint32_t shown_object, preview_object;
static uint32_t shown_pointer, shown_vtable, tool_generation;
static _Atomic unsigned ui_command_kind, ui_command_started, camera_contact, camera_navigation_intent;
static _Atomic unsigned camera_hover_enabled = 1;
static _Atomic uint64_t camera_hover_queries;
static uint32_t ui_command_value, cas_editor_window;
static struct timespec ui_command_expiry;
static _Atomic unsigned cas_pan_epoch;

#ifdef VOID_HAS_CASTAWAY
static void cs_touch_transition(void)
{
    s2_touch_cancel_text(); /* atomic only; text producers take text_lock before pick_lock */
    atomic_fetch_add(&cas_pan_epoch, 1);
    atomic_store(&cs_packet_context, 0);
    atomic_store(&cs_ui_context, 0);
    atomic_store(&cs_caf_context, 0);
    cs_caf_owner = 0;
    cs_packet_world = (struct cs_packet_world){0};
    cs_packet.serial = 0;
#ifdef S2_CS_CAMERA_REVIEW
    cs_camera_cancel();
#endif
    cs_finish_pick(pick_serial, 0);
}

/* Surface/pause/size changes can occur on host threads. No guest reads. */
void s2_touch_cs_invalidate(void)
{
    pthread_mutex_lock(&pick_lock);
    cs_touch_transition();
    pthread_mutex_unlock(&pick_lock);
}

void s2_touch_cs_drop_marker(unsigned serial)
{
    pthread_mutex_lock(&pick_lock);
    if (pick_pending) cs_finish_pick(serial, 0);
    if (cs_text_command.marker == serial) cs_text_command.marker = 0;
#ifdef S2_CS_CAMERA_REVIEW
    if (serial == pick_serial) cs_camera_cancel();
#endif
    pthread_mutex_unlock(&pick_lock);
}
#endif
static _Atomic uint64_t shown_swipe;
static _Atomic unsigned shown_swipe_context, shown_swipe_epoch;
static _Atomic unsigned swipe_version;
static unsigned swipe_sequence;
static _Atomic int floor_button_used;
static unsigned cas_pan_seen_epoch;
static float cas_pan_y;
static int cas_pan_selected;
static struct { float dx, dy, radians, zoom, pitch; unsigned epoch, context; uint64_t size; int absolute; float pose[6]; } camera_request;
static struct { int x, y, amount, info; unsigned context, epoch; uint64_t size, owner; } catalog_request;
static const char *touch_type(uint32_t object);

static void ui_command_expire(void)
{
    struct timespec now;
    if (ui_command_kind && (clock_gettime(CLOCK_MONOTONIC, &now) ||
        (now.tv_sec > ui_command_expiry.tv_sec ||
         (now.tv_sec == ui_command_expiry.tv_sec && now.tv_nsec >= ui_command_expiry.tv_nsec)))) {
        ui_command_kind = 0;
        pick_pending = 0;
        if (!++pick_serial) ++pick_serial;
    }
}

void s2_touch_reset_cas_pan(void)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) { s2_touch_cs_invalidate(); return; }
#endif
    s2_touch_cancel_text();
    atomic_fetch_add(&cas_pan_epoch, 1);
    pthread_mutex_lock(&pick_lock);
    if (ui_command_kind == S2_UI_CAS_PAN) {
        ui_command_kind = 0;
        pick_pending = 0;
        if (!++pick_serial) ++pick_serial;
    }
    pthread_mutex_unlock(&pick_lock);
}

unsigned s2_touch_layout_epoch(void) { return atomic_load(&cas_pan_epoch); }
uint64_t s2_touch_swipe_feedback(void)
{
    unsigned version = atomic_load(&swipe_version);
    if (version & 1) return 0;
    uint64_t receipt = atomic_load(&shown_swipe);
    return (atomic_load(&shown_swipe_context) & ~S2_TOUCH_FOCUSED_TEXT) == (s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT) &&
        atomic_load(&shown_swipe_epoch) == s2_touch_layout_epoch() && atomic_load(&swipe_version) == version ? receipt : 0;
}

void s2_touch_camera_contact(int active) { atomic_store(&camera_contact, active != 0); }
void s2_touch_camera_pointer_intent(void) { atomic_store(&camera_navigation_intent, 0); }

void s2_touch_note_floor_button(void) { atomic_store(&floor_button_used, 1); }
int s2_touch_floor_button_used(void) { return atomic_load(&floor_button_used); }

void s2_touch_camera_hover_enable(int enabled)
{
    atomic_store(&camera_hover_enabled, enabled != 0);
    void_log("[camera-hover] %s queries %llu contact %u pending %u started %u intent %u", enabled ? "on" : "off",
        (unsigned long long)atomic_load(&camera_hover_queries), atomic_load(&camera_contact),
        atomic_load(&ui_command_kind), atomic_load(&ui_command_started), atomic_load(&camera_navigation_intent));
}

int s2_touch_camera_hover_active(void)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) return 0;
#endif
    if (!atomic_load(&camera_hover_enabled)) return 0;
    int active = atomic_load(&camera_contact) || atomic_load(&ui_command_kind) == S2_UI_CAMERA ||
        atomic_load(&ui_command_started) == S2_UI_CAMERA || atomic_load(&camera_navigation_intent);
    if (active) atomic_fetch_add(&camera_hover_queries, 1);
    return active;
}

static int touch_layout_matches(unsigned context, uint64_t size, unsigned epoch)
{
    int w, h;
    void_input_screen_size(&w, &h);
    return w > 0 && h > 0 && size == ((uint64_t)(uint32_t)h << 32 | (uint32_t)w) &&
        s2_touch_context() == context && s2_touch_layout_epoch() == epoch;
}

static void cas_pan_sync(void)
{
    unsigned epoch = atomic_load(&cas_pan_epoch);
    if (cas_pan_seen_epoch != epoch) {
        cas_pan_seen_epoch = epoch;
        cas_editor_window = 0;
        cas_pan_y = 0;
        cas_pan_selected = 0;
    }
}

static int cas_editor_ready(uint32_t editor, int idle, int *height)
{
    if ((s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT) != S2_TOUCH_CAS ||
        !win_manager || win_manager_thread != void_thread_id() || !void_vm_readable(win_manager, 0x48) ||
        !editor || !void_vm_readable(editor, 0xEC) || MEM32(editor) != 0xA0DDB6E8u ||
        strcmp(touch_type(editor), ".?AVcTSUISimEditor@@") || !(MEM32(editor + 0xE8) & 1)) return 0;
    uint32_t root = MEM32(win_manager + 0x44);
    if (!root || !void_vm_readable(root, 0xEC) || MEM32(editor + 0x58) != root ||
        MEM32(root + 0x58) || MEM32(root + 0x24) || MEM32(root + 0x28) ||
        MEM32(root + 0x2C) < 800 || MEM32(root + 0x2C) > 8192 ||
        !MEM32(root + 0x30) || MEM32(root + 0x30) > 8192 ||
        MEM32(editor + 0xC8) || MEM32(editor + 0xD0) != 800 ||
        (int)MEM32(editor + 0xCC) < -600 || (int)MEM32(editor + 0xCC) > 8192 ||
        (int)MEM32(editor + 0xD4) != (int)MEM32(editor + 0xCC) + 600) return 0;
    *height = (int)MEM32(root + 0x30);
    return !idle || (!MEM32(win_manager + 0x34) &&
        !(void_input_key_state(1) & 0x8000) && !(void_input_key_state(2) & 0x8000) &&
        !(void_input_key_state(4) & 0x8000));
}

static void cas_pan_move(uint32_t editor, int height)
{
    if (height >= 600) return;
    if (!cas_pan_selected) cas_pan_y = (float)(height - 600);
    if (cas_pan_y < height - 600) cas_pan_y = (float)(height - 600);
    if (cas_pan_y > 0) cas_pan_y = 0;
    int y = (int)(cas_pan_y - 0.5f);
    if ((int)MEM32(editor + 0xC8) || (int)MEM32(editor + 0xCC) != y) {
        uint32_t args[2] = { 0, (uint32_t)y };
        void_call_guest_this(0xA0930F79u, editor, 2, args);
    }
}

void s2_cas_layout(uint32_t editor, int cs) __attribute__((weak));
void sub_A05E01E5_lifted(void);
void sub_A05E01E5(void)
{
    uint32_t self = g_ecx;
    sub_A05E01E5_lifted();
    void_regs saved;
    void_regs_save(&saved);
    if (s2_cas_layout) s2_cas_layout(self, 0);
    cas_pan_sync();
    int height;
    /* Keep the chosen native geometry during drags; only new pan commands need idle input. */
    if (cas_editor_ready(self, 0, &height)) {
        if (cas_editor_window && cas_editor_window != self) { cas_pan_y = 0; cas_pan_selected = 0; }
        cas_editor_window = self;
        cas_pan_move(self, height);
    }
    void_regs_load(&saved);
}

int s2_touch_ui_command(unsigned kind, uint32_t value)
{
#ifdef VOID_HAS_CASTAWAY
    int cs = s2_is_castaway();
    if (cs && kind == CS_TARGET_COMMAND && !s2_cs_targets_owner) return 0;
    if (cs && kind == S2_UI_CHEAT && !s2_cheats_owner) return 0;
    if (cs && kind == S2_UI_SCALE && (!s2_ui_scale_apply || value < 100 || value > 300)) return 0;
    if (cs && kind != S2_UI_TEXT_READ && kind != S2_UI_TEXT_WRITE && kind != S2_UI_CHEAT && kind != S2_UI_SCALE && kind != CS_TARGET_COMMAND) return 0;
#endif
    struct timespec expiry;
    if (clock_gettime(CLOCK_MONOTONIC, &expiry)) return 0;
    /* Settings and cancellation tolerate a long game frame; their owner snapshots reject stale UI. */
    if (kind == S2_UI_SCALE || kind == S2_UI_CLEAR_CATALOG) expiry.tv_sec += 2;
    else expiry.tv_nsec += 500000000;
    if (expiry.tv_nsec >= 1000000000) { ++expiry.tv_sec; expiry.tv_nsec -= 1000000000; }
#ifdef VOID_HAS_CASTAWAY
    if (cs) {
        int accepted = 0;
        pthread_mutex_lock(&pick_lock);
        if (cs_touch.root && !cs_touch.waiting && !cs_touch.running && !cs_text_running &&
            !cs_text_command_expire() && !cs_packet.serial && !s2_cs_drag_busy() &&
            !(void_audio_pause_state() & 1u) && !(s2_touch_context() & ~S2_TOUCH_MODAL)) {
            unsigned serial = pick_serial + 1;
            if (!serial) ++serial;
            if ((accepted = void_input_touch_barrier(serial))) {
                pick_serial = serial;
                cs_text_command.marker = serial; cs_text_command.request = value;
                cs_text_command.kind = kind; cs_text_command.expiry = expiry;
            }
        }
        pthread_mutex_unlock(&pick_lock);
        return accepted;
    }
#endif
    float delta = 0;
    if (kind == S2_UI_SCALE) {
        if (value < 100 || value > 300) return 0;
    } else if (kind == S2_UI_CAS_PAN) {
        memcpy(&delta, &value, 4);
        if (!isfinite(delta) || delta < -1 || delta > 1 || !delta ||
            (s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT) != S2_TOUCH_CAS) return 0;
    } else if (kind == S2_UI_CLEAR_CATALOG) {
        value = s2_catalog_clear_request();
        if (!value) return 0;
    } else if (kind != S2_UI_TEXT_READ && kind != S2_UI_TEXT_WRITE && kind != S2_UI_CHEAT) return 0;
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    if (slider_state == SLIDER_QUEUED || slider_state == SLIDER_STARTED || ui_command_started ||
        ui_command_kind >= S2_UI_TEXT_READ ||
        (kind >= S2_UI_TEXT_READ && ui_command_kind) ||
        (kind == S2_UI_CAS_PAN && ui_command_kind == S2_UI_SCALE)) {
        pthread_mutex_unlock(&pick_lock);
        return 0;
    }
    if (kind == S2_UI_CAS_PAN && ui_command_kind == S2_UI_CAS_PAN) {
        float previous;
        memcpy(&previous, &ui_command_value, 4);
        delta += previous;
        if (delta < -1) delta = -1;
        if (delta > 1) delta = 1;
        memcpy(&value, &delta, 4);
    }
    unsigned serial = pick_serial + 1;
    if (!serial) ++serial;
    int accepted = void_input_touch_barrier(serial);
    if (accepted) {
        pick_serial = serial;
        pick_pending = 1;
        pick_diagnostic = 0;
        ui_command_kind = kind;
        ui_command_value = value;
        ui_command_expiry = expiry;
    }
    pthread_mutex_unlock(&pick_lock);
    return accepted;
}

static int touch_camera_queue(float dx, float dy, float radians, float zoom, float pitch)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) {
#ifdef S2_CS_CAMERA_REVIEW
#ifdef VOID_ANDROID_APP
        /* Java sends the Base radian tilt. The CS field is a 0..1 parameter. */
        pitch *= 0.318309886f;
#endif
        return cs_camera_queue(dx, dy, radians, zoom, pitch, NULL);
#else
        return 0;
#endif
    }
#endif
    unsigned context = s2_touch_context();
    unsigned mode = context & ~S2_TOUCH_FOCUSED_TEXT;
    if (!isfinite(dx) || !isfinite(dy) || !isfinite(radians) || !isfinite(zoom) || !isfinite(pitch) || __builtin_fabsf(zoom) > 1 ||
        __builtin_fabsf(pitch) > 1.570797f ||
        __builtin_fabsf(dx) > 1 || __builtin_fabsf(dy) > 1 || __builtin_fabsf(radians) > 3.141593f ||
        (!dx && !dy && !radians && !zoom && !pitch) || (mode != S2_TOUCH_TOWN && mode != S2_TOUCH_LIVE &&
        mode != S2_TOUCH_BUY && mode != S2_TOUCH_BUILD)) return 0;
    struct timespec expiry;
    if (clock_gettime(CLOCK_MONOTONIC, &expiry)) return 0;
    expiry.tv_nsec += 500000000;
    if (expiry.tv_nsec >= 1000000000) { ++expiry.tv_sec; expiry.tv_nsec -= 1000000000; }
    int w, h;
    void_input_screen_size(&w, &h);
    if (w <= 0 || h <= 0) return 0;
    unsigned epoch = s2_touch_layout_epoch();
    uint64_t size = (uint64_t)(uint32_t)h << 32 | (uint32_t)w;
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    int accepted = 0;
    /* The running camera owns a copy; the pending slot retains the next MOVE. */
    if ((!ui_command_started || ui_command_started == S2_UI_CAMERA) && slider_state != SLIDER_QUEUED && slider_state != SLIDER_STARTED &&
        (!pick_pending || ui_command_kind == S2_UI_CAMERA)) {
        unsigned serial = pick_serial + 1;
        if (!serial) ++serial;
        accepted = void_input_touch_barrier(serial);
        if (accepted) {
            if (ui_command_kind != S2_UI_CAMERA || camera_request.epoch != epoch || camera_request.size != size ||
                (camera_request.context & ~S2_TOUCH_FOCUSED_TEXT) != mode || camera_request.absolute)
                memset(&camera_request, 0, sizeof camera_request);
            camera_request.dx = __builtin_fmaxf(-1, __builtin_fminf(1, camera_request.dx + dx));
            camera_request.dy = __builtin_fmaxf(-1, __builtin_fminf(1, camera_request.dy + dy));
            camera_request.radians = __builtin_fmaxf(-3.141593f, __builtin_fminf(3.141593f, camera_request.radians + radians));
            camera_request.zoom = __builtin_fmaxf(-1, __builtin_fminf(1, camera_request.zoom + zoom));
            camera_request.pitch = __builtin_fmaxf(-1.570796327f, __builtin_fminf(1.570796327f, camera_request.pitch + pitch));
            camera_request.epoch = epoch; camera_request.size = size;
            camera_request.context = context;
            pick_serial = serial; pick_pending = 1; pick_diagnostic = 0;
            ui_command_kind = S2_UI_CAMERA; ui_command_value = 0; ui_command_expiry = expiry;
            /* Camera-generated hover records can outlive the finger and the owner command. */
            atomic_store(&camera_navigation_intent, 1);
        }
    }
    pthread_mutex_unlock(&pick_lock);
    return accepted;
}

int s2_touch_camera(float dx, float dy, float radians, float zoom, float pitch)
{
    return touch_camera_queue(dx, dy, radians, zoom, pitch);
}

int s2_touch_pan(float from_x, float from_y, float to_x, float to_y)
{
    if (!isfinite(from_x) || !isfinite(from_y) || !isfinite(to_x) || !isfinite(to_y) ||
        from_x < 0 || from_x > 1 || from_y < 0 || from_y > 1 || to_x < 0 || to_x > 1 || to_y < 0 || to_y > 1) return 0;
#ifdef S2_CS_CAMERA_REVIEW
    if (s2_is_castaway()) {
        int w, h;
        void_input_screen_size(&w, &h);
        if (w > 0 && h > 0) {
            cs_cam_px = (int)(to_x * (float)(w - 1));
            cs_cam_py = (int)(to_y * (float)(h - 1));
        }
    }
#endif
    return touch_camera_queue(to_x - from_x, to_y - from_y, 0, 0, 0);
}

/* Benchmarks (script camset): put the town or lot camera at an absolute pose,
 * target x y z, yaw, distance and pitch as camget logs them, through the same
 * queue and owner checks as a touch gesture. */
int s2_touch_camera_pose(const float pose[6])
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) {
#ifdef S2_CS_CAMERA_REVIEW
        return cs_camera_queue(0, 0, 0, 0, 0, pose);
#else
        return 0;
#endif
    }
#endif
    unsigned context = s2_touch_context();
    for (int i = 0; i < 6; ++i) if (!isfinite(pose[i])) return 0;
    if (pose[4] <= 0 || pose[4] > 10000 || (context != S2_TOUCH_TOWN && context != S2_TOUCH_LIVE &&
        context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD)) return 0;
    struct timespec expiry;
    if (clock_gettime(CLOCK_MONOTONIC, &expiry)) return 0;
    expiry.tv_sec += 2;
    int w, h;
    void_input_screen_size(&w, &h);
    if (w <= 0 || h <= 0) return 0;
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    int accepted = 0;
    if (!ui_command_started && slider_state != SLIDER_QUEUED && slider_state != SLIDER_STARTED && !pick_pending) {
        unsigned serial = pick_serial + 1;
        if (!serial) ++serial;
        accepted = void_input_touch_barrier(serial);
        if (accepted) {
            memset(&camera_request, 0, sizeof camera_request);
            camera_request.absolute = 1;
            memcpy(camera_request.pose, pose, sizeof camera_request.pose);
            camera_request.epoch = s2_touch_layout_epoch();
            camera_request.size = (uint64_t)(uint32_t)h << 32 | (uint32_t)w;
            camera_request.context = context;
            pick_serial = serial; pick_pending = 1; pick_diagnostic = 0;
            ui_command_kind = S2_UI_CAMERA; ui_command_value = 0; ui_command_expiry = expiry;
            atomic_store(&camera_navigation_intent, 1);
        }
    }
    pthread_mutex_unlock(&pick_lock);
    return accepted;
}

static int touch_catalog_queue(int x, int y, int amount, unsigned context, uint64_t size, unsigned epoch, int info, uint64_t owner)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) return 0;
#endif
    if (info < 0 || info > 3 || amount < -8 || amount > (info == 2 ? 9 : 8) || !touch_layout_matches(context, size, epoch) ||
        (info == 3 && (!owner || !context || (context & S2_TOUCH_LOADING))) ||
        (info != 3 && context != S2_TOUCH_CAS && !(context == (S2_TOUCH_CAS | S2_TOUCH_FOCUSED_TEXT) && !info) &&
        context != S2_TOUCH_LIVE && context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD && context != S2_TOUCH_TOWN &&
        !(context == S2_TOUCH_CHOOSER && !info)) || (info == 2 && context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) ||
        x < 0 || y < 0 || (unsigned)x >= (uint32_t)size || (unsigned)y >= (uint32_t)(size >> 32)) return 0;
    struct timespec expiry;
    if (clock_gettime(CLOCK_MONOTONIC, &expiry)) return 0;
    expiry.tv_nsec += 500000000;
    if (expiry.tv_nsec >= 1000000000) { ++expiry.tv_sec; expiry.tv_nsec -= 1000000000; }
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    int accepted = 0;
    if (!ui_command_started && slider_state != SLIDER_QUEUED && slider_state != SLIDER_STARTED &&
        (!pick_pending || (ui_command_kind == S2_UI_CATALOG && (info == 0 || info == 3) && catalog_request.info == info &&
        catalog_request.owner == owner &&
        catalog_request.context == context && catalog_request.size == size && catalog_request.epoch == epoch &&
        catalog_request.x == x && catalog_request.y == y))) {
        unsigned serial = pick_serial + 1;
        if (!serial) ++serial;
        accepted = void_input_touch_barrier(serial);
        if (accepted) {
            if ((info == 0 || info == 3) && ui_command_kind == S2_UI_CATALOG) amount += catalog_request.amount;
            if (info != 2 && amount < -8) amount = -8;
            if (info != 2 && amount > 8) amount = 8;
            catalog_request.x = x; catalog_request.y = y; catalog_request.amount = amount;
            catalog_request.info = info;
            catalog_request.context = context; catalog_request.size = size; catalog_request.epoch = epoch;
            catalog_request.owner = owner;
            pick_serial = serial; pick_pending = 1; pick_diagnostic = 0;
            ui_command_kind = S2_UI_CATALOG; ui_command_value = 0; ui_command_expiry = expiry;
        }
    }
    pthread_mutex_unlock(&pick_lock);
    return accepted;
}

int s2_touch_scroll(int x, int y, int amount, unsigned context, uint64_t size, unsigned epoch)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) return cs_menu_queue(x, y, amount, context, size, epoch);
#endif
    return amount && touch_catalog_queue(x, y, amount, context, size, epoch, 0, 0);
}

int s2_touch_fling(int x, int y, int amount, unsigned context, uint64_t size, unsigned epoch, uint64_t owner)
{
    return amount && touch_catalog_queue(x, y, amount, context, size, epoch, 3, owner);
}

uint64_t s2_touch_scroll_owner(void)
{
    pthread_mutex_lock(&pick_lock);
    uint64_t owner = pick_done == pick_serial ? (uint64_t)pick_owner_root << 32 | pick_owner_hit : 0;
    pthread_mutex_unlock(&pick_lock);
    return owner;
}

void s2_touch_cancel_fling(void)
{
    pthread_mutex_lock(&pick_lock);
    if (ui_command_kind == S2_UI_CATALOG && catalog_request.info == 3) {
        ui_command_kind = 0; pick_pending = 0;
        if (!++pick_serial) ++pick_serial;
        pthread_cond_broadcast(&pick_ready);
    }
    pthread_mutex_unlock(&pick_lock);
}

int s2_touch_catalog_info(int x, int y, unsigned context, uint64_t size, unsigned epoch)
{
#ifdef VOID_HAS_CASTAWAY
    /* Both catalog kinds use the CS owner FIFO; a hold never clicks a cell. */
    if (s2_is_castaway()) {
        pthread_mutex_lock(&pick_lock);
        /* The owner has already consumed its offer while running info. */
        if (cs_text_running) { pthread_mutex_unlock(&pick_lock); return 0; }
        int reward = cs_reward_offer.thumbnail && cs_reward_offer.x == x && cs_reward_offer.y == y &&
            cs_reward_offer.epoch == epoch && cs_reward_offer.size == size;
        int ordinary = cs_catalog_offer.thumbnail && cs_catalog_offer.x == x && cs_catalog_offer.y == y &&
            cs_catalog_offer.epoch == epoch && cs_catalog_offer.size == size && cs_catalog_context == context;
        int queued = 0;
        if ((reward || ordinary) && !cs_touch.waiting && !cs_touch.running && !cs_text_command_expire()) {
            struct timespec expiry;
            clock_gettime(CLOCK_MONOTONIC, &expiry);
            expiry.tv_sec += 2;
            unsigned serial = pick_serial + 1;
            if (!serial) ++serial;
            if (void_input_touch_barrier(serial)) {
                pick_serial = serial; cs_text_command.marker = serial;
                cs_text_command.kind = reward ? CS_REWARD_INFO_COMMAND : CS_CATALOG_INFO_COMMAND;
                cs_text_command.expiry = expiry; queued = 1;
            }
        }
        pthread_mutex_unlock(&pick_lock);
        return queued;
    }
#endif
    return touch_catalog_queue(x, y, 0, context, size, epoch, 1, 0);
}

int s2_touch_tool_menu(int action, unsigned context, uint64_t size, unsigned epoch)
{
    return action >= 0 && action < 9 && touch_catalog_queue(0, 0, action + 1, context, size, epoch, 2, 0);
}

static void touch_camera_capture(uint32_t self)
{
    if (!self || !void_vm_readable(self, 0x458)) return;
    if (self != last_clamp_camera || MEM32(self) != last_clamp_vtable) {
        last_clamp_camera = self; last_clamp_vtable = MEM32(self);
        const char *type = touch_type(self);
        if (!strcmp(type, ".?AVcCameraNeighborhood@nTSSG@@")) town_camera = self;
        if (!strcmp(type, ".?AVcCameraLive@nTSSG@@") || !strcmp(type, ".?AVcCameraBuild@nTSSG@@")) lot_camera = self;
    }
}

void sub_A0B46E90_lifted(void);
void sub_A0B46E90(void)
{
    uint32_t self = g_ecx;
    sub_A0B46E90_lifted();
    touch_camera_capture(self);
}

/* A window resize may detach the scene without reconstructing its camera. */
void sub_A0B4C1B0_lifted(void);
void sub_A0B4C1B0(void)
{
    uint32_t self = g_ecx;
    uint32_t view = void_vm_readable(g_esp + 8, 4) ? MEM32(g_esp + 8) : 0;
    sub_A0B4C1B0_lifted();
    if (self >= 0x454) {
        touch_camera_capture(self - 0x454);
        camera_view_owner = self - 0x454;
        camera_view = view;
    }
}

/* Capture cameras at construction: initial touch must not wait for a zoom/clamp call. */
void sub_A03582A0_lifted(void);
void sub_A03582A0(void) { s2_camera_hud_reset(g_ecx); sub_A03582A0_lifted(); lot_camera = g_eax; }
void sub_A035A1B0_lifted(void);
void sub_A035A1B0(void) { sub_A035A1B0_lifted(); lot_camera = g_eax; }
void sub_A035AB10_lifted(void);
void sub_A035AB10(void) { sub_A035AB10_lifted(); town_camera = g_eax; }

void s2_touch_reset_camera(void)
{
    s2_touch_camera_pointer_intent();
    town_camera = lot_camera = last_clamp_camera = last_clamp_vtable = 0;
    camera_view = camera_view_owner = 0;
}

uint64_t s2_touch_tool_token(void) { return atomic_load(&shown_tool); }
int s2_touch_tool(void) { return (int)(uint32_t)s2_touch_tool_token(); }
int s2_touch_fill_kind(void) { return (int)atomic_load(&shown_fill_kind); }
int s2_touch_object_cost(void) { return atomic_load(&shown_cost); }

#ifdef __APPLE__
static _Atomic int inv_tool_holding = -1; /* -1 = unknown, 0 = empty, 1 = holding object */
int s2_ios_inv_tool_holding(void) { return atomic_load(&inv_tool_holding); }
static _Atomic int town_tool_subkind = 0; /* 0 = none, 1 = PlaceNewLot/PlaceLotFromInventory, 2 = MoveLot */
int s2_ios_town_tool_subkind(void) { return atomic_load(&town_tool_subkind); }
static _Atomic int unlisted_build_tool = 0; /* 1 when an unlisted cTSUserTool* is active in Buy/Build */
int s2_ios_unlisted_build_tool(void) { return atomic_load(&unlisted_build_tool); }
static _Atomic int build_tool_subkind = 0; /* 0 = drag/default, 1 = hover-to-place & click-to-place (CurvedPool/PoolCorner) */
int s2_ios_build_tool_subkind(void) { return atomic_load(&build_tool_subkind); }
static _Atomic int focused_text_editable = 0; /* 1 when focused Sims 2 window is an editable text box */
int s2_ios_focused_text_editable(void) { return atomic_load(&focused_text_editable); }
#endif

static void touch_tool_clear(void)
{
    shown_pointer = shown_vtable = 0;
    atomic_store(&shown_tool, 0);
    atomic_store(&shown_height_tool, 0);
    atomic_store(&shown_fill_kind, 0);
    atomic_store(&shown_cost, -1);
    atomic_store(&shown_object, 0);atomic_store(&preview_object, 0);
#ifdef __APPLE__
    atomic_store(&inv_tool_holding, -1);
    atomic_store(&town_tool_subkind, 0);
    atomic_store(&unlisted_build_tool, 0);
    atomic_store(&build_tool_subkind, 0);
#endif
}

/* One publisher for both games. Base still writes the atomics inline; Castaway
 * calls this so a tool/vtable change and a held-object change each bump the
 * generation the same way. */
static uint32_t sample_tool, sample_vt, sample_object;

void s2_touch_publish_sample(uint32_t tool, uint32_t vt, uint32_t object, int kind, int height, int cost, int fill)
{
    if (kind <= 0) {
        if (sample_tool || sample_vt || sample_object || atomic_load(&shown_tool)) {
            sample_tool = sample_vt = sample_object = 0;
            touch_tool_clear();
        }
        return;
    }
    if (tool != sample_tool || vt != sample_vt) {
        sample_tool = tool; sample_vt = vt;
        if (!++tool_generation) ++tool_generation;
    }
    if (object != sample_object) {
        sample_object = object;
        atomic_store(&preview_object, 0);
        if (!++tool_generation) ++tool_generation;
    }
    atomic_store(&shown_object, object);
    atomic_store(&shown_tool, (uint64_t)tool_generation << 32 | (unsigned)kind);
    atomic_store(&shown_height_tool, height ? atomic_load(&shown_tool) : 0);
    atomic_store(&shown_fill_kind, (unsigned)fill);
    atomic_store(&shown_cost, cost);
}

void sub_A076C5EB_lifted(void);
void sub_A076C5EB(void)
{
    uint32_t self = g_ecx;
    sub_A076C5EB_lifted();
    if (g_eax & 0xFF) { tool_handler = self; touch_tool_clear(); }
}

void sub_A076CABE_lifted(void);
void sub_A076CABE(void)
{
    if (tool_handler == g_ecx) { tool_handler = 0; touch_tool_clear(); }
    sub_A076CABE_lifted();
}

/* MSVC CompleteObjectLocator names describe real widget/proc types. */
static const char *touch_type(uint32_t object)
{
    if (!object || !void_vm_readable(object, 4)) return "";
    uint32_t vtable = MEM32(object);
    if (vtable < 4 || !void_vm_readable(vtable - 4, 4)) return "";
    uint32_t locator = MEM32(vtable - 4);
    if (!locator || !void_vm_readable(locator, 16)) return "";
    uint32_t descriptor = MEM32(locator + 12);
    if (descriptor > UINT32_MAX - 8 || !void_vm_readable(descriptor + 8, 128)) return "";
    const char *name = (const char *)GPTR(descriptor + 8);
    return memchr(name, 0, 128) ? name : "";
}

static float touch_float(uint32_t address)
{
    float value;
    memcpy(&value, GPTR(address), sizeof value);
    return value;
}

int s2_touch_camera_projection(float projection[3])
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) return 0;
#endif
    unsigned context=s2_touch_context();uint32_t camera=context==S2_TOUCH_TOWN?town_camera:lot_camera;
    if ((context!=S2_TOUCH_TOWN&&context!=S2_TOUCH_LIVE&&context!=S2_TOUCH_BUY&&context!=S2_TOUCH_BUILD) ||
        !camera||!void_vm_readable(camera,0x458))return 0;
    float near=touch_float(camera+0xFC),far=touch_float(camera+0x118),fov=touch_float(camera+0x134);
    if(!isfinite(near)||!isfinite(far)||!isfinite(fov)||near<=0||far<=near||fov<=0||fov>=3.141593f)return 0;
    projection[0]=near;projection[1]=far;projection[2]=fov;return 1;
}

static int touch_camera_basis(uint32_t camera, float distance, float eye[3], float matrix[9])
{
    uint32_t scratch = g_esp - 96;
    if (!void_vm_writable(scratch, 96)) return 0;
    uint32_t distance_bits;
    memcpy(&distance_bits, &distance, 4);
    uint32_t args[4] = { scratch, scratch + 16, distance_bits, 1 };
    g_esp = scratch;
    /* The native camera owns zoom-preset tilt, orbit offsets and the extra rotation. */
    void_call_guest_this(0xA0B4CEC0u, camera, 4, args);
    uint32_t matrix_args[2] = { scratch + 32, scratch + 16 };
    void_call_guest(0xA01A77F0u, 2, matrix_args, 0);
    g_esp = scratch + 96;
    memcpy(eye, GPTR(scratch), 3 * sizeof(float));
    memcpy(matrix, GPTR(scratch + 32), 9 * sizeof(float));
    for (unsigned n = 0; n < 3; ++n) if (!isfinite(eye[n])) return 0;
    for (unsigned n = 0; n < 9; ++n) if (!isfinite(matrix[n])) return 0;
    return 1;
}

static int touch_camera_ground_delta(const float matrix[9], float fov, float distance,
                                     float dx, float dy, uint64_t size, float movement[2])
{
    float span = 2 * distance * tanf(fov * .5f);
    float aspect = (float)(uint32_t)size / (float)(uint32_t)(size >> 32);
    /* Use the ground-plane derivative at the center of the view. A ray through the finger changes scale with position and terrain. */
    float down = matrix[7] < -.20f ? matrix[7] : -.20f;
    for (unsigned k = 0; k < 2; ++k) {
        float forward = matrix[k * 3 + 1];
        float right = matrix[k * 3] - forward * matrix[6] / down;
        float up = matrix[k * 3 + 2] - forward * matrix[8] / down;
        movement[k] = span * (-dx * right + dy / aspect * up);
        if (!isfinite(movement[k])) return 0;
    }
    return 1;
}

static int touch_camera_translation(uint32_t camera, float distance, float dx, float dy, uint64_t size, float movement[2])
{
    float eye[3], matrix[9];
    return touch_camera_basis(camera, distance, eye, matrix) &&
        touch_camera_ground_delta(matrix, touch_float(camera + 0x134), distance, dx, dy, size, movement);
}

static int touch_camera_apply(float dx, float dy, float radians, float zoom, float pitch, unsigned epoch, uint64_t size)
{
    unsigned context = s2_touch_context();
    int town = context == S2_TOUCH_TOWN;
    if (!town && context != S2_TOUCH_LIVE && context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) return 0;
    s2_extender_camera_sensitivity(&radians, &pitch);
    uint32_t camera = town ? town_camera : lot_camera;
    if (!touch_layout_matches(context, size, epoch) || !camera || !void_vm_writable(camera, 0x458)) return 0;
    uint32_t table = MEM32(camera), setter;
    const char *type = touch_type(camera);
    if (town && table == 0xA0DBAABCu && !strcmp(type, ".?AVcCameraNeighborhood@nTSSG@@")) setter = 0xA035B8C0u;
    else if (!town && table == 0xA0DBA6FCu && !strcmp(type, ".?AVcCameraLive@nTSSG@@")) setter = 0xA0359AC0u;
    else if (!town && table == 0xA0DBA8F4u && !strcmp(type, ".?AVcCameraBuild@nTSSG@@")) setter = 0xA035A850u;
    else return 0;
    float angle = touch_float(camera + 196), distance = touch_float(camera + 224);
    float x = touch_float(camera + 364), y = touch_float(camera + 368), z = touch_float(camera + 372);
    if (!isfinite(angle) || __builtin_fabsf(angle) > 100 || !isfinite(distance) || distance <= 0 || distance > 10000 ||
        !isfinite(x) || !isfinite(y) || !isfinite(z)) return 0;
    if (zoom) {
        uint32_t levels = MEM32(camera + 0x70), end = MEM32(camera + 0x74);
        if (end <= levels || end - levels > 256 || (end - levels) % 4 || !void_vm_readable(levels, end - levels)) return 0;
        float maximum = touch_float(levels), minimum = touch_float(end - 4);
        if (!isfinite(minimum) || !isfinite(maximum) || minimum <= 0 || maximum < minimum) return 0;
        distance = __builtin_fmaxf(minimum, __builtin_fminf(maximum, distance * expf(-zoom)));
    }
    angle += radians;
    while (angle < 0) angle += 6.283185307f;
    while (angle >= 6.283185307f) angle -= 6.283185307f;
    float fov = touch_float(camera + 0x134);
    if (!isfinite(fov) || fov <= 0 || fov >= 3.141593f) return 0;
    float tilt=touch_float(camera+0x154);
    if(pitch&&(!isfinite(tilt)||tilt<0||tilt>3.141593f))return 0;
    if (dx || dy) {
        float movement[2];
        if (!touch_camera_translation(camera, distance, dx, dy, size, movement) ||
            !touch_layout_matches(context, size, epoch) || camera != (town ? town_camera : lot_camera) ||
            !void_vm_writable(camera, 0x458) || MEM32(camera) != table) return 0;
        float position[3] = { x + movement[0], y + movement[1], z };
        uint32_t scratch = g_esp - 16;
        if (!void_vm_writable(scratch, 12)) return 0;
        memcpy(GPTR(scratch), position, 12);
        MEM8(camera + 388) = 0;
        g_esp = scratch;
        void_call_guest_this(setter, camera, 1, &scratch);
        g_esp += 16;
    }
    memcpy(GPTR(camera + 196), &angle, 4);
    memcpy(GPTR(camera + 200), &angle, 4);
    MEM8(camera + 204) = 1;
    if (radians) MEM8(camera + 0x201) = 1;
    if (pitch) {
        tilt=__builtin_fmaxf(.017453293f,__builtin_fminf(1.553343034f,tilt+pitch));
        memcpy(GPTR(camera+0x150),&tilt,4);memcpy(GPTR(camera+0x154),&tilt,4);
        MEM8(camera+0x158)=1;
    }
    memset(GPTR(camera + 424), 0, 12);
    MEM32(camera + 508) = 0;
    if (zoom) {
        MEM8(camera + 0x200) = 1; /* Use continuous distance instead of the preset zoom index. */
        memcpy(GPTR(camera + 0x6C), &distance, 4);
        memcpy(GPTR(camera + 0xE0), &distance, 4);
        memcpy(GPTR(camera + 0xE4), &distance, 4);
        MEM8(camera + 0xE8) = 1;
    }
    return 1;
}


/* The absolute form of touch_camera_apply (script camset): the same camera
 * checks, setter and fields, with the pose's position, yaw, distance (clamped
 * to the camera's zoom range) and pitch (clamped as the tilt gesture is). */
static int touch_camera_pose_apply(const float *pose, unsigned epoch, uint64_t size)
{
    unsigned context = s2_touch_context();
    int town = context == S2_TOUCH_TOWN;
    if (!town && context != S2_TOUCH_LIVE && context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) return 0;
    uint32_t camera = town ? town_camera : lot_camera;
    if (!touch_layout_matches(context, size, epoch) || !camera || !void_vm_writable(camera, 0x458)) return 0;
    uint32_t table = MEM32(camera), setter;
    const char *type = touch_type(camera);
    if (town && table == 0xA0DBAABCu && !strcmp(type, ".?AVcCameraNeighborhood@nTSSG@@")) setter = 0xA035B8C0u;
    else if (!town && table == 0xA0DBA6FCu && !strcmp(type, ".?AVcCameraLive@nTSSG@@")) setter = 0xA0359AC0u;
    else if (!town && table == 0xA0DBA8F4u && !strcmp(type, ".?AVcCameraBuild@nTSSG@@")) setter = 0xA035A850u;
    else return 0;
    uint32_t levels = MEM32(camera + 0x70), end = MEM32(camera + 0x74);
    if (end <= levels || end - levels > 256 || (end - levels) % 4 || !void_vm_readable(levels, end - levels)) return 0;
    float maximum = touch_float(levels), minimum = touch_float(end - 4);
    if (!isfinite(minimum) || !isfinite(maximum) || minimum <= 0 || maximum < minimum) return 0;
    float distance = __builtin_fmaxf(minimum, __builtin_fminf(maximum, pose[4]));
    float angle = pose[3];
    while (angle < 0) angle += 6.283185307f;
    while (angle >= 6.283185307f) angle -= 6.283185307f;
    float tilt = __builtin_fmaxf(.017453293f, __builtin_fminf(1.553343034f, pose[5]));
    uint32_t scratch = g_esp - 16;
    if (!void_vm_writable(scratch, 12)) return 0;
    memcpy(GPTR(scratch), pose, 12);
    MEM8(camera + 388) = 0;
    g_esp = scratch;
    void_call_guest_this(setter, camera, 1, &scratch);
    g_esp += 16;
    memcpy(GPTR(camera + 196), &angle, 4);
    memcpy(GPTR(camera + 200), &angle, 4);
    MEM8(camera + 204) = 1;
    MEM8(camera + 0x201) = 1;
    memcpy(GPTR(camera + 0x150), &tilt, 4);
    memcpy(GPTR(camera + 0x154), &tilt, 4);
    MEM8(camera + 0x158) = 1;
    memset(GPTR(camera + 424), 0, 12);
    MEM32(camera + 508) = 0;
    MEM8(camera + 0x200) = 1;
    memcpy(GPTR(camera + 0x6C), &distance, 4);
    memcpy(GPTR(camera + 0xE0), &distance, 4);
    memcpy(GPTR(camera + 0xE4), &distance, 4);
    MEM8(camera + 0xE8) = 1;
    return 1;
}

/* Benchmarks (script camget): the current camera's pose in camset's order. */
void s2_touch_camera_log(void)
{
    void_machine_enter();
    unsigned context = s2_touch_context();
    uint32_t camera = context == S2_TOUCH_TOWN ? town_camera :
        context & (S2_TOUCH_LIVE | S2_TOUCH_BUY | S2_TOUCH_BUILD) ? lot_camera : 0;
    if (camera && void_vm_readable(camera, 0x458))
        void_log("[camera] context %X camset %.4f %.4f %.4f %.5f %.4f %.5f", context, (double)touch_float(camera + 364),
            (double)touch_float(camera + 368), (double)touch_float(camera + 372), (double)touch_float(camera + 196),
            (double)touch_float(camera + 224), (double)touch_float(camera + 0x154));
    else
        void_log("[camera] context %X: no town or lot camera", context);
    void_machine_leave();
}

static void touch_log_camera_value(uint32_t camera)
{
    const char *type = touch_type(camera);
    if (strcmp(type, ".?AVcCameraNeighborhood@nTSSG@@") && strcmp(type, ".?AVcCameraLive@nTSSG@@") &&
        strcmp(type, ".?AVcCameraBuild@nTSSG@@")) return;
    if (!void_vm_readable(camera, 0xE8)) return;
    uint32_t zooms = MEM32(camera + 0x70), zoom_end = MEM32(camera + 0x74);
    if (zoom_end <= zooms || zoom_end - zooms < 4 || zoom_end - zooms > 512 ||
        (zoom_end - zooms) % 4 || !void_vm_readable(zooms, zoom_end - zooms)) return;
    void_log("[touch] active-camera=%08X type=%s distance=%.6g target=%.6g clamp-max=%.6g clamp-min=%.6g levels=%u",
        camera, type, (double)touch_float(camera + 0xE0), (double)touch_float(camera + 0xE4),
        (double)touch_float(zooms), (double)touch_float(zoom_end - 4), (zoom_end - zooms) / 4);
    if (camera_view_owner == camera && camera_view && void_vm_readable(camera_view, 4))
        void_log("[touch] camera-view=%08X vtable=%08X type=%s", camera_view, MEM32(camera_view), touch_type(camera_view));
}

static void touch_log_camera(void)
{
    unsigned context = s2_touch_context();
    uint32_t direct = context & S2_TOUCH_TOWN ? town_camera :
        context & (S2_TOUCH_LIVE | S2_TOUCH_BUY | S2_TOUCH_BUILD) ? lot_camera : 0;
    if (direct) touch_log_camera_value(direct);
}

static int touch_text(uint32_t window)
{
    const char *type = touch_type(window);
    return !strcmp(type, ".?AVcGZWinTextEdit@@") || !strcmp(type, ".?AVcGZWinLineInput@@");
}

static int touch_tool_kind(const char *type)
{
    static const struct { const char *name; int kind; } known[] = {
        {"StandardAction", 1}, {"SelectSim", 1}, {"CameraBase", 1},
        {"CameraHandDrag", 1}, {"CameraMiddleClick", 1}, {"CameraRightClick", 1},
        {"Object", 2},
        /* Price tagging is a one-click world tool, not an object-placement preview.
         * Kind 2 sends Buy/Build taps to nativeTouchObjectPreview, which only
         * accepts cTSUserToolObject and silently rejects ObjectForSale.
         * Use the same move/down/up path as Eyedropper and ObjectDesign. */
        {"ObjectForSale", 6},
        {"Eyedropper", 6}, {"ObjectDesign", 6},
        {"Wall", 3}, {"FloorPattern", 3}, {"Wallpaper", 3}, {"DeckFoundation", 3},
        {"CurvedPool", 3}, {"Water", 3}, {"Roof", 3}, {"RoofAngle", 3}, {"RoofPattern", 3},
        {"Awning", 3}, {"ModularStairs", 3}, {"StairsRailing", 3}, {"GardenPlot", 3},
        {"Fireplace", 3}, {"Elevator", 3}, {"AutoRoof", 3},
        {"FloorElevation", 3}, {"FloorLevel", 3}, {"FloorVisibility", 3},
        {"TerrainBrush", 4}, {"TerrainPaint", 4}, {"TerrainSculpt", 4}, {"FlattenLot", 4},
        {"SledgeHammer", 5}, {"BulldozeLot", 5}, {"EvictFamily", 5}, {"MoveLotToCatalog", 5},
        {"PlaceNewLot", 7}, {"PlaceLotFromInventory", 7}, {"MoveLot", 7},
        {"InventoryObject", 8} /* The inventory Hand uses the game's pickup and drop panel. */
#ifdef __APPLE__
        , {"Pool", 3}, {"SwimmingPool", 3}, {"PoolCorner", 3}, {"PoolWall", 3},
        {"Fence", 3}, {"HalfWall", 3}, {"Stage", 3}, {"Foundation", 3},
        {"Stairs", 3}, {"Driveway", 3}, {"Pond", 3}, {"Greenhouse", 3}, {"Dormer", 3}
#endif
    };
    const char *prefix = ".?AVcTSUserTool";
    size_t length = strlen(prefix);
    if (strncmp(type, prefix, length)) return 0;
    type += length;
    for (unsigned i = 0; i < sizeof known / sizeof known[0]; ++i) {
        length = strlen(known[i].name);
        if (!strncmp(type, known[i].name, length) && !strcmp(type + length, "@@")) return known[i].kind;
    }
    return 0;
}

static int touch_cas_rotation_window(uint32_t window)
{
    /* Original CAS resource CB980E50 calls this ID the rotation window. */
    if (!void_vm_readable(window, 0xA4) ||
        MEM32(window + 0x10) != 0x4D097B6Du || strcmp(touch_type(window), ".?AVcGZWinFlatRect@@")) return 0;
    uint32_t head = MEM32(window + 0xA0);
    if (!head || !void_vm_readable(head, 4)) return 0;
    uint32_t node = MEM32(head);
    for (unsigned n = 0; node && node != head && n < 64 && void_vm_readable(node, 12); ++n) {
        if (!strcmp(touch_type(MEM32(node + 8)), ".?AVcTSUISimEditor@@")) return 1;
        node = MEM32(node);
    }
    return 0;
}

static int touch_cas_viewport(uint32_t window)
{
    return (s2_touch_context() & S2_TOUCH_CAS) && touch_cas_rotation_window(window);
}

static int touch_scene_ancestry(uint32_t window)
{
    for (unsigned depth = 0; window && depth < 16; ++depth) {
        if (!void_vm_readable(window, 0xEC)) return 1;
        if (window == scene_window || !strcmp(touch_type(window), ".?AVcTSWinSceneGraph@@") ||
            touch_cas_rotation_window(window)) return 1;
        window = MEM32(window + 0x58);
    }
    return window != 0;
}

static int touch_ui_button(uint32_t window)
{
    /* Rewards and other panels can outlive Live mode; the picked enabled button still owns input. */
    return void_vm_readable(window, 0xEC) &&
        MEM32(window) == 0xA0E53EECu && (MEM32(window + 0xE8) & 3) == 3 &&
        !strcmp(touch_type(window), ".?AVcGZWinBtn@@");
}

static int touch_live_hud_context(unsigned context)
{
    return context == S2_TOUCH_LIVE || (context == S2_TOUCH_BUY && s2_touch_rewards());
}

static int touch_live_hud_background(uint32_t window)
{
    /* The unfilled Live HUD container's rectangle extends over the visible lot. */
    if (!void_vm_readable(window, 0xEC) || MEM32(window) != 0xA0E54B18u || MEM32(window + 0x10)) return 0;
    uint32_t parent = MEM32(window + 0x58);
    return void_vm_readable(parent, 0xEC) && MEM32(parent) == 0xA0DE3704u && MEM32(parent + 0x10) == 0x77D986A1u;
}

/* The pick result of a tap on the unfilled Live HUD container, which TouchLayer pans like the lot. */
static int touch_pan_background(unsigned context, uint32_t manager, uint32_t root, uint32_t hit, int result)
{
    return touch_live_hud_context(context) && result == 1 && s2_touch_context() == context &&
        manager && manager == s2_touch_owner_manager() && void_vm_readable(manager, 0x48) &&
        MEM32(manager + 0x44) == root && !MEM32(manager + 0x34) && touch_live_hud_background(hit);
}

static int touch_empty_procs(uint32_t window)
{
    if (!window || !void_vm_readable(window, 0xA8) || MEM32(window + 0xA4)) return 0;
    uint32_t head = MEM32(window + 0xA0);
    return head && void_vm_readable(head, 8) && MEM32(head) == head && MEM32(head + 4) == head;
}

static int touch_town_callout(uint32_t window, uint32_t root)
{
    if (s2_touch_context() != S2_TOUCH_TOWN || !root || !win_manager || !void_vm_readable(win_manager, 0x48) ||
        MEM32(win_manager + 0x44) != root || !window || !void_vm_readable(window, 0xEC) ||
        MEM32(window) != 0xA0E89208u || MEM32(window + 0x10) != 0x2AAB8CC1u ||
        strcmp(touch_type(window), ".?AVcTSWinMultiIconCalloutBox@@")) return 0;
    uint32_t parent = MEM32(window + 0x58);
    if (!parent || !void_vm_readable(parent, 0xEC) || MEM32(parent) != 0xA0DE3704u ||
        MEM32(parent + 0x10) != 0xC9615A3Fu || MEM32(parent + 0x58) != root ||
        strcmp(touch_type(parent), ".?AVcTSWinGenTransp@@") || !touch_empty_procs(window) || !touch_empty_procs(parent)) return 0;
    uint32_t table = MEM32(window);
    if (!void_vm_readable(table, 0x284) || MEM32(table + 0x280) != 0xA0147110u) return 0;
    /* Only the picked label has no mouse handlers; its parent/children stay UI. */
    for (unsigned offset = 0x26C; offset <= 0x27C; offset += 4)
        if (MEM32(table + offset) != 0xA01474A0u) return 0;
    return 1;
}

static int touch_grid_proc(uint32_t proc)
{
    return proc && void_vm_readable(proc, 0x58) && !strncmp(touch_type(proc), ".?AVcTS", 7) &&
        void_vm_readable(MEM32(proc), 0x6C) && MEM32(MEM32(proc) + 0x68) == 0xA07479F0u;
}

static uint32_t touch_bound_catalog_proc(uint32_t window)
{
    unsigned context = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    uint32_t manager = s2_touch_owner_manager();
#ifdef __APPLE__
    int bad_context = (context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD && context != S2_TOUCH_TOWN && context != S2_TOUCH_LIVE);
#else
    int bad_context = (context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD && context != S2_TOUCH_TOWN);
#endif
    if (bad_context || !manager ||
        !void_vm_readable(window, 0x130) || MEM32(window + 4) != manager) return 0;
    uint32_t table = MEM32(window), interface = MEM32(window + 0xF8);
    if (!((table == 0xA0E54498u && interface == 0xA0E54754u) ||
          (table == 0xA0DE3704u && interface == 0xA0DE39C0u))) return 0;
    /* A0939392 binds the Gen delegate at +12C; +A0 only lists auxiliary routers. */
    uint32_t proc = MEM32(window + 0x12C);
    if (proc && void_vm_readable(proc, 0x44) && MEM32(proc) == 0xA0E023D0u && MEM32(proc + 8) == window)
        return proc;
    return touch_grid_proc(proc) && MEM32(proc + 0x54) == window ? proc : 0;
}

static uint32_t touch_town_catalog_proc(uint32_t window)
{
    uint32_t manager = s2_touch_owner_manager();
    if (s2_touch_context() != S2_TOUCH_TOWN || !manager || !void_vm_readable(window, 0x130) ||
        MEM32(window) != 0xA0DE3704u || MEM32(window + 4) != manager || !(MEM32(window + 0xE8) & 1)) return 0;
    uint32_t delegate = MEM32(window + 0x12C), interface, expected;
    if (!delegate || !void_vm_readable(delegate, 0x2C) || MEM32(delegate + 0xC) != window) return 0;
    if (MEM32(delegate) == 0xA0DDADA8u && !strcmp(touch_type(delegate), ".?AVcTSWinProcNeighborhoodUCPSubPanelFamilies@@")) {
        interface = MEM32(delegate + 0x18); expected = 0xA0DDAF60u;
    } else if (MEM32(delegate) == 0xA0DDB1DCu && !strcmp(touch_type(delegate), ".?AVcTSWinProcNeighborhoodUCPSubPanelTools@@")) {
        interface = MEM32(delegate + 0x20); expected = 0xA0DDB374u;
    } else return 0;
    /* These subpanels hold the catalog's +160 COM interface, outside the window's proc list. */
    if (interface < 0x160 || !void_vm_readable(interface, 4) || MEM32(interface) != expected) return 0;
    uint32_t catalog = interface - 0x160;
    if (!touch_grid_proc(catalog) || MEM32(catalog) != (expected == 0xA0DDAF60u ? 0xA0DDAE7Cu : 0xA0DDB290u)) return 0;
    uint32_t owner = MEM32(catalog + 0x54);
    for (unsigned depth = 0; owner && depth < 16 && void_vm_readable(owner, 0xEC); ++depth) {
        if (MEM32(owner + 4) != manager) return 0;
        if (owner == window) return catalog;
        owner = MEM32(owner + 0x58);
    }
    return 0;
}

static uint32_t touch_cas_grid_proc(uint32_t proc, uint32_t window)
{
    if (!(s2_touch_context() & S2_TOUCH_CAS) || proc < 0x16C || !void_vm_readable(proc, 16) ||
        !void_vm_readable(MEM32(proc), 16) || MEM32(MEM32(proc) + 12) != 0xA075739Au) return 0;
    uint32_t owner = proc - 0x16C;
    if (!void_vm_readable(owner, 0x1CC) || !void_vm_readable(MEM32(owner), 0x2CC) ||
        strncmp(touch_type(owner), ".?AVcTSUICASComponent", sizeof ".?AVcTSUICASComponent" - 1) ||
        MEM32(MEM32(owner) + 0x2C8) != 0xA075843Eu ||
        !void_vm_readable(window, 0xEC) || strcmp(touch_type(window), ".?AVcGZWinGrid@@")) return 0;
    uint32_t first = MEM32(owner + 0x1B8), total = MEM32(owner + 0x174), page = MEM32(owner + 0x1BC);
    if (total > 1000000 || first > total || !page || page > 512) return 0;
    /* The component's +0x184 is its SimEditor interface; the grid owns the registered proc. */
    uint32_t head = MEM32(window + 0xA0);
    if (!head || !void_vm_readable(head, 4)) return 0;
    uint32_t node = MEM32(head);
    for (unsigned n = 0; node && node != head && n < 64 && void_vm_readable(node, 12); ++n) {
        if (MEM32(node + 8) == proc) {
            for (unsigned depth = 0; window && depth < 16 && void_vm_readable(window, 0x5C); ++depth) {
                if (window == owner) return owner;
                window = MEM32(window + 0x58);
            }
            return 0;
        }
        node = MEM32(node);
    }
    return 0;
}

/* IDs and order come from the original EP9 UI resources, including the pet/roommate variants. */
static const uint32_t touch_swipe_ids[2][10] = {
    { 0x27D7258Fu, 0x57E01CC1u, 0x37E01CC3u, 0x47E01CC5u, 0, 0 },
    { 0x0D8AB291u, 0x17DEFBF5u, 0x57DEFBF4u, 0x47DEFBF2u, 0x8B85BA4Eu, 0x8B85BADDu }
};

static uint32_t touch_chooser_window(uint32_t root)
{
    uint32_t manager = s2_touch_owner_manager();
    if (s2_touch_context() != S2_TOUCH_CHOOSER || !manager || MEM32(manager + 0x44) != root ||
        !void_vm_readable(root, 0xEC) || !void_vm_readable(MEM32(root), 0xA0)) return 0;
    uint32_t id = 0xCDA360CEu;
    uint32_t frame = void_call_guest_this(MEM32(MEM32(root) + 0x9C), root, 1, &id);
    if (!void_vm_readable(frame, 0xEC) || MEM32(frame + 4) != manager || MEM32(frame + 0x10) != id ||
        !(MEM32(frame + 0xE8) & 1) || !void_vm_readable(MEM32(frame), 0xA0)) return 0;
    /* Runtime wraps the menu in a FlatRect with the same ID; use the arrows' real owner. */
    id = 0x1005u;
    uint32_t arrow = void_call_guest_this(MEM32(MEM32(frame) + 0x9C), frame, 1, &id);
    if (s2_touch_context() != S2_TOUCH_CHOOSER || s2_touch_owner_manager() != manager || MEM32(manager + 0x44) != root ||
        !void_vm_readable(arrow, 0xEC) || MEM32(arrow) != 0xA0E53EECu || MEM32(arrow + 4) != manager || MEM32(arrow + 0x10) != id) return 0;
    uint32_t window = MEM32(arrow + 0x58);
    if (!void_vm_readable(window, 0xEC) || MEM32(window + 4) != manager || MEM32(window + 0x10) != 0xCDA360CEu ||
        (MEM32(window) != 0xA0DE3704u && MEM32(window) != 0xA0E54498u) || !(MEM32(window + 0xE8) & 1)) return 0;
    for (uint32_t owner = window, depth = 0; owner && depth < 16 && void_vm_readable(owner, 0xEC); ++depth) {
        if (owner == root) return window;
        if (MEM32(owner + 4) != manager || !(MEM32(owner + 0xE8) & 1)) return 0;
        owner = MEM32(owner + 0x58);
    }
    return 0;
}

/* IDs come from the original vertical panels; visual Y order also covers pet/CAS variants. */
static const uint32_t touch_vertical_ids[][10] = {
    {0x49064820u,0x40000000u,0x50000000u,0x60000000u,0x70000000u,0x80000000u},
    {0xFEED2008u,0xB1u,0xB2u,0xB3u,0xB4u},
    {0x4C6B1D69u,0x8C6B0000u,0x8C6B0001u,0x8C6B0002u,0x8C6B0003u,0x8C6B0004u,0x8C6B0005u,0x8C6B0006u},
    {0xCB980E82u,0x4CB80000u,0x4CB80001u,0x4CB80002u,0x4CB80003u,0x4CB80004u,0x4CB80005u,0x4CB80006u},
    {0xCB980E85u,0x6C6E0000u,0x6C6E0001u,0x6C6E0002u,0x6C6E0003u,0x6C6E0004u,0x6C6E0005u,0x6C6E0006u}
};

void s2_touch_swipe_publish(uint32_t id, unsigned family, unsigned position, unsigned count, unsigned epoch)
{
    if (!position || position > count || count > 15 || family > 15 || epoch != s2_touch_layout_epoch()) return;
    uint64_t receipt = (uint64_t)(++swipe_sequence & 0xFFFFFu) << 44 | (uint64_t)family << 40 |
        (uint64_t)count << 36 | (uint64_t)position << 32 | id;
    atomic_fetch_add(&swipe_version, 1);
    atomic_store(&shown_swipe_context, s2_touch_context());
    atomic_store(&shown_swipe_epoch, epoch);
    atomic_store(&shown_swipe, receipt);
    atomic_fetch_add(&swipe_version, 1);
    void_log("[touch-section] family %u section %u/%u id=%08X", family, position, count, id);
}

static const uint32_t *touch_vertical_set(uint32_t window, uint32_t *parent)
{
    unsigned context = s2_touch_context();
    if (context == (S2_TOUCH_CAS | S2_TOUCH_FOCUSED_TEXT)) context = S2_TOUCH_CAS;
    if (context != S2_TOUCH_CAS && !touch_live_hud_context(context)) return NULL;
    if (!void_vm_readable(window, 0xFC) || !(MEM32(window + 0xE8) & 1)) return NULL;
    uint32_t id = MEM32(window + 0x10);
    for (unsigned group = 0; group < sizeof touch_vertical_ids / sizeof touch_vertical_ids[0]; ++group) {
        const uint32_t *ids = touch_vertical_ids[group];
        if ((group >= 2) != (context == S2_TOUCH_CAS)) continue;
        if (!touch_ui_button(window)) continue;
        uint32_t owner = MEM32(window + 0x58);
        if (!void_vm_readable(owner, 0xEC)) continue;
        uint32_t component = owner;
        if (group == 4 && MEM32(owner) == 0xA0E54B18u && !MEM32(owner + 0x10) && (MEM32(owner + 0xE8) & 1))
            component = MEM32(owner + 0x58);
        if (!void_vm_readable(component, 0xEC) || MEM32(component + 0x10) != ids[0]) continue;
        for (unsigned n = 1; n < 10 && ids[n]; ++n)
            if (id == ids[n]) { *parent = owner; return ids + 1; }
    }
    return NULL;
}

static int touch_swipe_group(uint32_t window, int *index)
{
    uint32_t vertical_parent;
    if (touch_vertical_set(window, &vertical_parent)) { *index = -1; return 4; }
    unsigned context = s2_touch_context();
    if (context == S2_TOUCH_CHOOSER && void_vm_readable(window, 0xEC) &&
        MEM32(window + 0x10) == 0xCDA360CEu && (MEM32(window) == 0xA0DE3704u || MEM32(window) == 0xA0E54498u) &&
        (MEM32(window + 0xE8) & 1)) { *index = -1; return 3; }
    if ((context != S2_TOUCH_LIVE && context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) ||
        !void_vm_readable(window, 0xFC)) return 0;
    uint32_t id = MEM32(window + 0x10);
    if ((MEM32(window) == 0xA0E54B18u || MEM32(window) == 0xA0DE3D88u) && (MEM32(window + 0xE8) & 1)) {
        if (id == 0xA94E97E8u || id == 0xA94E97F4u || id == 0x31D5BA3Au) { *index = -1; return 2; }
        if (id == 0x2E9AF844u || id == 0x2E9AF849u) { *index = -1; return 1; }
    }
    /* The original clock is deliberately disabled; its visible label can still own a swipe. */
    if (id == 0x37D82A93u && MEM32(window) == 0xA0E53EECu && (MEM32(window + 0xE8) & 1) &&
        !strcmp(touch_type(window), ".?AVcGZWinBtn@@")) { *index = -1; return 1; }
    if (!touch_ui_button(window)) return 0;
    for (unsigned group = 0; group < 2; ++group)
        for (unsigned n = 0; n < 6 && touch_swipe_ids[group][n]; ++n)
            if (id == touch_swipe_ids[group][n]) { *index = (int)n; return (int)group + 1; }
    return 0;
}

static int touch_swipe_owner(uint32_t window, uint32_t parent, int group, uint32_t manager)
{
    if (!void_vm_readable(window, 0xEC) || MEM32(window + 4) != manager) return 0;
    if (window == parent) return group >= 2;
    uint32_t owner = MEM32(window + 0x58);
    if (owner == parent) return 1;
    /* Age, clock and speed widgets share the HUD, including nested age indicators. */
    for (unsigned depth = 0; group == 1 && owner && depth < 16 && void_vm_readable(owner, 0xEC); ++depth) {
        if (!void_vm_readable(MEM32(owner), 0xA0) || MEM32(owner + 4) != manager || !(MEM32(owner + 0xE8) & 1)) return 0;
        if (MEM32(owner + 0x58) == parent) return 1;
        owner = MEM32(owner + 0x58);
    }
    return 0;
}

/* The HUD's mouse router and tooltips can cover the original tab buttons. */
static uint32_t touch_vertical_band(uint32_t root, int x, int y)
{
    x = (int)((float)x / (float)s2_ui_factor()); y = (int)((float)y / (float)s2_ui_factor());
    unsigned context = s2_touch_context(), mode = context & ~S2_TOUCH_FOCUSED_TEXT, epoch = s2_touch_layout_epoch();
    int live_hud = touch_live_hud_context(context);
    uint32_t manager = s2_touch_owner_manager();
    if ((!live_hud && mode != S2_TOUCH_CAS) || !manager ||
        MEM32(manager + 0x44) != root || !void_vm_readable(root, 0xEC) || !void_vm_readable(MEM32(root), 0xA0)) return 0;
    uint32_t scope = live_hud ? scene_window : root;
    if (!scope || !void_vm_readable(scope, 0xEC) || MEM32(scope + 4) != manager ||
        !void_vm_readable(MEM32(scope), 0xA0)) return 0;
    static const uint32_t main_strip_ids[] = {0xA94E97E8u, 0xA94E97F4u, 0x31D5BA3Au};
    const unsigned subgroups = sizeof touch_vertical_ids / sizeof touch_vertical_ids[0];
    const unsigned strips = sizeof main_strip_ids / sizeof main_strip_ids[0];
    for (unsigned group = live_hud ? 0 : 2; group < (live_hud ? 2 + strips : subgroups); ++group) {
        int main_strip = live_hud && group >= 2;
        uint32_t parent_id = main_strip ? main_strip_ids[group - 2] : touch_vertical_ids[group][0];
        const uint32_t *ids = main_strip ? touch_swipe_ids[1] : touch_vertical_ids[group] + 1;
        uint32_t parent = void_call_guest_this(MEM32(MEM32(scope) + 0x9C), scope, 1, &parent_id);
        if (s2_touch_context() != context || s2_touch_layout_epoch() != epoch || s2_touch_owner_manager() != manager ||
            MEM32(manager + 0x44) != root || (live_hud && scene_window != scope)) return 0;
        int index;
        if (!parent || !void_vm_readable(parent, 0xEC) || MEM32(parent + 4) != manager || MEM32(parent + 0x10) != parent_id ||
            (main_strip && touch_swipe_group(parent, &index) != 2) ||
            !void_vm_readable(MEM32(parent), 0xA0) || x < (int)MEM32(parent + 0x24) || x >= (int)MEM32(parent + 0x2C) ||
            y < (int)MEM32(parent + 0x28) || y >= (int)MEM32(parent + 0x30)) continue;
        uint32_t owner = parent;
        for (unsigned depth = 0; owner && owner != root && depth < 16 && void_vm_readable(owner, 0xEC); ++depth) {
            if (MEM32(owner + 4) != manager || !(MEM32(owner + 0xE8) & 1)) { owner = 0; break; }
            owner = MEM32(owner + 0x58);
        }
        if (owner != root) continue;
        uint32_t first = 0;
        int left = INT32_MAX, top = INT32_MAX, right = 0, bottom = 0;
        for (unsigned n = 0; n < 9 && ids[n]; ++n) {
            uint32_t button = void_call_guest_this(MEM32(MEM32(parent) + 0x9C), parent, 1, &ids[n]);
            if (s2_touch_context() != context || s2_touch_layout_epoch() != epoch || s2_touch_owner_manager() != manager ||
                MEM32(manager + 0x44) != root || !void_vm_readable(parent, 0xEC) || MEM32(parent + 4) != manager ||
                MEM32(parent + 0x10) != parent_id || !(MEM32(parent + 0xE8) & 1)) return 0;
            uint32_t holder = parent;
            if (!button || !touch_ui_button(button) || MEM32(button + 4) != manager || MEM32(button + 0x10) != ids[n] ||
                (main_strip ? MEM32(button + 0x58) != parent : touch_vertical_set(button, &holder) != ids) || (holder != parent &&
                (!void_vm_readable(holder, 0xEC) || MEM32(holder + 4) != manager || MEM32(holder + 0x58) != parent))) continue;
            int l = (int)MEM32(button + 0x24), t = (int)MEM32(button + 0x28);
            int r = (int)MEM32(button + 0x2C), b = (int)MEM32(button + 0x30);
            if (r <= l || b <= t) continue;
            if (!first) first = button;
            if (l < left) left = l; if (t < top) top = t;
            if (r > right) right = r; if (b > bottom) bottom = b;
        }
        if (first && x >= left && x < right && y >= top && y < bottom) return first;
    }
    return 0;
}

static int touch_time_index(void)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) {
        /* Original CS HUD 005FD42C queries this simulator interface. */
        uint32_t simulator = void_call_guest(0x00772D46u, 0, NULL, 0);
        if (!simulator || !void_vm_readable(simulator, 4)) return -1;
        uint32_t table = MEM32(simulator);
        if (!void_vm_readable(table, 0x6C)) return -1;
        uint32_t speed_fn = MEM32(table + 0x54), pause_fn = MEM32(table + 0x68);
        if (speed_fn < 0x00401000u || speed_fn >= 0x01195000u ||
            pause_fn < 0x00401000u || pause_fn >= 0x01195000u ||
            !void_dispatch_find(speed_fn) || !void_dispatch_find(pause_fn)) return -1;
        uint32_t speed = void_call_guest_this(speed_fn, simulator, 0, NULL);
        uint32_t paused = void_call_guest_this(pause_fn, simulator, 0, NULL) & 255u;
        return paused ? 0 : speed >= 2 && speed <= 4 ? (int)speed - 1 : -1;
    }
#endif
    if (!void_vm_readable(0xA10CC2ACu, 4)) return -1;
    uint32_t simulator = MEM32(0xA10CC2ACu);
    if (!simulator || !void_vm_readable(simulator, 0x40) || MEM32(simulator) != 0xA0DCA99Cu) return -1;
    /* Original HUD A0779676 uses A0480CE0/A0480FE0, not the potentially stale toggles. */
    uint32_t state = MEM32(simulator + 0x3C), speed = state & 65535;
    return state >> 16 ? 0 : speed >= 2 && speed <= 4 ? (int)speed - 1 : -1;
}

int s2_touch_time_index(void) { return touch_time_index(); }

static unsigned touch_time_state(uint32_t window)
{
    uint32_t manager = s2_touch_owner_manager(), parent = MEM32(window + 0x58);
    for (unsigned depth = 0; parent && depth < 16 && void_vm_readable(parent, 0xEC) &&
        MEM32(parent + 0x10) != 0x77D986A1u; ++depth) parent = MEM32(parent + 0x58);
    if (!manager || !void_vm_readable(parent, 0xEC) || MEM32(parent) != 0xA0DE3704u ||
        MEM32(parent + 4) != manager || MEM32(parent + 0x10) != 0x77D986A1u ||
        !void_vm_readable(MEM32(parent), 0xA0) || !touch_swipe_owner(window, parent, 1, manager)) return 0;
    int current = touch_time_index();
    return current < 0 ? 0 : 1024 | (current << 11);
}

static uint32_t touch_time_band(uint32_t root, int x, int y)
{
    x = (int)(x / s2_ui_factor()); y = (int)(y / s2_ui_factor());
    unsigned context = s2_touch_context(), epoch = s2_touch_layout_epoch();
    uint32_t manager = s2_touch_owner_manager();
    if ((context != S2_TOUCH_LIVE && context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) || !manager ||
        MEM32(manager + 0x44) != root || !void_vm_readable(root, 0xEC) || !void_vm_readable(MEM32(root), 0xA0)) return 0;
    uint32_t view = scene_window;
    if (!scene_owner || !void_vm_readable(view, 0xEC) || MEM32(view) != 0xA0E54498u ||
        MEM32(view + 4) != manager || MEM32(view + 0x10) != 0x480E8304u || MEM32(view + 0x58) != root ||
        !(MEM32(view + 0xE8) & 1)) return 0;
    /* GetWindowByID searches hidden descendants too; bind the clock to the current scene's HUD. */
    uint32_t id = 0x77D986A1u;
    uint32_t parent = void_call_guest_this(MEM32(MEM32(view) + 0x9C), view, 1, &id);
    if (!void_vm_readable(parent, 0xEC) || MEM32(parent) != 0xA0DE3704u || MEM32(parent + 4) != manager ||
        MEM32(parent + 0x10) != id || MEM32(parent + 0x58) != view || !(MEM32(parent + 0xE8) & 1)) return 0;
    id = 0x37D82A93u;
    uint32_t clock = void_call_guest_this(MEM32(MEM32(parent) + 0x9C), parent, 1, &id);
    int index;
    if (!void_vm_readable(clock, 0xFC) || MEM32(clock + 0x10) != id || MEM32(clock + 0x58) != parent ||
        touch_swipe_group(clock, &index) != 1 || !touch_time_state(clock) || scene_window != view) return 0;
    uint32_t owner = parent;
    for (unsigned depth = 0; owner && owner != root && depth < 16 && void_vm_readable(owner, 0xEC); ++depth) {
        if (MEM32(owner + 4) != manager || !(MEM32(owner + 0xE8) & 1)) return 0;
        owner = MEM32(owner + 0x58);
    }
    if (owner != root) return 0;
    int left = (int)MEM32(clock + 0x24), top = (int)MEM32(clock + 0x28);
    int right = (int)MEM32(clock + 0x2C), bottom = (int)MEM32(clock + 0x30);
    if (right <= left || bottom <= top) return 0;
    static const uint32_t ids[] = {0x27D7258Fu,0x57E01CC1u,0x37E01CC3u,0x47E01CC5u,0x2E9AF844u,0x2E9AF849u};
    for (unsigned n = 0; n < sizeof ids / sizeof ids[0]; ++n) {
        uint32_t window = void_call_guest_this(MEM32(MEM32(parent) + 0x9C), parent, 1, &ids[n]);
        if (s2_touch_context() != context || s2_touch_layout_epoch() != epoch || s2_touch_owner_manager() != manager || scene_window != view ||
            MEM32(manager + 0x44) != root || !void_vm_readable(parent, 0xEC) || MEM32(parent + 4) != manager ||
            MEM32(parent + 0x10) != 0x77D986A1u || !touch_time_state(clock)) return 0;
        int index;
        if (!void_vm_readable(window, 0xFC) || MEM32(window + 0x10) != ids[n] || touch_swipe_group(window, &index) != 1 ||
            !touch_swipe_owner(window, parent, 1, manager)) continue;
        int l = (int)MEM32(window + 0x24), t = (int)MEM32(window + 0x28);
        int r = (int)MEM32(window + 0x2C), b = (int)MEM32(window + 0x30);
        if (r <= l || b <= t) continue;
        if (l < left) left = l; if (t < top) top = t;
        if (r > right) right = r; if (b > bottom) bottom = b;
    }
    return x >= left && x < right && y >= top && y < bottom ? clock : 0;
}

static int touch_swipe_apply(uint32_t window, int amount, unsigned context, uint64_t size, unsigned epoch)
{
    int current, group = touch_swipe_group(window, &current);
    if (!group || !amount || amount < -8 || amount > 8 || !touch_layout_matches(context, size, epoch)) return 0;
    uint32_t source_parent = MEM32(window + 0x58), parent = source_parent, manager = s2_touch_owner_manager();
    const uint32_t *ids = group == 4 ? touch_vertical_set(window, &parent) : touch_swipe_ids[group == 3 ? 0 : group - 1];
    if (!ids) return 0;
    if (group == 1) {
        for (unsigned depth = 0; parent && depth < 16 && void_vm_readable(parent, 0xEC) &&
            MEM32(parent + 0x10) != 0x77D986A1u; ++depth) parent = MEM32(parent + 0x58);
    } else if (group != 4 && (group == 3 || current < 0)) parent = window;
    if (!parent || !manager || !void_vm_readable(parent, 0xEC) || MEM32(parent + 4) != manager ||
        !void_vm_readable(MEM32(parent), 0xA0) || !touch_swipe_owner(window, parent, group, manager)) return 0;
    if (group == 1 && (MEM32(parent) != 0xA0DE3704u || MEM32(parent + 0x10) != 0x77D986A1u)) return 0;
    uint32_t root = MEM32(manager + 0x44);
    if (group == 3) {
        /* The chooser's original arrows page neighborhoods; a left swipe means Next. */
        uint32_t id = amount < 0 ? 0x1005u : 0x1004u;
        uint32_t target = void_call_guest_this(MEM32(MEM32(parent) + 0x9C), parent, 1, &id);
        if (!touch_layout_matches(context, size, epoch) || s2_touch_owner_manager() != manager ||
            MEM32(manager + 0x44) != root || !void_vm_readable(target, 0xEC) ||
            MEM32(target + 4) != manager || MEM32(target + 0x58) != parent || MEM32(target + 0x10) != id) return 0;
        if (!touch_ui_button(target)) return 1;
        if (target < 4 || !void_vm_readable(target - 4, 0x100) || MEM32(target - 4) != 0xA0E53E14u) return 0;
        void_call_guest_this(0xA093550Au, target - 4, 0, NULL);
        return 1;
    }
    uint32_t buttons[10] = {0};
    for (unsigned n = 0; n < 9 && ids[n]; ++n) {
        uint32_t id = ids[n];
        uint32_t button = void_call_guest_this(MEM32(MEM32(parent) + 0x9C), parent, 1, &id);
        if (!touch_layout_matches(context, size, epoch) || s2_touch_owner_manager() != manager ||
            MEM32(manager + 0x44) != root || !void_vm_readable(parent, 0xEC) ||
            !void_vm_readable(window, 0xEC) || MEM32(window + 0x58) != source_parent ||
            !touch_swipe_owner(window, parent, group, manager)) return 0;
        if (button && touch_ui_button(button) && void_vm_readable(button, 0xFC) &&
            MEM32(button + 0x10) == id && touch_swipe_owner(button, parent, group, manager)) {
            buttons[n] = button;
            /* cGZWinBtn's toggle bit is +FC on the base, +F8 on its window interface. */
            if (group != 1 && (MEM32(button + 0xF8) & 1)) current = (int)n;
        }
    }
    if (group == 4) {
        for (unsigned i = 0; i < 9; ++i) for (unsigned j = i + 1; j < 9; ++j) {
            if (buttons[j] && (!buttons[i] || (int)MEM32(buttons[j] + 0x28) < (int)MEM32(buttons[i] + 0x28))) {
                uint32_t swap = buttons[i]; buttons[i] = buttons[j]; buttons[j] = swap;
            }
        }
        current = -1;
        for (unsigned n = 0; n < 9 && buttons[n]; ++n)
            if (MEM32(buttons[n] + 0xF8) & 1) current = (int)n;
    }
    if (group == 1) current = touch_time_index();
    if (current < 0 || current >= 9 || !buttons[current]) return 0;
    int direction = amount > 0 ? 1 : -1, next = current;
    for (int n = 0; n < (amount > 0 ? amount : -amount); ++n) {
        int candidate = next + direction;
        while (candidate >= 0 && candidate < 9 && !buttons[candidate]) candidate += direction;
        if (candidate < 0 || candidate >= 9) break;
        next = candidate;
    }
    if (next == current) return 1;
    uint32_t target = buttons[next];
    if (!touch_layout_matches(context, size, epoch) || !touch_ui_button(target) || target < 4 ||
        !void_vm_readable(target - 4, 0x100) || MEM32(target - 4) != 0xA0E53E14u) return 0;
    /* Match left release: toggle on, then F6; F0 is the other button notification. */
    uint32_t toggle[] = { 1, 1 };
    void_call_guest_this(0xA0936F94u, target - 4, 2, toggle);
    if (!touch_layout_matches(context, size, epoch) || s2_touch_owner_manager() != manager ||
        MEM32(manager + 0x44) != root || !touch_ui_button(target) ||
        !touch_swipe_owner(target, parent, group, manager) ||
        !void_vm_readable(target - 4, 0x100) || MEM32(target - 4) != 0xA0E53E14u) return 0;
    void_call_guest_this(0xA093550Au, target - 4, 0, NULL);
    if (s2_touch_owner_manager() == manager && MEM32(manager + 0x44) == root &&
        (s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT) == (context & ~S2_TOUCH_FOCUSED_TEXT) &&
        s2_touch_layout_epoch() == epoch && touch_ui_button(target) &&
        touch_swipe_owner(target, parent, group, manager) &&
        (group == 1 ? touch_time_index() == next : (MEM32(target + 0xF8) & 1) != 0)) {
        unsigned family = group == 1 ? 0 : 1, position = 0, count = 0;
        if (group == 4) for (unsigned row = 0; row < sizeof touch_vertical_ids / sizeof touch_vertical_ids[0]; ++row)
            if (ids == touch_vertical_ids[row] + 1) family = row + 2;
        if (family == 4) {
            int human = 0;
            for (unsigned n = 0; n < 9; ++n) if (buttons[n] && MEM32(buttons[n] + 0x10) == 0x8C6B0000u) human = 1;
            if (!human) family = 7;
        }
        for (unsigned n = 0; n < 9; ++n) if (buttons[n]) { ++count; if ((int)n == next) position = count; }
        s2_touch_swipe_publish(MEM32(target + 0x10), family, position, count, epoch);
    }
    return 1;
}

/* Portraits and family-tree rows start a drag through cGZWinDragAndDropManager.
 * The filter object is not always the picked window's own proc. */
static int touch_drag_proc(const char *proc)
{
    return !strcmp(proc, ".?AVcTSWinDragAndDropMessageFilter@@") ||
        !strcmp(proc, ".?AVcTSWinProcPanelRelationships@@") ||
        !strcmp(proc, ".?AVcTSWinProcRelationshipThumbnail@@") ||
        !strcmp(proc, ".?AVcTSWinProcFamilyTree@@") ||
        !strcmp(proc, ".?AVcTSWinProcFamilyTreeRelDialog@@");
}

static unsigned touch_widget(uint32_t window)
{
    unsigned flags = 0;
    int drag_source = 0, direct_drag = 0, direct_button = 0, direct_text = 0, direct_slider = 0;
    for (unsigned depth = 0; window && depth < 16 && void_vm_readable(window, 0xA4); ++depth) {
        const char *type = touch_type(window);
        int index, group = touch_swipe_group(window, &index);
        if (group) flags |= group == 1 ? 256 | touch_time_state(window) : group == 3 ? 256 : 512;
        /* Ordinary buttons keep clicks; portrait buttons have their own drag filter. */
        if (!depth && MEM32(window) == 0xA0E53EECu && !strcmp(type, ".?AVcGZWinBtn@@")) direct_button = 1;
        if (!depth && touch_ui_button(window)) {
            uint32_t id = MEM32(window + 0x10);
            if (id == 0x2BF08BECu || id == 0xCCB70002u || id == 0x67D97B2Fu) flags |= 128;
        }
        if (strstr(type, "cGZWinSlider@@") || strstr(type, "cGZWinScrollbar") || strstr(type, "cGZWinSpinner@@")) {
            flags |= 4;
            if (!depth) direct_slider = 1;
        }
        if (!depth && s2_touch_text_editable(window)) { flags |= 16; direct_text = 1; }
        if (strstr(type, "cGZWinGrid@@") || strstr(type, "cGZWinListBox@@") || strstr(type, "cGZWinTreeView") ||
            !strcmp(type, ".?AVcTSWinListBox@@"))
            flags |= 8;
        /* Description fields can enable both editing and scrolling (town text uses 0x99CB). */
        if (!strcmp(type, ".?AVcGZWinTextEdit@@") &&
            void_vm_readable(window, 0x164) && (MEM32(window + 0x160) & 8)) flags |= 8;
        uint32_t bound = touch_bound_catalog_proc(window);
        if (bound) {
            flags |= MEM32(bound) == 0xA0E023D0u ? 8 | 64 : 8 | 32;
            if (MEM32(bound) == 0xA0E023D0u) s2_catalog_track(bound);
        }
        uint32_t reward = s2_reward_thumbnail(window, s2_touch_owner_manager());
        if (reward) { flags |= 1 | 8 | 64; s2_reward_track(reward); }
        if (touch_town_catalog_proc(window)) flags |= 8 | 32;
        uint32_t head = MEM32(window + 0xA0);
        if (head && void_vm_readable(head, 4)) {
            uint32_t node = MEM32(head);
            for (unsigned n = 0; node != head && node && n < 64 && void_vm_readable(node, 12); ++n) {
                uint32_t object = MEM32(node + 8);
                const char *proc = touch_type(object);
                if (touch_drag_proc(proc)) drag_source = 1;
                if (!depth && !strcmp(proc, ".?AVcTSWinDragAndDropMessageFilter@@")) direct_drag = 1;
                if (strstr(proc, "cTSWinProc") && strstr(proc, "Catalog")) flags |= 8;
                if (touch_grid_proc(object) || touch_cas_grid_proc(object, window)) flags |= 8 | 32;
                if (!strcmp(proc, ".?AVcTSWinProcCatalogThumbnail@@")) { flags |= 64; s2_catalog_track(object); }
#ifdef __APPLE__
                if (strstr(proc, "cTSWinProc") && strstr(proc, "Inventory") &&
                    (strstr(proc, "Thumb") || strstr(proc, "Item") || strstr(proc, "Slot") || strstr(proc, "Object")))
                    flags |= 64;
#endif
                node = MEM32(node);
            }
        }
        window = MEM32(window + 0x58);
    }
    /* Priming belongs on the portrait, not on the confirm button, a field, or a slider. */
    if (drag_source && (!direct_button || direct_drag) && !direct_text && !direct_slider)
        flags |= 4 | TOUCH_DRAG_FILTER;
    return flags;
}

/* vt+0xBC also hits winflag_ignoremouse overlays. vt+0xC0 is the mouse hit.
 * logical is set when x,y are already in guest space. flag_at is the flag
 * dword: Legacy keeps the bit at +E8, Castaway's vt+0x148 tests +D8. */
static uint32_t touch_guest_pick(uint32_t root, int x, int y, unsigned slot, int logical)
{
    float factor = logical ? 1.f : (float)s2_ui_factor();
    if (factor < 1.f) factor = 1.f;
    uint32_t point[2] = {
        (uint32_t)(int)((float)x / factor),
        (uint32_t)(int)((float)y / factor)
    };
    uint32_t table = MEM32(root);
    if (!table || !void_vm_readable(table, slot + 4)) return 0;
    return void_call_guest_this(MEM32(table + slot), root, 2, point);
}

static int touch_overlay_widget(uint32_t widget)
{
    return touch_ui_button(widget) || (touch_widget(widget) & (4 | 8 | 16));
}

/* One walk for both games. accept() decides whether the mouse hit may replace
 * the overlay; otherwise the broad hit stands. */
static uint32_t touch_pick_under_overlay(uint32_t root, int x, int y, unsigned flag_at, int logical,
    int (*accept)(uint32_t))
{
    uint32_t hit = touch_guest_pick(root, x, y, 0xBC, logical);
    if (!hit || !void_vm_readable(hit, flag_at + 4) || !(MEM32(hit + flag_at) & 0x200000u) ||
        !void_vm_readable(MEM32(root), 0xC4)) return hit;
    uint32_t widget = touch_guest_pick(root, x, y, 0xC0, logical);
    return widget && accept && accept(widget) ? widget : hit;
}

/* A decorative winflag_ignoremouse overlay can cover an interactive widget. */
static uint32_t touch_input_pick(uint32_t root, int x, int y)
{
    return touch_pick_under_overlay(root, x, y, 0xE8, 0, touch_overlay_widget);
}

static uint32_t touch_pie_owner(uint32_t window)
{
    for (unsigned depth = 0; window && depth < 16 && void_vm_readable(window, 0xEC); ++depth) {
        uint32_t vt = MEM32(window);
        if (vt == 0xA0DDA24Cu || vt == 0x011B4A10u)
            return (MEM32(window + (vt == 0x011B4A10u ? 0xD8 : 0xE8)) & 3) == 3 ? window : 0;
        window = MEM32(window + 0x58);
    }
    return 0;
}

static int touch_pie_item(uint32_t window, uint32_t menu)
{
    if (!menu || !void_vm_readable(window, 0xEC) || MEM32(window + 0x58) != menu) return 0;
    uint32_t head = MEM32(window + 0xA0);
    if (!head || !void_vm_readable(head, 4)) return 0;
    uint32_t node = MEM32(head);
    for (unsigned n = 0; node && node != head && n < 16 && void_vm_readable(node, 12); ++n) {
        uint32_t proc = MEM32(node + 8);
        if (void_vm_readable(proc, 4) && MEM32(proc) == 0xA0DDA548u) return 1;
        node = MEM32(node);
    }
    return 0;
}

static uint32_t touch_pie_label(uint32_t row)
{
    uint32_t menu = MEM32(row + 0x58);
    unsigned flags = menu && void_vm_readable(menu, 4) && MEM32(menu) == 0x011B4A10u ? 0xD8 : 0xE8;
    uint32_t list = MEM32(row + 0x54);
    if (!list || !void_vm_readable(list, 12)) return 0;
    uint32_t head = MEM32(list);
    if (!head || !void_vm_readable(head, 12)) return 0;
    uint32_t node = MEM32(head);
    for (unsigned n = 0; node && node != head && n < 32 && void_vm_readable(node, 12); ++n) {
        uint32_t child = MEM32(node + 8);
        if (void_vm_readable(child, 0xEC) && MEM32(child + 0x58) == row &&
            MEM32(child + 0x10) == 0xCB93E6FCu && (MEM32(child + flags) & 1)) return child;
        node = MEM32(node);
    }
    return 0;
}

/* cTSWinPieMenu (A05C88C0) highlights the item nearest the cursor's direction
 * once the cursor leaves kGesturePickBoundary, and button up (message 10,
 * A05C819C) selects it. A tap has no hover feedback, so a tap that reaches no
 * item closes the menu the way the original closes on a press with nothing
 * highlighted: outside its rectangle grown by kCancelBoundary (message 7,
 * A05C816C). The menu receives every click while it is open and hit-tests its
 * own item windows (A05C929E: a child of the item window at the point), not the
 * global z-order. Escape (A05C8148) also closes it but then loses the next
 * click; a right press (message 8, A05C818D) always cancels it. */
static uint32_t touch_open_pie(uint32_t manager, uint32_t root)
{
    int cs = MEM32(root) == 0x011CA0D0u || MEM32(root) == 0x011CC088u;
    unsigned flags = cs ? 0xD8 : 0xE8;
    uint32_t modal = cs ? MEM32(manager + 0x38) : s2_touch_modal_window();
    if (modal) return touch_pie_owner(modal);
    uint32_t capture = MEM32(manager + (cs ? 0x30 : 0x34));
    if (capture) return touch_pie_owner(capture);
    /* Live mode opens the pie without mouse capture: find it among the visible windows. */
    uint32_t stack[512] = {root};
    unsigned pending = 1, visited = 0;
    while (pending && ++visited <= 4096) {
        uint32_t window = stack[--pending];
        if (!void_vm_readable(window, 0xEC) || MEM32(window + 4) != manager || !(MEM32(window + flags) & 1)) continue;
        if (MEM32(window) == (cs ? 0x011B4A10u : 0xA0DDA24Cu)) {
            if ((MEM32(window + flags) & 3) == 3) return window;
            continue;
        }
        uint32_t list = MEM32(window + 0x54);
        if (!list || !void_vm_readable(list, 12)) continue;
        uint32_t head = MEM32(list), node = head && void_vm_readable(head, 12) ? MEM32(head) : 0;
        for (unsigned n = 0; node && node != head && n < 4096 && void_vm_readable(node, 12); ++n) {
            uint32_t child = MEM32(node + 8);
            if (child && void_vm_readable(child, 0xEC) && MEM32(child + 0x58) == window) {
                if (pending == 512) return 0;
                stack[pending++] = child;
            }
            node = MEM32(node);
        }
    }
    return 0;
}

static int touch_pie_rect(uint32_t window, double px, double py, double grow)
{
    int left = (int)MEM32(window + 0x24), top = (int)MEM32(window + 0x28);
    int right = (int)MEM32(window + 0x2C), bottom = (int)MEM32(window + 0x30);
    return left <= right && top <= bottom && right - left <= 8192 && bottom - top <= 8192 &&
        px >= left - grow && px < right + grow && py >= top - grow && py < bottom + grow;
}

/* The menu's own direct hit (A05C929E) for an item id at a logical point, after
 * the conversion A05C88C0 applies (the parent's vtable +128). */
static int touch_pie_direct(uint32_t pie, uint32_t id, int lx, int ly)
{
    uint32_t parent = MEM32(pie + 0x58);
    if (!parent || !void_vm_readable(parent, 4) || !void_vm_readable(MEM32(parent), 0x12C)) return 0;
    uint32_t convert = MEM32(MEM32(parent) + 0x128);
    if (!void_dispatch_find(convert)) return 0;
    uint32_t stack = g_esp, scratch = stack - 64;
    if (!void_vm_writable(scratch, 64)) return 0;
    MEM32(scratch) = (uint32_t)lx;
    MEM32(scratch + 4) = (uint32_t)ly;
    g_esp = scratch;
    uint32_t points[2] = { scratch, scratch + 4 };
    void_call_guest_this(convert, parent, 2, points);
    uint32_t args[3] = { id, MEM32(scratch), MEM32(scratch + 4) };
    g_esp = stack;
    /* CS 00586F9C uses the same conversion and child-only test (00585F12). */
    return (void_call_guest_this(MEM32(pie) == 0x011B4A10u ? 0x00585F12u : 0xA05C929Eu, pie, 3, args) & 255) != 0;
}

/* Any item (or the head) the menu hits directly at a game pixel. */
static int touch_pie_hits(uint32_t pie, double factor, int x, int y)
{
    int lx = (int)(x / factor), ly = (int)(y / factor);
    int cs = MEM32(pie) == 0x011B4A10u;
    if (touch_pie_direct(pie, MEM32(pie + (cs ? 0x160 : 0x1A0)), lx, ly)) return 1;
    uint32_t sentinel = MEM32(pie + (cs ? 0x204 : 0x254));
    if (!sentinel || !void_vm_readable(sentinel, 4)) return 0;
    uint32_t node = MEM32(sentinel);
    for (unsigned n = 0; node && node != sentinel && n < 64 && void_vm_readable(node, cs ? 0x48 : 0x6C); ++n) {
        if (touch_pie_direct(pie, MEM32(node + (cs ? 0x44 : 0x68)), lx, ly)) return 1;
        node = MEM32(node);
    }
    return 0;
}

static void touch_window_center(uint32_t window, double factor, int *x, int *y)
{
    int left = (int)MEM32(window + 0x24), top = (int)MEM32(window + 0x28);
    float sx = (left + ((int)MEM32(window + 0x2C) - left) / 2) * (float)factor;
    float sy = (top + ((int)MEM32(window + 0x30) - top) / 2) * (float)factor;
    /* The inverse input transform truncates to an integer logical pixel. */
    *x = (int)sx; *y = (int)sy;
    *x += *x < sx; *y += *y < sy;
}

static unsigned pie_pick_logs;

/* Logs the first open menus' windows and item parts, for touch diagnostics. */
static void touch_pie_describe(uint32_t pie, uint32_t manager)
{
    static uint32_t described[2];
    static unsigned count;
    for (unsigned i = 0; i < count; ++i) if (described[i] == pie) return;
    if (count == 2) return;
    described[count++] = pie;
    void_log("[touch-pie] menu %08X rect=%d,%d,%d,%d center=%d,%d cancel=%d gesture=%d factor=%.3f", pie,
        (int)MEM32(pie + 0x24), (int)MEM32(pie + 0x28), (int)MEM32(pie + 0x2C), (int)MEM32(pie + 0x30),
        (int)MEM32(pie + 0x108), (int)MEM32(pie + 0x10C), (int)MEM32(pie + 0x100), (int)MEM32(pie + 0x104), s2_ui_factor());
    uint32_t list = MEM32(pie + 0x54);
    if (!list || !void_vm_readable(list, 12)) return;
    uint32_t head = MEM32(list), node = head && void_vm_readable(head, 12) ? MEM32(head) : 0;
    for (unsigned n = 0; node && node != head && n < 32 && void_vm_readable(node, 12); ++n) {
        uint32_t child = MEM32(node + 8);
        if (child && void_vm_readable(child, 0xEC) && MEM32(child + 0x58) == pie) {
            uint32_t label = touch_pie_item(child, pie) ? touch_pie_label(child) : 0;
            void_log("[touch-pie]   child %08X vt=%08X id=%08X flags=%X rect=%d,%d,%d,%d item=%d label=%08X %d,%d,%d,%d mgr=%d",
                child, MEM32(child), MEM32(child + 0x10), MEM32(child + 0xE8),
                (int)MEM32(child + 0x24), (int)MEM32(child + 0x28), (int)MEM32(child + 0x2C), (int)MEM32(child + 0x30),
                touch_pie_item(child, pie), label,
                label ? (int)MEM32(label + 0x24) : 0, label ? (int)MEM32(label + 0x28) : 0,
                label ? (int)MEM32(label + 0x2C) : 0, label ? (int)MEM32(label + 0x30) : 0, MEM32(child + 4) == manager);
            uint32_t sub = MEM32(child + 0x54);
            uint32_t sub_head = sub && void_vm_readable(sub, 12) ? MEM32(sub) : 0;
            uint32_t sub_node = sub_head && void_vm_readable(sub_head, 12) ? MEM32(sub_head) : 0;
            for (unsigned k = 0; sub_node && sub_node != sub_head && k < 8 && void_vm_readable(sub_node, 12); ++k) {
                uint32_t grand = MEM32(sub_node + 8);
                if (grand && void_vm_readable(grand, 0xEC))
                    void_log("[touch-pie]     part %08X vt=%08X id=%08X flags=%X rect=%d,%d,%d,%d parent=%d kids=%d", grand,
                        MEM32(grand), MEM32(grand + 0x10), MEM32(grand + 0xE8), (int)MEM32(grand + 0x24), (int)MEM32(grand + 0x28),
                        (int)MEM32(grand + 0x2C), (int)MEM32(grand + 0x30), MEM32(grand + 0x58) == child, MEM32(grand + 0x54) != 0);
                sub_node = MEM32(sub_node);
            }
        }
        node = MEM32(node);
    }
}

/* Where a tap reaches an open menu, in game pixels: 1 when the menu itself hits
 * an item or the head there (the point is kept), 2 for an item row's own area
 * or a near miss (moved to the centre of its label), 0 for none. The bubble and
 * stem images are no direct hit, and the rows' rectangles overlap: the row
 * whose label is nearest wins, and only a label centre the menu hits counts.
 * `side` is the touch target in game pixels. */
static int touch_pie_pick(uint32_t pie, uint32_t manager, int *x, int *y, int side)
{
    double factor = s2_ui_factor();
    if (factor < 1 || factor > 8 || side < 1 || side > 512) return 0;
    if (touch_pie_hits(pie, factor, *x, *y)) return 1;
    unsigned flags = MEM32(pie) == 0x011B4A10u ? 0xD8 : 0xE8;
    double px = *x / factor, py = *y / factor, minimum = side / factor;
    uint32_t labels[8];
    double scores[8];
    unsigned count = 0;
    uint32_t list = MEM32(pie + 0x54);
    if (!list || !void_vm_readable(list, 12)) return 0;
    uint32_t head = MEM32(list), node = head && void_vm_readable(head, 12) ? MEM32(head) : 0;
    for (unsigned n = 0; node && node != head && n < 64 && void_vm_readable(node, 12); ++n) {
        uint32_t child = MEM32(node + 8);
        node = MEM32(node);
        if (!child || !void_vm_readable(child, 0xEC) || MEM32(child + 0x58) != pie || MEM32(child + 4) != manager ||
            (MEM32(child + flags) & 3) != 3 || (MEM32(child + flags) & 0x200000)) continue;
        uint32_t label = touch_pie_label(child);
        if (!label || MEM32(label + 4) != manager) continue;
        int left = (int)MEM32(label + 0x24), top = (int)MEM32(label + 0x28);
        int right = (int)MEM32(label + 0x2C), bottom = (int)MEM32(label + 0x30);
        int width = right - left, height = bottom - top;
        if (width <= 0 || height <= 0 || width > 8192 || height > 8192) continue;
        double cx = left + width * .5, cy = top + height * .5;
        double half_w = fmax(width, minimum) * .5 + minimum / 8, half_h = fmax(height, minimum) * .5 + minimum / 8;
        if (!touch_pie_rect(child, px, py, 0) && (fabs(px - cx) > half_w || fabs(py - cy) > half_h)) continue;
        double dx = px < left ? left - px : px > right ? px - right : 0;
        double dy = py < top ? top - py : py > bottom ? py - bottom : 0;
        double score = dx * dx + dy * dy;
        unsigned at = count < 8 ? count++ : 8;
        while (at > 0 && scores[at - 1] > score) {
            if (at < 8) { scores[at] = scores[at - 1]; labels[at] = labels[at - 1]; }
            --at;
        }
        if (at < 8) { scores[at] = score; labels[at] = label; }
    }
    for (unsigned i = 0; i < count; ++i) {
        int tx, ty;
        touch_window_center(labels[i], factor, &tx, &ty);
        /* Only a point the menu itself resolves to an item. */
        if (!touch_pie_hits(pie, factor, tx, ty)) continue;
        *x = tx; *y = ty;
        return 2;
    }
    return 0;
}

/* The pie's virtual picker returns the pie even outside its rectangle. Query
 * its siblings in the original front-to-back order instead: these are the
 * windows that receive the release after the modal pie has gone away. No
 * visibility/capture flags are changed while inspecting the live tree. */
static uint32_t touch_pie_release_hit(uint32_t pie, uint32_t root, int x, int y)
{
    if (!void_vm_readable(root, 0xEC) || MEM32(pie + 0x58) != root) return 0;
    unsigned flags = MEM32(pie) == 0x011B4A10u ? 0xD8 : 0xE8;
    uint32_t manager = MEM32(root + 4), list = MEM32(root + 0x54);
    if (!list || !void_vm_readable(list, 12)) return 0;
    uint32_t head = MEM32(list), node = head && void_vm_readable(head, 12) ? MEM32(head) : 0;
    for (unsigned n = 0; node && node != head && n < 4096 && void_vm_readable(node, 12); ++n) {
        uint32_t child = MEM32(node + 8);
        node = MEM32(node);
        if (child == pie || !void_vm_readable(child, 0xEC) || MEM32(child + 0x58) != root ||
            MEM32(child + 4) != manager || !(MEM32(child + flags) & 1) || (MEM32(child + flags) & 0x200000u)) continue;
        uint32_t hit = touch_guest_pick(child, x, y, 0xC0, 0);
        if (hit) return hit;
    }
    return 0;
}

/* The click that closes the menu: a press outside its rectangle grown by
 * kCancelBoundary cancels it (A05C816C), and the release then reaches the
 * window under the cursor. Over Live HUD controls that release swallows the next
 * tap, so the point is the nearest on-screen one over the lot (the scene) when
 * there is one. Never fall back to an unqualified UI release. */
static int touch_pie_outside(uint32_t pie, uint32_t root, int *x, int *y)
{
    double factor = s2_ui_factor();
    int width, height;
    void_input_screen_size(&width, &height);
    if (factor < 1 || factor > 8 || width < 1 || height < 1 || !void_vm_readable(pie, 0x104)) return 0;
    int cs = MEM32(pie) == 0x011B4A10u;
    int boundary = (int)MEM32(pie + (cs ? 0xF0 : 0x100));
    if (boundary < 0 || boundary > 512) return 0;
    /* Logical pixels, as the menu sees the cursor; a margin absorbs rounding. */
    double grow = boundary + 4;
    double left = (int)MEM32(pie + 0x24) - grow, top = (int)MEM32(pie + 0x28) - grow;
    double right = (int)MEM32(pie + 0x2C) + grow, bottom = (int)MEM32(pie + 0x30) + grow;
    double px = *x / factor, py = *y / factor, w = (width - 1) / factor, h = (height - 1) / factor;
    if (!(left < right && top < bottom)) return 0;
    double cx[64], cy[64], cd[64];
    unsigned count = 0;
    if (px < left || px > right || py < top || py > bottom) { cx[0] = px; cy[0] = py; cd[0] = 0; count = 1; }
    static const double steps[4] = { 0, 40, 100, 200 };
    for (unsigned step = 0; step < 4; ++step) {
        double ex[4] = { left - steps[step], right + steps[step], px, px };
        double ey[4] = { py, py, top - steps[step], bottom + steps[step] };
        for (unsigned i = 0; i < 4; ++i) {
            if (ex[i] < 0 || ey[i] < 0 || ex[i] > w || ey[i] > h) continue;
            double d = fabs(ex[i] - px) + fabs(ey[i] - py);
            unsigned at = count++;
            while (at > 0 && cd[at - 1] > d) { cx[at] = cx[at - 1]; cy[at] = cy[at - 1]; cd[at] = cd[at - 1]; --at; }
            cx[at] = ex[i]; cy[at] = ey[i]; cd[at] = d;
        }
    }
    /* Axis candidates can all lie in the HUD/tutorial. Add a bounded screen
     * grid, retaining only points outside the cancellation boundary. */
    for (unsigned row = 0; row < 5; ++row) for (unsigned col = 0; col < 9; ++col) {
        double ex = w * col / 8, ey = h * row / 4;
        if (ex >= left && ex <= right && ey >= top && ey <= bottom) continue;
        double d = fabs(ex - px) + fabs(ey - py);
        unsigned at = count++;
        while (at > 0 && cd[at - 1] > d) { cx[at] = cx[at - 1]; cy[at] = cy[at - 1]; cd[at] = cd[at - 1]; --at; }
        cx[at] = ex; cy[at] = ey; cd[at] = d;
    }
    if (!count) return 0;
    unsigned chosen = count;
    for (unsigned i = 0; i < count; ++i) {
        /* Both coordinates are on screen (non-negative): truncation is floor. */
        int gx = (int)(cx[i] * factor + (cx[i] < px ? 0 : cx[i] > px ? 1 : .5));
        int gy = (int)(cy[i] * factor + (cy[i] < py ? 0 : cy[i] > py ? 1 : .5));
        if (gx >= width) gx = width - 1;
        if (gy >= height) gy = height - 1;
        uint32_t hit = touch_pie_release_hit(pie, root, gx, gy);
        if (hit && (cs ? void_vm_readable(hit, 4) && MEM32(hit) == 0x011B6290u :
            hit == scene_window || !strcmp(touch_type(hit), ".?AVcTSWinSceneGraph@@"))) { chosen = i; break; }
    }
    if (chosen == count) return 0;
    int gx = (int)(cx[chosen] * factor + (cx[chosen] < px ? 0 : cx[chosen] > px ? 1 : .5));
    int gy = (int)(cy[chosen] * factor + (cy[chosen] < py ? 0 : cy[chosen] > py ? 1 : .5));
    *x = gx < 0 ? 0 : gx >= width ? width - 1 : gx;
    *y = gy < 0 ? 0 : gy >= height ? height - 1 : gy;
    return 1;
}

/* Want/fear panel is cGZWinGen id 480E8304; its raw thumbnail hits
 * are generic FlatRects without a thumbnail proc of their own. Keep those
 * mouse picks at the finger instead of snapping to a nearby HUD button. */
static int touch_live_want_fear_point(uint32_t root, int x, int y)
{
    if (s2_touch_context() != S2_TOUCH_LIVE) return 0;
    uint32_t window = s2_ui_mouse_pick(root, x, y);
    for (unsigned depth = 0; window && depth < 16 && void_vm_readable(window, 0xEC); ++depth) {
        if (MEM32(window + 0x10) == 0x480E8304u) return 1;
        window = MEM32(window + 0x58);
    }
    return 0;
}

static uint32_t touch_ui_target(uint32_t root, uint32_t hit, int *x, int *y, int side)
{
    double factor = s2_ui_factor();
    uint32_t manager = s2_touch_owner_manager();
    unsigned context = s2_touch_context(), epoch = s2_touch_layout_epoch();
    if (factor < 1 || side < 1 || side > 512 || !manager || !void_vm_readable(manager, 0x48) ||
        MEM32(manager + 0x44) != root) return 0;
    uint32_t capture = MEM32(manager + 0x34), pie = touch_pie_owner(capture ? capture : hit);
    if (capture && !pie) return 0;
    for (uint32_t parent = hit, depth = 0; parent && depth < 16 && void_vm_readable(parent, 0xEC); ++depth) {
        if (pie ? parent != hit && touch_pie_item(parent, pie) && touch_pie_label(parent) == hit
                : touch_ui_button(parent)) return 0;
        parent = MEM32(parent + 0x58);
    }
    if (!pie && hit && (touch_widget(hit) & (4 | 8 | 16))) return 0;
    int px = (int)(*x / factor), py = (int)(*y / factor);
    double minimum = side / factor, best_distance = 1e30;
    uint32_t stack[512] = {pie ? pie : root}, best = 0;
    unsigned pending = 1, visited = 0;
    int best_x = 0, best_y = 0;
    while (pending && ++visited <= 4096) {
        uint32_t window = stack[--pending];
        if (!void_vm_readable(window, 0xEC) || MEM32(window + 4) != manager || !(MEM32(window + 0xE8) & 1)) continue;
        uint32_t parent = MEM32(window + 0x58);
        uint32_t row_menu = pie;
        if (!row_menu && !(context & (S2_TOUCH_MODAL | S2_TOUCH_OPTIONS | S2_TOUCH_LOT_INFO)) &&
            (!hit || hit == root || hit == scene_window) && void_vm_readable(parent, 4) &&
            MEM32(parent) == 0xA0DDA24Cu) row_menu = touch_pie_owner(parent);
        if (row_menu ? (MEM32(window + 0xE8) & 3) == 3 && touch_pie_item(window, row_menu)
                     : touch_ui_button(window)) {
            /* Time controls must only receive a direct tap. Expanding them can turn a
             * queue/HUD tap into a click on the pause indicator or a neighboring speed. */
            uint32_t id = MEM32(window + 0x10);
            if (!row_menu && (id == 0x6C364770u || id == 0x27D7258Fu || id == 0x57E01CC1u ||
                id == 0x37E01CC3u || id == 0x47E01CC5u)) continue;
            /* The native pie hit test requires a child of the row, including its label. */
            uint32_t bounds = row_menu ? touch_pie_label(window) : window;
            if (!bounds) continue;
            int left = (int)MEM32(bounds + 0x24), top = (int)MEM32(bounds + 0x28);
            int right = (int)MEM32(bounds + 0x2C), bottom = (int)MEM32(bounds + 0x30);
            if (left < -8192 || top < -8192 || right > 8192 || bottom > 8192 || right < left || bottom < top) continue;
            int width = right - left, height = bottom - top;
            if (width > 0 && height > 0 && width <= 8192 && height <= 8192 &&
                (row_menu || width < minimum || height < minimum)) {
                double cx = (left + right) * .5, cy = (top + bottom) * .5;
                double half_w = fmax(width, minimum) * .5, half_h = fmax(height, minimum) * .5;
                if (row_menu) { half_w += minimum / 8; half_h += minimum / 8; }
                double distance = (px - cx) * (px - cx) + (py - cy) * (py - cy);
                if (fabs(px - cx) <= half_w && fabs(py - cy) <= half_h && distance < best_distance) {
                    float sx = (left + width / 2) * (float)factor, sy = (top + height / 2) * (float)factor;
                    /* The inverse input transform truncates to an integer logical pixel. */
                    int tx = (int)sx, ty = (int)sy;
                    tx += tx < sx;
                    ty += ty < sy;
                    uint32_t picked = s2_ui_pick(root, tx, ty), ancestor = picked;
                    if (s2_touch_context() != context || s2_touch_layout_epoch() != epoch ||
                        s2_touch_owner_manager() != manager || MEM32(manager + 0x44) != root ||
                        MEM32(manager + 0x34) != capture) return 0;
                    for (unsigned depth = 0; ancestor && depth < 16 && void_vm_readable(ancestor, 0xEC); ++depth) {
                        if (ancestor == window) break;
                        ancestor = MEM32(ancestor + 0x58);
                    }
                    if (ancestor != window && !row_menu) {
                        uint32_t target_parent = 0, band_parent = 0;
                        const uint32_t *set = touch_vertical_set(window, &target_parent);
                        uint32_t band = set ? touch_vertical_band(root, tx, ty) : 0;
                        if (band && touch_vertical_set(band, &band_parent) == set && target_parent == band_parent) ancestor = window;
                    }
                    if (ancestor == window && (!row_menu || picked != window)) {
                        best = window; best_x = tx; best_y = ty; best_distance = distance;
                    }
                }
            }
        }
        if (pie && window != pie) continue;
        /* Original cGZWin child list: +54 COW header, sentinel nodes carry the child at +8. */
        uint32_t list = MEM32(window + 0x54);
        if (!list || !void_vm_readable(list, 12)) continue;
        uint32_t head = MEM32(list), node = head && void_vm_readable(head, 12) ? MEM32(head) : 0;
        for (unsigned n = 0; node && node != head && n < 4096 && void_vm_readable(node, 12); ++n) {
            uint32_t child = MEM32(node + 8);
            if (child && void_vm_readable(child, 0xEC) && MEM32(child + 0x58) == window) {
                if (pending == 512) return 0;
                stack[pending++] = child;
            }
            node = MEM32(node);
        }
        if (node && node != head) return 0;
    }
    if (pending || s2_touch_context() != context || s2_touch_layout_epoch() != epoch ||
        s2_touch_owner_manager() != manager || MEM32(manager + 0x44) != root ||
        MEM32(manager + 0x34) != capture) return 0;
    if (best) {
        if (ui_target_logs++ < 32) void_log("[touch-ui-target] %d,%d -> %d,%d button=%08X side=%d scale=%.3f visited=%u",
            *x, *y, best_x, best_y, MEM32(best + 0x10), side, factor, visited);
        *x = best_x; *y = best_y;
    }
    return best;
}


static void touch_log_procs(uint32_t window)
{
    if (!void_vm_readable(window, 0xA4)) return;
    uint32_t head = MEM32(window + 0xA0);
    if (!head || !void_vm_readable(head, 4)) return;
    uint32_t node = MEM32(head);
    for (unsigned n = 0; node && node != head && n < 16 && void_vm_readable(node, 12); ++n) {
        uint32_t proc = MEM32(node + 8);
        void_log("[touch] proc %u object=%08X type=%s", n, proc, touch_type(proc));
        node = MEM32(node);
    }
}

static int touch_cas_grid_apply(uint32_t proc, uint32_t window, int amount, unsigned context, uint64_t size, unsigned epoch)
{
    if (!amount || amount < -8 || amount > 8) return 0;
    int applied = 0;
    for (int n = 0; n < (amount < 0 ? -amount : amount); ++n) {
        if (!touch_layout_matches(context, size, epoch) || context != S2_TOUCH_CAS) break;
        uint32_t owner = touch_cas_grid_proc(proc, window);
        if (!owner) break;
        uint32_t id = MEM32(owner + (amount < 0 ? 0x1C4 : 0x1C8));
        if (!id) break;
        uint32_t arrow = void_call_guest_this(MEM32(MEM32(owner) + 0x9C), owner, 1, &id);
        if (!touch_layout_matches(context, size, epoch) || touch_cas_grid_proc(proc, window) != owner ||
            !arrow || !void_vm_readable(arrow, 0xEC) || MEM32(arrow + 0x10) != id ||
            (MEM32(arrow + 0xE8) & 3) != 3) break;
        /* Registered callbacks retain each CAS section's page size, arrows and scrollbar ID. */
        if (!(void_call_guest_this(0xA0755C58u, owner, 1, &id) & 255)) break;
        applied = 1;
    }
    return applied;
}

static int touch_grid_apply(uint32_t proc, uint32_t window, int amount)
{
    if (!touch_grid_proc(proc) || MEM32(proc + 0x54) != window || !amount || amount < -8 || amount > 8) return 0;
    uint32_t current = MEM32(proc + 0x20), count = MEM32(proc + 0x24), step = MEM32(proc + 0x28);
    if (current > 1000000 || !count || count > 512 || step > 512) return 0;
    /* A07479F0 multiplies the position by +28 (or a whole page at zero).
     * Keep one-item steps for touch catalogs; native arrows use the same position. */
    if (s2_touch_context() != S2_TOUCH_CAS && step != 1) {
        current *= step ? step : count;
        if (current > 1000000 || !void_vm_writable(proc, 0x2C)) return 0;
        MEM32(proc + 0x20) = current;
        MEM32(proc + 0x28) = 1;
    }
    int64_t page = (int64_t)current - amount;
    if (page < 0) page = 0;
    uint32_t next = (uint32_t)page;
    if (next != current) void_call_guest_this(0xA07479F0u, proc, 1, &next);
    return 1;
}

static int touch_catalog_apply(int x, int y, int amount, int info, unsigned context, uint64_t size, unsigned epoch)
{
    if (!touch_layout_matches(context, size, epoch) || !win_manager ||
        !void_vm_readable(win_manager, 0x48) || MEM32(win_manager + 0x34)) return 0;
    uint32_t manager = win_manager, root = MEM32(manager + 0x44);
    if (!root || !void_vm_readable(root, 0xEC) || !void_vm_readable(MEM32(root), 0xC0)) return 0;
    if (!info && context == S2_TOUCH_CHOOSER) {
        uint32_t chooser = touch_chooser_window(root);
        return chooser && touch_swipe_apply(chooser, amount, context, size, epoch);
    }
    if (!info) {
        uint32_t vertical = touch_vertical_band(root, x, y);
        if (vertical) return touch_swipe_apply(vertical, amount, context, size, epoch);
        uint32_t clock = touch_time_band(root, x, y);
        if (clock) return touch_swipe_apply(clock, amount, context, size, epoch);
    }
    if (info == 2) {
        static const uint32_t ids[2][9] = {
            {0xCC607031u,0xCC607032u,0xCC607030u,0xAEu,0xCC607035u,0xCC6070AFu,0xCC607036u,0xCC607033u,0xCC607034u},
            {0xA5u,0xA4u,0xABu,0xAEu,0xAAu,0xAFu,0xA3u,0xA1u,0xA2u}
        };
        if ((context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) || amount < 1 || amount > 9) return 0;
        unsigned build = context == S2_TOUCH_BUILD, action = (unsigned)amount - 1;
        uint32_t owner_id = build ? 0x17D986A3u : 0x37D986A2u;
        uint32_t toolbar = void_call_guest_this(MEM32(MEM32(root) + 0x9C), root, 1, &owner_id);
        if (!touch_layout_matches(context, size, epoch) || s2_touch_owner_manager() != manager ||
            MEM32(manager + 0x44) != root || MEM32(manager + 0x34) || !void_vm_readable(toolbar, 0xEC) ||
            (MEM32(toolbar) != 0xA0DE3704u && MEM32(toolbar) != 0xA0E54498u) || MEM32(toolbar + 4) != manager || MEM32(toolbar + 0x10) != owner_id ||
            !(MEM32(toolbar + 0xE8) & 1) || !void_vm_readable(MEM32(toolbar), 0xA0)) return 0;
        uint32_t id = ids[build][action];
        uint32_t target = void_call_guest_this(MEM32(MEM32(toolbar) + 0x9C), toolbar, 1, &id);
        for (unsigned stage = 0; stage < 2; ++stage) {
            if (!touch_layout_matches(context, size, epoch) || s2_touch_owner_manager() != manager ||
                MEM32(manager + 0x44) != root || MEM32(manager + 0x34) || !void_vm_readable(toolbar, 0xEC) ||
                MEM32(toolbar + 4) != manager || MEM32(toolbar + 0x10) != owner_id || !(MEM32(toolbar + 0xE8) & 1) ||
                !touch_ui_button(target) || MEM32(target + 4) != manager || MEM32(target + 0x58) != toolbar ||
                MEM32(target + 0x10) != id || target < 4 || !void_vm_readable(target - 4, 0x100) ||
                MEM32(target - 4) != 0xA0E53E14u) return 0;
            if (stage == 0 && action < 7 && !(build && action == 4)) {
                uint32_t toggle[] = { action < 4 ? 1 : !(MEM32(target + 0xF8) & 1), 1 };
                void_call_guest_this(0xA0936F94u, target - 4, 2, toggle);
            }
        }
        void_call_guest_this(0xA093550Au, target - 4, 0, NULL);
        return 1;
    }
    uint32_t window = touch_input_pick(root, x, y);
    if (!touch_layout_matches(context, size, epoch) || s2_touch_owner_manager() != manager ||
        !void_vm_readable(manager, 0x48) || MEM32(manager + 0x44) != root || MEM32(manager + 0x34)) return 0;
    if (info == 1) {
        uint32_t reward = s2_reward_thumbnail(window, manager);
        if (reward) return s2_reward_info(reward, manager);
    }
    for (unsigned depth = 0; window && depth < 16 && void_vm_readable(window, 0xA4); ++depth) {
        int index;
        if (!info && touch_swipe_group(window, &index)) return touch_swipe_apply(window, amount, context, size, epoch);
        uint32_t town_catalog = touch_town_catalog_proc(window);
        if (!info && town_catalog) return touch_grid_apply(town_catalog, MEM32(town_catalog + 0x54), amount);
        uint32_t bound = touch_bound_catalog_proc(window);
        if (bound && info && MEM32(bound) == 0xA0E023D0u) return s2_catalog_info(bound);
        if (bound && !info && touch_grid_proc(bound)) return touch_grid_apply(bound, window, amount);
        uint32_t head = MEM32(window + 0xA0);
        uint32_t node = head && void_vm_readable(head, 4) ? MEM32(head) : 0;
        for (unsigned n = 0; node && node != head && n < 64 && void_vm_readable(node, 12); ++n) {
            uint32_t proc = MEM32(node + 8);
            const char *type = touch_type(proc);
            if (info && !strcmp(type, ".?AVcTSWinProcCatalogThumbnail@@"))
                return s2_catalog_info(proc);
            if (!info && touch_cas_grid_proc(proc, window))
                return touch_cas_grid_apply(proc, window, amount, context, size, epoch);
            if (!info && touch_grid_proc(proc) && MEM32(proc + 0x54) == window)
                return touch_grid_apply(proc, window, amount);
            node = MEM32(node);
        }
        window = MEM32(window + 0x58);
    }
    return 0;
}

/* One wheel notch per step at the finger. Callers pass the coordinate space
 * void_input_mouse_warp already uses (screen pixels). */
int s2_touch_wheel_send(int x, int y, int amount)
{
    if (!amount) return 0;
    void_input_mouse_warp(x, y);
    int wheel = amount > 0 ? 120 : -120;
    for (int n = 0; n < (amount < 0 ? -amount : amount); ++n) void_input_mouse_wheel(wheel);
    return wheel;
}

static int touch_fling_apply(int x, int y, int amount, unsigned context, uint64_t size, unsigned epoch, uint64_t owner)
{
    uint32_t manager = s2_touch_owner_manager(), root = (uint32_t)(owner >> 32), window = (uint32_t)owner;
    if (!amount || amount < -8 || amount > 8 || !touch_layout_matches(context, size, epoch) || !manager ||
        !root || !window || MEM32(manager + 0x44) != root || MEM32(manager + 0x34) ||
        !void_vm_readable(root, 0xEC) || !void_vm_readable(MEM32(root), 0xC0) || touch_input_pick(root, x, y) != window ||
        !touch_layout_matches(context, size, epoch) || s2_touch_owner_manager() != manager || MEM32(manager + 0x44) != root) return 0;
    unsigned flags = touch_widget(window);
    if (!(flags & 8) || (flags & (4 | 64 | 256 | 512))) return 0;
    if (fling_logs++ < 24) void_log("[touch-fling] window=%08X amount=%d flags=%X", window, amount, flags);
    if (flags & 32) return touch_catalog_apply(x, y, amount, 0, context, size, epoch);
    s2_touch_wheel_send(x, y, amount);
    return 1;
}

void sub_A05BDFD7_lifted(void);
void sub_A05BDFD7(void)
{
    uint32_t self = g_ecx, window = MEM32(g_esp + 4);
    sub_A05BDFD7_lifted();
    if (g_eax & 0xFF) {
        scene_owner = self;
        scene_window = window;
        s2_fit_scene_attached();
    }
    void_log("[touch] scene attach self=%08X type=%s window=%08X result=%08X", self, touch_type(self), window, g_eax);
}

void sub_A05BE0F2_lifted(void);
void sub_A05BE0F2(void)
{
    if (scene_owner == g_ecx) { scene_owner = 0; scene_window = 0; s2_touch_reset_camera(); }
    sub_A05BE0F2_lifted();
}

void sub_A0973692_lifted(void);
void sub_A0973692(void)
{
    uint32_t self = g_ecx;
    sub_A0973692_lifted();
    /* Init/Shutdown use the +4 COM interface; mouse dispatch uses the base. */
    win_manager = self - 4;
    win_manager_thread = void_thread_id();
    touch_tool_clear();
}

void sub_A0973E55_lifted(void);
void sub_A0973E55(void)
{
    if (win_manager == g_ecx - 4) { s2_touch_reset_cas_pan(); s2_touch_text_pump(win_manager); win_manager = 0; touch_tool_clear(); s2_touch_input_context(0); s2_touch_reset_camera(); last_world_context = 0; }
    sub_A0973E55_lifted();
}

#ifdef VOID_HAS_CASTAWAY
/* SimsCS.exe (00400000 image). No Legacy pick, RTTI, scaling or widget calls. */
enum {
    CS_MANAGER_VT = 0x011D2300, CS_MANAGER_INIT_VT = 0x011D22CC,
    CS_ROOT_VT = 0x011CA0D0, CS_CONCRETE_ROOT_VT = 0x011CC088,
    CS_BUTTON_VT = 0x011CA9E8, CS_MENU_BUTTON_VT = 0x011CB600, CS_PIE_VT = 0x011B4A10,
    CS_SCENE_VT = 0x011B6290, CS_MOUSE_PICK = 0x006CB8D4
};

static uint32_t cs_manager_root(uint32_t manager)
{
    if (!manager || !void_vm_readable(manager, 0x180) || MEM32(manager) != CS_MANAGER_VT ||
        MEM32(manager + 4) != CS_MANAGER_INIT_VT || !MEM8(manager + 0x2C)) return 0;
    uint32_t root = MEM32(manager + 0x40);
    /* 006D6A21 calls base 006CA32C, then installs 011CC088 at 006D6A3E.
     * Both tables retain the same base +C0 picker and window layout. */
    if (!root || !void_vm_readable(root, 0xE8) ||
        (MEM32(root) != CS_ROOT_VT && MEM32(root) != CS_CONCRETE_ROOT_VT) ||
        MEM32(root + 4) != manager || MEM32(root + 0x58)) return 0;
    /* +C0's first dereferences are the child list and its sentinel. */
    uint32_t list = MEM32(root + 0x54);
    if (!list || !void_vm_readable(list, 8)) return 0;
    uint32_t head = MEM32(list);
    return head && void_vm_readable(head, 12) ? root : 0;
}

static int cs_owned_window(uint32_t window, uint32_t manager)
{
    if (!window || !void_vm_readable(window, 0xDC) || MEM32(window + 4) != manager) return 0;
    uint32_t vt = MEM32(window);
    /* Read +58 only on a Castaway window with the proven base parent getter.
     * Exclude the mapped viewport, even when it has child windows. */
    return vt >= 0x01195000u && vt <= 0x0137A000u - 0x2C - 4 && vt != CS_SCENE_VT &&
        void_vm_readable(vt + 0x2C, 4) && MEM32(vt + 0x2C) == 0x005B335Cu;
}

/* Slot 0 is the interface entry on every real Castaway window (button
 * 011CA9E8 starts at 006CE445, menu button 011CB600 at 00525E46). A zero
 * slot is not a click handler. winflag_ignoremouse stays on +E8. */
static int cs_click_method(uint32_t window)
{
    if (!window || !void_vm_readable(window, 0xEC)) return 0;
    if ((MEM32(window + 0xE8) & 0x200000u) || (MEM32(window + 0xD8) & 0x200003u) != 3) return 0;
    uint32_t vt = MEM32(window);
    if (vt < 0x01195000u || vt > 0x0137A000u - 4 || !void_vm_readable(vt, 4)) return 0;
    uint32_t method = MEM32(vt);
    return method >= 0x00401000u && method < 0x01195000u && void_dispatch_find(method);
}

static int cs_button_hit(uint32_t hit, uint32_t manager, uint32_t root, uint32_t modal)
{
    /* Original window interfaces: 006CE2C4 stores 011CA9E8 at 006CE2E7;
     * 006D3918 calls base 006CA32C, then stores 011CB600 at 006D393B.
     * 005873C4 calls that base, then installs pie VT 011B4A10 at 00587403.
     * Queue-cancel and mode tabs use further button tables; a visible
     * enabled window with a real slot-0 handler is still a click. */
    if (!hit || hit == root || !void_vm_readable(hit, 0xDC)) return 0;
    int clickable = MEM32(hit) == CS_BUTTON_VT || MEM32(hit) == CS_MENU_BUTTON_VT || cs_click_method(hit);
    for (unsigned depth = 0; hit != root && depth < 32; ++depth) {
        if (!cs_owned_window(hit, manager)) return 0;
        uint32_t flags = MEM32(hit + 0xD8);
        if ((flags & 0x200003u) != 3) {
            /* The lot plate (011CC370) and other ignoremouse containers stay
             * visible without the enabled bit. They must not hide the button. */
            int plate = MEM32(hit) == 0x011CC370u && (flags & 1u);
            int overlay = (flags & 1u) && (flags & 0x200000u);
            if (depth == 0 || (!plate && !overlay)) return 0;
        }
        /* Bitmap/label children retain their owning button's click target. */
        if (MEM32(hit) == CS_BUTTON_VT || MEM32(hit) == CS_MENU_BUTTON_VT) clickable = 1;
        /* Pie rows/labels retain the native menu's original mouse handling. */
        if (MEM32(hit) == CS_PIE_VT && MEM32(hit + 0x58) == root) clickable = 1;
        if (hit == modal) modal = 0;
        hit = MEM32(hit + 0x58);
    }
    return hit == root && !modal && clickable;
}

static void cs_set_manager(uint32_t manager, uint32_t thread)
{
#ifdef S2_CS_CAMERA_REVIEW
    cs_camera_forget_scope();
#endif
    cs_touch.manager = manager;
    cs_touch.thread = thread;
    cs_touch.root = 0;
    cs_touch.modal = NULL;
    ++cs_touch.lifetime;
    atomic_store(&cs_modal_active, 0);
    cs_touch_transition();
}

void sub_00708A93_lifted(void);
void sub_00708A93(void)
{
    uint32_t manager = g_ecx > 4 ? g_ecx - 4 : 0;
    if (!s2_is_castaway() || !manager || !void_vm_readable(manager, 8) ||
        MEM32(manager) != CS_MANAGER_VT || MEM32(manager + 4) != CS_MANAGER_INIT_VT) {
        sub_00708A93_lifted();
        return;
    }
    uint32_t thread = void_thread_id();
    pthread_mutex_lock(&pick_lock);
    cs_set_manager(manager, thread);
    unsigned lifetime = cs_touch.lifetime;
    pthread_mutex_unlock(&pick_lock);

    /* ECX is the +4 interface, AL is success, and original pops its return. */
    sub_00708A93_lifted();

    pthread_mutex_lock(&pick_lock);
    if (cs_touch.lifetime == lifetime && cs_touch.manager == manager &&
        cs_touch.thread == void_thread_id()) {
        cs_touch.root = (g_eax & 0xFF) ? cs_manager_root(manager) : 0;
        if (!cs_touch.root) cs_set_manager(0, 0);
    }
    pthread_mutex_unlock(&pick_lock);
}

void sub_00708B5B_lifted(void);
void sub_00708B5B(void)
{
    if (s2_is_castaway() && g_ecx > 4) {
        s2_cs_drag_interrupt(g_ecx - 4);
        pthread_mutex_lock(&pick_lock);
        int teardown = cs_touch.manager == g_ecx - 4;
        if (teardown) cs_set_manager(0, 0);
        pthread_mutex_unlock(&pick_lock);
        if (teardown) s2_touch_text_pump(0);
    }
    sub_00708B5B_lifted();
}

void s2_cs_modal_fit(int enter, uint32_t window) __attribute__((weak));
void sub_00709813_lifted(void);
void sub_00709813(void)
{
    if (!s2_is_castaway()) { sub_00709813_lifted(); return; }
    uint32_t manager = g_ecx, root;
    s2_cs_drag_interrupt(manager);
    uint32_t fit_window = void_vm_readable(g_esp, 8) ? MEM32(g_esp + 4) : 0;
    /* Resize before RunModal installs its scope. During the modal the root
     * is frozen; neighborhood mode otherwise keeps the 360-high HUD layout.
     * Pie menus keep their world anchor and never ask for a dialog fit. */
    int fit = s2_cs_modal_fit && manager == s2_touch_cs_owner_manager() &&
        cs_owned_window(fit_window, manager) && MEM32(fit_window) != CS_PIE_VT;
    if (fit) {
        void_log("[fit] Castaway modal open %08X vt=%08X", fit_window, MEM32(fit_window));
        s2_cs_modal_fit(1, fit_window);
    }
    struct cs_modal_scope scope = {0};
    pthread_mutex_lock(&pick_lock);
    root = cs_touch.root;
    if (manager && manager == cs_touch.manager && cs_touch.thread == void_thread_id() &&
        root && cs_manager_root(manager) == root) {
        uint32_t window = void_vm_readable(g_esp, 8) ? MEM32(g_esp + 4) : 0;
        /* RunModal can attach a parentless window. Check ancestry in the
         * barrier after native attachment; an unknown window blocks picks. */
        scope.window = window != root && cs_owned_window(window, manager) ? window : 0;
        scope.previous = cs_touch.modal;
        /* RunModal sends callbacks before its native depth increment (709983).
         * A tutorial can open another modal from those callbacks: C wrapper
         * nesting then exceeds the native loop nesting. Snapshot the native
         * depth that this invocation will actually enter. */
        scope.depth = MEM32(manager + 0x17C) + 1;
        cs_touch.modal = &scope;
        atomic_store(&cs_modal_active, 1);
        cs_touch_transition();
    }
    pthread_mutex_unlock(&pick_lock);

    /* Preserve ECX/stack on entry, EAX/stack on exit. The guest alone does
     * ret 4. Even an untracked original modal gets normal message deferral. */
    unsigned previous_depth = void_begin_modal_messages();
    sub_00709813_lifted();
    void_end_modal_messages(previous_depth);

    pthread_mutex_lock(&pick_lock);
    if (cs_touch.modal == &scope) {
        if (cs_touch.manager != manager || cs_touch.thread != void_thread_id() || cs_manager_root(manager) != root)
            cs_set_manager(0, 0);
        else {
            cs_touch.modal = scope.previous;
            atomic_store(&cs_modal_active, cs_touch.modal != NULL);
            cs_touch_transition();
        }
    }
    pthread_mutex_unlock(&pick_lock);
    if (fit) s2_cs_modal_fit(0, 0);
}

int s2_cs_movie_tap(void) __attribute__((weak));

static int cs_touch_query_radius(int x, int y, int radius, uint64_t *point)
{
    if (s2_cs_movie_tap && s2_cs_movie_tap()) {
        void_log("[cs-movie] touch skip requested");
        return 0;
    }
    struct timespec until;
    if (clock_gettime(CLOCK_REALTIME, &until)) return 0;
    until.tv_nsec += 500000000;
    if (until.tv_nsec >= 1000000000) { ++until.tv_sec; until.tv_nsec -= 1000000000; }
    pthread_mutex_lock(&pick_lock);
    /* No guest reads by the producer. Keep one waiter through result delivery. */
    if (!cs_touch.root || cs_touch.waiting || cs_touch.running || cs_text_running || cs_text_command_expire() ||
        (s2_touch_context() & ~S2_TOUCH_MODAL)) {
        static unsigned cs_query_block_logs;
        if (cs_query_block_logs++ < 32) void_log("[cs-menu] query blocked manager=%08X root=%08X waiting=%d running=%d text=%d marker=%u context=%X",
            cs_touch.manager, cs_touch.root, cs_touch.waiting, cs_touch.running, cs_text_running,
            cs_text_command.marker, s2_touch_context());
        pthread_mutex_unlock(&pick_lock);
        return 0;
    }
    void_input_screen_size(&cs_touch.width, &cs_touch.height);
    if (x < 0 || y < 0 || x >= cs_touch.width || y >= cs_touch.height) {
        pthread_mutex_unlock(&pick_lock);
        return 0;
    }
#ifdef S2_CS_CAMERA_REVIEW
    cs_camera_cancel();
#endif
    unsigned serial = ++pick_serial;
    if (!serial) serial = ++pick_serial;
    pick_x = x; pick_y = y; pick_radius = radius;
    cs_touch.waiting = pick_pending = 1;
    pick_done = 0;
    if (void_input_touch_barrier(serial))
        while (pick_done != serial)
            if (pthread_cond_timedwait(&pick_ready, &pick_lock, &until)) break;
    int result = pick_done == serial ? pick_result : 0;
    if (point && pick_done == serial) *point = pick_point;
    cs_touch.waiting = pick_pending = 0;
    pthread_mutex_unlock(&pick_lock);
    return result;
}

static int cs_touch_query(int x, int y, uint64_t *point)
{
    return cs_touch_query_radius(x, y, 0, point);
}

/* Java's originContext is s2_touch_context() at pointer-down. During the
 * intro that is S2_TOUCH_MODAL, while cs_packet_context stays 0. Matching
 * only the world packet dropped the scroll with no log (I7 result=9, no editor=). */
static int cs_scroll_context_ok(unsigned context)
{
    if (!context) return 1;
    unsigned live = s2_touch_context();
    unsigned packet = atomic_load(&cs_packet_context);
    /* Java merges the validated lot/UI contexts before any world pick. A
     * catalog swipe must not require a prior tap on the ground to seed packet. */
    unsigned lot = atomic_load(&cs_lot_context), ui = s2_touch_cs_ui_context();
    if (context == live || context == packet || context == lot || context == ui) return 1;
    return (context & ~(unsigned)S2_TOUCH_MODAL) == (live & ~(unsigned)S2_TOUCH_MODAL);
}

static int __attribute__((unused)) cs_menu_queue(int x, int y, int amount, unsigned context, uint64_t size, unsigned epoch)
{
    if (!s2_cs_menu_scroll || !amount || amount < -8 || amount > 8) return 0;
    if (!cs_scroll_context_ok(context)) {
        static unsigned cs_scroll_context_logs;
        if (cs_scroll_context_logs++ < 24)
            void_log("[cs-scroll] probe x=%d y=%d amount=%d reason=context context=%X live=%X packet=%X lot=%X ui=%X",
                x, y, amount, context, s2_touch_context(), atomic_load(&cs_packet_context),
                atomic_load(&cs_lot_context), atomic_load(&cs_ui_context));
        return 0;
    }
    struct timespec expiry;
    if (clock_gettime(CLOCK_MONOTONIC, &expiry)) return 0;
    expiry.tv_nsec += 500000000;
    if (expiry.tv_nsec >= 1000000000) { ++expiry.tv_sec; expiry.tv_nsec -= 1000000000; }
    int accepted = 0, w, h;
    pthread_mutex_lock(&pick_lock);
    void_input_screen_size(&w, &h);
    if (cs_touch.root && !cs_touch.waiting && !cs_touch.running && !cs_text_running &&
        !cs_text_command_expire() && !cs_packet.serial && !s2_cs_drag_busy() &&
        !(s2_touch_context() & ~S2_TOUCH_MODAL) && !(void_audio_pause_state() & 1u) && epoch == s2_touch_layout_epoch() &&
        size == ((uint64_t)(uint32_t)h << 32 | (uint32_t)w) && x >= 0 && y >= 0 && x < w && y < h) {
        unsigned serial = pick_serial + 1;
        if (!serial) ++serial;
        if ((accepted = void_input_touch_barrier(serial))) {
            pick_serial = serial;
            cs_menu_scroll.x = x; cs_menu_scroll.y = y; cs_menu_scroll.amount = amount; cs_menu_scroll.epoch = epoch;
            cs_text_command.marker = serial; cs_text_command.kind = CS_MENU_SCROLL; cs_text_command.expiry = expiry;
        }
    }
    if (!accepted) {
        static unsigned cs_scroll_queue_logs;
        if (cs_scroll_queue_logs++ < 24)
            void_log("[cs-scroll] probe x=%d y=%d hit=0 scroll=0 reason=queue root=%08X context=%X",
                x, y, cs_touch.root, s2_touch_context());
    }
    pthread_mutex_unlock(&pick_lock);
    return accepted;
}
#endif

void s2_touch_request_pick(int x, int y)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) return;
#endif
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    if (slider_state == SLIDER_QUEUED || slider_state == SLIDER_STARTED || ui_command_kind || ui_command_started) { pthread_mutex_unlock(&pick_lock); return; }
    pick_x = x; pick_y = y; pick_radius = 0; pick_pending = 1; pick_diagnostic = 1; ++pick_serial;
    if (!pick_serial) ++pick_serial;
    if (!void_input_touch_barrier(pick_serial)) pick_pending = 0;
    pthread_mutex_unlock(&pick_lock);
}

static int touch_query(int x, int y, int radius, uint64_t *point, uint64_t key, s2_world_targets *targets)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) {
        extern int s2_cs_targets_query(int, int, int, uint64_t, s2_world_targets *) __attribute__((weak));
        if (radius > 0 || key) return s2_cs_targets_query && s2_cs_targets_query(x, y, radius, key, targets) ? 2 : 0;
        return cs_touch_query_radius(x, y, radius, point);
    }
#endif
    struct timespec until, started = {0};
    int timed = clock_gettime(CLOCK_MONOTONIC, &started) == 0;
    if (clock_gettime(CLOCK_REALTIME, &until)) return 0;
    /* A fresh owner pick can take two frames at 5 FPS; expiry still only cancels. */
    until.tv_nsec += 500000000;
    if (until.tv_nsec >= 1000000000) { ++until.tv_sec; until.tv_nsec -= 1000000000; }
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    if (slider_state == SLIDER_QUEUED || slider_state == SLIDER_STARTED || ui_command_kind || ui_command_started) {
        int trace = query_zero_logs < 16;
        if (trace) ++query_zero_logs;
        unsigned busy = slider_serial;
        pthread_mutex_unlock(&pick_lock);
        if (trace) void_log("[touch-query] zero reason=sliderBusy point=%d,%d sliderSerial=%u", x, y, busy);
        return 0;
    }
    unsigned serial = ++pick_serial;
    if (!serial) serial = ++pick_serial;
    pick_x = x; pick_y = y; pick_radius = radius; pick_world_key = key; pick_pending = 1; pick_diagnostic = 0;
    int queued = void_input_touch_barrier(serial);
    int wait_result = 0;
    while (queued && pick_done != serial) {
        wait_result = pthread_cond_timedwait(&pick_ready, &pick_lock, &until);
        if (wait_result) break;
    }
    int result = pick_done == serial ? pick_result : 0;
    if (point && pick_done == serial) *point = pick_point;
    if (targets && (result & 3) == 2) {
        targets->count = pick_world.count;
        memcpy(targets->items, pick_world.items, targets->count * sizeof targets->items[0]);
    }
    unsigned done = pick_done, current = pick_serial, owner_context = done == serial ? pick_owner_context : 0;
    uint32_t owner_root = done == serial ? pick_owner_root : 0, owner_hit = done == serial ? pick_owner_hit : 0;
    int pending = pick_pending, trace = !result && query_zero_logs < 16;
    if (trace) ++query_zero_logs;
    if (pick_done != serial && pick_serial == serial) { pick_pending = 0; ++pick_serial; }
    pthread_mutex_unlock(&pick_lock);
    if (trace) {
        struct timespec now;
        long long elapsed = timed && !clock_gettime(CLOCK_MONOTONIC, &now) ?
            (long long)(now.tv_sec - started.tv_sec) * 1000 + (now.tv_nsec - started.tv_nsec) / 1000000 : -1;
        void_log("[touch-query] zero serial=%u point=%d,%d queued=%d wait=%d ms=%lld done=%u current=%u pending=%d ownerContext=%X root=%08X hit=%08X",
            serial, x, y, queued, wait_result, elapsed, done, current, pending, owner_context, owner_root, owner_hit);
    }
    return result;
}

#ifdef VOID_HAS_CASTAWAY
int s2_touch_cs_ui_pick(int x, int y, uint64_t *point)
{
    return cs_touch_query(x, y, point);
}
#endif

int s2_touch_pick(int x, int y) { return touch_query(x, y, 0, NULL, 0, NULL); }

int s2_touch_ui_pick(int x, int y, int side, uint64_t *point)
{
    return point && side > 0 && side <= 512 ? touch_query(x, y, -side, point, 0, NULL) : 0;
}

int s2_touch_world_targets(int x, int y, int radius, s2_world_targets *targets)
{
    if (radius < 1) radius = 1;
    if (radius > S2_WORLD_PICK_RADIUS) radius = S2_WORLD_PICK_RADIUS;
    return (touch_query(x, y, radius, NULL, 0, targets) & 3) == 2;
}

int s2_touch_world_confirm(int x, int y, uint64_t key)
{
    return key && (touch_query(x, y, 1, NULL, key, NULL) & 3) == 2;
}

static int touch_object_kind(uint32_t tool)
{
    if (!tool || !void_vm_readable(tool, 0x100) || MEM32(tool) != 0xA0DE83FCu ||
        strcmp(touch_type(tool), ".?AVcTSUserToolObject@@")) return 0;
    uint32_t selected = MEM32(tool + (MEM8(tool + 0xFC) ? 0x68 : 0x64));
    if (!selected || !void_vm_readable(selected, 0x60) || MEM32(selected) != 0xA0DEBB54u ||
        strcmp(touch_type(selected), ".?AVcTSUserToolUndoableObject@@")) return 0;
    uint32_t state = MEM32(selected + 0x54), object = MEM32(selected + 0x5C);
    /* Original constructor is empty0/NULL; state2/4 are not an empty Hand. */
    if (!state && !object) return 1;
    return (state == 1 || state == 3) && object ? 2 : 0;
}

#ifdef __APPLE__
static int touch_undoable_holding(uint32_t selected)
{
    if (!selected || !void_vm_readable(selected, 0x60) || MEM32(selected) != 0xA0DEBB54u ||
        strcmp(touch_type(selected), ".?AVcTSUserToolUndoableObject@@")) return -1;
    uint32_t state = MEM32(selected + 0x54), object = MEM32(selected + 0x5C);
    if (!state && !object) return 0;
    return ((state == 1 || state == 3) && object) ? 1 : -1;
}

static int touch_inventory_holding(uint32_t tool)
{
    if (!tool || !void_vm_readable(tool, 0x100)) return -1;
    uint32_t slot_a = MEM32(tool + (MEM8(tool + 0xFC) ? 0x68 : 0x64));
    uint32_t slot_b = MEM32(tool + (MEM8(tool + 0xFC) ? 0x64 : 0x68));
    int ha = touch_undoable_holding(slot_a);
    int hb = touch_undoable_holding(slot_b);
    if (ha == 1 || hb == 1) return 1;
    if (ha == 0 || hb == 0) return 0;
    int saw_empty = 0;
    for (uint32_t off = 0x40; off <= 0x110; off += 4) {
        if (off == 0x64 || off == 0x68) continue;
        if (!void_vm_readable(tool + off, 4)) break;
        int h = touch_undoable_holding(MEM32(tool + off));
        if (h == 1) return 1;
        if (h == 0) saw_empty = 1;
    }
    return saw_empty ? 0 : -1;
}

static pthread_mutex_t ios_ui_rects_lock = PTHREAD_MUTEX_INITIALIZER;
static s2_ui_rect_snapshot_t ios_ui_rects_pub;
static uint64_t ios_ui_rects_last_ns = 0;
static unsigned ios_ui_rects_last_ctx = ~0u, ios_ui_rects_last_epoch = ~0u;
static double ios_ui_rects_last_factor = -1.0;

static void s2_ios_ui_rects_clear(void)
{
    pthread_mutex_lock(&ios_ui_rects_lock);
    s2_ui_rect_reset(&ios_ui_rects_pub, 0, 0, 0, 0);
    pthread_mutex_unlock(&ios_ui_rects_lock);
    ios_ui_rects_last_ctx = ~0u;
}

static int s2_ios_has_interactive_proc(uint32_t w)
{
    uint32_t head = MEM32(w + 0xA0);
    if (!head || !void_vm_readable(head, 4)) return 0;
    uint32_t node = MEM32(head);
    for (unsigned n = 0; node && node != head && n < 16 && void_vm_readable(node, 12); ++n) {
        const char *proc = touch_type(MEM32(node + 8));
        if (proc[0]) {
            if (touch_drag_proc(proc)) return 1;
            if (strstr(proc, "cTSWinProc") && strstr(proc, "Catalog")) return 1;
            if (strstr(proc, "cTSWinProc") && strstr(proc, "Inventory") &&
                (strstr(proc, "Thumb") || strstr(proc, "Item") || strstr(proc, "Slot") || strstr(proc, "Object")))
                return 1;
        }
        node = MEM32(node);
    }
    return 0;
}

static void s2_ios_ui_rects_add_win(s2_ui_rect_snapshot_t *snap, uint32_t w, double factor,
                                    int32_t root_w, int32_t root_h, int32_t pad)
{
    int32_t l = (int32_t)MEM32(w + 0x24), t = (int32_t)MEM32(w + 0x28);
    int32_t r = (int32_t)MEM32(w + 0x2C), b = (int32_t)MEM32(w + 0x30);
    if (r <= l || b <= t || r - l > root_w || b - t > root_h) return;
    int32_t x0 = (int32_t)floor((double)l * factor);
    int32_t y0 = (int32_t)floor((double)t * factor);
    int32_t x1 = (int32_t)ceil((double)r * factor);
    int32_t y1 = (int32_t)ceil((double)b * factor);
    s2_ui_rect_add_merged(snap, x0, y0, x1, y1, pad);
}

static void s2_ios_ui_rects_pump(unsigned cur_ctx)
{
    uint32_t manager = win_manager;
    if (!manager || win_manager_thread != void_thread_id() || !void_vm_readable(manager, 0x48)) {
        s2_ios_ui_rects_clear();
        return;
    }
    uint32_t root = MEM32(manager + 0x44);
    if (!root || !void_vm_readable(root, 0xEC)) {
        s2_ios_ui_rects_clear();
        return;
    }
    unsigned epoch = s2_touch_layout_epoch();
    double factor = s2_ui_factor();
    if (factor < 1.0) factor = 1.0;
    uint64_t now_ns = void_monotonic_ns();
    int state_changed = (cur_ctx != ios_ui_rects_last_ctx) ||
                        (epoch != ios_ui_rects_last_epoch) ||
                        (fabs(factor - ios_ui_rects_last_factor) > 1e-4);
    if (!state_changed && ios_ui_rects_last_ns != 0 &&
        (now_ns >= ios_ui_rects_last_ns) && (now_ns - ios_ui_rects_last_ns) < 60000000ull) {
        return;
    }
    ios_ui_rects_last_ns = now_ns;
    ios_ui_rects_last_ctx = cur_ctx;
    ios_ui_rects_last_epoch = epoch;
    ios_ui_rects_last_factor = factor;

    int gw = 0, gh = 0;
    void_input_screen_size(&gw, &gh);
    int32_t root_w = (int32_t)MEM32(root + 0x2C), root_h = (int32_t)MEM32(root + 0x30);
    s2_ui_rect_snapshot_t tmp;
    if (gw <= 0 || gh <= 0 || root_w <= 0 || root_h <= 0) {
        s2_ui_rect_reset(&tmp, 0, 0, 0, 0);
        pthread_mutex_lock(&ios_ui_rects_lock);
        ios_ui_rects_pub = tmp;
        pthread_mutex_unlock(&ios_ui_rects_lock);
        return;
    }
    if (cur_ctx & S2_TOUCH_LOADING) {
        s2_ui_rect_reset(&tmp, gw, gh, 1, 0);
        pthread_mutex_lock(&ios_ui_rects_lock);
        ios_ui_rects_pub = tmp;
        pthread_mutex_unlock(&ios_ui_rects_lock);
        return;
    }
    unsigned mode = cur_ctx & ~S2_TOUCH_FOCUSED_TEXT;
    if (mode == S2_TOUCH_CHOOSER) {
        s2_ui_rect_reset(&tmp, gw, gh, 1, 1);
        pthread_mutex_lock(&ios_ui_rects_lock);
        ios_ui_rects_pub = tmp;
        pthread_mutex_unlock(&ios_ui_rects_lock);
        return;
    }

    s2_ui_rect_reset(&tmp, gw, gh, 1, 0);
    int32_t btn_pad = (int32_t)(5.0 * factor + 0.5);
    int32_t proc_pad = (int32_t)(2.0 * factor + 0.5);
    int32_t pie_pad = (int32_t)(8.0 * factor + 0.5);

    uint32_t modal = s2_touch_modal_window();
    if (modal && modal != root && modal != scene_window && void_vm_readable(modal, 0xEC) &&
        MEM32(modal + 4) == manager && (MEM32(modal + 0xE8) & 1u)) {
        int32_t mw = (int32_t)MEM32(modal + 0x2C) - (int32_t)MEM32(modal + 0x24);
        int32_t mh = (int32_t)MEM32(modal + 0x30) - (int32_t)MEM32(modal + 0x28);
        if (mw > 0 && mh > 0 && ((int64_t)mw * 100 < (int64_t)root_w * 96 || (int64_t)mh * 100 < (int64_t)root_h * 96)) {
            s2_ios_ui_rects_add_win(&tmp, modal, factor, root_w, root_h, 0);
        }
    }

    uint32_t stack[512] = { root };
    unsigned pending = 1, visited = 0;
    while (pending && ++visited <= 2048) {
        uint32_t w = stack[--pending];
        if (!void_vm_readable(w, 0xEC) || MEM32(w + 4) != manager) continue;
        uint32_t fl = MEM32(w + 0xE8);
        if (!(fl & 1u)) continue;
        uint32_t vt = MEM32(w);

        /* Always recurse into visible children (even for root, scene_window, and transparent HUD wrappers). */
        uint32_t list = MEM32(w + 0x54);
        if (list && void_vm_readable(list, 12)) {
            uint32_t head = MEM32(list);
            uint32_t node = (head && void_vm_readable(head, 12)) ? MEM32(head) : 0;
            for (unsigned n = 0; node && node != head && n < 512 && void_vm_readable(node, 12); ++n) {
                uint32_t child = MEM32(node + 8);
                if (child && void_vm_readable(child, 0xEC) && MEM32(child + 0x58) == w && pending < 512) {
                    stack[pending++] = child;
                }
                node = MEM32(node);
            }
        }

        if (w == root || w == scene_window) continue;
        if (vt == 0xA0DDA24Cu && (fl & 3u) == 3u) {
            s2_ios_ui_rects_add_win(&tmp, w, factor, root_w, root_h, pie_pad);
            continue;
        }
        if ((fl & 0x200000u) || vt == 0xA0DE3704u || touch_live_hud_background(w)) continue;
        int32_t wl = (int32_t)MEM32(w + 0x24), wt = (int32_t)MEM32(w + 0x28);
        int32_t wr = (int32_t)MEM32(w + 0x2C), wb = (int32_t)MEM32(w + 0x30);
        int32_t ww = wr - wl, wh = wb - wt;
        if (ww <= 0 || wh <= 0 || ww > root_w || wh > root_h) continue;
        if ((int64_t)ww * 100 >= (int64_t)root_w * 65 && (int64_t)wh * 100 >= (int64_t)root_h * 50) continue;

        if (vt == 0xA0E53EECu && (fl & 3u) == 3u) {
            s2_ios_ui_rects_add_win(&tmp, w, factor, root_w, root_h, btn_pad);
            continue;
        }
        const char *type = touch_type(w);
        if (!type[0] || !strcmp(type, ".?AVcTSWinSceneGraph@@") ||
            !strcmp(type, ".?AVcTSWinGenTransp@@") ||
            !strcmp(type, ".?AVcTSWinMultiIconCalloutBox@@")) continue;

        if ((!strcmp(type, ".?AVcGZWinBtn@@") && (fl & 2u)) ||
            strstr(type, "cGZWinSlider@@") || strstr(type, "cGZWinScrollbar") ||
            strstr(type, "cGZWinSpinner@@") ||
            !strcmp(type, ".?AVcGZWinTextEdit@@") || !strcmp(type, ".?AVcGZWinLineInput@@")) {
            s2_ios_ui_rects_add_win(&tmp, w, factor, root_w, root_h, btn_pad);
        } else if (strstr(type, "cGZWinGrid@@") || strstr(type, "cGZWinListBox@@") ||
                   strstr(type, "cGZWinTreeView") || !strcmp(type, ".?AVcTSWinListBox@@") ||
                   touch_bound_catalog_proc(w) || touch_town_catalog_proc(w)) {
            s2_ios_ui_rects_add_win(&tmp, w, factor, root_w, root_h, 0);
        } else if (s2_ios_has_interactive_proc(w)) {
            s2_ios_ui_rects_add_win(&tmp, w, factor, root_w, root_h, proc_pad);
        }
    }

    pthread_mutex_lock(&ios_ui_rects_lock);
    ios_ui_rects_pub = tmp;
    pthread_mutex_unlock(&ios_ui_rects_lock);
}

int s2_ios_point_hits_game_ui(int gx, int gy)
{
    pthread_mutex_lock(&ios_ui_rects_lock);
    int hit = s2_ui_rect_hit_test(&ios_ui_rects_pub, gx, gy);
    pthread_mutex_unlock(&ios_ui_rects_lock);
    return hit;
}
#endif

/* Scene hit is tool slot 29 (0xA078D789) on these vtables. Buy/Build scan only the empty Hand and the sledgehammer. */
static int touch_world_pick_tool(uint32_t tool)
{
    if (!tool || !void_vm_readable(tool, 8)) return 0;
    uint32_t table = MEM32(tool), scene = MEM32(tool + 4);
    unsigned mode = s2_touch_context();
    if (!scene || !void_vm_readable(scene, 4)) return 0;
    if (mode == S2_TOUCH_LIVE && table == 0xA0DE9374u) return 1;
    if (mode != S2_TOUCH_BUY && mode != S2_TOUCH_BUILD) return 0;
    if (table == 0xA0DEB3D0u) return 1;
    return table == 0xA0DE83FCu && touch_object_kind(tool) == 1;
}

static int touch_world_owner(uint32_t manager, uint32_t tool, uint32_t root, unsigned epoch, unsigned origin)
{
    /* Same pointer can become a held object, or Buy can become Live/Build, between callbacks. */
    return s2_touch_context() == origin && touch_world_pick_tool(tool) &&
        s2_touch_layout_epoch() == epoch &&
        win_manager == manager && void_vm_readable(manager, 0x48) &&
        MEM32(manager + 0x44) == root && !MEM32(manager + 0x34) &&
        tool_handler && void_vm_readable(tool_handler, 0x24) && MEM32(tool_handler + 0x20) == tool;
}

static uint64_t touch_world_object(uint32_t node, uint32_t hit_position)
{
    if (!node || !void_vm_readable(node, 4) || !void_vm_readable(MEM32(node), 0x1EC)) return 0;
    /* The original click resolves the scene hit to a simulation object at the hit point. */
    uint32_t object = void_call_guest_this(MEM32(MEM32(node) + 0x1E8), node, 1, &hit_position);
    if (!object || !void_vm_readable(object, 4) || !void_vm_readable(MEM32(object), 0x4AC)) return 0;
    uint32_t table = MEM32(object), slot = 59;
    if (void_call_guest_this(MEM32(table + 0x188), object, 0, NULL) == 19 &&
        void_call_guest_this(MEM32(table + 0x34), object, 1, &slot) != 167) return 0;
    uint32_t primary = void_call_guest_this(MEM32(table + 0x1E0), object, 0, NULL);
    if (primary && void_vm_readable(primary, 4) && void_vm_readable(MEM32(primary), 0x4AC)) object = primary;
    uint16_t id = (uint16_t)void_call_guest_this(MEM32(MEM32(object) + 0xBC), object, 0, NULL);
    return (uint64_t)id << 32 | object;
}

static void touch_world_name(s2_world_target *target, uint32_t string)
{
    uint32_t object = (uint32_t)target->key;
    void_call_guest_this(0xA0144F5Bu, string, 0, NULL);
    void_call_guest_this(MEM32(MEM32(object) + 0x4A8), object, 1, &string);
    unsigned n = void_call_guest_this(0xA0149D00u, string, 0, NULL);
    uint32_t data = void_call_guest_this(0xA01ACD4Fu, string, 0, NULL);
    if (n && n < sizeof target->name && data && void_vm_readable(data, n))
        memcpy(target->name, GPTR(data), n);
    void_call_guest_this(0xA0141455u, string + 4, 0, NULL);
}

static uint32_t touch_scene_method(uint32_t node, unsigned offset)
{
    if (!node || !void_vm_readable(node, 4)) return 0;
    uint32_t table = MEM32(node);
    if (!table || !void_vm_readable(table, offset + 4)) return 0;
    uint32_t method = MEM32(table + offset);
    return void_dispatch_find(method) ? method : 0;
}

static uint32_t touch_world_member(uint32_t object, unsigned offset)
{
    uint32_t method = touch_scene_method(object, offset);
    return method ? void_call_guest_this(method, object, 0, NULL) : 0;
}

static uint32_t touch_world_guid(uint32_t object)
{
    uint32_t definition = touch_world_member(object, 0x100);
    if (!void_vm_readable(definition, 4) || MEM32(definition) != 0xA0DC3B30u) return 0;
    return void_call_guest_this(0xA041B670u, definition, 1, (uint32_t[]){201});
}

static int touch_world_phone_base(uint32_t object)
{
    switch (touch_world_guid(object)) {
    case 0x6C734D8Cu: case 0x6C7EF3B7u: case 0xECA6E041u:
    case 0x11243517u: case 0x3124350Fu: case 0x34250E7Eu: case 0x74250E9Cu:
        return 1;
    default: return 0;
    }
}

static int touch_world_phone_duplicate(const s2_world_targets *targets, uint32_t object)
{
    uint32_t guid = touch_world_guid(object);
    if (guid != 0x6C734DB3u && guid != 0xCCA8324Cu && guid != 0x112437F8u && guid != 0x342B59C8u) return 0;
    uint32_t holder = touch_world_member(object, 0x11C);
    uint32_t attribute = touch_scene_method(object, 0x3C);
    /* Create Handset stores the base's object ID in handset attribute zero. */
    uint16_t base = attribute && guid != 0xCCA8324Cu
        ? (uint16_t)void_call_guest_this(attribute, object, 1, (uint32_t[]){0}) : 0;
    for (unsigned i = 0; i < targets->count; ++i) {
        uint64_t key = targets->items[i].key;
        uint32_t candidate = (uint32_t)key;
        if (candidate != object && (candidate == holder || (base && base == (uint16_t)(key >> 32))) &&
            touch_world_phone_base(candidate)) return 1;
    }
    return 0;
}

static void touch_world_bounds(uint32_t node, uint32_t scratch, float bounds[6], unsigned *remaining, int root)
{
    uint32_t is_type = touch_scene_method(node, 0x64);
    if (!is_type || !*remaining) return;
    --*remaining;
    /* A slotted object has its own target and must not pull the supporting object's center. */
    if (!root && (void_call_guest_this(is_type, node, 1, (uint32_t[]){0xFA1C39EDu}) & 255)) return;

    /* cIRenderableNode extends cIBoundedNode. Ignore room, cutout and collision bounds. */
    uint32_t get_bounds = (void_call_guest_this(is_type, node, 1, (uint32_t[]){0x1C585E30u}) & 255)
        ? touch_scene_method(node, 0x120) : 0;
    if (get_bounds && void_call_guest_this(get_bounds, node, 1, &scratch) == scratch) {
        float part[6];
        memcpy(part, GPTR(scratch), sizeof part);
        int valid = 1, extent = 0;
        for (unsigned i = 0; i < 3; ++i) {
            valid &= isfinite(part[i + 3] - part[i]) && part[i] <= part[i + 3];
            extent |= part[i] < part[i + 3];
        }
        if (valid && extent) for (unsigned i = 0; i < 3; ++i) {
            bounds[i] = fminf(bounds[i], part[i]);
            bounds[i + 3] = fmaxf(bounds[i + 3], part[i + 3]);
        }
    }
    uint32_t first_child = touch_scene_method(node, 0x9C);
    uint32_t child = first_child ? void_call_guest_this(first_child, node, 0, NULL) : 0;
    while (child && *remaining) {
        uint32_t next_sibling = touch_scene_method(child, 0x98);
        unsigned before = *remaining;
        touch_world_bounds(child, scratch, bounds, remaining, 0);
        if (!next_sibling || *remaining == before) break;
        child = void_call_guest_this(next_sibling, child, 0, NULL);
    }
}

static void touch_world_anchor(s2_world_target *target, uint32_t node, uint32_t view, uint32_t scratch, int width, int height)
{
    if (!void_vm_readable(view, 16) || MEM32(view) != 0xA0DD8CB8u || !MEM32(view + 12)) return;
    float bounds[6] = { INFINITY, INFINITY, INFINITY, -INFINITY, -INFINITY, -INFINITY };
    unsigned remaining = 128;
    touch_world_bounds(node, scratch, bounds, &remaining, 1);
    /* shortcut: use the hit when the scene has no usable model bounds or the center is offscreen. */
    if (!remaining || !isfinite(bounds[0])) return;
    float center[3];
    for (unsigned i = 0; i < 3; ++i) center[i] = bounds[i] * .5f + bounds[i + 3] * .5f;
    memcpy(GPTR(scratch + 24), center, sizeof center);
    /* cTSWinSceneGraph projects world coordinates into the same screen space as its picker. */
    uint32_t args[] = { scratch, scratch + 24 };
    if (void_call_guest_this(0xA05BD6B6u, view, 2, args) != scratch) return;
    int x = (int)MEM32(scratch), y = (int)MEM32(scratch + 4);
    if (x >= 0 && x < width && y >= 0 && y < height) {
        target->anchor_x = x;
        target->anchor_y = y;
    }
}

static int touch_world_scan(uint32_t manager, uint32_t tool, uint32_t root, int x, int y,
    int radius, uint64_t expected, s2_world_targets *out)
{
    unsigned epoch = s2_touch_layout_epoch(), origin = s2_touch_context();
    uint32_t stack = g_esp, scratch = stack - 64;
    if (!touch_world_pick_tool(tool) ||
        !touch_world_owner(manager, tool, root, epoch, origin) || !void_vm_writable(scratch, 64)) {
        if (!expected) {
            out->count = 1;
            out->items[0] = (s2_world_target){ .x = x, .y = y, .anchor_x = x, .anchor_y = y };
        }
        return expected == 0;
    }

    uint64_t began = void_monotonic_ns(), scan_done = began, actions_done = began;
    unsigned rays = 0;
    int coarse = !expected && origin == S2_TOUCH_LIVE && target_scan_sparse;
    /* A single reported surface represents the terrain anywhere in the tap area. */
    s2_world_target ground = {0};
    int distances[S2_WORLD_TARGET_LIMIT];
    uint32_t nodes[S2_WORLD_TARGET_LIMIT];
    int ground_distance = radius * radius + 1;
    struct { uint32_t node; uint64_t key; } cache[32];
    unsigned cached = 0;
    int width, height;
    void_input_screen_size(&width, &height);
    g_esp = scratch;
    if (expected) radius = 0;
    int sparse_stride = 1, outer = radius;
    while (sparse_stride < (radius + 2) / 3) sparse_stride *= 2;
    while (outer > 0) {
        int ring = outer * outer;
        int step = ring > 32 * 32 ? 8 : ring > 16 * 16 ? 4 : ring > 8 ? 2 : 1;
        if (!(outer % step)) break;
        --outer;
    }
    /* Resolve the exact finger first. The Live disk keeps a dense 3x3
     * centre and a bounded coarse grid for ambiguity/near misses. We still
     * enumerate the disk on a centre hit: it must not suppress the chooser.
     * A centre terrain hit also avoids repeated terrain casts farther out. */
    for (int pass = coarse ? 0 : 1; pass < (coarse ? 3 : 2); ++pass) {
      /* Refine a coarse miss as well as ambiguity: thin off-centre objects
       * can fall between coarse rays. The original disk bounds the ray count;
       * one coarse object retains the fast path. */
      if (pass == 2 && out->count == 1) break;
      int extent = pass ? radius : 0;
      for (int dy = -extent; dy <= extent; ++dy) {
        for (int dx = -extent; dx <= extent; ++dx) {
            if (coarse && pass && !dx && !dy) continue;
            int sx = x + dx, sy = y + dy, distance = dx * dx + dy * dy;
            if (distance > radius * radius || sx < 0 || sy < 0 || sx >= width || sy >= height) continue;
            int step = distance > 32 * 32 ? 8 : distance > 16 * 16 ? 4 : distance > 8 ? 2 : 1;
            if (dx % step || dy % step) continue;
            int sparse_point = distance <= 2 || !(dx % sparse_stride || dy % sparse_stride) ||
                (!dx && (dy == outer || dy == -outer)) || (!dy && (dx == outer || dx == -outer));
            if (coarse && ((pass == 1 && !sparse_point) || (pass == 2 && sparse_point))) continue;
            uint32_t hit = s2_ui_pick(root, sx, sy);
            if (!touch_world_owner(manager, tool, root, epoch, origin)) goto stale;
            if (!hit || (hit != scene_window && strcmp(touch_type(hit), ".?AVcTSWinSceneGraph@@"))) continue;

            uint32_t args[5] = { (uint32_t)sx, (uint32_t)sy, 0, scratch, 0 };
            ++rays;
            uint32_t node = void_call_guest_this(0xA078D789u, tool, 5, args);
            uint64_t key = 0;
            if (node) {
                unsigned i = 0;
                while (i < cached && cache[i].node != node) ++i;
                if (i < cached) key = cache[i].key;
                else {
                    key = touch_world_object(node, scratch);
                    if (cached < sizeof cache / sizeof cache[0]) {
                        cache[cached].node = node;
                        cache[cached++].key = key;
                    }
                }
            }
            if (!key && distance < ground_distance &&
                (void_call_guest_this(0xA068C4C1u, tool, 3, (uint32_t[]){(uint32_t)sx, (uint32_t)sy, scratch}) & 255)) {
                ground = (s2_world_target){ .key = UINT64_MAX, .x = sx, .y = sy, .anchor_x = sx, .anchor_y = sy };
                ground_distance = distance;
            }
            if (expected) {
                g_esp = stack;
                return (key ? key == expected : ground.key == expected) && touch_world_owner(manager, tool, root, epoch, origin);
            }
            if (!key) continue;
            unsigned i = 0;
            while (i < out->count && out->items[i].key != key) ++i;
            if (i == out->count) {
                ++out->count;
                distances[i] = radius * radius + 1;
            }
            if (distance < distances[i]) {
                out->items[i] = (s2_world_target){ .key = key, .x = sx, .y = sy, .anchor_x = sx, .anchor_y = sy };
                nodes[i] = node;
                distances[i] = distance;
            }
        }
    }
    }
    scan_done = void_monotonic_ns();
    if (expected || !touch_world_owner(manager, tool, root, epoch, origin)) goto stale;
    for (unsigned i = 1; i < out->count; ++i) {
        s2_world_target target = out->items[i];
        uint32_t node = nodes[i];
        int distance = distances[i];
        unsigned j = i;
        for (; j > 0 && distance < distances[j - 1]; --j) {
            out->items[j] = out->items[j - 1];
            nodes[j] = nodes[j - 1];
            distances[j] = distances[j - 1];
        }
        out->items[j] = target;
        nodes[j] = node;
        distances[j] = distance;
    }
    int live_action = s2_touch_context() == S2_TOUCH_LIVE && MEM32(tool) == 0xA0DE9374u;
    if (live_action && out->count && void_vm_readable(0xA10CC288u, 4)) {
        /* StandardAction uses this test for the currently selected Sim. */
        uint32_t simulator = MEM32(0xA10CC288u);
        uint32_t actor = touch_world_member(touch_world_member(simulator, 104), 156);
        uint32_t service = actor ? touch_world_member(simulator, 60) : 0;
        uint32_t test = touch_scene_method(service, 72);
        struct timespec started;
        int timed = !clock_gettime(CLOCK_MONOTONIC, &started);
        unsigned count = 0;
        for (unsigned i = 0; test && i < out->count; ++i) {
            struct timespec now;
            /* shortcut: show confirmed options only, until action testing can be spread across frames. */
            if (i && timed && !clock_gettime(CLOCK_MONOTONIC, &now) &&
                (now.tv_sec - started.tv_sec) * 1000000000LL + now.tv_nsec - started.tv_nsec >= 120000000) break;
            uint32_t args[] = { actor, (uint32_t)out->items[i].key };
            int available = void_call_guest_this(test, service, 2, args) & 255;
            if (!touch_world_owner(manager, tool, root, epoch, origin)) goto stale;
            if (!available) continue;
            out->items[count] = out->items[i];
            nodes[count++] = nodes[i];
        }
        if (test) out->count = count;
    }
    actions_done = void_monotonic_ns();
    unsigned count = 0;
    for (unsigned i = 0; i < out->count; ++i) {
        if (live_action && out->count > 1 && touch_world_phone_duplicate(out, (uint32_t)out->items[i].key)) continue;
        out->items[count] = out->items[i];
        nodes[count++] = nodes[i];
    }
    out->count = count;
    if (!touch_world_owner(manager, tool, root, epoch, origin)) goto stale;
    if (out->count > 1) {
        uint32_t view = MEM32(tool + 4);
        for (unsigned i = 0; i < out->count; ++i) {
            touch_world_anchor(&out->items[i], nodes[i], view, scratch, width, height);
            if (!touch_world_owner(manager, tool, root, epoch, origin)) goto stale;
            touch_world_name(&out->items[i], scratch + 16);
            if (!touch_world_owner(manager, tool, root, epoch, origin)) goto stale;
        }
    }
    /* A separate target choice is needed only when at least two objects were hit. */
    if (out->count == 0 || (out->count > 1 && ground.key)) out->items[out->count++] = ground.key ? ground :
        (s2_world_target){ .x = x, .y = y, .anchor_x = x, .anchor_y = y };
    if (target_logs < 32) void_log("[touch-target-cost] rays=%u sparse=%d scan=%.3f actions=%.3f finish=%.3f ms",
        rays, coarse, (scan_done - began) / 1000000.0,
        (actions_done - scan_done) / 1000000.0, (void_monotonic_ns() - actions_done) / 1000000.0);
    g_esp = stack;
    return 1;

stale:
    out->count = 0;
    g_esp = stack;
    return 0;
}

static uint64_t slider_receipt(unsigned serial, int result, int before, int after)
{
    unsigned b = before >= -100 && before <= 100 ? (unsigned)(before + 101) : 0;
    unsigned a = after >= -100 && after <= 100 ? (unsigned)(after + 101) : 0;
    return (uint64_t)serial << 32 | (unsigned)result | b << 8 | a << 16;
}

static void slider_expire(void)
{
    struct timespec now;
    if (slider_state == SLIDER_QUEUED && (clock_gettime(CLOCK_MONOTONIC, &now) ||
        now.tv_sec > slider_expiry.tv_sec ||
        (now.tv_sec == slider_expiry.tv_sec && now.tv_nsec >= slider_expiry.tv_nsec))) {
        slider_state = SLIDER_CANCELLED; slider_result = S2_SLIDER_CANCELLED;
        pick_pending = 0; ++pick_serial;
        pthread_cond_broadcast(&pick_ready);
    }
}

uint64_t s2_touch_slider_status(unsigned serial)
{
    pthread_mutex_lock(&pick_lock);
    slider_expire();
    uint64_t result = serial && slider_serial == serial ? slider_receipt(serial,
        slider_state == SLIDER_QUEUED || slider_state == SLIDER_STARTED ? S2_SLIDER_IN_PROGRESS : slider_result,
        slider_before, slider_after) : 0;
    pthread_mutex_unlock(&pick_lock);
    return result;
}

static uint64_t touch_begin_command(int x, int y, int delta, uint64_t tool, unsigned context, uint64_t size, unsigned epoch)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) return S2_SLIDER_REJECTED;
#endif
    struct timespec until, expiry;
    if (clock_gettime(CLOCK_REALTIME, &until) || clock_gettime(CLOCK_MONOTONIC, &expiry)) return S2_SLIDER_REJECTED;
    until.tv_nsec += 80000000;
    /* Tool commands outlive the UI wait: two slow frames must still reach the owner. */
    if (tool) expiry.tv_sec += 2; else expiry.tv_nsec += 80000000;
    if (until.tv_nsec >= 1000000000) { ++until.tv_sec; until.tv_nsec -= 1000000000; }
    if (expiry.tv_nsec >= 1000000000) { ++expiry.tv_sec; expiry.tv_nsec -= 1000000000; }
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    if (slider_state == SLIDER_QUEUED || slider_state == SLIDER_STARTED || ui_command_kind || ui_command_started) { pthread_mutex_unlock(&pick_lock); return S2_SLIDER_BUSY; }
    unsigned serial = ++pick_serial;
    if (!serial) serial = ++pick_serial;
    slider_serial = serial; slider_state = SLIDER_QUEUED; slider_delta = delta;
    rotate_request.tool = tool; rotate_request.context = context;
    rotate_request.size = size; rotate_request.epoch = epoch;
    slider_result = S2_SLIDER_IN_PROGRESS; slider_before = slider_after = -101; slider_expiry = expiry;
    pick_x = x; pick_y = y; pick_pending = 1; pick_diagnostic = 0;
    int queued = void_input_touch_barrier(serial);
    while (queued && slider_serial == serial && (slider_state == SLIDER_QUEUED || slider_state == SLIDER_STARTED))
        if (pthread_cond_timedwait(&pick_ready, &pick_lock, &until)) break;
    if (slider_serial == serial && slider_state == SLIDER_QUEUED && (!queued || !tool)) {
        slider_state = SLIDER_CANCELLED; slider_result = S2_SLIDER_CANCELLED;
        pick_pending = 0; ++pick_serial;
    }
    uint64_t result = slider_serial == serial ? slider_receipt(serial, slider_result, slider_before, slider_after) :
        slider_receipt(serial, S2_SLIDER_UNKNOWN, -101, -101);
    pthread_mutex_unlock(&pick_lock);
    return result;
}

uint64_t s2_touch_slider_step(int x, int y, int delta)
{
    if (delta != -1 && delta != 1) return S2_SLIDER_REJECTED;
    return touch_begin_command(x, y, delta, 0, 0, 0, 0);
}

#ifdef __APPLE__
static int touch_placement_context(unsigned context);
#endif

uint64_t s2_touch_rotate_object(int x, int y, uint64_t tool, unsigned context, uint64_t size, unsigned epoch, int direction)
{
#ifdef __APPLE__
    if ((direction != -1 && direction != 1) || !touch_placement_context(context) || !tool || (uint32_t)tool != 2 ||
#else
    if ((direction != -1 && direction != 1) || (context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) || !tool || (uint32_t)tool != 2 ||
#endif
        !touch_layout_matches(context, size, epoch)) return S2_SLIDER_REJECTED;
    return touch_begin_command(x, y, direction > 0 ? 3 : 0, tool, context, size, epoch);
}

uint64_t s2_touch_height_object(int x, int y, uint64_t tool, unsigned context, uint64_t size, unsigned epoch, int direction)
{
    if ((direction != -1 && direction != 1) || (context != S2_TOUCH_BUY && context != S2_TOUCH_BUILD) ||
        !tool || tool != atomic_load(&shown_height_tool) || !touch_layout_matches(context, size, epoch)) {
        void_log("[touch-height] direction=%d result=rejected scope/capability", direction);
        return S2_SLIDER_REJECTED;
    }
    uint64_t receipt = touch_begin_command(x, y, direction > 0 ? 4 : 5, tool, context, size, epoch);
    void_log("[touch-height] direction=%d receipt=%llu", direction, (unsigned long long)receipt);
    return receipt;
}

int s2_touch_object_height_capable(uint64_t token)
{
    unsigned mode = s2_touch_context();
    return (mode == S2_TOUCH_BUY || mode == S2_TOUCH_BUILD) && token &&
        token == s2_touch_tool_token() && token == atomic_load(&shown_height_tool);
}

uint64_t s2_touch_fill_room(int x, int y, uint64_t tool, unsigned context, uint64_t size, unsigned epoch)
{
    if (context != S2_TOUCH_BUILD || !tool || (uint32_t)tool != 3 ||
        !touch_layout_matches(context, size, epoch)) return S2_SLIDER_REJECTED;
    return touch_begin_command(x, y, 2, tool, context, size, epoch);
}

/* Explicit touchpick diagnostics: query the original interface, never focus/set. */
static void touch_log_slider(uint32_t manager, uint32_t hit)
{
    if (strcmp(touch_type(hit), ".?AVcGZWinSlider@@") || !void_vm_readable(hit, 0x12D) ||
        !void_vm_readable(MEM32(hit), 0x29C)) return;
    uint32_t table = MEM32(hit), qi_fn = MEM32(table), slot = g_esp - 4;
    uint32_t slider = 0, iface_table = 0, value_fn = 0, min_fn = 0, max_fn = 0;
    int retained = 0, value = 0, minimum = 0, maximum = 0, read = 0, accept = -1, member = -1;
    if (qi_fn == 0xA0957FE3u && void_vm_writable(slot, 4)) {
        uint32_t old = MEM32(slot), args[2] = { 0x21325207u, slot };
        g_esp = slot; MEM32(slot) = 0;
        retained = void_call_guest_this(qi_fn, hit, 2, args) & 0xFFu;
        slider = MEM32(slot); MEM32(slot) = old; g_esp += 4;
        if (retained) {
            if (slider && void_vm_readable(slider, 0x14) && void_vm_readable(MEM32(slider), 0x28)) {
                iface_table = MEM32(slider); value_fn = MEM32(iface_table + 0x10);
                min_fn = MEM32(iface_table + 0x1C); max_fn = MEM32(iface_table + 0x24);
                if (value_fn == 0xA0957FA3u) { value = (int)void_call_guest_this(value_fn, slider, 0, NULL); read |= 1; }
                if (min_fn == 0xA0046390u) { minimum = (int)void_call_guest_this(min_fn, slider, 0, NULL); read |= 2; }
                if (max_fn == 0xA0145770u) { maximum = (int)void_call_guest_this(max_fn, slider, 0, NULL); read |= 4; }
            }
            uint32_t mask = 0x8000u;
            accept = void_call_guest_this(MEM32(table + 0x148), hit, 1, &mask) & 0xFFu;
            if (manager && void_vm_readable(manager, 4) && void_vm_readable(MEM32(manager), 0x5C))
                member = void_call_guest_this(MEM32(MEM32(manager) + 0x58), manager, 1, &hit) & 0xFFu;
            void_call_guest_this(MEM32(MEM32(hit) + 8), hit, 0, NULL);
        }
    }
    uint32_t focus = manager && void_vm_readable(manager, 0x3C) ? MEM32(manager + 0x38) : 0;
    void_log("[touch] slider win=%08X vtable=%08X qiFn=%08X qi=%d iface=%08X ifaceVtable=%08X valueFn=%08X minFn=%08X maxFn=%08X read=%X value=%d min=%d max=%d focus=%08X accept=%d member=%d",
        hit, table, qi_fn, retained, slider, iface_table, value_fn, min_fn, max_fn, read, value, minimum, maximum, focus, accept, member);
}

static int touch_slider_ready(uint32_t manager, uint32_t hit, int focused)
{
    unsigned context = s2_touch_context();
    return manager && manager == win_manager && void_vm_readable(manager, 0x48) &&
        (context == S2_TOUCH_CAS || (!focused && context == (S2_TOUCH_CAS | S2_TOUCH_FOCUSED_TEXT))) &&
        !MEM32(manager + 0x34) && hit && (!focused || MEM32(manager + 0x38) == hit) &&
        !strcmp(touch_type(hit), ".?AVcGZWinSlider@@") && void_vm_readable(hit, 0x12D) &&
        void_vm_readable(MEM32(hit), 0x29C) && MEM32(MEM32(hit)) == 0xA0957FE3u;
}

static int touch_slider_apply(uint32_t manager, uint32_t hit, int x, int y, int delta, int *before, int *after)
{
    const char *stage = "preFocus";
    uint32_t slider = 0, iface_table = 0, focus_return = 0, post_pick = 0;
    int retained = 0, minimum = 0, maximum = 0, current = 0, read = 0, accept_value = -1;
    int result = S2_SLIDER_REJECTED;
    if (!touch_slider_ready(manager, hit, 0)) goto slider_release;
    stage = "stack";
    uint32_t slot = g_esp - 4;
    if (!void_vm_writable(slot, 4)) goto slider_release;
    uint32_t old_slot = MEM32(slot);
    g_esp = slot; MEM32(slot) = 0;
    uint32_t qi[2] = { 0x21325207u, slot };
    stage = "QI";
    retained = void_call_guest_this(0xA0957FE3u, hit, 2, qi) & 0xFFu;
    slider = MEM32(slot);
    MEM32(slot) = old_slot; g_esp += 4;
    if (retained && slider == hit + 0xF8 && void_vm_readable(slider, 4) && void_vm_readable(MEM32(slider), 0x28)) {
        stage = "interface";
        uint32_t table = MEM32(slider);
        iface_table = table;
        if (MEM32(table + 0x10) == 0xA0957FA3u && MEM32(table + 0x14) == 0xA0958268u &&
            MEM32(table + 0x1C) == 0xA0046390u && MEM32(table + 0x24) == 0xA0145770u) {
            stage = "rangeBeforeFocus";
            minimum = (int)void_call_guest_this(0xA0046390u, slider, 0, NULL); read |= 1;
            if (minimum != 0 && minimum != -100) goto slider_release;
            maximum = (int)void_call_guest_this(0xA0145770u, slider, 0, NULL); read |= 2;
            if (maximum != 100) goto slider_release;
            uint32_t accept = 0x8000u;
            stage = "acceptBeforeFocus";
            accept_value = void_call_guest_this(MEM32(MEM32(hit) + 0x148), hit, 1, &accept) & 0xFFu;
            if (!accept_value) goto slider_release;
            if (MEM32(manager + 0x38) != hit) {
                stage = "focusMethod";
                if (!void_vm_readable(MEM32(manager), 0x9C) || MEM32(MEM32(manager) + 0x98) != 0xA09734CBu) goto slider_release;
                stage = "FocusReturn";
                focus_return = void_call_guest_this(0xA09734CBu, manager, 1, &hit);
                if (focus_return != hit) goto slider_release;
            }
            /* Focus callbacks can replace the UI; never reuse their old pick. */
            s2_touch_pump();
            stage = "postFocusGuard";
            if (!touch_slider_ready(manager, hit, 1)) goto slider_release;
            uint32_t root = MEM32(manager + 0x44), point[2] = { (uint32_t)x, (uint32_t)y };
            stage = "postRoot";
            if (!root || !void_vm_readable(root, 4) || !void_vm_readable(MEM32(root), 0xC0)) goto slider_release;
            stage = "postPick";
            post_pick = s2_ui_pick(root, x, y);
            if (post_pick != hit) goto slider_release;
            stage = "postPickGuard";
            if (!touch_slider_ready(manager, hit, 1)) goto slider_release;
            stage = "acceptAfterFocus";
            accept_value = void_call_guest_this(MEM32(MEM32(hit) + 0x148), hit, 1, &accept) & 0xFFu;
            if (!accept_value) goto slider_release;
            stage = "rangeAfterFocus";
            minimum = (int)void_call_guest_this(0xA0046390u, slider, 0, NULL); read |= 1;
            if (minimum != 0 && minimum != -100) goto slider_release;
            maximum = (int)void_call_guest_this(0xA0145770u, slider, 0, NULL); read |= 2;
            if (maximum != 100) goto slider_release;
            stage = "current";
            current = (int)void_call_guest_this(0xA0957FA3u, slider, 0, NULL); read |= 4;
            if (current >= minimum && current <= maximum && touch_slider_ready(manager, hit, 1)) {
                *before = *after = current;
                int desired = current + delta;
                if (desired < minimum) desired = minimum;
                if (desired > maximum) desired = maximum;
                result = S2_SLIDER_LIMIT;
                if (desired != current) {
                    uint32_t arg = (uint32_t)desired;
                    result = S2_SLIDER_FAILED;
                    stage = "setter";
                    if (void_call_guest_this(0xA0958268u, slider, 1, &arg) & 0xFFu) {
                        uint32_t table = MEM32(hit);
                        uint32_t id = void_call_guest_this(MEM32(table + 0x138), hit, 0, NULL);
                        uint32_t args[5] = { MEM32(hit + 0x5C), 3, 0x887113A4u, id, 0 };
                        /* Finish the original edit even if A3 changed focus/context. */
                        void_call_guest_this(MEM32(table + 0x298), hit, 5, args);
                        *after = (int)void_call_guest_this(0xA0957FA3u, slider, 0, NULL);
                        stage = "readback";
                        if (*after == desired) result = S2_SLIDER_CHANGED;
                    }
                }
            }
        }
    }
slider_release:
    if ((result == S2_SLIDER_REJECTED || result == S2_SLIDER_FAILED) && slider_reject_logs < 16) {
        ++slider_reject_logs;
        uint32_t focus = manager && void_vm_readable(manager, 0x3C) ? MEM32(manager + 0x38) : 0;
        uint32_t capture = manager && void_vm_readable(manager, 0x38) ? MEM32(manager + 0x34) : 0;
        uint32_t manager_table = manager && void_vm_readable(manager, 4) ? MEM32(manager) : 0;
        uint32_t focus_fn = manager_table && void_vm_readable(manager_table, 0x9C) ? MEM32(manager_table + 0x98) : 0;
        uint32_t table = hit && void_vm_readable(hit, 4) ? MEM32(hit) : 0;
        uint32_t qi_fn = table && void_vm_readable(table, 4) ? MEM32(table) : 0;
        void_log("[touch-step] reject stage=%s status=%d context=%X manager=%08X managerVtable=%08X focusFn=%08X hit=%08X type=%s focus=%08X capture=%08X qiFn=%08X qi=%d iface=%08X ifaceVtable=%08X read=%X min=%d max=%d current=%d accept=%d focusReturn=%08X postPick=%08X",
            stage, result, s2_touch_context(), manager, manager_table, focus_fn, hit, touch_type(hit), focus, capture, qi_fn, retained, slider, iface_table,
            read, minimum, maximum, current, accept_value, focus_return, post_pick);
    }
    if (retained) void_call_guest_this(MEM32(MEM32(hit) + 8), hit, 0, NULL);
    return result;
}

static int touch_fill_type(uint32_t tool)
{
    if (!tool || !void_vm_readable(tool, 0xC0) || !void_vm_writable(tool, 0xC0)) return 0;
    if (MEM32(tool) == 0xA0DE8DA8u && !strcmp(touch_type(tool), ".?AVcTSUserToolFloorPattern@@")) return 1;
    if (MEM32(tool) == 0xA0DE9DCCu && !strcmp(touch_type(tool), ".?AVcTSUserToolWallpaper@@")) return 2;
    return 0;
}

/* Field 0x52 is a Sim object field ID, NOT a byte offset. Match A067C414. */
static uint32_t height_sample_flags; /* game thread only, diagnostic field 0x52 */
static uint32_t height_trace_object; /* diagnostic only; never dereferenced after release */
static double height_trace_value;
static uint32_t height_reposition_tool; /* game-thread scope: update geometry at the frozen anchor */
static uint32_t touch_height_target(uint32_t tool)
{
    height_sample_flags = 0;
    if (touch_object_kind(tool) != 2) return 0;
    void_regs saved;
    void_regs_save(&saved);
    uint32_t object = 0;
    if (void_call_guest_this(0xA067BE89u, tool, 0, NULL) & 255) {
        uint32_t selected = void_call_guest_this(0xA067B182u, tool, 0, NULL);
        if (selected && void_vm_readable(selected, 0x60))
            object = void_call_guest_this(0xA0229B60u, selected, 0, NULL);
        if (object && void_vm_readable(object, 4) && void_vm_readable(MEM32(object), 0x2B4)) {
            uint32_t field = 0x52;
            height_sample_flags = void_call_guest_this(MEM32(MEM32(object) + 0x34), object, 1, &field);
            if (!(height_sample_flags & 0x200)) object = 0;
        } else object = 0;
    }
    void_regs_load(&saved);
    return object;
}

static double touch_height_read(uint32_t object)
{
    void_regs saved;
    void_regs_save(&saved);
    void_call_guest_this(MEM32(MEM32(object) + 0xB4), object, 0, NULL);
    double height = g_st[0];
    void_regs_load(&saved);
    return height;
}

#ifdef __APPLE__
static int touch_placement_context(unsigned context) {
    unsigned mode = context & ~S2_TOUCH_FOCUSED_TEXT;
    if (mode == S2_TOUCH_BUY || mode == S2_TOUCH_BUILD) return 1;
    if (mode == S2_TOUCH_LIVE) {
        int tool = s2_touch_tool();
        return tool == 2 || tool == 8;
    }
    return 0;
}
#endif

int s2_touch_object_preview(uint64_t token)
{
    unsigned context=s2_touch_context();
#ifdef VOID_HAS_CASTAWAY
    /* Java's merged lot context is what shows Buy/Build. The Base atom stays 0. */
    if (s2_is_castaway()) {
        if (s2_touch_cs_modal_active()) return 0;
        context = s2_touch_cs_lot_context();
        /* A catalog button's capture temporarily suppresses the lot sampler.
         * The completed world pick fence has already validated this mode. */
        if (!context) context = s2_touch_cs_world_context();
    }
#endif
#ifdef __APPLE__
    if (!touch_placement_context(context) || (uint32_t)token!=2 || token!=s2_touch_tool_token()) return 0;
#else
    if ((context!=S2_TOUCH_BUY && context!=S2_TOUCH_BUILD) || (uint32_t)token!=2 || token!=s2_touch_tool_token()) return 0;
#endif
    uint32_t object=atomic_load(&shown_object);
    if (!object) {
#ifdef VOID_HAS_CASTAWAY
        /* CS has no Base shown-object. A Buy/Build lot tap must still move the
         * held ghost (nativeMouseMove). The confirm click places it. */
        if (s2_is_castaway()) return 1;
#endif
        return 0;
    }
    atomic_store(&preview_object,object);return 1;
}

static int touch_object_preview_frozen(uint32_t tool)
{
    unsigned context=s2_touch_context();
#ifdef __APPLE__
    if (!touch_placement_context(context) || touch_object_kind(tool)!=2) return 0;
#else
    if ((context!=S2_TOUCH_BUY && context!=S2_TOUCH_BUILD) || touch_object_kind(tool)!=2) return 0;
#endif
    uint32_t selected=MEM32(tool+(MEM8(tool+0xFC)?0x68:0x64));
    return MEM32(selected+0x54)==3 && MEM32(selected+0x5C)!=atomic_load(&preview_object);
}

void sub_A06815D7_lifted(void);
void sub_A06815D7(void)
{
    /* Picking must not snap an owned object to the finger's ray. */
    if (touch_object_preview_frozen(g_ecx) && height_reposition_tool != g_ecx) { g_eax=(g_eax&~255u)|1u;g_esp+=8;return; }
    sub_A06815D7_lifted();
}

void sub_A067D1BD_lifted(void);
void sub_A067D1BD(void)
{
    unsigned context = s2_touch_context();
#ifdef __APPLE__
    int ok_ctx = touch_placement_context(context);
    int ok_tool = void_vm_readable(g_ecx, 0x100) &&
        (MEM32(g_ecx) == 0xA0DE83FCu || !strcmp(touch_type(g_ecx), ".?AVcTSUserToolInventoryObject@@"));
#else
    int ok_ctx = (context == S2_TOUCH_BUY || context == S2_TOUCH_BUILD);
    int ok_tool = void_vm_readable(g_ecx, 0x100) && MEM32(g_ecx) == 0xA0DE83FCu;
#endif
    if (ok_ctx && ok_tool) {
        /* A stationary mouse pickup still quantizes its ray; touch rotation is explicit. */
        g_eax = 1; g_esp += 8; return;
    }
    sub_A067D1BD_lifted();
}

void sub_A067D8A4_lifted(void);
void sub_A067D8A4(void)
{
    uint32_t slot=g_esp+4,argument=MEM32(slot);
    if(touch_object_preview_frozen(g_ecx)){
        uint32_t selected=MEM32(g_ecx+(MEM8(g_ecx+0xFC)?0x68:0x64));
        if(!void_vm_readable(selected,0x80)||!MEM8(selected+0x7D)||MEM32(selected+0x70)||!void_vm_writable(g_ecx+0x74,12)) { g_eax=(g_eax&~255u)|1u;g_esp+=8;return; }
        /* The undo record owns the exact original WorldLocation, including its floor. */
        memcpy(GPTR(g_ecx+0x74),GPTR(selected+0x60),12);MEM32(slot)=g_ecx+0x74;
    }
    sub_A067D8A4_lifted();MEM32(slot)=argument;
}

static uint32_t touch_fill_painter(uint32_t tool, int kind)
{
    uint32_t painter = MEM32(tool + (kind == 1 ? 0x64 : 0x50));
    return painter && void_vm_readable(painter, 0x64) &&
        MEM32(painter) == (kind == 1 ? 0xA0DEBC7Cu : 0xA0DEBFECu) ? painter : 0;
}

static int touch_town_navigation(void)
{
    unsigned context = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    uint32_t tool = tool_handler && void_vm_readable(tool_handler, 0x24) ? MEM32(tool_handler + 0x20) : 0;
    int town_tool = !strncmp(touch_type(tool), ".?AVcTSUserToolNeighborhood", sizeof ".?AVcTSUserToolNeighborhood" - 1);
    return last_world_context == S2_TOUCH_TOWN && (!context || context == S2_TOUCH_TOWN) &&
        (town_tool || (scene_owner && void_vm_readable(scene_owner, 4) && scene_window && void_vm_readable(scene_window, 0xEC) &&
        MEM32(scene_window) == 0xA0DD89FCu && MEM32(scene_window + 4) == win_manager &&
        !strcmp(touch_type(scene_window), ".?AVcTSWinSceneGraph@@"))) &&
        town_camera && void_vm_readable(town_camera, 0x458) && MEM32(town_camera) == 0xA0DBAABCu &&
        !strcmp(touch_type(town_camera), ".?AVcCameraNeighborhood@nTSSG@@");
}

/* Outside the menu-touch extract. The packet barrier stores Live only after a
 * scene pick, so Java never sees the checkbox (or the exact-mode floor chord)
 * on a lot that has not been picked yet. Read the same owner the packet
 * preflight uses, on the owner thread only, and publish Live/Buy/Build/Town. */
#ifdef VOID_HAS_CASTAWAY
static int cs_qa_trace_enabled(void)
{
    const char *data = void_data_dir();
    return data && strstr(data, "userdata-qa-") != NULL;
}

static void cs_publish_lot(void)
{
    pthread_mutex_lock(&pick_lock);
    uint32_t manager = cs_touch.manager, root = cs_touch.root;
    int owner = cs_touch.thread && cs_touch.thread == void_thread_id();
    int ready = owner && manager && root && !cs_touch.modal && !cs_touch.running && !cs_text_running;
    pthread_mutex_unlock(&pick_lock);
    if (!owner) return;
    unsigned context = 0;
    if (ready && cs_manager_root(manager) == root &&
        !(void_audio_pause_state() & 1u) && void_vm_readable(manager, 0x180) &&
        !MEM32(manager + 0x30) && !MEM32(manager + 0x38) && !MEM32(manager + 0x17C) &&
        void_vm_readable(0x014440ECu, 4)) {
        uint32_t lot = MEM32(0x014440ECu);
        if (lot && void_vm_readable(lot, 0x74) && MEM32(lot) == 0x011ACC80u) {
            uint32_t mode = MEM32(lot + 0x3C), object = MEM32(lot + 0x58), vt = 0;
            switch (mode) {
            case 2: vt = 0x011ACBD8u; context = S2_TOUCH_LIVE; break;
            case 3: vt = 0x011ACBF4u; context = S2_TOUCH_BUY; break;
            case 4: vt = 0x011ACBE0u; context = S2_TOUCH_BUILD; break;
            case 8: case 9: vt = 0x011ACA14u; context = S2_TOUCH_TOWN; break;
            case 11: vt = 0x011ACBF8u; context = S2_TOUCH_BUY; break;
            default: break;
            }
            if (!context || !object || MEM32(lot + 0x40) != mode ||
                !void_vm_readable(object, 4) || MEM32(object) != vt) context = 0;
        }
    }
    unsigned prev = atomic_exchange(&cs_lot_context, context);
    if (prev != context && cs_qa_trace_enabled())
        void_log("[touch] cs lot %X -> %X base=%X ui=%X world=%X",
                 prev, context, s2_touch_context(),
                 atomic_load(&cs_ui_context), atomic_load(&cs_packet_context));
}

static int cs_publish_on_owner(void)
{
    pthread_mutex_lock(&pick_lock);
    int owner = cs_touch.thread && cs_touch.thread == void_thread_id();
    pthread_mutex_unlock(&pick_lock);
    return owner;
}

void cs_publish_tool(void) __attribute__((weak));
#endif

#ifdef VOID_ANDROID_APP
void s2_world_label_install(void);
#endif

void s2_touch_pump(void)
{
#ifdef VOID_HAS_CASTAWAY
    /* Legacy sampling lives below. CS has no safe no-arg getter; the startup
     * file (and a later console command) is what shows the Shift checkbox. */
    if (s2_is_castaway()) {
#ifdef VOID_ANDROID_APP
        if (cs_touch.thread == void_thread_id()) s2_world_label_install();
#endif
        s2_cheats_sample_testing();
        cs_publish_lot();
        if (cs_publish_on_owner()) {
            unsigned lot = atomic_load(&cs_lot_context);
            if ((lot == S2_TOUCH_LIVE || lot == S2_TOUCH_BUY || lot == S2_TOUCH_BUILD) && cs_publish_tool)
                cs_publish_tool();
            else if (lot != S2_TOUCH_LIVE && lot != S2_TOUCH_BUY && lot != S2_TOUCH_BUILD)
                s2_touch_publish_sample(0, 0, 0, 0, 0, -1, 0);
        }
        return;
    }
#endif
    if (!win_manager) {
#ifdef __APPLE__
        s2_ios_ui_rects_clear();
        atomic_store(&focused_text_editable, 0);
        atomic_store(&unlisted_build_tool, 0);
        atomic_store(&build_tool_subkind, 0);
#endif
        atomic_store(&shown_height_tool, 0); atomic_store(&shown_cost, -1); atomic_store(&shown_tool, 0); atomic_store(&shown_fill_kind, 0); s2_touch_input_context(0); return;
    }
    if (win_manager_thread != void_thread_id()) return;
#ifdef VOID_ANDROID_APP
    s2_world_label_install();
#endif
    s2_touch_text_pump(win_manager);
    uint32_t focus = win_manager && void_vm_readable(win_manager, 0x3C) ? MEM32(win_manager + 0x38) : 0;
    uint32_t tool = tool_handler && void_vm_readable(tool_handler, 0x24) ? MEM32(tool_handler + 0x20) : 0;
    const char *type = touch_type(tool);
    unsigned input=touch_text(focus)?S2_TOUCH_FOCUSED_TEXT:0;
    unsigned world=s2_touch_context()&(S2_TOUCH_TOWN|S2_TOUCH_LIVE|S2_TOUCH_BUY|S2_TOUCH_BUILD);
    if(world)last_world_context=world;
    /* Reused world panels survive Options/Rewards; recover only from their exact active tool. */
    if(lot_camera&&!strcmp(type,".?AVcTSUserToolStandardAction@@")&&MEM32(tool)==0xA0DE9374u)input|=S2_TOUCH_LIVE;
    else if(!strcmp(type,".?AVcTSUserToolObject@@")&&MEM32(tool)==0xA0DE83FCu&&
        (last_world_context==S2_TOUCH_BUY||last_world_context==S2_TOUCH_BUILD))input|=last_world_context;
#ifdef __APPLE__
    else if(lot_camera&&!strcmp(type,".?AVcTSUserToolInventoryObject@@")&&
        (last_world_context==S2_TOUCH_LIVE||last_world_context==S2_TOUCH_BUY||last_world_context==S2_TOUCH_BUILD))
        input|=last_world_context;
#endif
    else if(touch_town_navigation()) input |= S2_TOUCH_TOWN;
    s2_touch_input_context(input);
#ifdef __APPLE__
    atomic_store(&focused_text_editable, s2_touch_text_editable(focus) ? 1 : 0);
    s2_ios_ui_rects_pump(s2_touch_context());
#endif
#if defined(__ANDROID__) || defined(__APPLE__)
    if (s2_touch_context() & (S2_TOUCH_TOWN | S2_TOUCH_LIVE | S2_TOUCH_BUY | S2_TOUCH_BUILD | S2_TOUCH_CAS))
        s2_cheats_sample_testing();
#endif
#ifdef __APPLE__
    static unsigned inv_diag_ctx = ~0u;
    static uint32_t inv_diag_tool = 0, inv_diag_vt = 0, inv_diag_obj = ~0u;
    static int inv_diag_kind = -99, inv_diag_hold = -99, inv_diag_town_sub = -99, inv_diag_unlisted = -99, inv_diag_build_sub = -99;
#endif
    if (strncmp(type, ".?AVcTSUserTool", 15)) {
#ifdef __APPLE__
        unsigned cur_ctx = s2_touch_context();
        uint32_t d_vt = (tool && void_vm_readable(tool, 4)) ? MEM32(tool) : 0;
        if (cur_ctx != inv_diag_ctx || tool != inv_diag_tool || d_vt != inv_diag_vt ||
            0 != inv_diag_kind || 0 != inv_diag_obj || -1 != inv_diag_hold ||
            0 != inv_diag_town_sub || 0 != inv_diag_unlisted || 0 != inv_diag_build_sub) {
            inv_diag_ctx = cur_ctx; inv_diag_tool = tool; inv_diag_vt = d_vt;
            inv_diag_kind = 0; inv_diag_obj = 0; inv_diag_hold = -1;
            inv_diag_town_sub = 0; inv_diag_unlisted = 0; inv_diag_build_sub = 0;
            void_log("[inv-diag] ctx=%X tool=%08X vt=%08X type=%s kind=%d obj=%08X invHold=-1 townSub=0 unlisted=0 buildSub=0",
                cur_ctx, tool, d_vt, type, 0, 0u);
        }
#endif
        touch_tool_clear();
        return;
    }
    uint32_t vtable = MEM32(tool);
    if (tool != shown_pointer || vtable != shown_vtable) {
        shown_pointer = tool; shown_vtable = vtable;
        if (!++tool_generation) ++tool_generation;
    }
    /* Observed identity, not a semantic transaction or an unseen ABA guarantee. */
    int kind = !strcmp(type, ".?AVcTSUserToolObject@@") ? touch_object_kind(tool) : touch_tool_kind(type);
    uint32_t object=0;
    if (kind==2) { uint32_t selected=MEM32(tool+(MEM8(tool+0xFC)?0x68:0x64));if(selected&&void_vm_readable(selected,0x60))object=MEM32(selected+0x5C); }
    int object_changed = atomic_load(&shown_object)!=object;
    if (object_changed) {
        atomic_store(&preview_object,0);atomic_store(&shown_object,object);
        /* A queued/repeated command must never transfer to a different held object. */
        if (!++tool_generation) ++tool_generation;
    }
    atomic_store(&shown_tool, (uint64_t)tool_generation << 32 | (unsigned)kind);
#ifdef __APPLE__
    {
        int cur_inv_hold = (kind == 8) ? touch_inventory_holding(tool) : -1;
        atomic_store(&inv_tool_holding, cur_inv_hold);
        int cur_town_sub = 0;
        if (kind == 7) {
            cur_town_sub = !strcmp(type, ".?AVcTSUserToolMoveLot@@") ? 2 : 1;
        }
        atomic_store(&town_tool_subkind, cur_town_sub);
        unsigned cur_ctx = s2_touch_context();
        unsigned cur_mode = cur_ctx & ~S2_TOUCH_FOCUSED_TEXT;
        int cur_unlisted = 0;
        if (kind == 0 && (cur_mode == S2_TOUCH_BUY || cur_mode == S2_TOUCH_BUILD) &&
            !strstr(type, "Camera") && !strstr(type, "Standard") && !strstr(type, "Navigation")) {
            cur_unlisted = 1;
        }
        atomic_store(&unlisted_build_tool, cur_unlisted);
        int cur_build_sub = 0;
        if ((cur_mode == S2_TOUCH_BUILD || cur_mode == S2_TOUCH_BUY) &&
            (strstr(type, "CurvedPool") || strstr(type, "PoolCorner"))) {
            cur_build_sub = 1; /* Hover-to-move, click-to-place, LeftDown would rotate */
        }
        atomic_store(&build_tool_subkind, cur_build_sub);
        if (cur_ctx != inv_diag_ctx || tool != inv_diag_tool || vtable != inv_diag_vt ||
            kind != inv_diag_kind || object != inv_diag_obj || cur_inv_hold != inv_diag_hold ||
            cur_town_sub != inv_diag_town_sub || cur_unlisted != inv_diag_unlisted ||
            cur_build_sub != inv_diag_build_sub) {
            inv_diag_ctx = cur_ctx; inv_diag_tool = tool; inv_diag_vt = vtable;
            inv_diag_kind = kind; inv_diag_obj = object; inv_diag_hold = cur_inv_hold;
            inv_diag_town_sub = cur_town_sub; inv_diag_unlisted = cur_unlisted;
            inv_diag_build_sub = cur_build_sub;
            void_log("[inv-diag] ctx=%X tool=%08X vt=%08X type=%s kind=%d obj=%08X invHold=%d townSub=%d unlisted=%d buildSub=%d",
                cur_ctx, tool, vtable, type, kind, object, cur_inv_hold, cur_town_sub, cur_unlisted, cur_build_sub);
        }
    }
#endif
    uint32_t height_target = kind == 2 ? touch_height_target(tool) : 0;
    atomic_store(&shown_height_tool, height_target ? atomic_load(&shown_tool) : 0);
    if (object_changed && height_trace_object) {
        uint32_t selected = vtable == 0xA0DE83FCu ? MEM32(tool + (MEM8(tool + 0xFC) ? 0x68 : 0x64)) : 0;
        unsigned state = selected && void_vm_readable(selected, 0x60) ? MEM32(selected + 0x54) : ~0u;
        void_log("[touch-height] selection-change previous=%08x last-height=%.4f kind=%d state=%u held=%08x",
            height_trace_object, height_trace_value, kind, state, object);
        height_trace_object = 0;
    }
    if (object_changed && kind == 2) {
        void_log("[touch-height] capability object=%08x field52=%04x capable=%d", object, height_sample_flags, height_target != 0);
        if (height_target) void_log("[touch-height] pickup object=%08x height=%.4f", height_target, touch_height_read(height_target));
    }
    atomic_store(&shown_fill_kind, touch_fill_type(tool));
    int cost = -1;
    if (kind == 2 && vtable == 0xA0DE83FCu) {
        void_regs saved;
        void_regs_save(&saved);
        /* The original affordability path queries this exact selected-object total. */
        cost = (int)void_call_guest_this(0xA067AD3Au, tool, 0, NULL);
        /* Unchanged previews have no transaction cost; show the object's value until placement. */
        uint32_t selected = MEM32(tool + (MEM8(tool + 0xFC) ? 0x68 : 0x64));
        if (!cost && selected && void_vm_readable(selected, 0x60) &&
            MEM32(selected) == 0xA0DEBB54u &&
            (MEM32(selected + 0x54) == 1 || MEM32(selected + 0x54) == 3)) {
            uint32_t object = MEM32(selected + 0x5C);
            if (object && void_vm_readable(object, 0x2F4) && void_vm_readable(MEM32(object), 0x218)) {
                uint32_t method=MEM32(MEM32(object)+0x1B8);
                if(method==0xA0547400u||method==0xA052F8D0u)
                    cost=(uint16_t)void_call_guest_this(method,object,0,NULL);
            }
        }
        void_regs_load(&saved);
        if (cost < 0 || cost > 1000000000) cost = -1;
    }
    atomic_store(&shown_cost, cost);
}

static int touch_fill_idle(void)
{
    static const uint32_t keys[] = { 1, 2, 4, 0x10, 0x11, 0x12 };
    for (unsigned i = 0; i < sizeof keys / sizeof keys[0]; ++i)
        if (void_input_key_state(keys[i]) & 0x8000) return 0;
    return 1;
}

static int touch_fill_current(uint32_t manager, uint32_t handler, uint32_t tool, uint32_t root,
    int kind, uint64_t expected, uint64_t size, unsigned epoch)
{
    return touch_layout_matches(S2_TOUCH_BUILD, size, epoch) &&
        s2_touch_owner_manager() == manager && tool_handler == handler &&
        void_vm_readable(handler, 0x2C) && MEM32(handler + 0x20) == tool &&
        expected == s2_touch_tool_token() && touch_fill_type(tool) == kind &&
        touch_fill_painter(tool, kind) && MEM32(manager + 0x44) == root;
}

static int touch_fill_owner(uint32_t manager, uint32_t tool, uint32_t owner, uint32_t viewport)
{
    return void_vm_readable(tool, 0xC0) && MEM32(tool + 4) == owner &&
        void_vm_readable(viewport, 0x100) && MEM32(viewport) == 0xA0DD89FCu &&
        MEM32(owner) == 0xA0DD8CB8u && MEM32(viewport + 4) == manager &&
        void_vm_readable(manager, 0x1E1) &&
        (MEM32(manager) == 0xA0E5B240u || MEM32(manager) == 0xA0E5B5B8u);
}

/* An explicit release gesture uses original mode/Down/Up, never host Shift/LMB.
 * Once Down starts, Up completes on the retained target even after a mode change. */
static int touch_fill_room_apply(uint64_t expected, int x, int y, unsigned context, uint64_t size, unsigned epoch)
{
    uint32_t manager = s2_touch_owner_manager(), handler = tool_handler;
    if (context != S2_TOUCH_BUILD || !touch_layout_matches(context, size, epoch) ||
        !manager || manager != win_manager || !void_vm_readable(manager, 0x1E1) ||
        !MEM8(manager + 0x1E0) || MEM32(manager + 0x34) || !touch_fill_idle() ||
        !expected || (uint32_t)expected != 3 || expected != s2_touch_tool_token() ||
        !handler || !void_vm_readable(handler, 0x2C)) return S2_SLIDER_REJECTED;
    uint32_t tool = MEM32(handler + 0x20), root = MEM32(manager + 0x44);
    int kind = touch_fill_type(tool);
    if (!kind || !root || !void_vm_readable(root, 4) || !void_vm_readable(MEM32(root), 0xC0) ||
        !touch_fill_painter(tool, kind) || MEM8(tool + 0x10) || MEM8(tool + 0x1C) ||
        !(MEM32(tool + 0x20) & 1)) return S2_SLIDER_REJECTED;
    uint32_t tag = MEM32(handler + 0x28), original_mode = (tag & 0xFFFFu) - 1;
    if ((tag >> 16) != 1 || original_mode > 3 ||
        MEM32(tool + (kind == 1 ? 0x8C : 0x58)) != original_mode ||
        (kind == 1 && MEM32(tool + 0x90) != original_mode)) return S2_SLIDER_REJECTED;
    uint32_t owner = MEM32(tool + 4), viewport = owner >= 0xF8 ? owner - 0xF8 : 0;
    if (!viewport || !touch_fill_owner(manager, tool, owner, viewport) ||
        !(MEM32(viewport + 0xFC) & 0x7FFFFFFFu) || !MEM32(manager + 0xC) ||
        (MEM32(viewport + 0xE8) & 3) != 3) return S2_SLIDER_REJECTED;

    void_regs saved;
    void_regs_save(&saved);
    int result = S2_SLIDER_REJECTED, armed = 0;
    uint32_t point = 0, painter = touch_fill_painter(tool, kind);
    uint32_t setter = kind == 1 ? 0xA0685954u : 0xA0693287u;
    /* The tool's owner can be detached by a callback. Keep both original
     * viewport and manager alive independently through completion/cleanup. */
    void_call_guest_this(0xA0145240u, manager, 0, NULL);
    void_call_guest_this(0xA05B84E8u, viewport, 0, NULL);
    void_call_guest_this(0xA078D60Au, tool, 0, NULL);
    if (!touch_fill_current(manager, handler, tool, root, kind, expected, size, epoch) ||
        !touch_fill_owner(manager, tool, owner, viewport) || MEM32(manager + 0x34) || !touch_fill_idle()) goto done;
    if (s2_ui_pick(root, x, y) != viewport ||
        !touch_fill_current(manager, handler, tool, root, kind, expected, size, epoch) ||
        touch_fill_painter(tool, kind) != painter || !touch_fill_owner(manager, tool, owner, viewport) || MEM32(handler + 0x28) != tag ||
        MEM32(manager + 0x34) || MEM8(tool + 0x10) || MEM8(tool + 0x1C) || !touch_fill_idle()) goto done;
    point = void_galloc(8);
    if (!point) goto done;
    MEM32(point) = (uint32_t)x; MEM32(point + 4) = (uint32_t)y;
    uint32_t fill = 0x10003u;
    armed = 1;
    void_call_guest_this(setter, tool, 1, &fill);
    if (!touch_fill_current(manager, handler, tool, root, kind, expected, size, epoch) ||
        touch_fill_painter(tool, kind) != painter || MEM32(handler + 0x28) != tag ||
        MEM32(tool + (kind == 1 ? 0x8C : 0x58)) != 2 || !touch_fill_owner(manager, tool, owner, viewport) ||
        MEM32(manager + 0x34) || MEM8(tool + 0x10) || MEM8(tool + 0x1C) || !touch_fill_idle()) goto done;
    uint32_t args[4] = { 1, 4, point, 0 };
    int down = void_call_guest_this(0xA078DC91u, tool, 4, args) & 255;
    int stable = touch_fill_current(manager, handler, tool, root, kind, expected, size, epoch);
    args[1] = 5;
    int up = 0;
    if (touch_fill_type(tool) == kind && touch_fill_owner(manager, tool, owner, viewport))
        up = void_call_guest_this(0xA078DC91u, tool, 4, args) & 255;
    else if (MEM32(manager) == 0xA0E5B240u || MEM32(manager) == 0xA0E5B5B8u)
        void_call_guest_this(0xA097340Au, manager, 1, &viewport);
    result = down && up && stable &&
        touch_fill_current(manager, handler, tool, root, kind, expected, size, epoch) &&
        !MEM8(tool + 0x10) && !MEM8(tool + 0x1C) ? S2_SLIDER_CHANGED : S2_SLIDER_UNKNOWN;
done:
    /* Normal End may replace the painter. Restore only a fresh live current
     * target; original setters dereference a cleared painter after UnInit. */
    if (armed && tool_handler == handler && void_vm_readable(handler, 0x2C) &&
        MEM32(handler + 0x20) == tool && MEM32(handler + 0x28) == tag &&
        touch_fill_type(tool) == kind && touch_fill_painter(tool, kind) &&
        touch_fill_owner(manager, tool, owner, viewport) && !MEM8(tool + 0x1C)) {
        void_call_guest_this(setter, tool, 1, &tag);
        if (MEM32(tool + (kind == 1 ? 0x8C : 0x58)) != original_mode ||
            (result == S2_SLIDER_CHANGED && !touch_fill_current(manager, handler, tool, root, kind, expected, size, epoch)))
            result = S2_SLIDER_UNKNOWN;
    } else if (armed && result == S2_SLIDER_CHANGED) result = S2_SLIDER_UNKNOWN;
    if (point) void_gfree(point);
    void_call_guest_this(0xA078D8E9u, tool, 0, NULL);
    void_call_guest_this(0xA05BBE91u, viewport, 0, NULL);
    void_call_guest_this(0xA01A85B0u, manager, 0, NULL);
    void_regs_load(&saved);
    return result;
}

/* One original object START/STOP pair, retained across picker/handler callbacks. */
static int touch_rotate_object_apply(uint64_t expected, int x, int y, unsigned expected_context, uint64_t expected_size, unsigned expected_epoch, int direction)
{
    unsigned mode = s2_touch_context();
    uint32_t manager = s2_touch_owner_manager();
    if (!touch_layout_matches(expected_context, expected_size, expected_epoch) ||
#ifdef __APPLE__
        !touch_placement_context(mode) || !manager ||
#else
        (mode != S2_TOUCH_BUY && mode != S2_TOUCH_BUILD) || !manager ||
#endif
        manager != win_manager || !void_vm_readable(manager, 0x48) || MEM32(manager + 0x34) ||
        !expected || (uint32_t)expected != 2 || expected != s2_touch_tool_token() ||
        !tool_handler || !void_vm_readable(tool_handler, 0x24)) return 0;
    static const uint32_t held_keys[] = { 1, 2, 4, 0x10, 0x11, 0x12, 0xBC, 0xBE };
    for (unsigned i = 0; i < sizeof held_keys / sizeof held_keys[0]; ++i)
        if (void_input_key_state(held_keys[i]) & 0x8000) return 0;
    uint32_t handler = tool_handler;
    uint32_t tool = MEM32(handler + 0x20), root = MEM32(manager + 0x44);
    if (!tool || !void_vm_readable(tool, 0x140) || !void_vm_writable(tool, 0x140) ||
        MEM32(tool) != 0xA0DE83FCu || strcmp(touch_type(tool), ".?AVcTSUserToolObject@@") ||
        MEM8(tool + 0x13E) || !root || !void_vm_readable(root, 0xEC) ||
        !void_vm_readable(MEM32(root), 0xC0)) return 0;
    uint32_t selected = MEM32(tool + (MEM8(tool + 0xFC) ? 0x68 : 0x64));
    if (!selected || !void_vm_readable(selected, 0x60)) return 0;

    void_regs saved;
    void_regs_save(&saved);
    int result = 0, retained = 0, constructed = 0;
    uint32_t message = 0;
    /* The capability chain is proved read-only. Hold the target before the
     * picker or original callbacks can replace its owning tool reference. */
    if (!(void_call_guest_this(0xA067BE89u, tool, 0, NULL) & 255)) goto done;
    void_call_guest_this(0xA078D60Au, tool, 0, NULL);
    retained = 1;
    if (!touch_layout_matches(expected_context, expected_size, expected_epoch) ||
        s2_touch_context() != mode || expected != s2_touch_tool_token() ||
        s2_touch_owner_manager() != manager || tool_handler != handler ||
        !void_vm_readable(handler, 0x24) || MEM32(handler + 0x20) != tool ||
        MEM32(manager + 0x34) || MEM32(manager + 0x44) != root) goto done;
    uint32_t hit = s2_ui_pick(root, x, y);
    if (!hit || !(hit == scene_window || !strcmp(touch_type(hit), ".?AVcTSWinSceneGraph@@")) ||
        !touch_layout_matches(expected_context, expected_size, expected_epoch) ||
        s2_touch_context() != mode || expected != s2_touch_tool_token() ||
        s2_touch_owner_manager() != manager || tool_handler != handler ||
        !void_vm_readable(handler, 0x24) || MEM32(handler + 0x20) != tool ||
        MEM32(manager + 0x44) != root || MEM32(manager + 0x34) ||
        MEM32(tool) != 0xA0DE83FCu || MEM8(tool + 0x13E)) goto done;
    /* The exact original ToolObject AddRef/Release preserve this target even
     * if START's original callbacks replace the handler's current tool. */
    if (!(void_call_guest_this(0xA067BE89u, tool, 0, NULL) & 255) ||
        MEM32(tool + (MEM8(tool + 0xFC) ? 0x68 : 0x64)) != selected ||
        !touch_layout_matches(expected_context, expected_size, expected_epoch) ||
        s2_touch_context() != mode || expected != s2_touch_tool_token() ||
        s2_touch_owner_manager() != manager || tool_handler != handler ||
        !void_vm_readable(handler, 0x24) || MEM32(handler + 0x20) != tool ||
        MEM32(manager + 0x44) != root || MEM32(manager + 0x34)) goto done;
    for (unsigned i = 0; i < sizeof held_keys / sizeof held_keys[0]; ++i)
        if (void_input_key_state(held_keys[i]) & 0x8000) goto done;
    message = void_galloc(44);
    if (!message) goto done;
    void_call_guest_this(0xA01C033Du, message, 0, NULL);
    constructed = 1;
    int height_action = direction == 2 || direction == -2;
    uint32_t height_object = height_action ? touch_height_target(tool) : 0;
    if (height_action && !height_object) goto done;
    double height_before = height_object ? touch_height_read(height_object) : 0;
    if (height_action && touch_object_preview_frozen(tool)) {
        if (!void_vm_readable(selected, 0x80) || !MEM8(selected + 0x7D) ||
            MEM32(selected + 0x70) || !void_vm_writable(tool + 0x74, 12)) goto done;
        /* Height dispatch calls +11C directly, before the ordinary +160 move hook. */
        memcpy(GPTR(tool + 0x74), GPTR(selected + 0x60), 12);
    }
    uint32_t id = height_action ? (direction > 0 ? 0x751487E9u : 0x751487F5u) : 0xACB3A629u;
    uint32_t turn = (uint32_t)direction;
    void_call_guest_this(0xA01C0915u, message, 1, &id);
    void_call_guest_this(0xA01C0874u, message, 1, &turn);
    uint32_t args[2] = { message, 0 };
    /* Refresh the wall mesh at the anchor supplied above; other frozen-preview
     * updates continue to suppress cursor-ray movement. */
    uint32_t previous_reposition_tool = height_reposition_tool;
    if (height_action) {
        height_reposition_tool = tool;
        if (void_vm_readable(selected, 0x80))
            void_log("[touch-height] anchor state=%u original-valid=%u attachment=%08x",
                MEM32(selected + 0x54), MEM8(selected + 0x7D), MEM32(selected + 0x70));
    }
    result = (void_call_guest_this(0xA067C356u, tool, 2, args) & 255) != 0;
    height_reposition_tool = previous_reposition_tool;
    if (height_action) {
        uint32_t after_object = touch_height_target(tool);
        if (after_object == height_object) {
            height_trace_object = height_object;
            height_trace_value = touch_height_read(height_object);
            void_log("[touch-height] direction=%d result=%d object=%08x before=%.4f height=%.4f state=%u",
                direction > 0 ? 1 : -1, result, height_object, height_before, height_trace_value, MEM32(selected + 0x54));
        }
        else void_log("[touch-height] direction=%d result=%d height=unavailable", direction > 0 ? 1 : -1, result);
        goto done;
    }
    /* A067C56C is an interior branch, never a callable entry. START latches
     * tool+13E. Finish on the retained ORIGINAL target, never a replacement. */
    id = 0x2FE3C0CEu;
    void_call_guest_this(0xA01C0915u, message, 1, &id);
    void_call_guest_this(0xA067C356u, tool, 2, args);
done:
    /* Explicit original constructor/destructor pairing: the 44-byte object
     * is host-galloc-owned. Do not call deleting Release or guess a flag. */
    if (constructed) void_call_guest_this(0xA01C0388u, message, 0, NULL);
    if (message) void_gfree(message);
    if (retained) void_call_guest_this(0xA078D8E9u, tool, 0, NULL);
    void_regs_load(&saved);
    return result;
}

uint32_t s2_touch_owner_manager(void)
{
    return win_manager_thread == void_thread_id() ? win_manager : 0;
}

#ifdef VOID_HAS_CASTAWAY
/* Caller holds pick_lock and the machine. Check again after the guest pick:
 * it can yield or run callbacks. Native depth/window must agree with the
 * wrapper; don't pick during RunModal's setup/unwind or an untracked modal. */
static int cs_pick_ready(uint32_t manager, uint32_t root)
{
    if (!manager || cs_touch.manager != manager || cs_touch.thread != void_thread_id() ||
        !root || root != cs_manager_root(manager) || (s2_touch_context() & ~S2_TOUCH_MODAL) ||
        MEM32(manager + 0x30)) return 0; /* Castaway mouse capture */
    const struct cs_modal_scope *modal = cs_touch.modal;
    if (MEM32(manager + 0x17C) != (modal ? modal->depth : 0) ||
        (modal && (!modal->window || MEM32(manager + 0x38) != modal->window))) return 0;
    int w, h;
    void_input_screen_size(&w, &h);
    return w == cs_touch.width && h == cs_touch.height &&
        void_vm_readable(CS_ROOT_VT + 0xC0, 4) && MEM32(CS_ROOT_VT + 0xC0) == CS_MOUSE_PICK &&
        void_dispatch_find(CS_MOUSE_PICK) != NULL;
}

/* Raw game mode of the owner (011ACC80 +3C, as cs_camera_bind reads it).
 * The tracker only records play modes; Create-a-Family commits mode 1. */
static int cs_cas_mode(void)
{
    uint32_t owner = void_vm_readable(0x014440ECu, 4) ? MEM32(0x014440ECu) : 0;
    return owner && void_vm_readable(owner, 0x40) && MEM32(owner) == 0x011ACC80u && MEM32(owner + 0x3C) == 1;
}

uint32_t s2_cas_view_editor(int cs) __attribute__((weak));

static uint32_t cs_caf_editor(void)
{
    if (cs_touch.thread != void_thread_id() || cs_touch.modal || !cs_cas_mode() ||
        !s2_cas_view_editor || (s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT)) return 0;
    uint32_t editor = s2_cas_view_editor(1), manager = cs_touch.manager, root = cs_touch.root;
    if (!editor || !void_vm_readable(editor, 0x5D4) ||
        !manager || !void_vm_readable(manager, 0x180) || cs_manager_root(manager) != root ||
        !root || !void_vm_readable(root, 0xDC) || !(MEM32(root + 0xD8) & 1u) ||
        MEM32(editor + 4) != manager || MEM32(editor + 0x58) != root ||
        !MEM32(editor + 0x29C) || MEM32(editor + 0x5B0) ||
        MEM32(manager + 0x38) || MEM32(manager + 0x17C)) return 0;
    return editor;
}

/* CS has no RTTI locator here. Match the editor's exact registered WinProc
 * interface in the native +98 procedure ring (Base stores its ring at +A0). */
static int cs_caf_rotation_window(uint32_t window, uint32_t editor)
{
    if (!editor || !void_vm_readable(window, 0xDC) ||
        MEM32(window + 4) != cs_touch.manager || MEM32(window + 0x10) != 0x4D097B6Du) return 0;
    uint32_t head = MEM32(window + 0x98);
    if (!head || !void_vm_readable(head, 8)) return 0;
    uint32_t node = MEM32(head), prev = head;
    int found = 0;
    for (unsigned n = 0; node != head; ++n) {
        if (!node || n == 64 || !void_vm_readable(node, 12) || MEM32(node + 4) != prev) return 0;
        if (MEM32(node + 8) == editor + 0x164 && MEM32(editor + 0x164) == 0x011B37F4u) found = 1;
        prev = node; node = MEM32(node);
    }
    return found && MEM32(head + 4) == prev;
}

uint32_t s2_touch_cs_owner_manager(void)
{
    return !cs_touch.modal && cs_pick_ready(cs_touch.manager, cs_touch.root) ? cs_touch.manager : 0;
}

/* Native catalog callbacks run while their own button is still captured.
 * Retain the current owner/root/thread/modal checks and allow only that capture. */
int s2_touch_cs_card_scope(uint32_t manager, uint32_t root, uint32_t button)
{
    if (!manager || cs_touch.manager != manager || cs_touch.root != root ||
        cs_touch.thread != void_thread_id() || cs_touch.modal ||
        !void_vm_readable(manager, 0x180) || cs_manager_root(manager) != root ||
        MEM32(manager + 0x17C) || MEM32(manager + 0x38)) return 0;
    uint32_t capture = MEM32(manager + 0x30);
    return !capture || capture == button;
}

void s2_touch_cs_ui_layout(int width, int height)
{
    /* Play mode asks for a 360-tall logical root (Base in-game floor). Menus stay at 600. */
    if (width < 800 || height < 360) return;
    pthread_mutex_lock(&pick_lock);
    uint32_t manager = cs_touch.manager, root = cs_touch.root;
    /* Layout also runs before the first touch query publishes these dimensions. */
    if (cs_touch.thread == void_thread_id())
        void_input_screen_size(&cs_touch.width, &cs_touch.height);
    if (cs_touch.waiting || cs_touch.running || cs_touch.modal || !cs_pick_ready(manager, root) ||
        ((int)MEM32(root + 0x2C) == width && (int)MEM32(root + 0x30) == height)) {
        pthread_mutex_unlock(&pick_lock);
        return;
    }
    uint32_t method = MEM32(MEM32(root) + 0x100);
    if (method != 0x006D53FEu && method != 0x006CA9FBu) {
        pthread_mutex_unlock(&pick_lock);
        return;
    }
    cs_touch.running = 1;
    cs_touch_transition();
    pthread_mutex_unlock(&pick_lock);
    void_regs saved;
    void_regs_save(&saved);
    uint32_t bounds[4] = {0, 0, (uint32_t)width, (uint32_t)height};
    void_call_guest_this(method, root, 4, bounds);
    void_regs_load(&saved);
    pthread_mutex_lock(&pick_lock);
    cs_touch.running = 0;
    pthread_mutex_unlock(&pick_lock);
    void_log("[ui-layout] Castaway root %ux%u, scale %.4f", (unsigned)width, (unsigned)height, s2_ui_factor());
}

/* CAS moves existing widgets at the same owner fence as a root resize.
 * Reserve the scope across guest setters, which may yield or notify procs. */
int s2_touch_cs_layout_begin(uint32_t manager, uint32_t root)
{
    pthread_mutex_lock(&pick_lock);
    if (cs_touch.waiting || cs_touch.running || cs_touch.modal || cs_text_running ||
        void_input_active() || !cs_pick_ready(manager, root)) {
        pthread_mutex_unlock(&pick_lock);
        return 0;
    }
    cs_touch.running = 1;
    cs_touch_transition();
    pthread_mutex_unlock(&pick_lock);
    return 1;
}

void s2_touch_cs_layout_end(void)
{
    pthread_mutex_lock(&pick_lock);
    cs_touch.running = 0;
    pthread_mutex_unlock(&pick_lock);
}

/* Text uses the same pinned CS root pick, but not the world/camera authorization.
 * Caller holds pick_lock and the guest machine. No guest calls here. */
static int cs_text_scope_locked(uint32_t manager, s2_cs_text_scope *out, int idle)
{
    uint32_t root = cs_touch.root;
    if (!manager || manager != cs_touch.manager || cs_touch.thread != void_thread_id() ||
        !root || cs_manager_root(manager) != root || (s2_touch_context() & ~S2_TOUCH_MODAL) ||
        (void_audio_pause_state() & 1u) || s2_cs_drag_busy() || cs_packet.serial) return 0;
    const struct cs_modal_scope *modal = cs_touch.modal;
    unsigned depth = modal ? modal->depth : 0;
    uint32_t window = modal ? modal->window : 0, userdata;
    if ((modal && !window) || MEM32(manager + 0x17C) != depth || MEM32(manager + 0x38) != window) return 0;
    uint32_t hwnd = void_cs_text_window(&userdata, idle);
    int w, h;
    void_input_screen_size(&w, &h);
    if (!hwnd || w <= 0 || h <= 0 || (idle && (!cs_pick_ready(manager, root) ||
        (void_input_key_state(1) & 0x8000) || (void_input_key_state(2) & 0x8000) ||
        (void_input_key_state(4) & 0x8000)))) return 0;
    *out = (s2_cs_text_scope){root, window, depth, hwnd, userdata, cs_touch.lifetime,
        s2_touch_layout_epoch(), (uint32_t)w, (uint32_t)h, {{0}}};
    return 1;
}

/* Family-name plate. Secondary 011CC340 at +E8 distinguishes it from story
 * scrollbar chrome that only shares primary 011CC370. */
static int cs_text_plate(uint32_t window)
{
    if (!window || !void_vm_readable(window, 0xEC)) return 0;
    if (MEM32(window) != 0x011CC370u || MEM32(window + 0xE8) != 0x011CC340u) return 0;
    uint32_t flags = MEM32(window + 0xD8);
    return (flags & 1u) && !(flags & 0x200000u);
}

static int cs_text_lineage(uint32_t hit, uint32_t manager, s2_cs_text_scope *scope)
{
    if (hit == scope->root || !s2_touch_cs_text_editable(hit)) return 0;
    uint32_t modal = scope->modal;
    for (unsigned n = 0; n < 32; ++n) {
        /* The plate's own flags are the visible bit. Ancestors keep the
         * button mask so a broken pie still fails the menu fixture. */
        if (!cs_owned_window(hit, manager)) return 0;
        int plate = cs_text_plate(hit);
        uint32_t flags = MEM32(hit + 0xD8);
        if (plate ? !(flags & 1u) || (flags & 0x200000u) : (flags & 0x200003u) != 3) return 0;
        /* 006C886B uses the origin; 006C884A/006CAC39 use the bounds. */
        scope->path[n].window = hit;
        memcpy(scope->path[n].origin, GPTR(hit + 0x24), sizeof scope->path[n].origin);
        memcpy(scope->path[n].rect, GPTR(hit + 0xB8), sizeof scope->path[n].rect);
        if (hit == modal) modal = 0;
        if (hit == scope->root) return !modal;
        hit = MEM32(hit + 0x58);
    }
    return 0;
}

/* Right-panel tab strip (vt 011CB9E0 id 0000E000). Type 7 captures it
 * (manager+0x30) and sets +E8 0x1000. The matching type 9 is what releases
 * both; this records the strip so the up can be logged after the wndproc. */
static uint32_t cs_tab_window, cs_tab_manager;
static int cs_tab_logical_y, cs_tab_armed, cs_tab_saw_down;
enum { CS_TAB_LOG = 0xE0000001u };

static void cs_tab_arm(uint32_t window, uint32_t manager, int logical_y)
{
    cs_tab_window = window;
    cs_tab_manager = manager;
    cs_tab_logical_y = logical_y;
    cs_tab_armed = 1;
    cs_tab_saw_down = 0;
}

static void cs_tab_log(void)
{
    uint32_t capture = cs_tab_manager && void_vm_readable(cs_tab_manager, 0x34) ? MEM32(cs_tab_manager + 0x30) : 0;
    uint32_t flags = cs_tab_window && void_vm_readable(cs_tab_window, 0xEC) ? MEM32(cs_tab_window + 0xE8) : 0;
    void_log("[cs-tab] y=%d capture=%08X flags=%08X", cs_tab_logical_y, capture, flags);
    cs_tab_armed = 0;
}

/* Missing up for a strip that is still captured. Posted, not stored. */
static void cs_tab_release_up(int x, int y)
{
    uint32_t hwnd = void_window_main();
    if (!hwnd || x < 0 || y < 0 || x > 65535 || y > 65535) return;
    uint32_t point = ((uint32_t)y << 16) | (uint32_t)x;
    void_cs_post_input(hwnd, 0x0200u, 0, point);
    void_cs_post_input(hwnd, 0x0202u, 0, point);
}

/* Only an ordinary button dispatch can complete a text offer. The release
 * must not replace its field (including a native focus-away/back). Actual
 * post-up pick, editability and lifetime are checked on the owner fence. */
unsigned s2_touch_cs_text_click(uint32_t hwnd, uint32_t msg, uint32_t point)
{
    unsigned token = 0;
    pthread_mutex_lock(&pick_lock);
    if (cs_text_offer.stage) {
        s2_cs_text_scope scope;
        uint32_t manager = cs_touch.manager;
        if (void_monotonic_ns() >= cs_text_offer.expires ||
            hwnd != cs_text_offer.scope.hwnd || (int16_t)point != cs_text_offer.x ||
            (int16_t)(point >> 16) != cs_text_offer.y || !cs_text_scope_locked(manager, &scope, 0) ||
            !cs_text_lineage(cs_text_offer.field, manager, &scope) ||
            memcmp(&scope, &cs_text_offer.scope, sizeof scope) ||
            MEM32(cs_text_offer.field) != cs_text_offer.primary) cs_text_offer.stage = 0;
        else if ((msg == 0x0201u || msg == 0x0203u) && cs_text_offer.stage == 1) cs_text_offer.stage = 2;
        else if (msg == 0x0202u && cs_text_offer.stage == 2 && MEM32(manager + 0x34) == cs_text_offer.field) {
            cs_text_offer.stage = 3;
            cs_text_offer.native_epoch = atomic_load(&cs_text_native_epoch);
            token = cs_text_offer.serial;
        } else cs_text_offer.stage = 0;
    }
    pthread_mutex_unlock(&pick_lock);
    if (cs_tab_armed && msg == 0x0201u) cs_tab_saw_down = 1;
    /* Log from the post-wndproc hook so capture reflects the up. A release
     * posted before the new down has saw_down clear and stays quiet. */
    if (!token && msg == 0x0202u && cs_tab_armed && cs_tab_saw_down) token = CS_TAB_LOG;
    return token;
}

void s2_touch_cs_text_clicked(unsigned click)
{
    if (click == CS_TAB_LOG) { cs_tab_log(); return; }
    pthread_mutex_lock(&pick_lock);
    if (cs_text_offer.serial == click && cs_text_offer.stage == 3) cs_text_offer.stage = 4;
    pthread_mutex_unlock(&pick_lock);
}

uint32_t s2_touch_cs_text_field(uint32_t manager, int x, int y, s2_cs_text_scope *out, int read)
{
    s2_cs_text_scope before, after;
    pthread_mutex_lock(&pick_lock);
    unsigned focus = atomic_load(&cs_text_native_epoch);
    int ok = cs_text_scope_locked(manager, &before, 1) && x >= 0 && (uint32_t)x < before.width &&
        y >= 0 && (uint32_t)y < before.height;
    uint32_t expected = ok ? MEM32(manager + 0x34) : 0;
    ok = ok && cs_text_lineage(expected, manager, &before);
    if (read) {
        ok = ok && cs_text_offer.stage == 4 && cs_text_offer.x == x && cs_text_offer.y == y &&
            void_monotonic_ns() < cs_text_offer.expires && focus == cs_text_offer.native_epoch &&
            expected == cs_text_offer.field && !memcmp(&before, &cs_text_offer.scope, sizeof before) &&
            MEM32(expected) == cs_text_offer.primary;
        cs_text_offer.stage = 0;
    }
    pthread_mutex_unlock(&pick_lock);
    if (!ok || !expected) return 0;
    double factor = s2_ui_factor();
    uint32_t args[] = {(uint32_t)(int)(x / factor), (uint32_t)(int)(y / factor)};
    uint32_t hit = void_call_guest_this(CS_MOUSE_PICK, before.root, 2, args);
    pthread_mutex_lock(&pick_lock);
    ok = hit == expected && cs_text_scope_locked(manager, &after, 1) &&
        focus == atomic_load(&cs_text_native_epoch) && MEM32(manager + 0x34) == hit &&
        cs_text_lineage(hit, manager, &after) && !memcmp(&before, &after, sizeof before);
    if (ok) *out = after;
    pthread_mutex_unlock(&pick_lock);
    return ok ? hit : 0;
}

/* Original packet preflight. None of these checks grants action ownership:
 * raw listeners, modal/root routing and the native tools still see the packet. */
static int cs_packet_identify_at(uint32_t scene, struct cs_packet_world *out, uint32_t capture, unsigned drag)
{
    uint32_t manager = cs_touch.manager, root = cs_touch.root;
    if (cs_touch.thread != void_thread_id() || !root || root != cs_manager_root(manager) ||
        cs_touch.modal || s2_touch_context() || (void_audio_pause_state() & 1u) ||
        MEM32(manager + 0x30) != capture || MEM32(manager + 0x38) || MEM32(manager + 0x17C) ||
        !scene || !void_vm_readable(scene, 0x105) || MEM32(scene) != CS_SCENE_VT ||
        !MEM8(scene + 0x104) || !void_vm_readable(0x014440ECu, 4)) return 0;
    uint32_t window = scene;
    for (unsigned depth = 0; window != root && depth < 32; ++depth) {
        if ((window != scene && !cs_owned_window(window, manager)) || MEM32(window + 4) != manager ||
            (MEM32(window + 0xD8) & 0x200003u) != 3) return 0;
        window = MEM32(window + 0x58);
    }
    if (window != root) return 0;
    uint32_t owner = MEM32(0x014440ECu);
    if (!owner || !void_vm_readable(owner, 0x74) || MEM32(owner) != 0x011ACC80u ||
        MEM32(owner + 0x6C) != scene + 0xE8) return 0;
    uint32_t mode = MEM32(owner + 0x3C), object = MEM32(owner + 0x58), vt, context;
    switch (mode) {
    case 2: vt = 0x011ACBD8u; context = S2_TOUCH_LIVE; break;
    case 3: vt = 0x011ACBF4u; context = S2_TOUCH_BUY; break;
    case 4: vt = 0x011ACBE0u; context = S2_TOUCH_BUILD; break;
    case 8: case 9: vt = 0x011ACA14u; context = S2_TOUCH_TOWN; break;
    case 11: vt = 0x011ACBF8u; context = S2_TOUCH_BUY; break;
    default: return 0;
    }
    if (!object || MEM32(owner + 0x40) != mode || !void_vm_readable(object, 4) || MEM32(object) != vt) return 0;
    uint32_t router = MEM32(owner + 0x70), service = MEM32(scene + 0xF4);
    if ((router && (!void_vm_readable(router, 0x20) || MEM32(router) != 0x011BF478u ||
        MEM32(router + 0x1C) != scene)) || !service || !void_vm_readable(service, 4)) return 0;
    uint32_t hwnd = drag ? void_cs_drag_window(drag) : void_cs_input_window();
    if (!hwnd) return 0;
    *out = (struct cs_packet_world){.manager = manager, .root = root, .scene = scene,
        .owner = owner, .mode = mode, .mode_object = object, .router = router,
        .service = service, .context = context, .hwnd = hwnd};
    return 1;
}

static int cs_packet_identify(uint32_t scene, struct cs_packet_world *out)
{
    return cs_packet_identify_at(scene, out, 0, 0);
}

static int cs_packet_selection(struct cs_packet_world *w, uint32_t view)
{
    if (!view || !void_vm_readable(view, 0x24) || MEM32(view) != 0x0129D040u) return 0;
    uint32_t backend = MEM32(view + 0x20), index = MEM32(view + 0x1C);
    if (!backend || !void_vm_readable(backend, 4) || MEM32(backend) != 0x0119589Cu) return 0;
    uint32_t begin = MEM32(view + 0x10), end = MEM32(view + 0x14);
    if (!begin || end <= begin || ((end | begin) & 3u) || index >= (end - begin) / 4u ||
        !void_vm_readable(begin + index * 4, 4)) return 0;
    uint32_t entry = MEM32(begin + index * 4);
    if (!entry || !void_vm_readable(entry, 4)) return 0;
    uint32_t vt = MEM32(entry);
    if (w->context == S2_TOUCH_TOWN ? vt != 0x011F6EF8u : (vt != 0x011F7390u && vt != 0x011F70E8u)) return 0;
    w->view = view; w->backend = backend; w->index = index; w->entry = entry;
    return 1;
}

static int cs_packet_same(const struct cs_packet_world *old)
{
    struct cs_packet_world current;
    return cs_packet_identify(old->scene, &current) && cs_packet_selection(&current, old->view) &&
        !memcmp(&current, old, sizeof current);
}

/* Owner and saved guest registers; no guest calls while holding pick_lock. */
static int cs_packet_resolve(uint32_t scene, struct cs_packet_world *w)
{
    pthread_mutex_lock(&pick_lock);
    int valid = cs_packet_identify(scene, w);
    pthread_mutex_unlock(&pick_lock);
    if (!valid || !void_dispatch_find(0x0042CE9Fu) ||
        void_call_guest(0x0042CE9Fu, 0, NULL, 0) != w->service || !void_vm_readable(w->service, 4)) return 0;
    uint32_t vt = MEM32(w->service);
    if (!vt || vt > UINT32_MAX - 0xD8 || !void_vm_readable(vt + 0xD4, 4)) return 0;
    uint32_t getter = MEM32(vt + 0xD4);
    if (!getter || !void_dispatch_find(getter)) return 0;
    uint32_t view = void_call_guest_this(getter, w->service, 0, NULL);
    pthread_mutex_lock(&pick_lock);
    valid = cs_packet_selection(w, view) && cs_packet_same(w);
    pthread_mutex_unlock(&pick_lock);
    return valid;
}

int s2_cs_drag_world(struct cs_packet_world *out, unsigned epoch)
{
    pthread_mutex_lock(&pick_lock);
    int ok = epoch == s2_touch_layout_epoch() && cs_packet_world.scene && !cs_packet.serial &&
        !s2_touch_context() && !(void_audio_pause_state() & 1u);
    if (ok) *out = cs_packet_world;
    pthread_mutex_unlock(&pick_lock);
    return ok;
}

int s2_cs_drag_same(const struct cs_packet_world *world, unsigned epoch, uint32_t capture, unsigned id)
{
    struct cs_packet_world current;
    pthread_mutex_lock(&pick_lock);
    int ok = epoch == s2_touch_layout_epoch() && cs_packet_identify_at(world->scene, &current, capture, id) &&
        void_vm_readable(world->scene + 0x129, 1) && !MEM8(world->scene + 0x129) &&
        cs_packet_selection(&current, world->view) && !memcmp(world, &current, sizeof current);
    pthread_mutex_unlock(&pick_lock);
    return ok;
}

int s2_cs_drag_view_same(const struct cs_packet_world *world)
{
    struct cs_packet_world current = *world;
    return cs_packet_selection(&current, world->view) && !memcmp(world, &current, sizeof current);
}

int s2_cs_drag_hit(const struct cs_packet_world *world, int x, int y)
{
    void_regs saved;
    void_regs_save(&saved);
    double factor = s2_ui_factor();
    uint32_t xy[] = {(uint32_t)(int)(x / factor), (uint32_t)(int)(y / factor)};
    struct cs_packet_world current;
    int ok = void_dispatch_find(CS_MOUSE_PICK) &&
        void_call_guest_this(CS_MOUSE_PICK, world->root, 2, xy) == world->scene &&
        cs_packet_resolve(world->scene, &current) && !memcmp(world, &current, sizeof current);
    void_regs_load(&saved);
    return ok;
}

static void cs_packet_observe_locked(void)
{
    if (!cs_touch.manager || cs_touch.thread != void_thread_id()) return;
    uint32_t root = cs_manager_root(cs_touch.manager);
    if (root != cs_touch.root) {
        cs_touch_transition();
        cs_touch.root = root;
    }
    if (cs_packet_world.scene && !s2_cs_drag_busy() && !cs_packet_same(&cs_packet_world)) cs_touch_transition();
    if (cs_packet.serial && (void_monotonic_ns() >= cs_packet.expires ||
        void_input_cs_idle_generation() != cs_packet.physical)) cs_packet.serial = 0;
}

/* The pie reads VK_SHIFT after the click. Holding it earlier makes
 * void_input_cs_idle_generation return 0 and the point packet is dropped.
 * Arm the key only after that idle check has accepted the down message. */
static uint64_t cs_shift_until;
static void cs_shift_arm(void)
{
    cs_shift_until = void_monotonic_ns() + UINT64_C(800000000);
    void_input_key(0xA0, 1);
}
static void cs_shift_tick(void)
{
    if (!cs_shift_until || void_monotonic_ns() < cs_shift_until) return;
    cs_shift_until = 0;
    void_input_key(0xA0, 0);
}

void s2_touch_cs_shift_clear(void)
{
    cs_shift_until = 0;
    void_input_key(0xA0, 0);
}

void s2_touch_cs_observe(void)
{
    cs_shift_tick();
    pthread_mutex_lock(&pick_lock);
    cs_packet_observe_locked();
    if (cs_touch.thread == void_thread_id()) {
        uint32_t editor = cs_caf_editor();
        unsigned context = editor ? S2_TOUCH_CAS : 0;
        if (editor != cs_caf_owner || context != atomic_load(&cs_caf_context)) {
            cs_touch_transition();
            cs_caf_owner = editor;
            atomic_store(&cs_caf_context, context);
            if (context) atomic_store(&cs_lot_context, 0);
            if (cs_qa_trace_enabled()) void_log("[cs-caf] context=%X editor=%08X", context, editor);
        }
    }
    pthread_mutex_unlock(&pick_lock);
    /* Publish only Java's options affordance; the CS native packet guards
     * intentionally retain their own zero/world context contract. */
    static uint64_t last_controls_tick;
    uint64_t now = void_monotonic_ns();
    if (s2_cs_controls_context && now - last_controls_tick >= UINT64_C(250000000)) {
        pthread_mutex_lock(&pick_lock);
        uint32_t manager = cs_touch.manager, root = cs_touch.root;
        int ready = !cs_touch.running && !cs_touch.waiting && !cs_text_running && !cs_touch.modal &&
            !s2_cs_drag_busy() && cs_pick_ready(manager, root);
        if (ready) cs_touch.running = 1;
        pthread_mutex_unlock(&pick_lock);
        if (ready) {
            last_controls_tick = now;
            void_regs saved; void_regs_save(&saved);
            unsigned context = s2_cs_controls_context(manager, root);
            void_regs_load(&saved);
            pthread_mutex_lock(&pick_lock);
            cs_touch.running = 0;
            if (cs_pick_ready(manager, root) && !cs_touch.modal) atomic_store(&cs_ui_context, context);
            pthread_mutex_unlock(&pick_lock);
        }
    }
    s2_touch_text_pump(0); /* stale refs are released only by their original owner */
}

int s2_touch_cs_point_shift(unsigned serial)
{
    /* Called on the game thread while the caller holds pick_lock. */
    return serial && cs_packet.serial == serial && cs_packet.shift && !cs_packet.detents;
}

int s2_touch_cs_packet(int x, int y, int detents, unsigned epoch)
{
    if (!s2_is_castaway() || detents < -8 || detents > 8) return 0;
    unsigned world = atomic_load(&cs_packet_context);
    if (!world) world = atomic_load(&cs_lot_context);
    if (!world) world = atomic_load(&cs_ui_context);
    int shift = !detents && s2_cheats_testing_shift && s2_cheats_testing_shift() &&
        world == S2_TOUCH_LIVE;
    pthread_mutex_lock(&pick_lock);
    int width, height;
    void_input_screen_size(&width, &height);
    uint64_t now = void_monotonic_ns(), physical = void_input_cs_idle_generation();
    int ok = 0;
    if (!s2_cs_drag_busy() && (!cs_packet.serial || now >= cs_packet.expires) && physical && cs_packet_world.scene &&
        epoch == s2_touch_layout_epoch() && !s2_touch_context() && !(void_audio_pause_state() & 1u) &&
        x >= 0 && y >= 0 && x < width && y < height) {
        if (!++cs_packet_serial) ++cs_packet_serial;
        if ((ok = void_input_cs_point_barrier(cs_packet_serial))) {
            cs_packet.world = cs_packet_world;
            cs_packet.serial = cs_packet_serial;
            cs_packet.epoch = epoch;
            cs_packet.physical = physical;
            /* Catalog mesh uploads can stall a frame beyond 250 ms. The
             * generation/epoch/owner checks still revoke intervening input. */
            cs_packet.expires = now + UINT64_C(1000000000);
            cs_packet.x = x; cs_packet.y = y; cs_packet.width = width; cs_packet.height = height;
            cs_packet.detents = detents; cs_packet.queued = 0; cs_packet.shift = shift;
        }
    }
    if (world & (S2_TOUCH_BUY | S2_TOUCH_BUILD))
        void_log("[cs-buy] point queue=%d at=%d,%d epoch=%u live=%u idle=%llu scene=%08X pending=%u",
            ok, x, y, epoch, s2_touch_layout_epoch(), (unsigned long long)physical,
            cs_packet_world.scene, cs_packet.serial);
    pthread_mutex_unlock(&pick_lock);
    /* Never acquire target_lock while holding pick_lock: the query producer
     * uses the opposite order. The original packet is already published. */
    if (ok && !detents) {
        extern void s2_cs_pie_handoff_point(unsigned) __attribute__((weak));
        if (s2_cs_pie_handoff_point) s2_cs_pie_handoff_point(epoch);
    }
    return ok;
}

void s2_touch_cs_cancel_packet(void)
{
    pthread_mutex_lock(&pick_lock);
    cs_packet.serial = 0;
    pthread_mutex_unlock(&pick_lock);
}

static int cs_packet_ready(unsigned serial)
{
    return serial && cs_packet.serial == serial && cs_packet.epoch == s2_touch_layout_epoch() &&
        void_monotonic_ns() < cs_packet.expires && void_input_cs_idle_generation() == cs_packet.physical &&
        cs_packet_same(&cs_packet.world);
}

void s2_touch_cs_point_barrier(unsigned serial)
{
    pthread_mutex_lock(&pick_lock);
    if (!cs_packet_ready(serial) || cs_packet.queued || cs_touch.running || !void_dispatch_find(CS_MOUSE_PICK)) {
        if (serial == cs_packet.serial && !cs_packet.queued) cs_packet.serial = 0;
        pthread_mutex_unlock(&pick_lock);
        return;
    }
    uint32_t root = cs_packet.world.root;
    double factor = s2_ui_factor();
    uint32_t xy[] = {(uint32_t)(int)(cs_packet.x / factor), (uint32_t)(int)(cs_packet.y / factor)};
    cs_touch.running = 1;
    pthread_mutex_unlock(&pick_lock);

    void_regs saved;
    void_regs_save(&saved);
    uint32_t hit = void_call_guest_this(CS_MOUSE_PICK, root, 2, xy);
    struct cs_packet_world world;
    int valid = cs_packet_resolve(hit, &world);
    void_regs_load(&saved);

    pthread_mutex_lock(&pick_lock);
    cs_touch.running = 0;
    if (serial == cs_packet.serial) {
        if (hit == cs_packet.world.scene && (!valid || memcmp(&world, &cs_packet.world, sizeof world)))
            cs_touch_transition();
        else if (valid && cs_packet_ready(serial) && !memcmp(&world, &cs_packet.world, sizeof world) &&
            void_cs_queue_point(serial, cs_packet.x, cs_packet.y, cs_packet.detents)) cs_packet.queued = 1;
        else cs_packet.serial = 0;
    }
    pthread_mutex_unlock(&pick_lock);
}

int s2_touch_cs_packet_start(unsigned serial, int sx, int sy)
{
    pthread_mutex_lock(&pick_lock);
    int shift = cs_packet.shift && !cs_packet.detents;
    int ok = cs_packet_ready(serial) && cs_packet.queued &&
        void_input_cs_position(cs_packet.physical, cs_packet.width, cs_packet.height, sx, sy);
    if (serial == cs_packet.serial) cs_packet.serial = 0;
    pthread_mutex_unlock(&pick_lock);
    if (ok && shift) cs_shift_arm();
    return ok;
}

#ifdef S2_CS_CAMERA_REVIEW
/* Review-only. No Android build defines this and no lifecycle hooks are
 * installed. Feed the scope only after original attach/mode commit; revoke it
 * on scene or owner exit. Selection/view replacement, loader boundaries and
 * surface changes must invalidate the epoch before they can reuse addresses. */
struct cs_camera_scope {
    uint32_t handler, scene, owner, mode_object, mode;
};
struct cs_camera_selection {
    uint32_t service, view, index, entry, camera, setter;
};
struct cs_camera_anchor {
    struct cs_camera_scope scope;
    struct cs_camera_selection selected;
    uint32_t manager, root;
    unsigned epoch, context;
    uint64_t size;
    int x, y;
};
struct cs_camera_command {
    struct cs_camera_anchor anchor;
    unsigned serial;
    struct timespec expiry;
    float dx, dy, yaw, zoom, pitch, pose[6];
    int absolute;
};
static struct cs_camera_scope cs_world;
static struct cs_camera_anchor cs_anchor;
static struct cs_camera_command cs_command;
#ifdef VOID_ANDROID_APP
static const char *cs_camera_why;
/* Last bind, including a failed one, so a denied line names the mode and the
 * scene/handler vtables the lookup actually saw. */
static unsigned cs_camera_seen_mode;
static uint32_t cs_camera_seen_scene, cs_camera_seen_svt, cs_camera_seen_handler, cs_camera_seen_hvt, cs_camera_seen_list;
static uint32_t cs_camera_seen_hit;
static int cs_camera_seen_x, cs_camera_seen_y;
/* Neighbourhood camera base (VT 0x011F6F90), captured from sub_009DC970.
 * The island scene's handler list at +0x164 stays empty; this object is the map. */
static uint32_t cs_town_camera;
/* Constructor captures are diagnostic only for lots: story scenes construct
 * several live/build cameras, and the last one may never become active.
 * Lot selection comes from the current view entry, even without a handler. */
static uint32_t cs_lot_camera, cs_alt_camera;
#endif

static void cs_camera_cancel(void)
{
    cs_anchor.context = 0;
    cs_command.serial = 0;
}

static void cs_camera_forget_scope(void)
{
    cs_world = (struct cs_camera_scope){0};
}

void s2_cs_camera_review_scope(uint32_t handler, uint32_t scene, uint32_t owner)
{
    pthread_mutex_lock(&pick_lock);
    if (cs_touch.thread && cs_touch.thread == void_thread_id()) {
        cs_touch_transition();
        cs_camera_forget_scope();
        if (handler && scene && owner && void_vm_readable(owner, 0x74) && MEM32(owner) == 0x011ACC80u)
            cs_world = (struct cs_camera_scope){handler, scene, owner, MEM32(owner + 0x58), MEM32(owner + 0x3C)};
    }
    pthread_mutex_unlock(&pick_lock);
}

static unsigned cs_camera_mode(uint32_t mode)
{
    switch (mode) {
        case 2: return S2_TOUCH_LIVE;
        case 3: case 11: return S2_TOUCH_BUY;
        case 4: return S2_TOUCH_BUILD;
        case 8: case 9: return S2_TOUCH_TOWN;
        default: return 0;
    }
}

static uint64_t cs_camera_size(void)
{
    int w, h;
    void_input_screen_size(&w, &h);
    return w > 0 && h > 0 ? (uint64_t)(uint32_t)h << 32 | (uint32_t)w : 0;
}

/* Story lots nest the scene under a native panel (011CC088). Match the
 * packet preflight's owned, enabled ancestry instead of requiring a direct child. */
static int cs_camera_under_root(uint32_t window, uint32_t root, uint32_t manager)
{
    for (unsigned d = 0; window && window != root && d < 32; ++d) {
        if (!void_vm_readable(window, 0xDC) || MEM32(window + 4) != manager ||
            (MEM32(window + 0xD8) & 0x200003u) != 3) return 0;
        window = MEM32(window + 0x58);
    }
    return window == root;
}

/* Owner only, with pick_lock. No guest calls from the locked section. */
static uint32_t cs_camera_service(const struct cs_camera_anchor *a)
{
    const struct cs_camera_scope *s = &a->scope;
    uint32_t w = s->scene, o = s->owner;
    int town = a->context == S2_TOUCH_TOWN;
    int handler_ok = s->handler && void_vm_readable(s->handler, 0x20) && MEM32(s->handler) == 0x011B5F60u &&
        MEM32(s->handler + 0x1C) == w;
    if (a->epoch != s2_touch_layout_epoch() || !a->size || a->size != cs_camera_size() ||
        cs_touch.modal || cs_touch.root != a->root || !cs_pick_ready(a->manager, a->root) || s2_touch_context() ||
        !w || !s->mode_object || !a->context || (s->handler && !handler_ok) ||
        !void_vm_readable(w, 0x12A) || MEM32(w) != CS_SCENE_VT || !MEM8(w + 0x104) ||
        MEM32(w + 4) != a->manager || !cs_camera_under_root(w, a->root, a->manager) ||
        (MEM32(w + 0xD8) & 0x200003u) != 3 ||
        !void_vm_readable(0x014440ECu, 4) || MEM32(0x014440ECu) != o ||
        !o || !void_vm_readable(o, 0x74) || MEM32(o) != 0x011ACC80u ||
        (!town && MEM32(o + 0x6C) != w + 0xE8) || MEM32(o + 0x3C) != s->mode || MEM32(o + 0x58) != s->mode_object)
        return 0;
    /* A scene need not have a mouse handler/router (story lots leave the list
     * empty). The active view service still belongs to this validated scene.
     * Check a present router binding; owner +30/+54 are simulation pause. */
    if (!town && !MEM8(w + 0x129)) {
        uint32_t router = MEM32(o + 0x70);
        if (router && (!void_vm_readable(router, 0x20) || MEM32(router) != 0x011BF478u || MEM32(router + 0x1C) != w))
            return 0;
    }
    return MEM32(w + 0xF4);
}

/* Bounds-checked equivalent of view +94 -> +90. Also used after guest calls
 * so a stale +94 result cannot authorize a write into a replaced entry. */
static uint32_t cs_camera_entry(uint32_t view)
{
    if (!view || !void_vm_readable(view, 0x24) || MEM32(view) != 0x0129D040u || MEM32(view + 0x0C)) return 0;
    uint32_t backend = MEM32(view + 0x20);
    if (!backend || !void_vm_readable(backend, 4) || MEM32(backend) != 0x0119589Cu) return 0;
    uint32_t begin = MEM32(view + 0x10), end = MEM32(view + 0x14), i = MEM32(view + 0x1C);
    if (!begin || end <= begin || ((end | begin) & 3) || i >= (end - begin) / 4 ||
        !void_vm_readable(begin + 4 * i, 4)) return 0;
    return MEM32(begin + 4 * i);
}

static uint32_t cs_camera_vcall(uint32_t object, unsigned slot)
{
    if (!object || !void_vm_readable(object, 4)) return 0;
    uint32_t vt = MEM32(object);
    if (!vt || vt > UINT32_MAX - slot - 4 || !void_vm_readable(vt + slot, 4)) return 0;
    uint32_t method = MEM32(vt + slot);
    return method && void_dispatch_find(method) != NULL ? method : 0;
}

static uint32_t cs_camera_base(uint32_t entry, unsigned context, uint32_t *setter)
{
    static const struct { uint32_t entry, base, layout, adjustment, setter; } types[] = {
        {0x011F7390u, 0x011F7418u, 0x011F7458u, 0x4BC, 0x009DEEA0u},
        {0x011F70E8u, 0x011F7180u, 0x011F71B0u, 0x468, 0x009DDE60u},
        {0x011F6EF8u, 0x011F6F90u, 0x011F6FC0u, 0x484, 0x009DD300u},
    };
    if (!entry || !void_vm_readable(entry, 4)) return 0;
    for (unsigned i = 0; i < sizeof types / sizeof types[0]; ++i) {
        if (MEM32(entry) != types[i].entry || (i == 2) != (context == S2_TOUCH_TOWN)) continue;
        if (entry <= types[i].adjustment) return 0;
        uint32_t camera = entry - types[i].adjustment;
        if (!void_vm_writable(camera, types[i].adjustment) || MEM32(camera) != types[i].base ||
            MEM32(camera + 4) != types[i].layout || !void_vm_readable(types[i].layout + 8, 4) ||
            MEM32(types[i].layout + 8) != types[i].adjustment - 4 ||
            cs_camera_vcall(camera, 0x0C) != types[i].setter) return 0;
        *setter = types[i].setter;
        return camera;
    }
    return 0;
}

#ifdef VOID_ANDROID_APP
/* Scene interface installed at scene+0xE8 by 00596EC8. */
enum { CS_SCENE_IFACE_VT = 0x011B61D8u };

static int cs_camera_scene_vt(uint32_t scene)
{
    return scene && void_vm_readable(scene, 4) && MEM32(scene) == CS_SCENE_VT;
}

/* owner+0x6C is the lot scene's +0xE8 interface (mode commit 00533473).
 * Modes 8 and 9 keep the neighbourhood document in owner+0xD0 / +0xD4 and the
 * active document in owner+0xCC (00533571, 00533642, refcounted assign 004E30E6).
 * Those pointers are the scene itself, or the same +0xE8 interface. */
static uint32_t cs_camera_as_scene(uint32_t p)
{
    if (cs_camera_scene_vt(p)) return p;
    if (p >= 0xE8 && void_vm_readable(p, 4) && MEM32(p) == CS_SCENE_IFACE_VT && cs_camera_scene_vt(p - 0xE8))
        return p - 0xE8;
    return 0;
}

static uint32_t cs_camera_scene_from_owner(uint32_t owner, unsigned mode, uint32_t iface)
{
    uint32_t found = 0;
    if (mode == 8 || mode == 9) {
        uint32_t slot_off = mode == 8 ? 0xD0u : 0xD4u;
        uint32_t cur = void_vm_readable(owner + 0xCC, 4) ? MEM32(owner + 0xCC) : 0;
        uint32_t slot = void_vm_readable(owner + slot_off, 4) ? MEM32(owner + slot_off) : 0;
        found = cs_camera_as_scene(cur);
        if (!found) found = cs_camera_as_scene(slot);
    }
    if (!found) found = cs_camera_as_scene(iface);
    if (!found && iface >= 0xE8) found = iface - 0xE8;
    return found;
}

/* Scene+0x164 is the std::list filled by 00596A80/00596B2E/00596BD9. Each node
 * is {next, prev, handler}. The handler VT 0x011B5F60 stores the scene at +0x1C
 * (00596AED). Owner +0x30/+0x54 are simulation pause and are not read.
 * The neighbourhood scene is the same window class but often has no lot handler
 * in that list; the caller then keeps the scene and resolves the town camera. */
static uint32_t cs_camera_handler(uint32_t scene)
{
    cs_camera_seen_scene = scene;
    cs_camera_seen_svt = scene && void_vm_readable(scene, 4) ? MEM32(scene) : 0;
    cs_camera_seen_handler = 0;
    cs_camera_seen_hvt = 0;
    cs_camera_seen_list = 0;
    if (!scene || !void_vm_readable(scene + 0x164, 4)) return 0;
    uint32_t sentinel = MEM32(scene + 0x164);
    if (!sentinel || !void_vm_readable(sentinel, 8)) return 0;
    uint32_t node = MEM32(sentinel);
    for (unsigned n = 0; n < 8 && node && node != sentinel; ++n) {
        if (!void_vm_readable(node, 12)) return 0;
        uint32_t handler = MEM32(node + 8);
        if (!cs_camera_seen_handler) {
            cs_camera_seen_handler = handler;
            cs_camera_seen_hvt = handler && void_vm_readable(handler, 4) ? MEM32(handler) : 0;
            cs_camera_seen_list = cs_camera_seen_hvt;
        }
        if (handler && void_vm_readable(handler, 0x20) && MEM32(handler) == 0x011B5F60u &&
            MEM32(handler + 0x1C) == scene) {
            cs_camera_seen_handler = handler;
            cs_camera_seen_hvt = 0x011B5F60u;
            return handler;
        }
        node = MEM32(node);
    }
    return 0;
}

/* Game thread only. Fills scope from the live owner; keeps the caller's hit point. */
static int cs_camera_bind(struct cs_camera_anchor *a)
{
    int x = a->x, y = a->y;
    uint32_t manager = cs_touch.manager, root = cs_touch.root;
    *a = (struct cs_camera_anchor){0};
    a->x = x; a->y = y;
    if (!manager || !root || cs_touch.thread != void_thread_id() || cs_touch.modal ||
        cs_manager_root(manager) != root) { cs_camera_why = "modal"; return 0; }
    unsigned host = s2_touch_context();
    if (host & (S2_TOUCH_MODAL | S2_TOUCH_CAS | S2_TOUCH_LOADING | S2_TOUCH_CHOOSER | S2_TOUCH_OPTIONS)) {
        cs_camera_why = host & S2_TOUCH_LOADING ? "loading" : host & S2_TOUCH_CAS ? "cas" : "modal";
        return 0;
    }
    if (!void_vm_readable(0x014440ECu, 4)) { cs_camera_why = "owner"; return 0; }
    uint32_t owner = MEM32(0x014440ECu);
    if (!owner || !void_vm_readable(owner, 0x74) || MEM32(owner) != 0x011ACC80u) { cs_camera_why = "owner"; return 0; }
    unsigned mode = MEM32(owner + 0x3C), tracked = s2_cs_tracked_mode(owner);
    cs_camera_seen_mode = mode;
    unsigned context = cs_camera_mode(mode);
    uint32_t mode_vt = mode == 2 ? 0x011ACBD8u : mode == 3 ? 0x011ACBF4u : mode == 4 ? 0x011ACBE0u :
        mode == 11 ? 0x011ACBF8u : (mode == 8 || mode == 9) ? 0x011ACA14u : 0;
    if (!context || !mode_vt || tracked != mode || MEM32(owner + 0x40) != mode) { cs_camera_why = "mode"; return 0; }
    uint32_t object = MEM32(owner + 0x58), iface = MEM32(owner + 0x6C);
    if (!object || !void_vm_readable(object, 4) || MEM32(object) != mode_vt) { cs_camera_why = "mode"; return 0; }
    int town = context == S2_TOUCH_TOWN;
    if (!town && iface < 0xE8) { cs_camera_why = "mode"; return 0; }
    uint32_t scene = cs_camera_scene_from_owner(owner, mode, iface);
    uint32_t handler = cs_camera_handler(scene);
    /* The camera comes from the active view, not the last constructor. Story
     * lots construct additional live/build cameras that never render the lot. */
    if (!cs_camera_scene_vt(scene)) { cs_camera_why = "handler"; return 0; }
    uint64_t size = cs_camera_size();
    if (!size) { cs_camera_why = "size"; return 0; }
    a->scope = (struct cs_camera_scope){handler, scene, owner, object, mode};
    a->manager = manager; a->root = root;
    a->epoch = s2_touch_layout_epoch(); a->context = context; a->size = size;
    a->x = x; a->y = y;
    {
        static time_t noted;
        struct timespec now;
        uint32_t camera = town ? cs_town_camera : (mode == 2 ? cs_lot_camera : cs_alt_camera);
        if (!clock_gettime(CLOCK_MONOTONIC, &now) && now.tv_sec != noted) {
            noted = now.tv_sec;
            void_log("[cs-camera] found handler=%08X hvt=%08X captured=%08X vt=%08X mode=%u scene=%08X",
                handler, handler && void_vm_readable(handler, 4) ? MEM32(handler) : 0,
                camera, camera && void_vm_readable(camera, 4) ? MEM32(camera) : 0, mode, scene);
        }
    }
    return 1;
}
#endif

static void cs_camera_log(int applied, const struct cs_camera_command *cmd)
{
#ifdef VOID_ANDROID_APP
    static time_t last;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) || now.tv_sec == last) return;
    last = now.tv_sec;
    if (applied)
        void_log("[cs-camera] apply mode=%u dx=%.3f dy=%.3f yaw=%.3f zoom=%.3f pitch=%.3f camera=%08X view=%08X entry=%08X",
            cmd->anchor.scope.mode, cmd->dx, cmd->dy, cmd->yaw, cmd->zoom, cmd->pitch,
            cmd->anchor.selected.camera, cmd->anchor.selected.view, cmd->anchor.selected.entry);
    else
        void_log("[cs-camera] denied reason=%s mode=%u scene=%08X svt=%08X handler=%08X hvt=%08X list=%08X host=%X hit=%08X point=%d,%d",
            cs_camera_why ? cs_camera_why : "apply", cs_camera_seen_mode, cs_camera_seen_scene,
            cs_camera_seen_svt, cs_camera_seen_handler, cs_camera_seen_hvt, cs_camera_seen_list,
            s2_touch_context(), cs_camera_seen_hit, cs_camera_seen_x, cs_camera_seen_y);
#else
    (void)applied; (void)cmd;
#endif
}

#ifdef VOID_ANDROID_APP
/* Shipping grant. cs_camera_service / cs_camera_base already accepted this anchor.
 * The mode commit hook must have recorded Live, Buy, Build or the island map,
 * and no modal, CAS or loading screen may own the view. Owner +0x30/+0x54
 * (simulation pause) are not read, so a paused Buy/Build lot still passes. */
static int cs_camera_ship_granted(const struct cs_camera_anchor *a, const struct cs_camera_command *cmd)
{
    unsigned host = s2_touch_context();
    (void)cmd;
    if (!a || !a->selected.camera || !a->selected.setter || !a->context ||
        cs_camera_mode(a->scope.mode) != a->context) { cs_camera_why = "camera"; return 0; }
    if (s2_cs_tracked_mode(a->scope.owner) != a->scope.mode) { cs_camera_why = "mode"; return 0; }
    if (cs_touch.modal || (host & (S2_TOUCH_MODAL | S2_TOUCH_CAS | S2_TOUCH_LOADING | S2_TOUCH_CHOOSER | S2_TOUCH_OPTIONS))) {
        cs_camera_why = host & S2_TOUCH_LOADING ? "loading" : host & S2_TOUCH_CAS ? "cas" : "modal";
        return 0;
    }
    return 1;
}

/* Map pan uses the captured neighbourhood camera, not the lot view entry.
 * cs_camera_base checks entry VT 0x011F6EF8 at camera+0x484 and setter 0x009DD300. */
static int cs_camera_use_town(struct cs_camera_anchor *a)
{
    uint32_t setter = 0;
    if (!cs_town_camera) return 0;
    uint32_t camera = cs_camera_base(cs_town_camera + 0x484u, S2_TOUCH_TOWN, &setter);
    if (!camera) return 0;
    a->selected = (struct cs_camera_selection){0, 0, 0, camera + 0x484u, camera, setter};
    return 1;
}

#endif

/* Review builds keep this closed. tools/check_castaway_menu_touch.py substitutes
 * this body under FIXTURE_GRANT; do not rewrite these three lines. */
static int cs_camera_route_granted(const struct cs_camera_anchor *a, const struct cs_camera_command *cmd)
{
    (void)a;
    (void)cmd;
    return 0;
}

static int cs_camera_resolve(struct cs_camera_anchor *a)
{
#ifdef VOID_ANDROID_APP
    if (a->context == S2_TOUCH_TOWN && cs_camera_use_town(a)) return 1;
#endif
    pthread_mutex_lock(&pick_lock);
    uint32_t service = cs_camera_service(a);
    pthread_mutex_unlock(&pick_lock);
    if (!service || !void_dispatch_find(0x0042CE9Fu) ||
        void_call_guest(0x0042CE9Fu, 0, NULL, 0) != service || a->epoch != s2_touch_layout_epoch()) return 0;
    uint32_t method = cs_camera_vcall(service, 0xD4);
    if (!method) return 0;
    uint32_t view = void_call_guest_this(method, service, 0, NULL);
    if (a->epoch != s2_touch_layout_epoch() || !cs_camera_entry(view) ||
        cs_camera_vcall(view, 0x9C) != 0x010538B0u || cs_camera_vcall(view, 0x94) != 0x010538A0u ||
        cs_camera_vcall(view, 0x90) != 0x010540F0u ||
        (void_call_guest_this(0x010538B0u, view, 0, NULL) & 255) ||
        a->epoch != s2_touch_layout_epoch() || !cs_camera_entry(view)) return 0;
    uint32_t entry = void_call_guest_this(0x010538A0u, view, 0, NULL), setter = 0;
    pthread_mutex_lock(&pick_lock);
    uint32_t camera = cs_camera_service(a) == service && entry == cs_camera_entry(view) ?
        cs_camera_base(entry, a->context, &setter) : 0;
    if (camera) a->selected = (struct cs_camera_selection){service, view, MEM32(view + 0x1C), entry, camera, setter};
    pthread_mutex_unlock(&pick_lock);
    return camera != 0;
}

static int cs_camera_refresh(const struct cs_camera_command *cmd)
{
    struct cs_camera_anchor current = cmd->anchor;
    return cs_camera_resolve(&current) && !memcmp(&current.selected, &cmd->anchor.selected, sizeof current.selected) &&
#ifdef VOID_ANDROID_APP
        cs_camera_ship_granted(&current, cmd);
#else
        cs_camera_route_granted(&current, cmd);
#endif
}

/* Caller holds pick_lock. The original queries were already performed; check
 * once more here so a producer size/epoch change cannot race the final stores. */
static int cs_camera_snapshot_live(const struct cs_camera_anchor *a)
{
#ifdef VOID_ANDROID_APP
    if (a->context == S2_TOUCH_TOWN && !a->selected.service && a->selected.camera == cs_town_camera) {
        uint32_t setter = 0;
        return cs_camera_base(cs_town_camera + 0x484u, S2_TOUCH_TOWN, &setter) == a->selected.camera &&
            setter == a->selected.setter;
    }
#endif
    return cs_camera_service(a) == a->selected.service && cs_camera_entry(a->selected.view) == a->selected.entry &&
        MEM32(a->selected.view + 0x1C) == a->selected.index;
}

static int cs_camera_basis(uint32_t camera, float distance, float matrix[9])
{
    /* 009DF96A calls base+2C(out eye, out quat, float, bool), then
     * 00E45CC0(vec, quat) on {0,1,0}. Rotate all three unit vectors; the
     * row/column convention is the same as Legacy A01A77F0. */
    uint32_t sp = g_esp, scratch = sp - 32, bits;
    if (sp < 32 || !void_vm_writable(scratch, 32) || cs_camera_vcall(camera, 0x2C) != 0x00CD80D0u ||
        !void_dispatch_find(0x00E45CC0u)) return 0;
    memcpy(&bits, &distance, 4);
    uint32_t args[] = {scratch, scratch + 16, bits, 1};
    g_esp = scratch;
    void_call_guest_this(0x00CD80D0u, camera, 4, args);
    for (unsigned col = 0; col < 3; ++col) {
        const float axis[3] = {col == 0, col == 1, col == 2};
        memcpy(GPTR(scratch), axis, sizeof axis);
        void_call_guest(0x00E45CC0u, 2, args, 0);
        for (unsigned row = 0; row < 3; ++row) matrix[row * 3 + col] = touch_float(scratch + 4 * row);
    }
    g_esp = sp;
    for (unsigned i = 0; i < 9; ++i) if (!isfinite(matrix[i])) return 0;
    return 1;
}

static void cs_camera_pair(uint32_t field, float value)
{
    memcpy(GPTR(field), &value, 4);
    memcpy(GPTR(field + 4), &value, 4);
    MEM8(field + 8) = 1;
}

static int cs_camera_apply(const struct cs_camera_command *cmd)
{
    const struct cs_camera_anchor *a = &cmd->anchor;
    double factor = s2_ui_factor();
    uint32_t xy[] = {(uint32_t)(int)(a->x / factor), (uint32_t)(int)(a->y / factor)};
    if (!cs_camera_refresh(cmd)) return 0;
    /* Lots still require the pick to be the scene. The island map's open water
     * is not that window (handler list empty); the gesture is already a pan. */
    if (a->context != S2_TOUCH_TOWN) {
        uint32_t hit = void_call_guest_this(CS_MOUSE_PICK, a->root, 2, xy);
        #ifdef VOID_ANDROID_APP
        cs_camera_seen_hit = hit;
        cs_camera_seen_x = (int)xy[0]; cs_camera_seen_y = (int)xy[1];
        if (hit != a->scope.scene) cs_camera_why = "pick";
        #endif
        if (hit != a->scope.scene || !cs_camera_refresh(cmd)) return 0;
    }
    uint32_t c = a->selected.camera;
    int zoom = cmd->absolute || cmd->zoom, pitch = cmd->absolute || cmd->pitch;
    float angle = cmd->absolute ? cmd->pose[3] : touch_float(c + 0xC0) + cmd->yaw;
    float distance = cmd->absolute ? cmd->pose[4] : touch_float(c + 0xDC);
    float tilt = cmd->absolute ? cmd->pose[5] : touch_float(c + 0x14C) + cmd->pitch;
    if (!isfinite(angle) || !isfinite(distance) || distance <= 0 || distance > 10000 || (pitch && !isfinite(tilt))) return 0;
    if (zoom) {
        uint32_t levels = MEM32(c + 0x6C), end = MEM32(c + 0x70);
        if (!levels || end <= levels || end - levels > 256 || (end - levels) % 4 || !void_vm_readable(levels, end - levels)) return 0;
        float max = touch_float(levels), min = touch_float(end - 4);
        if (!isfinite(max) || !isfinite(min) || min <= 0 || max < min) return 0;
        distance = fmaxf(min, fminf(max, distance * expf(-cmd->zoom)));
    }
    angle = fmodf(angle, 6.283185307f);
    if (angle < 0) angle += 6.283185307f;
    /* CD8D56-CD8D98 stores a normalized pitch parameter, bounded by 0/1. */
    tilt = fmaxf(0, fminf(1, tilt));
    if (cmd->absolute || cmd->dx || cmd->dy) {
        float position[3];
        if (cmd->absolute) memcpy(position, cmd->pose, sizeof position);
        else {
            float matrix[9], move[2], fov = touch_float(c + 0x130);
            memcpy(position, GPTR(c + 0x168), sizeof position);
            if (!isfinite(fov) || fov <= 0 || fov >= 3.141593f || !cs_camera_basis(c, distance, matrix) ||
                !touch_camera_ground_delta(matrix, fov, distance, cmd->dx, cmd->dy, a->size, move)) return 0;
            position[0] += move[0]; position[1] += move[1];
        }
        for (unsigned i = 0; i < 3; ++i) if (!isfinite(position[i])) return 0;
        uint32_t sp = g_esp, scratch = sp - 16;
        if (sp < 16 || !void_vm_writable(scratch, 12) || !cs_camera_refresh(cmd)) return 0;
        pthread_mutex_lock(&pick_lock);
        if (!cs_camera_snapshot_live(a)) { pthread_mutex_unlock(&pick_lock); return 0; }
        memcpy(GPTR(scratch), position, 12);
        MEM8(c + 0x180) = 0; /* CD4BD0 adopts this position immediately. */
        pthread_mutex_unlock(&pick_lock);
        g_esp = scratch;
        void_call_guest_this(a->selected.setter, c, 1, &scratch);
        g_esp = sp;
        if (!cs_camera_refresh(cmd)) return 0;
    }
    pthread_mutex_lock(&pick_lock);
    int live = cs_camera_snapshot_live(a);
    if (live) {
        cs_camera_pair(c + 0xC0, angle);
        if (cmd->absolute || cmd->yaw) MEM8(c + 0x1F1) = 1; /* CD8D2E */
        if (pitch) cs_camera_pair(c + 0x14C, tilt);
        memset(GPTR(c + 0x1A4), 0, 12); /* XY drag velocity, CD87EA–CD8804 */
        if (zoom) {
            MEM8(c + 0x1F0) = 1; /* continuous zoom, CD88F1/CD899E */
            memcpy(GPTR(c + 0x68), &distance, 4); /* +6C is vector begin */
            cs_camera_pair(c + 0xDC, distance);
        }
    }
    pthread_mutex_unlock(&pick_lock);
    return live;
}

static int cs_camera_queue(float dx, float dy, float yaw, float zoom, float pitch, const float *pose)
{
    if (pose) {
        for (unsigned i = 0; i < 6; ++i) if (!isfinite(pose[i])) return 0;
        if (pose[4] <= 0 || pose[4] > 10000) return 0;
    } else if (!(fabsf(dx) <= 1 && fabsf(dy) <= 1 && fabsf(yaw) <= 3.141593f &&
                 fabsf(zoom) <= 1 && fabsf(pitch) <= 1.570797f) || (!dx && !dy && !yaw && !zoom && !pitch)) return 0;
    struct timespec expiry;
    if (clock_gettime(CLOCK_MONOTONIC, &expiry)) return 0;
    expiry.tv_nsec += 500000000;
    if (expiry.tv_nsec >= 1000000000) { ++expiry.tv_sec; expiry.tv_nsec -= 1000000000; }
    int accepted = 0;
    int px = cs_cam_px, py = cs_cam_py;
    cs_cam_px = cs_cam_py = -1;
    pthread_mutex_lock(&pick_lock);
#ifdef VOID_ANDROID_APP
    if (px < 0 || py < 0) {
        uint64_t size = cs_camera_size();
        int w = (int)(size & 0xffffffffu), h = (int)(size >> 32);
        px = w > 0 ? w / 2 : 0;
        py = h > 0 ? h / 2 : 0;
    }
    /* Bind and the grant run on the game thread, so a paused Buy/Build lot
     * still queues. Modal, CAS and loading are rejected there with a log line. */
    if (!cs_touch.waiting && !cs_touch.running) {
        if (cs_command.serial && !pose && !cs_command.absolute) {
            cs_command.dx = __builtin_fmaxf(-1, __builtin_fminf(1, cs_command.dx + dx));
            cs_command.dy = __builtin_fmaxf(-1, __builtin_fminf(1, cs_command.dy + dy));
            cs_command.yaw = __builtin_fmaxf(-3.141593f, __builtin_fminf(3.141593f, cs_command.yaw + yaw));
            cs_command.zoom = __builtin_fmaxf(-1, __builtin_fminf(1, cs_command.zoom + zoom));
            cs_command.pitch = __builtin_fmaxf(-1.570796327f, __builtin_fminf(1.570796327f, cs_command.pitch + pitch));
            cs_command.expiry = expiry;
            cs_command.anchor.x = px; cs_command.anchor.y = py;
            accepted = 1;
        } else if (!cs_command.serial) {
            unsigned serial = pick_serial + 1;
            if (!serial) ++serial;
            if ((accepted = void_input_touch_barrier(serial))) {
                pick_serial = serial;
                cs_command = (struct cs_camera_command){.serial = serial, .expiry = expiry,
                    .dx = dx, .dy = dy, .yaw = yaw, .zoom = zoom, .pitch = pitch, .absolute = pose != NULL};
                cs_command.anchor.x = px; cs_command.anchor.y = py;
                if (pose) memcpy(cs_command.pose, pose, sizeof cs_command.pose);
            }
        }
    }
#else
    (void)px; (void)py;
    if (cs_anchor.context && cs_anchor.epoch == s2_touch_layout_epoch() && cs_anchor.size == cs_camera_size() &&
        !s2_touch_context() && !cs_touch.waiting && !cs_touch.running && !cs_command.serial) {
        unsigned serial = pick_serial + 1;
        if (!serial) ++serial;
        if ((accepted = void_input_touch_barrier(serial))) {
            pick_serial = serial;
            cs_command = (struct cs_camera_command){.anchor = cs_anchor, .serial = serial, .expiry = expiry,
                .dx = dx, .dy = dy, .yaw = yaw, .zoom = zoom, .pitch = pitch, .absolute = pose != NULL};
            if (pose) memcpy(cs_command.pose, pose, sizeof cs_command.pose);
        }
    }
#endif
    pthread_mutex_unlock(&pick_lock);
    return accepted;
}

static int cs_camera_barrier(unsigned serial)
{
    pthread_mutex_lock(&pick_lock);
    if (!serial || cs_command.serial != serial) { pthread_mutex_unlock(&pick_lock); return 0; }
    struct cs_camera_command cmd = cs_command;
    cs_command.serial = 0;
    struct timespec now;
    if (cs_touch.thread != void_thread_id() || cs_touch.running || clock_gettime(CLOCK_MONOTONIC, &now) ||
        now.tv_sec > cmd.expiry.tv_sec || (now.tv_sec == cmd.expiry.tv_sec && now.tv_nsec >= cmd.expiry.tv_nsec)) {
        cs_camera_cancel();
        pthread_mutex_unlock(&pick_lock);
        return 1;
    }
    cs_touch.running = 1;
    pthread_mutex_unlock(&pick_lock);
    void_regs saved;
    void_regs_save(&saved);
#ifdef VOID_ANDROID_APP
    if (!cmd.anchor.context) {
        cs_camera_why = "bind";
        if (!cs_camera_bind(&cmd.anchor)) {
            cs_camera_log(0, &cmd);
            void_regs_load(&saved);
            pthread_mutex_lock(&pick_lock);
            cs_touch.running = 0;
            pthread_mutex_unlock(&pick_lock);
            return 1;
        }
    }
    /* refresh compares this selection with a second resolve. Bind leaves it empty. */
    if (!cs_camera_resolve(&cmd.anchor)) {
        cs_camera_why = "camera";
        cs_camera_log(0, &cmd);
        void_regs_load(&saved);
        pthread_mutex_lock(&pick_lock);
        cs_touch.running = 0;
        pthread_mutex_unlock(&pick_lock);
        return 1;
    }
    cs_camera_why = "apply";
#endif
    int applied = cs_camera_apply(&cmd);
    cs_camera_log(applied, &cmd);
    void_regs_load(&saved);
    pthread_mutex_lock(&pick_lock);
    cs_touch.running = 0;
    /* Require a fresh owner hit for another command after any rejected delta. */
    if (!applied && cmd.anchor.epoch == s2_touch_layout_epoch()) cs_touch_transition();
    pthread_mutex_unlock(&pick_lock);
    return 1;
}
#endif

static int cs_text_barrier(unsigned serial)
{
    pthread_mutex_lock(&pick_lock);
    if (!serial || cs_text_command.marker != serial) { pthread_mutex_unlock(&pick_lock); return 0; }
    unsigned kind = cs_text_command.kind, request = cs_text_command.request;
    struct cs_reward_snapshot reward = kind == CS_CATALOG_INFO_COMMAND ? cs_catalog_offer : cs_reward_offer;
    if (kind == CS_CATALOG_INFO_COMMAND) cs_catalog_offer.thumbnail = 0;
    if (kind == CS_REWARD_INFO_COMMAND) cs_reward_offer.thumbnail = 0;
    uint32_t manager = cs_touch.manager, root = cs_touch.root;
    int x = cs_menu_scroll.x, y = cs_menu_scroll.y, amount = cs_menu_scroll.amount;
    int run = cs_touch.thread == void_thread_id() && !cs_text_running && !cs_touch.running && !cs_touch.waiting;
    int scroll_ready = kind == CS_MENU_SCROLL && cs_pick_ready(manager, root);
    if (kind == CS_MENU_SCROLL) run = run && s2_cs_menu_scroll && cs_text_command_expire() &&
        cs_menu_scroll.epoch == s2_touch_layout_epoch() && scroll_ready;
    if (kind == CS_REWARD_INFO_COMMAND || kind == CS_CATALOG_INFO_COMMAND) run = run && cs_text_command_expire() &&
        !cs_touch.modal && cs_pick_ready(manager, root) && reward.manager == manager &&
        reward.root == root && reward.epoch == s2_touch_layout_epoch();
    if (kind == CS_SCALE_COMMAND) run = run && s2_ui_scale_apply && cs_text_command_expire() &&
        !cs_touch.modal && cs_pick_ready(manager, root);
    if (kind == CS_TARGET_COMMAND) run = run && s2_cs_targets_owner && cs_text_command_expire() &&
        !cs_touch.modal && cs_pick_ready(manager, root);
    if (kind == CS_CHEAT_COMMAND) run = run && s2_cheats_owner && cs_text_command_expire() &&
        !cs_touch.modal && cs_pick_ready(manager, root);
    cs_text_command.marker = 0;
    if (run) cs_text_running = 1;
    if (!run && kind == CS_MENU_SCROLL) {
        static unsigned cs_scroll_barrier_logs;
        if (cs_scroll_barrier_logs++ < 24)
            void_log("[cs-scroll] probe x=%d y=%d amount=%d reason=barrier thread=%d running=%d waiting=%d text=%d epoch=%u layout=%u ready=%d",
                x, y, amount, cs_touch.thread == void_thread_id(), cs_touch.running, cs_touch.waiting,
                cs_text_running, cs_menu_scroll.epoch, s2_touch_layout_epoch(), scroll_ready);
    }
    pthread_mutex_unlock(&pick_lock);
    if (run) {
        void_regs saved;
        void_regs_save(&saved);
        if (kind == CS_CATALOG_INFO_COMMAND) {
            int width, height; void_input_screen_size(&width, &height);
            uint32_t hit = touch_guest_pick(root, reward.x, reward.y, 0xC0, 0);
            if (reward.size == ((uint64_t)(uint32_t)height << 32 | (uint32_t)width) &&
                cs_pick_ready(manager, root) && !cs_touch.modal && reward.epoch == s2_touch_layout_epoch() &&
                cs_catalog_context == atomic_load(&cs_lot_context) && s2_cs_catalog_info && hit == reward.thumbnail) s2_cs_catalog_info(hit);
        }
        else if (kind == CS_REWARD_INFO_COMMAND) {
            int width, height; void_input_screen_size(&width, &height);
            uint32_t thumb = reward.thumbnail;
            uint32_t hit = touch_guest_pick(root, reward.x, reward.y, 0xC0, 0);
            if (reward.size == ((uint64_t)(uint32_t)height << 32 | (uint32_t)width) &&
                cs_pick_ready(manager, root) && !cs_touch.modal && reward.epoch == s2_touch_layout_epoch() &&
                s2_reward_thumbnail(hit, manager) == thumb &&
                void_vm_readable(thumb, 0x28) && MEM32(thumb + 0x20) == reward.product &&
                MEM32(thumb + 0x24) == reward.cell) s2_reward_info(thumb, manager);
        }
        else if (kind == CS_MENU_SCROLL) s2_cs_menu_scroll(manager, root, x, y, amount);
        else if (kind == CS_TARGET_COMMAND) s2_cs_targets_owner(request, manager);
        else if (kind == CS_CHEAT_COMMAND) s2_cheats_owner(request, manager);
        else if (kind == CS_SCALE_COMMAND) s2_ui_scale_apply((int)request);
        else s2_touch_text_owner(kind, request, manager);
        void_regs_load(&saved);
        pthread_mutex_lock(&pick_lock);
        cs_text_running = 0;
        pthread_mutex_unlock(&pick_lock);
    }
    return 1;
}

/* Own click, ignoring ancestors. Button and pie tables stay on cs_button_hit:
 * the menu fixture rejects a button whose parent is the scene. */
static int cs_self_click(uint32_t hit, uint32_t manager, uint32_t root)
{
    if (!hit || hit == root || !cs_owned_window(hit, manager)) return 0;
    uint32_t vt = MEM32(hit);
    if (vt == CS_BUTTON_VT || vt == CS_MENU_BUTTON_VT || vt == CS_PIE_VT || vt == CS_SCENE_VT) return 0;
    if ((MEM32(hit + 0xE8) & 0x200000u) || (MEM32(hit + 0xD8) & 0x200003u) != 3) return 0;
    return cs_click_method(hit);
}

/* 006C886B subtracts the origin at +24/+28. 006CAC39 tests the local point
 * against the +B8 bounds. Screen rect is origin plus that size. */
static int cs_window_rect(uint32_t window, int *left, int *top, int *right, int *bottom)
{
    if (!window || !void_vm_readable(window, 0xC8)) return 0;
    int ox = (int)MEM32(window + 0x24), oy = (int)MEM32(window + 0x28);
    int x0 = (int)MEM32(window + 0xB8), y0 = (int)MEM32(window + 0xBC);
    int x1 = (int)MEM32(window + 0xC0), y1 = (int)MEM32(window + 0xC4);
    int width = x1 - x0, height = y1 - y0;
    if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return 0;
    if (ox < -8192 || oy < -8192 || ox > 8192 || oy > 8192) return 0;
    *left = ox; *top = oy; *right = ox + width; *bottom = oy + height;
    return 1;
}

static int cs_window_covers_root(uint32_t window, uint32_t root)
{
    int left, top, right, bottom, rw, rh;
    if (!cs_window_rect(window, &left, &top, &right, &bottom) || !void_vm_readable(root, 0x34)) return 0;
    rw = (int)MEM32(root + 0x2C); rh = (int)MEM32(root + 0x30);
    if (rw < 100 || rh < 100) return 0;
    return (right - left) * 10 > rw * 7 && (bottom - top) * 10 > rh * 7;
}

static int cs_plain_target(uint32_t hit, uint32_t manager, uint32_t root)
{
    /* id 0 is the menu fixture. A real CAS cluster (id 0000000A) still has to
     * receive the mouse click so the game's own hotspot handler can run. */
    if (!hit || hit == root || !cs_owned_window(hit, manager) || !void_vm_readable(hit, 0x14)) return 0;
    if (!MEM32(hit + 0x10) || MEM32(hit) == CS_SCENE_VT || cs_window_covers_root(hit, root)) return 0;
    uint32_t flags = MEM32(hit + 0xD8);
    if (!(flags & 1u) || (flags & 0x200000u) || (MEM32(hit + 0xE8) & 0x200000u)) return 0;
    return 1;
}

static void cs_push_children(uint32_t window, uint32_t *stack, unsigned *count, unsigned cap)
{
    if (!void_vm_readable(window, 0x58)) return;
    uint32_t list = MEM32(window + 0x54);
    if (!list || !void_vm_readable(list, 8)) return;
    uint32_t head = MEM32(list);
    if (!head || !void_vm_readable(head, 12)) return;
    uint32_t node = MEM32(head);
    for (unsigned n = 0; node && node != head && n < 4096 && void_vm_readable(node, 12); ++n) {
        uint32_t child = MEM32(node + 8);
        if (child && void_vm_readable(child, 0xEC) && MEM32(child + 0x58) == window && *count < cap)
            stack[(*count)++] = child;
        node = MEM32(node);
    }
}

/* +24..+30 is the global rect (006C886B subtracts +24/+28 from the desktop
 * point). +B8 is only the local hit size and misses buttons the plate covers. */
static int cs_screen_rect(uint32_t window, int *left, int *top, int *right, int *bottom)
{
    if (!window || !void_vm_readable(window, 0x34)) return 0;
    int l = (int)MEM32(window + 0x24), t = (int)MEM32(window + 0x28);
    int r = (int)MEM32(window + 0x2C), b = (int)MEM32(window + 0x30);
    if (r <= l || b <= t || r - l > 8192 || b - t > 8192) return 0;
    if (l < -8192 || t < -8192 || r > 8192 || b > 8192) return 0;
    *left = l; *top = t; *right = r; *bottom = b;
    return 1;
}

static int cs_screen_covers_root(int left, int top, int right, int bottom, uint32_t root)
{
    int rw, rh;
    if (!void_vm_readable(root, 0x34)) return 0;
    rw = (int)MEM32(root + 0x2C); rh = (int)MEM32(root + 0x30);
    if (rw < 100 || rh < 100) return 0;
    return (right - left) * 10 > rw * 7 && (bottom - top) * 10 > rh * 7;
}

static int cs_in_pie(uint32_t hit, uint32_t root)
{
    for (unsigned depth = 0; hit && hit != root && depth < 32; ++depth) {
        if (!void_vm_readable(hit, 0x5C)) return 0;
        if (MEM32(hit) == CS_PIE_VT) return 1;
        hit = MEM32(hit + 0x58);
    }
    return 0;
}

/* Slot 0 is QueryInterface on every Castaway window, so cs_button_hit is
 * true for a plain enabled panel. The walk may only steal a point for a
 * real button table. A transparent HUD (011CC628) or the portrait
 * (011AA7B0) stays out of this walk; the guest mouse pick still returns
 * them when they are the actual target. */
static int cs_walk_button(uint32_t window)
{
    uint32_t vt = MEM32(window);
    if (vt != CS_BUTTON_VT && vt != CS_MENU_BUTTON_VT) return 0;
    uint32_t flags = MEM32(window + 0xD8);
    return (flags & 1u) && !(flags & 0x200000u) && !(MEM32(window + 0xE8) & 0x200000u);
}

/* One line per window whose global rect contains the logical point.
 * Castaway only; the caller rate-limits output to 24 lines. Depth 6.
 * Always finish the bounded walk to find a visible catalog grid at the point. */
static uint32_t cs_log_tree(uint32_t root, uint32_t manager, int sx, int sy, int px, int py, int emit)
{
    uint32_t stack[128];
    unsigned depth_of[128];
    unsigned count = 0, lines = 0, guard = 0;
    uint32_t grid = 0;
    if (emit) void_log("[cs-tree] %d,%d", sx, sy);
    stack[count] = root;
    depth_of[count] = 0;
    ++count;
    while (count && ++guard <= 1024) {
        uint32_t window = stack[--count];
        unsigned depth = depth_of[count];
        int left = 0, top = 0, right = 0, bottom = 0;
        int have = cs_screen_rect(window, &left, &top, &right, &bottom);
        int inside = !have || (px >= left && py >= top && px < right && py < bottom);
        /* Diagnostics: list the whole open modal subtree, hit or not. */
        int in_modal = 0;
        if (emit && cs_touch.modal && cs_touch.modal->window)
            for (uint32_t w = window, n = 0; w && n < 16 && void_vm_readable(w, 0x5C); w = MEM32(w + 0x58), ++n)
                if (w == cs_touch.modal->window) { in_modal = 1; break; }
        if ((inside || in_modal) && void_vm_readable(window, 0xEC)) {
            uint32_t flags = MEM32(window + 0xD8);
            if (have && (flags & 1u) && MEM32(window) == 0x011AAD78u &&
                MEM32(window + 0x10) == 0xBEEF1000u) grid = window;
            if (emit && lines < (cs_touch.modal ? 64u : 24u)) {
                uint32_t sub = 0;
                if (void_vm_readable(window + 0xEC, 4)) {
                    uint32_t obj = MEM32(window + 0xEC);
                    if (obj && void_vm_readable(obj, 4)) sub = MEM32(obj);
                }
                void_log("[cs-tree] d=%u vt=%08X id=%08X rect=%d,%d,%d,%d raw=%d,%d,%d,%d hit=%d,%d,%d,%d par=%08X vis=%d en=%d ign=%d win=%08X sub=%08X",
                    depth, MEM32(window), MEM32(window + 0x10), left, top, right, bottom,
                    (int)MEM32(window + 0x24), (int)MEM32(window + 0x28), (int)MEM32(window + 0x2C), (int)MEM32(window + 0x30),
                    (int)MEM32(window + 0xB8), (int)MEM32(window + 0xBC), (int)MEM32(window + 0xC0), (int)MEM32(window + 0xC4),
                    MEM32(window + 0x58),
                    (flags & 1u) != 0, (flags & 2u) != 0,
                    ((flags | MEM32(window + 0xE8)) & 0x200000u) != 0, window, sub);
                ++lines;
                uint32_t head = MEM32(window + 0x98);
                uint32_t node = head && void_vm_readable(head, 12) ? MEM32(head) : 0;
                for (unsigned n = 0; node && node != head && n < 4 && void_vm_readable(node, 12); ++n) {
                    uint32_t proc = MEM32(node + 8);
                    if (proc && void_vm_readable(proc, 0x60))
                        void_log("[cs-catalog] window=%08X id=%08X proc=%08X vt=%08X fields=%08X,%08X,%08X,%08X",
                            window, MEM32(window + 0x10), proc, MEM32(proc), MEM32(proc + 0x20),
                            MEM32(proc + 0x24), MEM32(proc + 0x28), MEM32(proc + 0x54));
                    node = MEM32(node);
                }
            }
        }
        if (depth < 6) {
            unsigned before = count;
            cs_push_children(window, stack, &count, 128);
            for (unsigned i = before; i < count; ++i) depth_of[i] = depth + 1;
            (void)manager;
        }
    }
    return grid;
}

/* Buy or Build, from the committed owner: a button capture hides the sampled context,
 * and shipping picks cannot use the optional camera-review scope. */
int s2_cs_catalog_mode(void)
{
    uint32_t owner = void_vm_readable(0x014440ECu, 4) ? MEM32(0x014440ECu) : 0;
    unsigned mode = s2_cs_tracked_mode(owner);
    return (cs_camera_mode(mode) & (S2_TOUCH_BUY | S2_TOUCH_BUILD)) &&
        void_vm_readable(owner, 0x74) && MEM32(owner) == 0x011ACC80u &&
        MEM32(owner + 0x3C) == mode && MEM32(owner + 0x40) == mode;
}

/* Match the product grid geometrically: button parent links need not lead to it.
 * Use the same bounded tree walk and logical point as the diagnostic dump. */
static int cs_catalog_tile(uint32_t hit, uint32_t grid)
{
    if (!hit || !void_vm_readable(hit, 0x14) || MEM32(hit) != CS_MENU_BUTTON_VT) return 0;
    if (!s2_cs_catalog_mode()) return 0;
    /* Native thumbnails all use id 3. BEEF1000 is a cached resource panel:
     * its global rectangle can stop short of the rightmost visible tile,
     * and category/sell buttons also lie inside it. The committed mode and
     * validated mouse-owned button identify this product, not that rectangle. */
    int match = MEM32(hit + 0x10) == 3;
    static unsigned traces;
    if (match && traces++ < 8) {
        uint32_t walk = hit;
        for (unsigned d = 0; walk && d < 10 && void_vm_readable(walk, 0xDC); ++d) {
            uint32_t head = MEM32(walk + 0x98);
            uint32_t node = head && void_vm_readable(head, 12) ? MEM32(head) : 0;
            void_log("[cs-catalog] ancestor=%08X vt=%08X id=%08X rect=%d,%d,%d,%d",
                walk, MEM32(walk), MEM32(walk + 0x10), (int)MEM32(walk + 0x24),
                (int)MEM32(walk + 0x28), (int)MEM32(walk + 0x2C), (int)MEM32(walk + 0x30));
            for (unsigned n = 0; node && node != head && n < 8 && void_vm_readable(node, 12); ++n) {
                uint32_t proc = MEM32(node + 8);
                if (proc && void_vm_readable(proc, 0x60))
                    void_log("[cs-catalog] proc=%08X vt=%08X fields=%08X,%08X,%08X,%08X",
                        proc, MEM32(proc), MEM32(proc + 0x20), MEM32(proc + 0x24),
                        MEM32(proc + 0x28), MEM32(proc + 0x54));
                node = MEM32(node);
            }
            walk = MEM32(walk + 0x58);
        }
    }
    if (grid) void_log("[cs-tile] hit=%08X/%08X grid=%08X match=%d",
        MEM32(hit), MEM32(hit + 0x10), grid, match);
    else void_log("[cs-tile] hit=%08X/%08X grid=none match=%d", MEM32(hit), MEM32(hit + 0x10), match);
    return match;
}

/* Smallest real button whose global rect contains the logical point.
 * Starts at `from` (the root, so a plate cannot hide a sibling button).
 * No slop: a miss stays a world pick. */
static uint32_t cs_touch_child(uint32_t from, uint32_t manager, uint32_t root, uint32_t modal,
    int px, int py, int *sx, int *sy)
{
    uint32_t stack[128];
    unsigned count = 0, guard = 0;
    cs_push_children(modal ? modal : from, stack, &count, 128);
    if (!count) return 0;
    double factor = s2_ui_factor();
    if (factor < 1.0 || factor > 8.0) factor = 1.0;
    uint32_t best = 0;
    int best_area = 0x7fffffff;
    int bl = 0, bt = 0, br = 0, bb = 0;
    while (count && ++guard <= 1024) {
        uint32_t window = stack[--count];
        /* Hidden menu/CAS parents retain visible children and stale rectangles.
         * They must never redirect a live queue/HUD tap. */
        if (!void_vm_readable(window, 0xDC) || !(MEM32(window + 0xD8) & 1u)) continue;
        if (!cs_owned_window(window, manager) || MEM32(window) == CS_SCENE_VT) {
            cs_push_children(window, stack, &count, 128);
            continue;
        }
        int left, top, right, bottom;
        /* CAS check/X sit under vt=011B3540, which is visible but not
         * winflag_enabled, so cs_button_hit rejects them. A real button
         * table with a small rect is still the click. */
        int glyph = cs_walk_button(window);
        if (cs_screen_rect(window, &left, &top, &right, &bottom) &&
            !cs_screen_covers_root(left, top, right, bottom, root) &&
            glyph) {
            int width = right - left, height = bottom - top, area = width * height;
            int inside = px >= left && py >= top && px < right && py < bottom;
            /* A panel that covers the finger and most of the root (CAS
             * vt=011B3540, center 240,180 -> screen 720,540 at factor 3)
             * must not beat the field or button the guest picker returned. */
            int rw = (int)MEM32(root + 0x2C), rh = (int)MEM32(root + 0x30);
            int huge = rw > 0 && rh > 0 && area * 5 > rw * rh;
            if (inside && area > 0 && area < best_area && !huge) {
                best = window; best_area = area; bl = left; bt = top; br = right; bb = bottom;
            }
        }
        cs_push_children(window, stack, &count, 128);
    }
    uint32_t chosen = best;
    int left = bl, top = bt, right = br, bottom = bb;
    if (!chosen) return 0;
    double cx = (left + right) * 0.5, cy = (top + bottom) * 0.5;
    double fx = cx * factor, fy = cy * factor;
    int tx = (int)fx, ty = (int)fy;
    if ((double)tx < fx) ++tx;
    if ((double)ty < fy) ++ty;
    int sw, sh;
    void_input_screen_size(&sw, &sh);
    if (tx < 0) tx = 0;
    if (ty < 0) ty = 0;
    if (sw > 0 && tx >= sw) tx = sw - 1;
    if (sh > 0 && ty >= sh) ty = sh - 1;
    *sx = tx; *sy = ty;
    return chosen;
}

static void cs_touch_barrier(unsigned serial)
{
    if (cs_text_barrier(serial)) return;
#ifdef S2_CS_CAMERA_REVIEW
    if (cs_camera_barrier(serial)) return;
#endif
    pthread_mutex_lock(&pick_lock);
    if (!cs_touch.waiting || !pick_pending || pick_serial != serial) {
        pthread_mutex_unlock(&pick_lock);
        return;
    }
    uint32_t manager = cs_touch.manager, root = cs_touch.root;
    if (!cs_pick_ready(manager, root)) {
        if (manager && void_vm_readable(manager, 0x180)) void_log("[cs-menu] pick blocked manager=%08X root=%08X current=%08X capture=%08X focus=%08X modal=%08X depth=%u tracked=%u context=%X",
            manager, root, cs_manager_root(manager), MEM32(manager + 0x30), MEM32(manager + 0x34),
            MEM32(manager + 0x38), MEM32(manager + 0x17C), cs_touch.modal ? cs_touch.modal->depth : 0, s2_touch_context());
        cs_finish_pick(serial, 0);
        pthread_mutex_unlock(&pick_lock);
        return;
    }
    uint32_t modal = cs_touch.modal ? cs_touch.modal->window : 0;
    unsigned epoch = s2_touch_layout_epoch();
    s2_cs_text_scope text_before;
    unsigned native_epoch = atomic_load(&cs_text_native_epoch);
    int text_ready = cs_text_scope_locked(manager, &text_before, 1);
    cs_text_offer.stage = 0;
    double factor = s2_ui_factor();
    uint32_t args[] = { (uint32_t)(int)(pick_x / factor), (uint32_t)(int)(pick_y / factor) };
    uint32_t method = MEM32(CS_ROOT_VT + 0xC0);
    static unsigned cs_tree_logs;
    static int diagnostics = -1;
    if (diagnostics < 0) diagnostics = getenv("S2_TOUCH_DIAGNOSTICS") != NULL ||
        getenv("PORT_OPTION_TOUCH_DIAGNOSTICS") != NULL;
    int log_tree = diagnostics && cs_tree_logs < 48;
    if (log_tree) ++cs_tree_logs;
    pick_pending = 0;
    cs_touch.running = 1;
#ifdef S2_CS_CAMERA_REVIEW
    struct cs_camera_anchor candidate = {.scope = cs_world, .manager = manager, .root = root,
        .epoch = epoch, .context = cs_camera_mode(cs_world.mode), .size = cs_camera_size(), .x = pick_x, .y = pick_y};
#endif
    pthread_mutex_unlock(&pick_lock);

    void_regs saved;
    void_regs_save(&saved);
    /* Share Base's item/near-miss/outside routing. Directional pie picking
     * needs hover feedback; an empty finger tap must never choose a row. */
    uint32_t pie = pick_radius < 0 ? touch_open_pie(manager, root) : 0;
    if (pie) {
        int tx = pick_x, ty = pick_y;
        int item = touch_pie_pick(pie, manager, &tx, &ty, -pick_radius);
        int result = item ? 1 | 32768 : touch_pie_outside(pie, root, &tx, &ty) ? 1 | 16384 : 0;
        void_regs_load(&saved);
        pthread_mutex_lock(&pick_lock);
        cs_touch.running = 0;
        if (cs_touch.waiting && pick_serial == serial && pick_done != serial) {
            if (epoch != s2_touch_layout_epoch() || !cs_pick_ready(manager, root)) result = 0;
            if (pie_pick_logs++ < 64) void_log("[touch-pie] cs tap %d,%d -> %d,%d result=%d menu=%08X head=%08X",
                pick_x, pick_y, tx, ty, result, pie, MEM32(pie + 0x190));
            pick_x = tx; pick_y = ty;
            cs_finish_pick(serial, result);
        }
        pthread_mutex_unlock(&pick_lock);
        return;
    }
    /* This walk only locates a Buy catalog for the bounded diagnostic dump.
     * Tile classification already validates the committed mode and native ID. */
    uint32_t catalog_grid = log_tree ? cs_log_tree(root, manager, pick_x, pick_y, (int)args[0], (int)args[1], 1) : 0;
    /* Root tables 011CA0D0 and 011CC088 both store 006CB853 at +BC and
     * 006CB8D4 at +C0. +BC hits winflag_ignoremouse overlays; +C0 skips them.
     * Same helper as touch_input_pick. Castaway's vt+0x148 reads the bit at
     * +D8 (Legacy stores it at +E8). Coordinates are already logical. */
    uint32_t table = void_vm_readable(root, 4) ? MEM32(root) : 0;
    uint32_t broad = table && void_vm_readable(table, 0xC4) ? MEM32(table + 0xBC) : 0;
    uint32_t mouse = table && void_vm_readable(table, 0xC4) ? MEM32(table + 0xC0) : 0;
    uint32_t hit = broad == 0x006CB853u && void_dispatch_find(broad)
        ? touch_guest_pick(root, (int)args[0], (int)args[1], 0xBC, 1)
        : void_call_guest_this(method, root, 2, args);
    uint32_t descended = 0;
    /* +C0 is the mouse hit (006CB8D4). +BC also returns ignoremouse plates.
     * Buy/build catalog container 011CC370 (id 00001002) is visible and
     * enabled, so the old +D8 0x200000 test never asked +C0 and the product
     * tile stayed the plate. */
    int plate_hit = hit && void_vm_readable(hit, 0xDC) && MEM32(hit) == 0x011CC370u;
    int overlay_hit = hit && void_vm_readable(hit, 0xDC) && (MEM32(hit + 0xD8) & 0x200000u);
    if ((overlay_hit || plate_hit) && mouse == CS_MOUSE_PICK && void_dispatch_find(mouse)) {
        uint32_t widget = touch_guest_pick(root, (int)args[0], (int)args[1], 0xC0, 1);
        int take = widget && widget != hit && cs_owned_window(widget, manager) &&
            MEM32(widget) != CS_SCENE_VT &&
            (cs_button_hit(widget, manager, root, modal) || cs_plain_target(widget, manager, root) ||
             cs_text_plate(widget) || s2_touch_cs_text_editable(widget) ||
             MEM32(widget) == CS_BUTTON_VT || MEM32(widget) == CS_MENU_BUTTON_VT);
        if (take) {
            descended = widget;
            hit = widget;
        }
    }
#ifdef S2_CS_CAMERA_REVIEW
    int world = hit && hit == candidate.scope.scene && cs_camera_resolve(&candidate) &&
#ifdef VOID_ANDROID_APP
        cs_camera_ship_granted(&candidate, NULL);
#else
        cs_camera_route_granted(&candidate, NULL);
#endif
#endif
    struct cs_packet_world original;
    int playable = !modal && cs_packet_resolve(hit, &original);
    int controls = !modal && s2_cs_menu_kind ? s2_cs_menu_kind(hit, manager, root) : 0;
    int speed = (controls & 1024) && s2_touch_time_index ? s2_touch_time_index() : -1;
    int child_x = pick_x, child_y = pick_y;
    /* Pie rows stay on the guest hit. Everywhere else the smallest button
     * whose global rect contains the point wins, including one the plate hid. */
    /* A scene hit is the world. The walk used to replace it with the
     * smallest enabled panel (HUD vt=011CC628 over the Sim). */
    uint32_t child = cs_in_pie(hit, root) || playable ||
        (hit && void_vm_readable(hit, 4) && MEM32(hit) == 0x011BAFD0u) ? 0 :
        cs_touch_child(root, manager, root, modal, (int)args[0], (int)args[1], &child_x, &child_y);
    /* Keep a text plate or editor. The 720,540 panel is an ancestor of the
     * name field; replacing the field dropped the IME offer. */
    if (child && child != hit && !cs_text_plate(hit) && !s2_touch_cs_text_editable(hit)) {
        uint32_t cvt = void_vm_readable(child, 0x14) ? MEM32(child) : 0;
        void_log("[cs-menu] child %d,%d -> %d,%d hit=%08X vt=%08X id=%08X",
            pick_x, pick_y, child_x, child_y, child, cvt,
            void_vm_readable(child, 0x14) ? MEM32(child + 0x10) : 0);
        hit = child;
        descended = child;
        playable = 0;
    } else child = 0;
    /* The FIFO pick fence follows the catalog's queued button-up. Publish
     * its resulting held-object state before Java snapshots this lot tap;
     * waiting until the next render pump can misclassify it as an empty Hand
     * and buy immediately instead of opening the preview controls. */
    extern void cs_publish_tool(void) __attribute__((weak));
    if (playable && cs_publish_tool) cs_publish_tool();
    void_regs_load(&saved);

    pthread_mutex_lock(&pick_lock);
    cs_touch.running = 0;
    if (cs_touch.waiting && pick_serial == serial && pick_done != serial) {
        if (child) { pick_x = child_x; pick_y = child_y; }
        int ready = epoch == s2_touch_layout_epoch() && cs_pick_ready(manager, root);
        int button = ready && (cs_button_hit(hit, manager, root, modal) || child);
        int self = ready && !button && cs_self_click(hit, manager, root);
        int plate = ready && cs_text_plate(hit);
        int plain = ready && !button && !self && !plate && cs_plain_target(hit, manager, root);
        int result = button || self || plate || plain;
        /* The rotation rectangle and the unobscured scene share Base CAF's
         * kind 2: horizontal native model drag and wheel pinch. UI hits win
         * over the scene fallback, including invisible component-bin areas. */
        uint32_t caf = ready && !modal ? cs_caf_editor() : 0;
        if (caf && hit && (cs_caf_rotation_window(hit, caf) ||
            (!result && void_vm_readable(hit, 4) && MEM32(hit) == CS_SCENE_VT))) {
            result = 2;
            static unsigned cas_drag_logs;
            if (cas_drag_logs++ < 8) void_log("[cs-cas] scene drag %d,%d", pick_x, pick_y);
        } else if (!result && hit && void_vm_readable(hit, 4) && MEM32(hit) == CS_SCENE_VT) {
            static unsigned cas_skip_logs;
            if (cas_skip_logs++ < 8) void_log("[cs-cas] scene skip ready=%d epoch=%d modal=%08X mode=%u owner=%08X context=%X",
                ready, epoch == s2_touch_layout_epoch(), modal,
                cs_cas_mode(),
                void_vm_readable(0x014440ECu, 4) ? MEM32(0x014440ECu) : 0, s2_touch_context());
        }
        if (plain) void_log("[cs-menu] hotspot %d,%d hit=%08X vt=%08X id=%08X",
            pick_x, pick_y, hit, void_vm_readable(hit, 0x14) ? MEM32(hit) : 0,
            void_vm_readable(hit, 0x14) ? MEM32(hit + 0x10) : 0);
        if ((result & 3) != 2 && !modal && epoch == s2_touch_layout_epoch() && cs_pick_ready(manager, root) && s2_cs_menu_kind) {
            int extra = s2_cs_menu_kind(hit, manager, root);
            if ((extra & 1024) && controls == extra && speed >= 0 && speed < 4) extra |= speed << 11;
            else extra &= ~1024;
            if (result || (extra & 256)) result |= 1 | extra; /* visible disabled clock may own a swipe */
        }
        s2_cs_text_scope text_after;
        int lineage = text_ready && native_epoch == atomic_load(&cs_text_native_epoch) &&
            cs_text_scope_locked(manager, &text_after, 1) && !memcmp(&text_before, &text_after, sizeof text_after) &&
            cs_text_lineage(hit, manager, &text_after);
        /* A plate that is already a button is chrome (story scrollbar). Keep
         * the click and leave flag 16 clear so scroll still runs. */
        if (lineage && (!plate || !button)) {
            cs_text_offer.scope = text_after;
            cs_text_offer.field = hit; cs_text_offer.primary = MEM32(hit);
            cs_text_offer.serial = serial; cs_text_offer.stage = 1;
            cs_text_offer.x = pick_x; cs_text_offer.y = pick_y;
            cs_text_offer.expires = void_monotonic_ns() + UINT64_C(2000000000);
            result = 1 | 16;
            void_log("[cs-menu] focus field=%08X vt=%08X id=%08X ime=1",
                hit, MEM32(hit), void_vm_readable(hit, 0x14) ? MEM32(hit + 0x10) : 0);
        } else if (plate && !button) void_log("[cs-menu] focus field=%08X vt=%08X id=%08X ime=0",
            hit, void_vm_readable(hit, 4) ? MEM32(hit) : 0,
            void_vm_readable(hit, 0x14) ? MEM32(hit + 0x10) : 0);
#ifdef S2_CS_CAMERA_REVIEW
        if (world && cs_camera_snapshot_live(&candidate)) {
            cs_anchor = candidate;
            result = 2;
        }
#endif
        if (playable && epoch == s2_touch_layout_epoch() && cs_pick_ready(manager, root) && cs_packet_same(&original)) {
            if (cs_packet_world.scene && memcmp(&original, &cs_packet_world, sizeof original)) cs_touch_transition();
            else {
                cs_packet_world = original;
                atomic_store(&cs_packet_context, original.context);
                result = 2;
            }
        }
        /* Flag 8 starts TouchLayer's drag-scroll. Flag 16 stays on editable fields only.
         * CS story text is not editable, so flag 16 stays clear and flag 8 must still be set. */
        int scroll_hit = 0, scroll_direct = 0;
        if ((result & 3) != 2 && !(result & 16) && s2_cs_scroll_hit) {
            scroll_direct = s2_cs_scroll_hit(hit, manager, root, modal);
            scroll_hit = scroll_direct;
            if (!scroll_hit && s2_cs_scroll_near)
                scroll_hit = s2_cs_scroll_near(hit, manager, root, modal, (int)args[0], (int)args[1], NULL);
            if (scroll_hit) result |= 1 | 8;
        }
        {
            uint32_t vt = hit && void_vm_readable(hit, 0x14) ? MEM32(hit) : 0;
            int textish = vt == 0x011CDBD8u || vt == 0x011CE1A8u || vt == 0x011D12F0u ||
                vt == 0x011CC370u || scroll_hit;
            static unsigned cs_scroll_probe_logs;
            if (textish || cs_scroll_probe_logs < 24) {
                if (!textish) ++cs_scroll_probe_logs;
                void_log("[cs-scroll] probe x=%d y=%d hit=%08X vt=%08X id=%08X scroll=%d result=%d reason=%s",
                    pick_x, pick_y, hit, vt, hit && void_vm_readable(hit, 0x14) ? MEM32(hit + 0x10) : 0,
                    scroll_hit, result, scroll_hit ? (scroll_direct ? "hit" : "bar") : "miss");
            }
        }
        int tab_release = 0, tab_sx = pick_x, tab_sy = pick_y;
        if (hit && void_vm_readable(hit, 0xEC) && MEM32(hit) == 0x011CB9E0u && MEM32(hit + 0x10) == 0x0000E000u) {
            /* Stay on the finger. The strip is not a button table, so the
             * walk does not recenter; Java then posts move, down and up there. */
            uint32_t flags = MEM32(hit + 0xE8);
            uint32_t capture = void_vm_readable(manager, 0x34) ? MEM32(manager + 0x30) : 0;
            if (capture == hit || (flags & 0x1000u)) tab_release = 1;
            cs_tab_arm(hit, manager, (int)args[1]);
            result |= 1;
        }
        /* Modal buttons share Legacy's jitter/hold policy. Keep the HUD's
         * existing hold-card gestures; drag, scroll and text keep theirs. */
        if (modal && (result & 3) == 1 && hit && cs_walk_button(hit) && !(result & (4 | 8 | 16 | 256 | 512)))
            result |= 65536;
        s2_cs_card_track(0, manager, root, epoch);
        cs_reward_offer.thumbnail = 0;
        cs_catalog_offer.thumbnail = 0;
        uint32_t reward = !modal ? s2_reward_thumbnail(hit, manager) : 0;
        if (reward) {
            cs_reward_offer.thumbnail = reward; cs_reward_offer.manager = manager; cs_reward_offer.root = root;
            cs_reward_offer.epoch = epoch; cs_reward_offer.x = pick_x; cs_reward_offer.y = pick_y;
            cs_reward_offer.product = MEM32(reward + 0x20); cs_reward_offer.cell = MEM32(reward + 0x24);
            int width, height; void_input_screen_size(&width, &height);
            cs_reward_offer.size = (uint64_t)(uint32_t)height << 32 | (uint32_t)width;
            result |= 1 | 8 | 64;
        }
        if (!modal && button && cs_catalog_tile(hit, catalog_grid)) {
            result |= 1 | 64;
            s2_cs_card_track(hit, manager, root, epoch);
            cs_catalog_offer.thumbnail = hit; cs_catalog_offer.manager = manager; cs_catalog_offer.root = root;
            cs_catalog_offer.epoch = epoch; cs_catalog_offer.x = pick_x; cs_catalog_offer.y = pick_y;
            cs_catalog_context = atomic_load(&cs_lot_context);
            int width, height; void_input_screen_size(&width, &height);
            cs_catalog_offer.size = (uint64_t)(uint32_t)height << 32 | (uint32_t)width;
        }
        extern uint32_t s2_cs_catalog_scroll_hit(uint32_t, uint32_t, uint32_t) __attribute__((weak));
        if (!modal && s2_cs_catalog_scroll_hit && s2_cs_catalog_scroll_hit(hit, manager, root))
            result |= 1 | 8 | 32;
        if (diagnostics && modal) void_log("[modal-tap] ms=%llu at=%d,%d window=%08X control=%08X id=%08X kind=%u depth=%u",
            (unsigned long long)(void_monotonic_ns() / UINT64_C(1000000)), pick_x, pick_y, modal, hit,
            hit && void_vm_readable(hit, 0x14) ? MEM32(hit + 0x10) : 0, (unsigned)result, MEM32(manager + 0x17C));
        static unsigned cs_menu_pick_logs;
        if (!playable && cs_menu_pick_logs++ < 96) void_log("[cs-menu] pick %d,%d hit=%08X vt=%08X id=%08X result=%d child=%08X",
            pick_x, pick_y, hit, hit && void_vm_readable(hit, 0x14) ? MEM32(hit) : 0,
            hit && void_vm_readable(hit, 0x14) ? MEM32(hit + 0x10) : 0, result, descended);
        cs_finish_pick(serial, result);
        pthread_mutex_unlock(&pick_lock);
        if (tab_release) cs_tab_release_up(tab_sx, tab_sy);
        return;
    }
    pthread_mutex_unlock(&pick_lock);
}
#endif

void s2_touch_barrier(unsigned serial)
{
#ifdef VOID_HAS_CASTAWAY
    if (s2_is_castaway()) { cs_touch_barrier(serial); return; }
#endif
    if (!win_manager || win_manager_thread != void_thread_id()) return;
    s2_touch_pump();
    uint32_t tool = tool_handler && void_vm_readable(tool_handler, 0x24) ? MEM32(tool_handler + 0x20) : 0;
    int x, y, diagnostic, radius, step = 0, delta = 0;
    uint64_t rotate_tool = 0, rotate_size = 0;
    unsigned rotate_context = 0, rotate_epoch = 0;
    unsigned command = 0;
    float camera_dx = 0, camera_dy = 0, camera_radians = 0, camera_zoom = 0, camera_pitch = 0, camera_pose[6] = {0};
    int camera_absolute = 0;
    unsigned camera_epoch = 0, camera_context = 0;
    uint64_t camera_size = 0;
    int catalog_x = 0, catalog_y = 0, catalog_amount = 0, catalog_info = 0;
    unsigned catalog_context = 0, catalog_epoch = 0;
    uint64_t catalog_size = 0, catalog_owner = 0;
    uint32_t command_value = 0;
    pthread_mutex_lock(&pick_lock);
    ui_command_expire();
    slider_expire();
    int pending = pick_pending && pick_serial == serial;
    uint64_t world_key = pick_world_key;
    x = pick_x; y = pick_y; diagnostic = pick_diagnostic; radius = pick_radius;
    if (pending && slider_serial == serial && slider_state == SLIDER_QUEUED) {
        slider_state = SLIDER_STARTED; step = 1; delta = slider_delta;
        rotate_tool = rotate_request.tool; rotate_context = rotate_request.context;
        rotate_size = rotate_request.size; rotate_epoch = rotate_request.epoch;
    }
    if (pending && ui_command_kind) {
        command = ui_command_kind;
        command_value = ui_command_value;
        if (command == S2_UI_CAMERA) {
            camera_dx = camera_request.dx; camera_dy = camera_request.dy; camera_radians = camera_request.radians; camera_zoom = camera_request.zoom;
            camera_pitch = camera_request.pitch;
            camera_epoch = camera_request.epoch; camera_context = camera_request.context; camera_size = camera_request.size;
            camera_absolute = camera_request.absolute;
            memcpy(camera_pose, camera_request.pose, sizeof camera_pose);
        }
        if (command == S2_UI_CATALOG) {
            catalog_x = catalog_request.x; catalog_y = catalog_request.y;
            catalog_amount = catalog_request.amount; catalog_info = catalog_request.info;
            catalog_context = catalog_request.context; catalog_size = catalog_request.size; catalog_epoch = catalog_request.epoch;
            catalog_owner = catalog_request.owner;
        }
        ui_command_kind = 0;
        ui_command_started = command;
    }
    if (pending) pick_pending = 0;
    pthread_mutex_unlock(&pick_lock);
    if (!pending) return;
    if (step && (delta == 0 || delta == 2 || delta == 3 || delta == 4 || delta == 5)) {
        int result = delta == 2 ? touch_fill_room_apply(rotate_tool, x, y, rotate_context, rotate_size, rotate_epoch) :
            touch_rotate_object_apply(rotate_tool, x, y, rotate_context, rotate_size, rotate_epoch, delta == 4 ? 2 : delta == 5 ? -2 : delta == 3 ? 1 : -1) ? S2_SLIDER_CHANGED : S2_SLIDER_REJECTED;
        if (delta == 4 || delta == 5) void_log("[touch-height] applied direction=%d result=%d serial=%u", delta == 4 ? 1 : -1, result, serial);
        pthread_mutex_lock(&pick_lock);
        if (slider_serial == serial && slider_state == SLIDER_STARTED) {
            slider_result = result; slider_state = SLIDER_DONE;
        }
        pthread_cond_broadcast(&pick_ready);
        pthread_mutex_unlock(&pick_lock);
        return;
    }
    if (command) {
        void_regs saved;
        void_regs_save(&saved);
        int applied = 0;
        if (command == S2_UI_SCALE) applied = s2_ui_scale_apply((int)command_value);
        else if (command == S2_UI_CAMERA && (s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT) == (camera_context & ~S2_TOUCH_FOCUSED_TEXT) && camera_absolute) {
            applied = touch_camera_pose_apply(camera_pose, camera_epoch, camera_size);
            void_log("[camera] camset applied=%d", applied);
        }
        else if (command == S2_UI_CAMERA && (s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT) == (camera_context & ~S2_TOUCH_FOCUSED_TEXT)) applied = touch_camera_apply(camera_dx, camera_dy, camera_radians, camera_zoom, camera_pitch, camera_epoch, camera_size);
        else if (command == S2_UI_CATALOG) applied = catalog_info == 3 ?
            touch_fling_apply(catalog_x, catalog_y, catalog_amount, catalog_context, catalog_size, catalog_epoch, catalog_owner) :
            touch_catalog_apply(catalog_x, catalog_y, catalog_amount, catalog_info, catalog_context, catalog_size, catalog_epoch);
        else if (command == S2_UI_TEXT_READ || command == S2_UI_TEXT_WRITE) {
            s2_touch_text_owner(command, command_value, win_manager);
            applied = 1;
        }
        else if (command == S2_UI_CHEAT) { s2_cheats_owner(command_value, win_manager); applied = 1; }
        else if (command == S2_UI_CLEAR_CATALOG) {
            uint32_t tool = tool_handler && void_vm_readable(tool_handler, 0x24) ? MEM32(tool_handler + 0x20) : 0;
            if (tool && void_vm_readable(tool, 0x100) && MEM32(tool) == 0xA0DE83FCu && touch_object_kind(tool) == 1)
                applied = s2_catalog_clear_owner(command_value);
        }
        else if (command == S2_UI_CAS_PAN) {
            cas_pan_sync();
            int height;
            if (cas_editor_ready(cas_editor_window, 1, &height) && height < 600) {
                s2_touch_cancel_text();
                float dy;
                memcpy(&dy, &command_value, 4);
                if (!cas_pan_selected) cas_pan_y = (float)(height - 600);
                cas_pan_y += dy * height;
                cas_pan_selected = 1;
                cas_pan_move(cas_editor_window, height);
                applied = 1;
            }
        }
        void_regs_load(&saved);
        pthread_mutex_lock(&pick_lock);
        ui_command_started = 0;
        pthread_cond_broadcast(&pick_ready);
        pthread_mutex_unlock(&pick_lock);
        if (command != S2_UI_CAMERA && command != S2_UI_CATALOG)
            void_log("[native-ui] command=%u serial=%u applied=%d scale=%d", command, serial, applied, s2_ui_scale());
        return;
    }
    uint32_t manager = win_manager;
    uint32_t root = manager && void_vm_readable(manager, 0x48) ? MEM32(manager + 0x44) : 0;
    uint32_t hit = 0;
    int result = 0;
    void_regs saved;
    void_regs_save(&saved);
    unsigned context = s2_touch_context();
    if (!(context & S2_TOUCH_LOADING) && root && void_vm_readable(root, 0x5C) && void_vm_readable(MEM32(root), 0xC0)) {
        hit = touch_input_pick(root, x, y);
        if (hit) {
            unsigned modes = S2_TOUCH_CAS | S2_TOUCH_TOWN | S2_TOUCH_LIVE | S2_TOUCH_BUY | S2_TOUCH_BUILD;
            unsigned blockers = S2_TOUCH_MODAL | S2_TOUCH_OPTIONS | S2_TOUCH_CHOOSER | S2_TOUCH_LOT_INFO;
            if ((context & modes) && !(context & blockers))
                result = hit == scene_window || !strcmp(touch_type(hit), ".?AVcTSWinSceneGraph@@") || touch_cas_viewport(hit) || touch_town_callout(hit, root)
                    ? 2 : 1 | (int)touch_widget(hit);
            else if (hit != root && touch_type(hit)[0] && (!touch_scene_ancestry(hit) || touch_ui_button(hit)))
                result = 1 | (int)touch_widget(hit);
        }
        if (context == S2_TOUCH_CHOOSER && touch_chooser_window(root)) result = 1 | 256;
        else if ((result & 3) == 1 || (!step && radius < 0 && result == 2)) {
            if (touch_vertical_band(root, x, y)) result = 1 | (result & ~3) | 512;
            if ((result & 3) == 1) {
                uint32_t clock = touch_time_band(root, x, y);
                if (clock) result |= 256 | touch_time_state(clock);
            }
        }
    }
    int target_x = x, target_y = y;
    /* An open pie menu takes every click (TouchLayer.PIE_ITEM / PIE_DISMISS). It runs as
     * a modal loop; in Live mode without mouse capture. */
    uint32_t pie = !step && radius < 0 && root && !(context & S2_TOUCH_LOADING) &&
        (context & S2_TOUCH_MODAL) && s2_touch_context() == context && manager == s2_touch_owner_manager() &&
        void_vm_readable(manager, 0x48) && MEM32(manager + 0x44) == root ? touch_open_pie(manager, root) : 0;
    if (pie) {
        touch_pie_describe(pie, manager);
        int item = touch_pie_pick(pie, manager, &target_x, &target_y, -radius);
        if (item) result = 1 | 32768;
        else if (touch_pie_outside(pie, root, &target_x, &target_y)) result = 1 | 16384;
        else result = 1 | 32768; /* no point outside the menu: the original resolves the finger */
        if (pie_pick_logs++ < 64) void_log("[touch-pie] tap %d,%d -> %d,%d %s hit=%08X", x, y, target_x, target_y,
            item == 1 ? "item" : item == 2 ? "label" : (result & 16384) ? "dismiss" : "none", hit);
    }
    else if (!step && radius < 0 && root && !(context & S2_TOUCH_LOADING)) {
        int keep_raw_want = touch_live_want_fear_point(root, x, y);
        uint32_t target = keep_raw_want ? 0 :
            touch_ui_target(root, hit, &target_x, &target_y, -radius);
        /* Enlarged tap targets must not change the gesture that starts at the finger. */
        const unsigned swipe_flags = 256 | 512 | 1024 | (3 << 11);
        unsigned gestures = result & swipe_flags;
        if (touch_pan_background(context, manager, root, hit, result))
            gestures |= 8192; /* TouchLayer.PAN_BACKGROUND */
        if (target) {
            hit = target;
            result = 1 | (touch_widget(target) & ~swipe_flags);
        }
        result |= gestures;
        if ((result & TOUCH_DRAG_FILTER) && void_vm_readable(MEM32(root), 0xC4)) {
            /* The drag manager needs a move of over three logical pixels inside the source.
             * Four logical pixels is 4*ui_factor screen pixels. A 32px portrait still contains
             * that step through factor 12 (48 screen pixels). */
            double factor = s2_ui_factor();
            int start_x, start_y, width, height;
            int step = (int)(4 * factor);
            step += step < 4 * factor;
            touch_window_center(hit, factor, &start_x, &start_y);
            void_input_screen_size(&width, &height);
            if (step > 0 && step <= 48 && start_x >= 0 && start_x < width - step && start_y >= 0 && start_y < height &&
                s2_ui_mouse_pick(root, start_x, start_y) == hit && s2_ui_mouse_pick(root, start_x + step, start_y) == hit) {
                target_x = start_x;
                target_y = start_y;
                result |= step << TOUCH_DRAG_STEP_SHIFT;
            }
        }
        /* TouchLayer.HOLD_BUTTON: a held finger keeps an original button pressed, as a held mouse. */
        if (!keep_raw_want && (result & 3) == 1)
            for (uint32_t window = hit, depth = 0; window && depth < 4 && void_vm_readable(window, 0xEC); ++depth) {
                if (touch_ui_button(window)) { result |= 65536; break; }
                window = MEM32(window + 0x58);
            }
    }
    /* A second finger on the HUD's transparent container is a world finger for a pinch. */
    else if (!step && !radius && touch_pan_background(context, manager, root, hit, result)) result |= 8192;
#ifdef VOID_ANDROID_APP
    if (radius < 0 && (context & S2_TOUCH_MODAL)) {
        static int modal_trace = -1;
        if (modal_trace < 0) modal_trace = getenv("PORT_OPTION_TOUCH_DIAGNOSTICS") != NULL;
        if (modal_trace) void_log("[modal-tap] ms=%llu at=%d,%d window=%08X control=%08X id=%08X kind=%u game=legacy",
            (unsigned long long)(void_monotonic_ns() / UINT64_C(1000000)), target_x, target_y,
            s2_touch_modal_window(), hit, hit && void_vm_readable(hit, 0x14) ? MEM32(hit + 0x10) : 0, (unsigned)result);
    }
#endif
    uint32_t picked = hit;
    static s2_world_targets world;
    static _Atomic int world_busy;
    int scan_world = !step && radius > 0 && result == 2;
    if (scan_world && atomic_exchange(&world_busy, 1)) { scan_world = 0; result = 0; }
    if (scan_world) {
        world.count = 0;
        struct timespec started = {0}, finished = {0};
        clock_gettime(CLOCK_MONOTONIC, &started);
        if (!touch_world_scan(manager, tool, root, x, y, radius, world_key, &world)) result = 0;
        clock_gettime(CLOCK_MONOTONIC, &finished);
        if (target_logs++ < 32) void_log("[touch-target] %d,%d radius=%d choices=%u result=%d us=%lld", x, y, radius,
            world.count, result, (long long)(finished.tv_sec - started.tv_sec) * 1000000 + (finished.tv_nsec - started.tv_nsec) / 1000);
    }
    int before = -101, after = -101;
    if (step) result = touch_slider_apply(manager, hit, x, y, delta, &before, &after);
    if (diagnostic) void_log("[touch] pick %d,%d root=%08X hit=%08X scene=%08X area=%d context=%X",
        x, y, root, hit, scene_window, result, s2_touch_context());
    if (diagnostic) void_log("[touch] manager=%08X type=%s thread=%u/%u", win_manager,
        touch_type(win_manager), void_thread_id(), win_manager_thread);
    if (diagnostic) {
        uint32_t cx, cy;
        void_input_cursor(&cx, &cy);
        void_log("[touch] cursor=%u,%u", cx, cy);
        static const uint32_t offsets[] = { 0x34, 0x3C, 0x38 };
        static const char *names[] = { "capture", "hover", "focus" };
        for (unsigned i = 0; i < 3; ++i) {
            uint32_t window = win_manager && void_vm_readable(win_manager, 0x40) ? MEM32(win_manager + offsets[i]) : 0;
            void_log("[touch] %s=%08X id=%08X flags=%08X type=%s", names[i], window,
                window && void_vm_readable(window, 0xEC) ? MEM32(window + 0x10) : 0,
                window && void_vm_readable(window, 0xEC) ? MEM32(window + 0xE8) : 0, touch_type(window));
        }
    }
    if (diagnostic) void_log("[touch] scene-owner=%08X type=%s", scene_owner, touch_type(scene_owner));
    if (diagnostic) void_log("[touch] tool=%08X kind=%d type=%s", tool, s2_touch_tool(), touch_type(tool));
    if (diagnostic && tool && void_vm_readable(tool, 0x100) && MEM32(tool) == 0xA0DE83FCu) {
        uint32_t selected = MEM32(tool + (MEM8(tool + 0xFC) ? 0x68 : 0x64));
        int readable = selected && void_vm_readable(selected, 0x60);
        void_log("[touch] object activeSlot=%u wrapper=%08X vtable=%08X state=%u object=%08X kind=%d",
            MEM8(tool + 0xFC) != 0, selected, readable ? MEM32(selected) : 0,
            readable ? MEM32(selected + 0x54) : UINT32_MAX, readable ? MEM32(selected + 0x5C) : 0, touch_object_kind(tool));
    }
    if (diagnostic) touch_log_camera();
    if (diagnostic) touch_log_slider(manager, hit);
    for (unsigned depth = 0; diagnostic && hit && depth < 16 && void_vm_readable(hit, 0xEC); ++depth) {
        void_log("[touch] ancestor %u win=%08X vtable=%08X id=%08X rect=%d,%d,%d,%d parent=%08X flags=%08X",
            depth, hit, MEM32(hit), MEM32(hit + 0x10), (int)MEM32(hit + 0x24), (int)MEM32(hit + 0x28),
            (int)MEM32(hit + 0x2C), (int)MEM32(hit + 0x30), MEM32(hit + 0x58), MEM32(hit + 0xE8));
        void_log("[touch] type %s", touch_type(hit));
        touch_log_procs(hit);
        hit = MEM32(hit + 0x58);
    }
    void_regs_load(&saved);
    pthread_mutex_lock(&pick_lock);
    if (step && slider_serial == serial && slider_state == SLIDER_STARTED) {
        slider_before = before; slider_after = after; slider_result = result; slider_state = SLIDER_DONE;
    }
    if (pick_serial == serial) {
        pick_done = serial; pick_result = result;
        pick_point = (uint64_t)(uint32_t)target_y << 32 | (uint32_t)target_x;
        if (scan_world && !world_key && result == 2) {
            pick_world.count = world.count;
            memcpy(pick_world.items, world.items, world.count * sizeof world.items[0]);
        }
        pick_owner_context = context; pick_owner_root = root; pick_owner_hit = picked;
    }
    if (scan_world) atomic_store(&world_busy, 0);
    pthread_cond_broadcast(&pick_ready);
    pthread_mutex_unlock(&pick_lock);
}

#if defined(VOID_HAS_CASTAWAY) && defined(VOID_ANDROID_APP) && defined(S2_CS_CAMERA_REVIEW)
/* Neighbourhood camera constructor. eax is the base (VT 0x011F6F90); the
 * scene handler list is not involved. ret 4 is inside the lifted body. */
void sub_009DC970_lifted(void);
void sub_009DC970(void)
{
    sub_009DC970_lifted();
    uint32_t camera = g_eax;
    if (camera && void_vm_readable(camera, 0x488) && MEM32(camera) == 0x011F6F90u)
        cs_town_camera = camera;
}

/* Live lot camera. eax is the base (VT 0x011F7418). ret 4 is in the lifted body. */
void sub_009DE1D0_lifted(void);
void sub_009DE1D0(void)
{
    s2_camera_hud_reset(g_ecx);
    sub_009DE1D0_lifted();
    uint32_t camera = g_eax;
    if (camera && void_vm_readable(camera, 0x4C0) && MEM32(camera) == 0x011F7418u)
        cs_lot_camera = camera;
}

/* Buy/build lot camera. eax is the base (VT 0x011F7180). */
void sub_009DD5F0_lifted(void);
void sub_009DD5F0(void)
{
    sub_009DD5F0_lifted();
    uint32_t camera = g_eax;
    if (camera && void_vm_readable(camera, 0x470) && MEM32(camera) == 0x011F7180u)
        cs_alt_camera = camera;
}
#endif

#include "sims2_pie_probe.h"
