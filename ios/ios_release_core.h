#ifndef S2_IOS_RELEASE_CORE_H
#define S2_IOS_RELEASE_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* --------------------------------------------------------------------------
 * Part 1: MetalFX Spatial Upscaling + Smart Frame Generation (30->60)
 * -------------------------------------------------------------------------- */
typedef enum {
    S2_PERF_60_NATIVE = 0,
    S2_PERF_30_TO_60_FG = 1,
    S2_PERF_30_ECO = 2
} s2_perf_mode_t;

typedef enum {
    S2_THERMAL_NOMINAL = 0,
    S2_THERMAL_FAIR = 1,
    S2_THERMAL_SERIOUS = 2,
    S2_THERMAL_CRITICAL = 3
} s2_thermal_state_t;

typedef struct {
    int base_sim_fps;       /* Internal simulation / render FPS (half refresh in FG, 30 Eco/Critical, or native target) */
    int display_fps;        /* DisplayLink / output FPS (30, 60, or 120) */
    int frame_gen_active;   /* 1 when GPU motion-compensated Frame Gen pass is enabled */
    int bypassed_for_power; /* 1 when FG was requested but bypassed due to LPM or thermal */
    int enforce_metalfx;    /* 1 when MetalFX Spatial Upscaling should stay active for thermal/battery efficiency */
} s2_perf_resolved_t;

/* Device-independent MetalFX render scale percentage (works identically on 2x iPad & 3x iPhone).
 * Quality (2) = 70%, Balanced (3) = 65%, Ultra Quality (1) = 75% (0.65x-0.75x sweet spot). */
int s2_ios_metalfx_mode_pct(int upscaling_mode);

/* Resolve active simulation FPS, display output FPS, and Frame Gen enablement.
 * When FG is active, base_sim_fps locks to half the display refresh rate (30->60 / 60->120). */
s2_perf_resolved_t s2_ios_resolve_perf_mode(s2_perf_mode_t requested,
                                            int manual_target_fps,
                                            int display_max_hz,
                                            int low_power_mode,
                                            s2_thermal_state_t thermal_state,
                                            int fg_supported);

/* Map a native screen point (view_x, view_y) in a view of (view_w, view_h)
 * into game viewport coordinates [0, game_w - 1] x [0, game_h - 1] with exact
 * aspect-fit centering (zero offset or stretching across iPhone & iPad aspect ratios). */
void s2_ios_map_touch_to_game(double view_x, double view_y,
                              double view_w, double view_h,
                              int game_w, int game_h,
                              int *out_gx, int *out_gy);

/* --------------------------------------------------------------------------
 * Part 2: Save Game Path & Corruption-Proof Atomic Write + fsync
 * -------------------------------------------------------------------------- */
int s2_ios_build_save_paths(const char *documents_dir,
                            char *out_game_dir, size_t game_sz,
                            char *out_userdata_dir, size_t data_sz,
                            char *out_runtime_dir, size_t rt_sz);

/* Atomically write bytes to dst_path via sibling temp file + fsync + rename + dir fsync.
 * Returns 1 on success, 0 on failure. */
int s2_ios_atomic_write_file(const char *dst_path, const void *data, size_t len);

/* --------------------------------------------------------------------------
 * Part 5: Top Toolbar Smart State & 6-Second Auto-Hide Logic
 * -------------------------------------------------------------------------- */
#define S2_TOOLBAR_AUTOHIDE_NS (6000000000ULL)

typedef struct {
    int collapsed;            /* 1 = hidden/collapsed by default */
    int keyboard_focused;     /* 1 = cheat keyboard/input active (locks toolbar open) */
    uint64_t last_activity_ns;
} s2_toolbar_sm_t;

void s2_toolbar_sm_init(s2_toolbar_sm_t *sm);
void s2_toolbar_sm_toggle(s2_toolbar_sm_t *sm, uint64_t now_ns);
void s2_toolbar_sm_user_action(s2_toolbar_sm_t *sm, uint64_t now_ns);
void s2_toolbar_sm_set_keyboard_focused(s2_toolbar_sm_t *sm, int focused, uint64_t now_ns);
/* Returns 1 if toolbar collapsed on outside canvas tap. */
int s2_toolbar_sm_outside_tap(s2_toolbar_sm_t *sm);
/* Returns 1 if toolbar auto-collapsed due to >= 6s inactivity. */
int s2_toolbar_sm_tick(s2_toolbar_sm_t *sm, uint64_t now_ns);

/* --------------------------------------------------------------------------
 * Part 6: Unified Touch State Machine (Unique UITouch Identity & Strict Locks)
 * -------------------------------------------------------------------------- */
typedef enum {
    S2_TSM_IDLE = 0,
    S2_TSM_PENDING = 1,
    S2_TSM_OBJECT_DRAG = 2,
    S2_TSM_CAMERA = 3
} s2_tsm_phase_t;

typedef enum {
    S2_TEV_NONE = 0,
    S2_TEV_WARP = 1,
    S2_TEV_MOVE = 2,          /* Pure cursor move with NO mouse buttons held */
    S2_TEV_LEFT_CLICK = 3,    /* Clean LeftDown + LeftUp at (x, y) */
    S2_TEV_ROTATE_KEY = 4,    /* Single '.' key Down + Up while cursor stays locked to 1st finger */
    S2_TEV_CAMERA_START = 5,
    S2_TEV_CAMERA_STOP = 6
} s2_touch_action_kind_t;

typedef struct {
    s2_touch_action_kind_t kind;
    int x, y;
    int dx, dy;
    uint32_t vk;
} s2_touch_action_t;

typedef struct {
    s2_touch_action_t items[8];
    int count;
} s2_touch_action_list_t;

typedef struct {
    s2_tsm_phase_t phase;
    uintptr_t primary_id;
    uintptr_t secondary_id;
    int start_x, start_y;
    int primary_x, primary_y;
    int started_in_panel;     /* 1 = bottom Buy/Inventory UI */
    int started_on_placed;    /* 1 = already-placed object on 3D lot */
    int started_holding;      /* 1 = already holding object (tool 2 or tool 8 on lot) */
    int is_inventory_mode;    /* 1 = Inventory tool (8) active */
    unsigned last_context;    /* Track Live <-> Buy <-> Build mode switches */
    int active_finger_count;
} s2_touch_sm_t;

void s2_tsm_init(s2_touch_sm_t *sm);
void s2_tsm_reset(s2_touch_sm_t *sm, s2_touch_action_list_t *out);
void s2_tsm_sync_context(s2_touch_sm_t *sm, unsigned current_context, s2_touch_action_list_t *out);

void s2_tsm_touch_began(s2_touch_sm_t *sm, uintptr_t touch_id, int x, int y,
                        unsigned context, int holding_obj, int is_inventory,
                        int in_panel, int on_placed_obj,
                        s2_touch_action_list_t *out);

void s2_tsm_touch_moved(s2_touch_sm_t *sm, uintptr_t touch_id, int x, int y,
                        int drag_threshold_px, int can_world_pan,
                        s2_touch_action_list_t *out);

void s2_tsm_touch_ended(s2_touch_sm_t *sm, uintptr_t touch_id, int x, int y,
                        int panel_top_y, s2_touch_action_list_t *out);

void s2_tsm_touch_cancelled(s2_touch_sm_t *sm, s2_touch_action_list_t *out);

/* --------------------------------------------------------------------------
 * Part 7: Virtual Cursor (Touchpad & Analog Stick) Math Helpers
 * -------------------------------------------------------------------------- */
typedef struct {
    float nx;   /* normalized X velocity/direction [-1, 1] after deadzone & curve */
    float ny;   /* normalized Y velocity/direction [-1, 1] after deadzone & curve */
    float mag;  /* curved magnitude [0, 1] */
    int active; /* 1 when outside deadzone, 0 otherwise */
} s2_analog_out_t;

/* Exact inverse of s2_ios_map_touch_to_game for rendering the virtual cursor overlay. */
void s2_ios_map_game_to_touch(int gx, int gy,
                              int game_w, int game_h,
                              double view_w, double view_h,
                              double *out_vx, double *out_vy);

/* Overflow-safe clamped relative cursor step in [0, game_w - 1] x [0, game_h - 1]. */
void s2_ios_clamp_move(int cur_x, int cur_y, int dx, int dy,
                       int game_w, int game_h,
                       int *out_x, int *out_y);

/* Radial deadzone + smooth power curve evaluation for the virtual analog stick. */
s2_analog_out_t s2_ios_analog_stick_eval(double dx, double dy,
                                         double max_radius,
                                         double deadzone_frac,
                                         double curve_exp);

/* Returns 1 when a touch starts inside the top system gesture bezel (Control Center / Notification Center). */
int s2_ios_is_top_system_edge(double y, double view_h, double safe_top);

/* --------------------------------------------------------------------------
 * Part 8: Inventory Holding-State Tracking Helpers (Client-side tool == 8)
 * -------------------------------------------------------------------------- */
typedef enum {
    S2_INV_LIFT_KEEP = 0,          /* Leave invHoldingItem unchanged (flick < 10pt pickup-only) */
    S2_INV_LIFT_CLEAR_NOW = 1,     /* Clear invHoldingItem immediately on anchor release */
    S2_INV_LIFT_CLEAR_DELAYED = 2  /* Keep during 16ms delay; clear when delayed placement click fires */
} s2_inv_lift_action_t;

/* Return 1 when 1-finger camera pan is permitted for the given tool/state.
 * Leaves base_pan1_allowed untouched (tool == 2 stays blocked) and allows
 * tool == 8 only when empty-handed. */
int s2_inv_can_pan1(int base_pan1_allowed, int cur_tool, int inv_holding);

/* Same as s2_inv_can_pan1, also blocking tool == 8 pan while a quick-tap pick is still unresolved. */
int s2_inv_can_pan1_with_pending(int base_pan1_allowed, int cur_tool, int inv_holding, int pending_inv_pick);

/* Return 1 when starting a catalog/inventory drag-out (moved >= 10pt) should
 * mark invHoldingItem = 1 (covers Live Mode tool == 1 during the 25ms pickup click). */
int s2_inv_should_hold_on_drag_out(int is_live_mode, int cur_tool, int is_inv_buy_like);

/* Return 1 when touching in Inventory mode should lock immediately to buyAnchorTouch. */
int s2_inv_should_anchor_world_touch(int cur_tool, int in_catalog_region, int inv_holding);

/* Decide how invHoldingItem transitions when buyAnchorTouch lifts. */
s2_inv_lift_action_t s2_inv_on_buy_anchor_lift(int was_cancel, int flushed_pickup, int moved_ge_10);

/* Extended buy-anchor lift decision: also keep holding if a flushed pickup flick
 * lifted while the finger was still inside the bottom Inventory panel zone. */
s2_inv_lift_action_t s2_inv_on_buy_anchor_lift_ex(int was_cancel,
                                                  int flushed_pickup,
                                                  int moved_ge_10,
                                                  int lift_in_bottom_panel);

/* Decide the next invHoldingItem value after a non-anchor direct tap/release. */
int s2_inv_on_direct_tap(int was_holding,
                         int in_inv_context,
                         int cur_tool,
                         int pick_done,
                         int pick_result,
                         int moved_small);

/* Decide the next invHoldingItem value when an async s2_touch_pick from a quick tap
 * finishes after touchesEnded already fired. */
int s2_inv_on_pending_pick_resolved(int was_holding,
                                    int in_inv_context,
                                    int cur_tool,
                                    int tap_tool,
                                    int pick_result);

/* Decide the next invHoldingItem value on syncInventoryBuyLikeMode. */
int s2_inv_on_mode_sync(int was_holding,
                        int was_inv_buy_like,
                        int now_inv_buy_like,
                        int is_live_mode,
                        int cur_tool);

/* Fuse engine ground-truth Inventory holding state (-1=unknown, 0=empty, 1=holding)
 * with client-side invHoldingItem and the post-pickup grace window. */
int s2_inv_effective_holding(int engine_holding, int client_holding, int in_pickup_grace);

/* --------------------------------------------------------------------------
 * Part 9: Invisible Split-Screen Touchpad Mode (Zero-Drift Relative Cursor)
 * -------------------------------------------------------------------------- */
typedef enum {
    S2_TP_SECOND_TWO_FINGER = 0, /* Simultaneous 2-finger gesture (Right Click / Scroll) */
    S2_TP_SECOND_ROTATE_TAP = 1, /* 2nd-finger quick tap while dragging/holding rotates object */
    S2_TP_SECOND_IGNORE = 2      /* Ignore accidental 2nd finger mid-drag when not holding */
} s2_tp_second_finger_mode_t;

/* Return 1 if view x belongs to the Cursor side (0 = Camera side). */
int s2_touchpad_point_is_cursor(double x, double view_w, int cursor_on_right, double cursor_fraction);

/* Compute deterministic relative cursor gain (Fixed 1.25x when accel_enabled == 0,
 * or smooth clamped curve 0.75x..2.20x with zero inertia when accel_enabled != 0). */
double s2_touchpad_pointer_gain(double speed_pt_per_sec, int accel_enabled);

/* Convert a relative view-point delta (dx_pt, dy_pt) into symmetric game-pixel deltas
 * using the exact fitted viewport scale (identical on X and Y across Full/4:3/16:9). */
void s2_touchpad_rel_delta_to_game(double dx_pt, double dy_pt,
                                   double view_w, double view_h,
                                   int game_w, int game_h,
                                   double gain,
                                   double *out_gx, double *out_gy);

/* Classify a 2nd finger landing in Touchpad Mode so 2-finger camera gestures stay
 * responsive after resting the first finger, while still supporting rotate-tap when holding. */
s2_tp_second_finger_mode_t s2_touchpad_classify_second_finger(int holding_object,
                                                              uint64_t primary_held_ms,
                                                              double primary_moved_pt);

/* Parse a Sims 2 cheat console command for testingCheatsEnabled state.
 * Returns 1 (enabled), 0 (disabled), or -1 (unrelated/unrecognized). */
int s2_cheat_parse_testing_cheats(const char *cmd);

typedef enum {
    S2_TP_CAM2_NONE = 0,
    S2_TP_CAM2_PAN = 1,
    S2_TP_CAM2_PINCH = 2,
    S2_TP_CAM2_ROTATE = 3,
    S2_TP_CAM2_PITCH = 4
} s2_tp_cam2_mode_t;

/* Classify a 2-finger gesture on the Touchpad camera side while separating
 * radial pinch zoom from tangential twist rotation across close and wide spans. */
s2_tp_cam2_mode_t s2_touchpad_classify_cam2(double initial_dist,
                                            double cur_dist,
                                            double angle_accum_rad,
                                            double center_dx,
                                            double center_dy,
                                            double finger0_dy,
                                            double finger1_dy);

/* Compute the bottom Sims 2 HUD height in view points (compact Live HUD bar, or
 * taller catalog/inventory panel height when placement_catalog_mode != 0). */
double s2_touchpad_bottom_hud_clear(double view_h, int placement_catalog_mode);

/* Return 1 when a touch Y coordinate falls inside the bottom game UI band that
 * should pass straight through Touchpad Mode to the game canvas underneath. */
int s2_touchpad_is_bottom_hud_passthrough(double y,
                                          double view_h,
                                          double safe_max_y,
                                          int placement_catalog_mode);

/* Compact snapshot of real interactive Sims 2 UI rectangles in game pixels. */
#define S2_UI_RECT_MAX 128

typedef struct {
    int32_t x0, y0, x1, y1; /* half-open [x0, x1) x [y0, y1) */
} s2_ui_rect_t;

typedef struct {
    s2_ui_rect_t rects[S2_UI_RECT_MAX];
    int count;
    int valid;    /* 1 once populated from the live game UI tree */
    int full_ui;  /* 1 for full-screen non-world menus (e.g., chooser) */
    int game_w;
    int game_h;
} s2_ui_rect_snapshot_t;

void s2_ui_rect_reset(s2_ui_rect_snapshot_t *snap, int game_w, int game_h, int valid, int full_ui);
void s2_ui_rect_add_merged(s2_ui_rect_snapshot_t *snap,
                           int32_t x0, int32_t y0, int32_t x1, int32_t y1,
                           int32_t pad);
int s2_ui_rect_hit_test(const s2_ui_rect_snapshot_t *snap, int gx, int gy);

#ifdef __cplusplus
}
#endif

#endif /* S2_IOS_RELEASE_CORE_H */
