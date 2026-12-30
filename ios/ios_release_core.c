#include "ios_release_core.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* --------------------------------------------------------------------------
 * Part 1: MetalFX Spatial Upscaling + Smart Frame Generation (30->60)
 * -------------------------------------------------------------------------- */
int s2_ios_metalfx_mode_pct(int upscaling_mode) {
    switch (upscaling_mode) {
        case 1: return 75; /* Ultra Quality: 0.75x native */
        case 2: return 70; /* Quality (Default): 0.70x native */
        case 3: return 65; /* Balanced: 0.65x native */
        case 4: return 55; /* Performance: 0.55x native */
        case 5: return 45; /* Ultra Performance: 0.45x native */
        default: return 100;
    }
}

s2_perf_resolved_t s2_ios_resolve_perf_mode(s2_perf_mode_t requested,
                                            int manual_target_fps,
                                            int display_max_hz,
                                            int low_power_mode,
                                            s2_thermal_state_t thermal_state,
                                            int fg_supported) {
    s2_perf_resolved_t r;
    r.base_sim_fps = 60;
    r.display_fps = 60;
    r.frame_gen_active = 0;
    r.bypassed_for_power = 0;
    r.enforce_metalfx = 0;

    int constrained = (low_power_mode != 0) || (thermal_state >= S2_THERMAL_SERIOUS);
    int max_hz = (display_max_hz >= 100) ? 120 : 60;

    if (requested == S2_PERF_30_ECO) {
        r.base_sim_fps = 30;
        r.display_fps = 30;
        r.frame_gen_active = 0;
        r.enforce_metalfx = 1;
        return r;
    }

    if (requested == S2_PERF_30_TO_60_FG) {
        /* Smooth Performance + MetalFX + Frame Gen mode:
         * Never artificially throttle the simulation down to a sluggish 30 FPS.
         * Keep 60 FPS base unlocked with MetalFX Spatial Upscaling to cut GPU heat,
         * and enable GPU Frame Gen for 60->120 ProMotion or adaptive dip smoothing. */
        r.enforce_metalfx = 1;
        if (thermal_state >= S2_THERMAL_CRITICAL) {
            r.base_sim_fps = 30;
            r.display_fps = 30;
            r.frame_gen_active = 0;
            r.bypassed_for_power = 1;
            return r;
        }
        if (constrained || !fg_supported) {
            r.base_sim_fps = 60;
            r.display_fps = 60;
            r.frame_gen_active = 0;
            r.bypassed_for_power = constrained ? 1 : 0;
            return r;
        }
        r.base_sim_fps = 60;
        r.display_fps = max_hz; /* 120Hz ProMotion gets 60->120 FG; 60Hz gets locked 60 + adaptive dip smoothing */
        r.frame_gen_active = 1;
        return r;
    }

    /* S2_PERF_60_NATIVE (also respects manual 30/60/120 target clamped to display max_hz when not constrained) */
    int fps = (manual_target_fps == 30 || manual_target_fps == 60 || manual_target_fps == 120)
                  ? manual_target_fps
                  : 60;
    if (fps > max_hz) fps = max_hz;
    if (constrained && fps > 60) fps = 60;
    if (thermal_state >= S2_THERMAL_CRITICAL) fps = 30;
    r.base_sim_fps = fps;
    r.display_fps = fps;
    r.frame_gen_active = 0;
    return r;
}

void s2_ios_map_touch_to_game(double view_x, double view_y,
                              double view_w, double view_h,
                              int game_w, int game_h,
                              int *out_gx, int *out_gy) {
    if (!out_gx || !out_gy) return;
    if (view_w <= 0.0 || view_h <= 0.0 || game_w <= 0 || game_h <= 0) {
        *out_gx = 0;
        *out_gy = 0;
        return;
    }
    double sx = view_w / (double)game_w;
    double sy = view_h / (double)game_h;
    double scale = (sx < sy) ? sx : sy;
    double fw = (double)game_w * scale;
    double fh = (double)game_h * scale;
    double ox = 0.0, oy = 0.0;
    if (fw + 2.0 >= view_w && fh + 2.0 >= view_h) {
        fw = view_w;
        fh = view_h;
    } else {
        ox = (view_w - fw) * 0.5;
        oy = (view_h - fh) * 0.5;
    }
    double fx = fw > 0.0 ? (view_x - ox) / fw : 0.0;
    double fy = fh > 0.0 ? (view_y - oy) / fh : 0.0;
    if (fx < 0.0) fx = 0.0;
    if (fx > 1.0) fx = 1.0;
    if (fy < 0.0) fy = 0.0;
    if (fy > 1.0) fy = 1.0;
    int gx = (int)lround(fx * (double)(game_w - 1));
    int gy = (int)lround(fy * (double)(game_h - 1));
    if (gx < 0) gx = 0;
    if (gx >= game_w) gx = game_w - 1;
    if (gy < 0) gy = 0;
    if (gy >= game_h) gy = game_h - 1;
    *out_gx = gx;
    *out_gy = gy;
}

/* --------------------------------------------------------------------------
 * Part 2: Save Game Path & Corruption-Proof Atomic Write + fsync
 * -------------------------------------------------------------------------- */
int s2_ios_build_save_paths(const char *documents_dir,
                            char *out_game_dir, size_t game_sz,
                            char *out_userdata_dir, size_t data_sz,
                            char *out_runtime_dir, size_t rt_sz) {
    if (!documents_dir || !documents_dir[0]) return 0;
    size_t len = strlen(documents_dir);
    while (len > 1 && documents_dir[len - 1] == '/') --len;
    if (out_game_dir && game_sz > 0) {
        int n = snprintf(out_game_dir, game_sz, "%.*s/Sims2/game", (int)len, documents_dir);
        if (n < 0 || (size_t)n >= game_sz) return 0;
    }
    if (out_userdata_dir && data_sz > 0) {
        int n = snprintf(out_userdata_dir, data_sz, "%.*s/Sims2/userdata", (int)len, documents_dir);
        if (n < 0 || (size_t)n >= data_sz) return 0;
    }
    if (out_runtime_dir && rt_sz > 0) {
        int n = snprintf(out_runtime_dir, rt_sz, "%.*s/Sims2/runtime", (int)len, documents_dir);
        if (n < 0 || (size_t)n >= rt_sz) return 0;
    }
    return 1;
}

static int s2_full_sync_fd(int fd) {
    int rc;
#ifdef F_FULLFSYNC
    rc = fcntl(fd, F_FULLFSYNC);
    if (rc == 0) return 0;
#endif
    do {
        rc = fsync(fd);
    } while (rc < 0 && errno == EINTR);
    return rc;
}

int s2_ios_atomic_write_file(const char *dst_path, const void *data, size_t len) {
    if (!dst_path || !dst_path[0] || (!data && len > 0)) return 0;
    size_t plen = strlen(dst_path);
    char *tmp_path = (char *)malloc(plen + 16);
    if (!tmp_path) return 0;
    snprintf(tmp_path, plen + 16, "%s.tmp.%d", dst_path, (int)getpid());

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        free(tmp_path);
        return 0;
    }
    const uint8_t *p = (const uint8_t *)data;
    size_t remaining = len;
    while (remaining > 0) {
        ssize_t w = write(fd, p, remaining);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            unlink(tmp_path);
            free(tmp_path);
            return 0;
        }
        p += (size_t)w;
        remaining -= (size_t)w;
    }
    if (s2_full_sync_fd(fd) != 0) {
        close(fd);
        unlink(tmp_path);
        free(tmp_path);
        return 0;
    }
    if (close(fd) != 0) {
        unlink(tmp_path);
        free(tmp_path);
        return 0;
    }
    if (rename(tmp_path, dst_path) != 0) {
        unlink(tmp_path);
        free(tmp_path);
        return 0;
    }
    free(tmp_path);

    /* Sync parent directory entry so rename is durable against abrupt termination. */
    const char *slash = strrchr(dst_path, '/');
    if (slash) {
        size_t dlen = (size_t)(slash - dst_path);
        char *dir_path = (char *)malloc(dlen + 2);
        if (dir_path) {
            if (dlen == 0) {
                dir_path[0] = '/';
                dir_path[1] = '\0';
            } else {
                memcpy(dir_path, dst_path, dlen);
                dir_path[dlen] = '\0';
            }
            int dfd = open(dir_path, O_RDONLY);
            if (dfd >= 0) {
                (void)s2_full_sync_fd(dfd);
                close(dfd);
            }
            free(dir_path);
        }
    }
    return 1;
}

/* --------------------------------------------------------------------------
 * Part 5: Top Toolbar Smart State & 6-Second Auto-Hide Logic
 * -------------------------------------------------------------------------- */
void s2_toolbar_sm_init(s2_toolbar_sm_t *sm) {
    if (!sm) return;
    sm->collapsed = 1; /* Hidden by default on launch */
    sm->keyboard_focused = 0;
    sm->last_activity_ns = 0;
}

void s2_toolbar_sm_toggle(s2_toolbar_sm_t *sm, uint64_t now_ns) {
    if (!sm) return;
    sm->collapsed = !sm->collapsed;
    sm->last_activity_ns = now_ns;
}

void s2_toolbar_sm_user_action(s2_toolbar_sm_t *sm, uint64_t now_ns) {
    if (!sm) return;
    sm->last_activity_ns = now_ns;
}

void s2_toolbar_sm_set_keyboard_focused(s2_toolbar_sm_t *sm, int focused, uint64_t now_ns) {
    if (!sm) return;
    int f = focused ? 1 : 0;
    if (sm->keyboard_focused != f) {
        sm->keyboard_focused = f;
        /* When keyboard is dismissed, resume the 6-second inactivity timer from now. */
        if (!f) sm->last_activity_ns = now_ns;
    }
}

int s2_toolbar_sm_outside_tap(s2_toolbar_sm_t *sm) {
    if (!sm || sm->collapsed || sm->keyboard_focused) return 0;
    sm->collapsed = 1;
    return 1;
}

int s2_toolbar_sm_tick(s2_toolbar_sm_t *sm, uint64_t now_ns) {
    if (!sm || sm->collapsed || sm->keyboard_focused) return 0;
    if (now_ns >= sm->last_activity_ns && (now_ns - sm->last_activity_ns) >= S2_TOOLBAR_AUTOHIDE_NS) {
        sm->collapsed = 1;
        return 1;
    }
    return 0;
}

/* --------------------------------------------------------------------------
 * Part 6: Unified Touch State Machine (Unique UITouch Identity & Strict Locks)
 * -------------------------------------------------------------------------- */
static void tsm_emit(s2_touch_action_list_t *out, s2_touch_action_kind_t kind,
                     int x, int y, int dx, int dy, uint32_t vk) {
    if (!out || out->count >= 8) return;
    s2_touch_action_t *a = &out->items[out->count++];
    a->kind = kind;
    a->x = x;
    a->y = y;
    a->dx = dx;
    a->dy = dy;
    a->vk = vk;
}

void s2_tsm_init(s2_touch_sm_t *sm) {
    if (!sm) return;
    memset(sm, 0, sizeof *sm);
    sm->phase = S2_TSM_IDLE;
}

void s2_tsm_reset(s2_touch_sm_t *sm, s2_touch_action_list_t *out) {
    if (out) out->count = 0;
    if (!sm) return;
    if (sm->phase == S2_TSM_CAMERA) {
        tsm_emit(out, S2_TEV_CAMERA_STOP, 0, 0, 0, 0, 0);
    }
    unsigned prev_ctx = sm->last_context;
    memset(sm, 0, sizeof *sm);
    sm->phase = S2_TSM_IDLE;
    sm->last_context = prev_ctx;
}

void s2_tsm_sync_context(s2_touch_sm_t *sm, unsigned current_context, s2_touch_action_list_t *out) {
    if (out) out->count = 0;
    if (!sm) return;
    if (sm->last_context != 0 && current_context != 0 && sm->last_context != current_context) {
        s2_tsm_reset(sm, out);
    }
    if (current_context != 0) sm->last_context = current_context;
}

void s2_tsm_touch_began(s2_touch_sm_t *sm, uintptr_t touch_id, int x, int y,
                        unsigned context, int holding_obj, int is_inventory,
                        int in_panel, int on_placed_obj,
                        s2_touch_action_list_t *out) {
    if (out) out->count = 0;
    if (!sm || !touch_id) return;

    /* Reset any stale drag state automatically on mode switch (Live <-> Buy <-> Build). */
    if (sm->last_context != 0 && context != 0 && sm->last_context != context) {
        s2_tsm_reset(sm, out);
    }
    if (context != 0) sm->last_context = context;

    sm->active_finger_count++;

    /* 2nd finger tap while actively dragging an object:
     * Lock cursor strictly to 1st finger coordinates and inject a single '.' rotation key press! */
    if (sm->phase == S2_TSM_OBJECT_DRAG && touch_id != sm->primary_id) {
        if (sm->secondary_id == 0) {
            sm->secondary_id = touch_id;
            tsm_emit(out, S2_TEV_WARP, sm->primary_x, sm->primary_y, 0, 0, 0);
            tsm_emit(out, S2_TEV_ROTATE_KEY, sm->primary_x, sm->primary_y, 0, 0, 0xBEu);
        }
        return;
    }

    /* 2nd finger added while NOT dragging an object -> enter strict camera gesture lock. */
    if (sm->primary_id != 0 && touch_id != sm->primary_id) {
        if (sm->phase != S2_TSM_CAMERA) {
            sm->phase = S2_TSM_CAMERA;
            sm->secondary_id = touch_id;
            tsm_emit(out, S2_TEV_CAMERA_START, x, y, 0, 0, 0);
        }
        return;
    }

    /* First (primary) finger down */
    sm->primary_id = touch_id;
    sm->secondary_id = 0;
    sm->start_x = x;
    sm->start_y = y;
    sm->primary_x = x;
    sm->primary_y = y;
    sm->started_in_panel = in_panel ? 1 : 0;
    sm->started_on_placed = on_placed_obj ? 1 : 0;
    sm->started_holding = holding_obj ? 1 : 0;
    sm->is_inventory_mode = is_inventory ? 1 : 0;

    tsm_emit(out, S2_TEV_WARP, x, y, 0, 0, 0);

    if (holding_obj || (is_inventory && !in_panel)) {
        /* Already holding a Buy/Build object or Inventory placement tool on the 3D lot:
         * lock immediately into OBJECT_DRAG so camera gestures can never hijack it. */
        sm->phase = S2_TSM_OBJECT_DRAG;
    } else {
        sm->phase = S2_TSM_PENDING;
    }
}

void s2_tsm_touch_moved(s2_touch_sm_t *sm, uintptr_t touch_id, int x, int y,
                        int drag_threshold_px, int can_world_pan,
                        s2_touch_action_list_t *out) {
    if (out) out->count = 0;
    if (!sm || !touch_id) return;

    /* Strict UITouch pointer identity: ignore movement from non-primary fingers during object drag! */
    if (sm->phase == S2_TSM_OBJECT_DRAG) {
        if (touch_id != sm->primary_id) return;
        int dx = x - sm->primary_x;
        int dy = y - sm->primary_y;
        sm->primary_x = x;
        sm->primary_y = y;
        /* Pure cursor movement with NO mouse buttons held so object follows finger smoothly without spinning. */
        tsm_emit(out, S2_TEV_MOVE, x, y, dx, dy, 0);
        return;
    }

    if (sm->phase == S2_TSM_CAMERA) {
        return;
    }

    if (sm->phase != S2_TSM_PENDING || touch_id != sm->primary_id) {
        return;
    }

    int ddx = x - sm->start_x;
    int ddy = y - sm->start_y;
    int dist_sq = ddx * ddx + ddy * ddy;
    int thresh = drag_threshold_px > 0 ? drag_threshold_px : 10;

    if (dist_sq < thresh * thresh) {
        return;
    }

    /* Unified Drag Promotion: Inventory item, Buy Mode catalog item, OR already-placed lot object!
     * Send initial LeftDown + LeftUp at startPt to pick up onto cursor, then pure MouseMove! */
    if (sm->started_in_panel || sm->started_on_placed) {
        sm->phase = S2_TSM_OBJECT_DRAG;
        tsm_emit(out, S2_TEV_LEFT_CLICK, sm->start_x, sm->start_y, 0, 0, 0);
        sm->primary_x = x;
        sm->primary_y = y;
        tsm_emit(out, S2_TEV_MOVE, x, y, x - sm->start_x, y - sm->start_y, 0);
        return;
    }

    /* Empty world floor drag -> engage camera pan lock */
    if (can_world_pan) {
        sm->phase = S2_TSM_CAMERA;
        tsm_emit(out, S2_TEV_CAMERA_START, x, y, 0, 0, 0);
        return;
    }

    int dx = x - sm->primary_x;
    int dy = y - sm->primary_y;
    sm->primary_x = x;
    sm->primary_y = y;
    tsm_emit(out, S2_TEV_MOVE, x, y, dx, dy, 0);
}

void s2_tsm_touch_ended(s2_touch_sm_t *sm, uintptr_t touch_id, int x, int y,
                        int panel_top_y, s2_touch_action_list_t *out) {
    if (out) out->count = 0;
    if (!sm || !touch_id) return;

    if (sm->active_finger_count > 0) sm->active_finger_count--;

    /* Lifting 2nd (or 3rd) finger during OBJECT_DRAG: completely ignored by placement! */
    if (sm->phase == S2_TSM_OBJECT_DRAG && touch_id != sm->primary_id) {
        if (touch_id == sm->secondary_id) sm->secondary_id = 0;
        return;
    }

    /* 1st finger release during OBJECT_DRAG: send clean LeftClick at 1st finger's coordinates
     * (unless dragged from bottom panel and released back inside the bottom panel) and reset state. */
    if (sm->phase == S2_TSM_OBJECT_DRAG && touch_id == sm->primary_id) {
        int final_x = x;
        int final_y = y;
        int moved_x = final_x - sm->start_x;
        int moved_y = final_y - sm->start_y;
        int moved_small = (moved_x * moved_x + moved_y * moved_y) < (10 * 10);
        int place_x = moved_small ? sm->start_x : final_x;
        int place_y = moved_small ? sm->start_y : final_y;
        int skip_place = (sm->started_in_panel && panel_top_y > 0 && place_y >= panel_top_y);
        if (!skip_place) {
            tsm_emit(out, S2_TEV_LEFT_CLICK, place_x, place_y, 0, 0, 0);
        }
        s2_tsm_reset(sm, NULL);
        return;
    }

    if (sm->phase == S2_TSM_CAMERA) {
        if (touch_id == sm->primary_id) sm->primary_id = 0;
        if (touch_id == sm->secondary_id) sm->secondary_id = 0;
        if (sm->active_finger_count <= 0) {
            s2_tsm_reset(sm, out);
        }
        return;
    }

    /* Quick tap in PENDING state (catalog item, color swatch, inventory slot, placed object, Sim) */
    if (sm->phase == S2_TSM_PENDING && touch_id == sm->primary_id) {
        int moved_x = x - sm->start_x;
        int moved_y = y - sm->start_y;
        int click_x = (moved_x * moved_x + moved_y * moved_y) < (10 * 10) ? sm->start_x : x;
        int click_y = (moved_x * moved_x + moved_y * moved_y) < (10 * 10) ? sm->start_y : y;
        tsm_emit(out, S2_TEV_LEFT_CLICK, click_x, click_y, 0, 0, 0);
        s2_tsm_reset(sm, NULL);
    }
}

void s2_tsm_touch_cancelled(s2_touch_sm_t *sm, s2_touch_action_list_t *out) {
    s2_tsm_reset(sm, out);
}

/* --------------------------------------------------------------------------
 * Part 7: Virtual Cursor (Touchpad & Analog Stick) Math Helpers
 * -------------------------------------------------------------------------- */
void s2_ios_map_game_to_touch(int gx, int gy,
                              int game_w, int game_h,
                              double view_w, double view_h,
                              double *out_vx, double *out_vy) {
    if (!out_vx || !out_vy) return;
    if (view_w <= 0.0 || view_h <= 0.0 || game_w <= 0 || game_h <= 0) {
        *out_vx = 0.0;
        *out_vy = 0.0;
        return;
    }
    if (gx < 0) gx = 0;
    if (gx >= game_w) gx = game_w - 1;
    if (gy < 0) gy = 0;
    if (gy >= game_h) gy = game_h - 1;

    double sx = view_w / (double)game_w;
    double sy = view_h / (double)game_h;
    double scale = (sx < sy) ? sx : sy;
    double fw = (double)game_w * scale;
    double fh = (double)game_h * scale;
    double ox = 0.0, oy = 0.0;
    if (fw + 2.0 >= view_w && fh + 2.0 >= view_h) {
        fw = view_w;
        fh = view_h;
    } else {
        ox = (view_w - fw) * 0.5;
        oy = (view_h - fh) * 0.5;
    }
    double fx = game_w > 1 ? (double)gx / (double)(game_w - 1) : 0.0;
    double fy = game_h > 1 ? (double)gy / (double)(game_h - 1) : 0.0;
    *out_vx = ox + fx * fw;
    *out_vy = oy + fy * fh;
}

void s2_ios_clamp_move(int cur_x, int cur_y, int dx, int dy,
                       int game_w, int game_h,
                       int *out_x, int *out_y) {
    if (!out_x || !out_y) return;
    if (game_w <= 0 || game_h <= 0) {
        *out_x = 0;
        *out_y = 0;
        return;
    }
    int64_t nx = (int64_t)cur_x + (int64_t)dx;
    int64_t ny = (int64_t)cur_y + (int64_t)dy;
    int64_t max_x = (int64_t)(game_w - 1);
    int64_t max_y = (int64_t)(game_h - 1);
    if (nx < 0) nx = 0;
    if (nx > max_x) nx = max_x;
    if (ny < 0) ny = 0;
    if (ny > max_y) ny = max_y;
    *out_x = (int)nx;
    *out_y = (int)ny;
}

s2_analog_out_t s2_ios_analog_stick_eval(double dx, double dy,
                                         double max_radius,
                                         double deadzone_frac,
                                         double curve_exp) {
    s2_analog_out_t out = { 0.0f, 0.0f, 0.0f, 0 };
    if (max_radius <= 0.0) return out;
    if (deadzone_frac < 0.0) deadzone_frac = 0.0;
    if (deadzone_frac >= 0.95) deadzone_frac = 0.95;
    if (curve_exp <= 0.0) curve_exp = 1.0;

    double dist = hypot(dx, dy);
    double raw = dist / max_radius;
    if (raw <= deadzone_frac || dist <= 1e-9) {
        return out;
    }
    if (raw > 1.0) raw = 1.0;
    double remapped = (raw - deadzone_frac) / (1.0 - deadzone_frac);
    double curved = pow(remapped, curve_exp);
    out.nx = (float)((dx / dist) * curved);
    out.ny = (float)((dy / dist) * curved);
    out.mag = (float)curved;
    out.active = 1;
    return out;
}

int s2_ios_is_top_system_edge(double y, double view_h, double safe_top) {
    if (view_h <= 0.0) return 0;
    if (safe_top < 0.0) safe_top = 0.0;
    double guard = safe_top + 6.0;
    if (guard < 24.0) guard = 24.0;
    double cap = view_h * 0.12;
    if (guard > cap) guard = cap;
    return (y >= 0.0 && y < guard) ? 1 : 0;
}

/* --------------------------------------------------------------------------
 * Part 8: Inventory Holding-State Tracking Helpers (Client-side tool == 8)
 * -------------------------------------------------------------------------- */
int s2_inv_can_pan1(int base_pan1_allowed, int cur_tool, int inv_holding) {
    if (base_pan1_allowed) return 1;
    return (cur_tool == 8 && !inv_holding) ? 1 : 0;
}

int s2_inv_can_pan1_with_pending(int base_pan1_allowed, int cur_tool, int inv_holding, int pending_inv_pick) {
    if (cur_tool == 8 && pending_inv_pick) return 0;
    return s2_inv_can_pan1(base_pan1_allowed, cur_tool, inv_holding);
}

int s2_inv_should_hold_on_drag_out(int is_live_mode, int cur_tool, int is_inv_buy_like) {
    return (is_live_mode || cur_tool == 8 || is_inv_buy_like) ? 1 : 0;
}

int s2_inv_should_anchor_world_touch(int cur_tool, int in_catalog_region, int inv_holding) {
    return (cur_tool == 8 && !in_catalog_region && inv_holding) ? 1 : 0;
}

s2_inv_lift_action_t s2_inv_on_buy_anchor_lift(int was_cancel, int flushed_pickup, int moved_ge_10) {
    if (was_cancel) return S2_INV_LIFT_CLEAR_NOW;
    if (!flushed_pickup) return S2_INV_LIFT_CLEAR_NOW;
    return moved_ge_10 ? S2_INV_LIFT_CLEAR_DELAYED : S2_INV_LIFT_KEEP;
}

s2_inv_lift_action_t s2_inv_on_buy_anchor_lift_ex(int was_cancel,
                                                  int flushed_pickup,
                                                  int moved_ge_10,
                                                  int lift_in_bottom_panel) {
    if (was_cancel) return S2_INV_LIFT_CLEAR_NOW;
    if (!flushed_pickup) return S2_INV_LIFT_CLEAR_NOW;
    if (!moved_ge_10 || lift_in_bottom_panel) return S2_INV_LIFT_KEEP;
    return S2_INV_LIFT_CLEAR_DELAYED;
}

int s2_inv_on_direct_tap(int was_holding,
                         int in_inv_context,
                         int cur_tool,
                         int pick_done,
                         int pick_result,
                         int moved_small) {
    if (!in_inv_context) return 0;
    int pick_is_thumb = pick_done && ((pick_result & 64) != 0);
    int pick_is_world = pick_done && (((pick_result & 3) == 2) || ((pick_result & 8192) != 0));
    if (moved_small) {
        if (pick_is_thumb) return 1;
        if (!was_holding && cur_tool == 8 && pick_is_world) return 1;
        return 0;
    }
    if (was_holding && pick_is_world) return 0;
    return was_holding ? 1 : 0;
}

int s2_inv_on_pending_pick_resolved(int was_holding,
                                    int in_inv_context,
                                    int cur_tool,
                                    int tap_tool,
                                    int pick_result) {
    if (!in_inv_context) return 0;
    if (!pick_result) return 0;
    int pick_is_thumb = (pick_result & 64) != 0;
    int pick_is_world = ((pick_result & 3) == 2) || ((pick_result & 8192) != 0);
    if (pick_is_thumb) return 1;
    if (!was_holding && (cur_tool == 8 || tap_tool == 8) && pick_is_world) return 1;
    return 0;
}

int s2_inv_on_mode_sync(int was_holding,
                        int was_inv_buy_like,
                        int now_inv_buy_like,
                        int is_live_mode,
                        int cur_tool) {
    if (was_inv_buy_like && !now_inv_buy_like) return 0;
    if (!now_inv_buy_like && !is_live_mode && cur_tool != 8) return 0;
    return was_holding ? 1 : 0;
}

int s2_inv_effective_holding(int engine_holding, int client_holding, int in_pickup_grace) {
    if (engine_holding == 1) return 1;
    if (engine_holding == 0) return (in_pickup_grace && client_holding) ? 1 : 0;
    return client_holding ? 1 : 0;
}

/* --------------------------------------------------------------------------
 * Part 9: Invisible Split-Screen Touchpad Mode (Zero-Drift Relative Cursor)
 * -------------------------------------------------------------------------- */
int s2_touchpad_point_is_cursor(double x, double view_w, int cursor_on_right, double cursor_fraction) {
    if (view_w <= 0.0) return cursor_on_right ? 1 : 0;
    if (cursor_fraction < 0.25) cursor_fraction = 0.25;
    if (cursor_fraction > 0.85) cursor_fraction = 0.85;
    if (cursor_on_right) {
        double divider = view_w * (1.0 - cursor_fraction);
        return x >= divider ? 1 : 0;
    } else {
        double divider = view_w * cursor_fraction;
        return x < divider ? 1 : 0;
    }
}

double s2_touchpad_pointer_gain(double speed_pt_per_sec, int accel_enabled) {
    if (!accel_enabled) return 1.25;
    if (!isfinite(speed_pt_per_sec) || speed_pt_per_sec <= 140.0) return 0.75;
    if (speed_pt_per_sec >= 760.0) return 2.20;
    double t = (speed_pt_per_sec - 140.0) / (760.0 - 140.0);
    return 0.75 + pow(t, 1.35) * (2.20 - 0.75);
}

void s2_touchpad_rel_delta_to_game(double dx_pt, double dy_pt,
                                   double view_w, double view_h,
                                   int game_w, int game_h,
                                   double gain,
                                   double *out_gx, double *out_gy) {
    if (!out_gx || !out_gy) return;
    if (view_w <= 0.0 || view_h <= 0.0 || game_w <= 0 || game_h <= 0 ||
        !isfinite(dx_pt) || !isfinite(dy_pt) || !isfinite(gain) || gain <= 0.0) {
        *out_gx = 0.0;
        *out_gy = 0.0;
        return;
    }
    double sx = view_w / (double)game_w;
    double sy = view_h / (double)game_h;
    double scale = (sx < sy) ? sx : sy;
    double fw = (double)game_w * scale;
    double fh = (double)game_h * scale;
    if (fw + 2.0 >= view_w && fh + 2.0 >= view_h) {
        fw = view_w;
        fh = view_h;
    }
    double gx_per_pt = fw > 0.0 ? ((double)game_w / fw) : 1.0;
    double gy_per_pt = fh > 0.0 ? ((double)game_h / fh) : 1.0;
    /* Use uniform geometric scale so diagonal sweeps never drift or skew. */
    double unit = (gx_per_pt + gy_per_pt) * 0.5;
    *out_gx = dx_pt * unit * gain;
    *out_gy = dy_pt * unit * gain;
}

s2_tp_second_finger_mode_t s2_touchpad_classify_second_finger(int holding_object,
                                                              uint64_t primary_held_ms,
                                                              double primary_moved_pt) {
    if (holding_object) {
        int already_dragging_obj = (primary_held_ms >= 180ull) || (primary_moved_pt >= 12.0);
        return already_dragging_obj ? S2_TP_SECOND_ROTATE_TAP : S2_TP_SECOND_TWO_FINGER;
    }
    /* When not holding an object, ignore a 2nd finger only after an active cursor drag;
     * resting the 1st finger briefly (>150ms) should still allow 2-finger camera pan/twist. */
    if (primary_moved_pt >= 22.0) {
        return S2_TP_SECOND_IGNORE;
    }
    return S2_TP_SECOND_TWO_FINGER;
}

static int s2_ascii_tolower(unsigned char c) {
    return (c >= 'A' && c <= 'Z') ? (int)(c - 'A' + 'a') : (int)c;
}

static int s2_is_ws(unsigned char c) {
    return (c == ' ' || c == '\t' || c == '\r' || c == '\n');
}

static int s2_token_ieq(const char *start, size_t len, const char *lit) {
    for (size_t i = 0; i < len; ++i) {
        if (lit[i] == '\0' || s2_ascii_tolower((unsigned char)start[i]) != s2_ascii_tolower((unsigned char)lit[i])) {
            return 0;
        }
    }
    return lit[len] == '\0';
}

int s2_cheat_parse_testing_cheats(const char *cmd) {
    if (!cmd) return -1;
    const char *p = cmd;
    const char *toks[4];
    size_t lens[4];
    int n = 0;
    while (*p && n < 4) {
        while (*p && s2_is_ws((unsigned char)*p)) ++p;
        if (!*p) break;
        const char *s = p;
        while (*p && !s2_is_ws((unsigned char)*p)) ++p;
        toks[n] = s;
        lens[n] = (size_t)(p - s);
        ++n;
    }
    int idx = 0;
    if (n >= 3 && s2_token_ieq(toks[0], lens[0], "boolprop")) {
        idx = 1;
    }
    if (n - idx < 2) return -1;
    if (!s2_token_ieq(toks[idx], lens[idx], "testingcheatsenabled")) return -1;
    const char *val = toks[idx + 1];
    size_t vlen = lens[idx + 1];
    if (s2_token_ieq(val, vlen, "true") || s2_token_ieq(val, vlen, "1") || s2_token_ieq(val, vlen, "on")) {
        return 1;
    }
    if (s2_token_ieq(val, vlen, "false") || s2_token_ieq(val, vlen, "0") || s2_token_ieq(val, vlen, "off")) {
        return 0;
    }
    return -1;
}

s2_tp_cam2_mode_t s2_touchpad_classify_cam2(double initial_dist,
                                            double cur_dist,
                                            double angle_accum_rad,
                                            double center_dx,
                                            double center_dy,
                                            double finger0_dy,
                                            double finger1_dy) {
    if (!isfinite(initial_dist) || !isfinite(cur_dist) || !isfinite(angle_accum_rad) ||
        !isfinite(center_dx) || !isfinite(center_dy) ||
        !isfinite(finger0_dy) || !isfinite(finger1_dy)) {
        return S2_TP_CAM2_NONE;
    }
    double radial_len = fabs(cur_dist - initial_dist);
    double move_delta = hypot(center_dx, center_dy);
    double abs_ang = fabs(angle_accum_rad);
    double avg_dist = (initial_dist + cur_dist) * 0.5;
    if (avg_dist < 40.0) avg_dist = 40.0;
    double arc_len = abs_ang * avg_dist;
    int same_vert_dir = (finger0_dy * finger1_dy > 0.0) &&
                        (fabs(finger0_dy) > 8.0) && (fabs(finger1_dy) > 8.0);

    /* Ergonomic pinch-vs-twist separation:
     * 1. Give radial zoom priority over natural 5–8 deg thumb swing during pinch
     *    (even on wide 200pt+ iPad spans where arc_len grows with span).
     * 2. Guard Rotate against close-finger atan2 singularities (<42pt span) and
     *    require a deliberate twist (arc_len > 18pt, angle > 0.13 rad / ~7.5 deg,
     *    and clearly dominant over radial change by 1.45x). */
    if (radial_len > 14.0 && radial_len > arc_len * 0.80 && radial_len > move_delta * 0.85) {
        return S2_TP_CAM2_PINCH;
    }
    if (initial_dist >= 42.0 && cur_dist >= 38.0 &&
        abs_ang > 0.13 && arc_len > 18.0 && arc_len > radial_len * 1.45) {
        return S2_TP_CAM2_ROTATE;
    }
    if (same_vert_dir && fabs(center_dy) > 14.0 &&
        fabs(center_dy) > fabs(center_dx) * 1.2 && radial_len < 22.0 && abs_ang < 0.18) {
        return S2_TP_CAM2_PITCH;
    }
    if (move_delta > 20.0 && radial_len < 22.0 && abs_ang < 0.18) {
        return S2_TP_CAM2_PAN;
    }
    return S2_TP_CAM2_NONE;
}

double s2_touchpad_bottom_hud_clear(double view_h, int placement_catalog_mode) {
    if (!isfinite(view_h) || view_h <= 0.0) return 0.0;
    if (placement_catalog_mode) {
        /* Buy/Build/Inventory catalog rows extend higher than the Live Mode bar. */
        double cat_h = view_h * 0.32;
        if (view_h >= 650.0) {
            if (cat_h < 210.0) cat_h = 210.0;
            if (cat_h > 340.0) cat_h = 340.0;
        } else {
            if (cat_h < 116.0) cat_h = 116.0;
            if (cat_h > 152.0) cat_h = 152.0;
        }
        return cat_h;
    }
    if (view_h >= 650.0) {
        double h = view_h * 0.145;
        if (h < 118.0) h = 118.0;
        if (h > 148.0) h = 148.0;
        return h;
    }
    double h = view_h * 0.21;
    if (h < 72.0) h = 72.0;
    if (h > 94.0) h = 94.0;
    return h;
}

int s2_touchpad_is_bottom_hud_passthrough(double y,
                                          double view_h,
                                          double safe_max_y,
                                          int placement_catalog_mode) {
    if (!isfinite(y) || !isfinite(view_h) || view_h <= 0.0) return 0;
    if (!isfinite(safe_max_y) || safe_max_y <= 0.0 || safe_max_y > view_h) {
        safe_max_y = view_h;
    }
    double band_h = s2_touchpad_bottom_hud_clear(view_h, placement_catalog_mode);
    if (band_h <= 0.0) return 0;
    double top_y = placement_catalog_mode ? (view_h - band_h) : (safe_max_y - band_h);
    if (top_y < view_h * 0.50) top_y = view_h * 0.50;
    return (y >= top_y && y <= view_h) ? 1 : 0;
}

void s2_ui_rect_reset(s2_ui_rect_snapshot_t *snap, int game_w, int game_h, int valid, int full_ui) {
    if (!snap) return;
    snap->count = 0;
    snap->valid = valid ? 1 : 0;
    snap->full_ui = full_ui ? 1 : 0;
    snap->game_w = game_w > 0 ? game_w : 0;
    snap->game_h = game_h > 0 ? game_h : 0;
}

static int64_t s2_rect_area(int32_t x0, int32_t y0, int32_t x1, int32_t y1) {
    if (x1 <= x0 || y1 <= y0) return 0;
    return (int64_t)(x1 - x0) * (int64_t)(y1 - y0);
}

void s2_ui_rect_add_merged(s2_ui_rect_snapshot_t *snap,
                           int32_t x0, int32_t y0, int32_t x1, int32_t y1,
                           int32_t pad) {
    if (!snap || x1 <= x0 || y1 <= y0) return;
    if (pad < 0) pad = 0;
    int64_t nx0 = (int64_t)x0 - pad;
    int64_t ny0 = (int64_t)y0 - pad;
    int64_t nx1 = (int64_t)x1 + pad;
    int64_t ny1 = (int64_t)y1 + pad;
    if (snap->game_w > 0) {
        if (nx0 < 0) nx0 = 0;
        if (nx1 > snap->game_w) nx1 = snap->game_w;
    }
    if (snap->game_h > 0) {
        if (ny0 < 0) ny0 = 0;
        if (ny1 > snap->game_h) ny1 = snap->game_h;
    }
    if (nx1 <= nx0 || ny1 <= ny0) return;
    int32_t rx0 = (int32_t)nx0, ry0 = (int32_t)ny0, rx1 = (int32_t)nx1, ry1 = (int32_t)ny1;

    for (int i = 0; i < snap->count; ++i) {
        s2_ui_rect_t *e = &snap->rects[i];
        /* Already fully covered by an existing UI rect. */
        if (rx0 >= e->x0 && ry0 >= e->y0 && rx1 <= e->x1 && ry1 <= e->y1) return;
        /* Merge only same-row or same-column touching strips to avoid L-shape world bloat. */
        int same_row = (abs(e->y0 - ry0) <= 6) && (abs(e->y1 - ry1) <= 6) &&
                       (rx0 <= e->x1 + 2) && (rx1 >= e->x0 - 2);
        int same_col = (abs(e->x0 - rx0) <= 6) && (abs(e->x1 - rx1) <= 6) &&
                       (ry0 <= e->y1 + 2) && (ry1 >= e->y0 - 2);
        if (same_row || same_col) {
            if (rx0 < e->x0) e->x0 = rx0;
            if (ry0 < e->y0) e->y0 = ry0;
            if (rx1 > e->x1) e->x1 = rx1;
            if (ry1 > e->y1) e->y1 = ry1;
            return;
        }
    }
    if (snap->count < S2_UI_RECT_MAX) {
        snap->rects[snap->count].x0 = rx0;
        snap->rects[snap->count].y0 = ry0;
        snap->rects[snap->count].x1 = rx1;
        snap->rects[snap->count].y1 = ry1;
        snap->count++;
        return;
    }
    /* Capacity fallback: merge into existing rect with smallest added bounding area. */
    int best = -1;
    int64_t best_add = INT64_MAX;
    for (int i = 0; i < snap->count; ++i) {
        const s2_ui_rect_t *e = &snap->rects[i];
        int32_t ux0 = e->x0 < rx0 ? e->x0 : rx0;
        int32_t uy0 = e->y0 < ry0 ? e->y0 : ry0;
        int32_t ux1 = e->x1 > rx1 ? e->x1 : rx1;
        int32_t uy1 = e->y1 > ry1 ? e->y1 : ry1;
        int64_t add = s2_rect_area(ux0, uy0, ux1, uy1) - s2_rect_area(e->x0, e->y0, e->x1, e->y1);
        if (add < best_add) { best_add = add; best = i; }
    }
    if (best >= 0) {
        s2_ui_rect_t *e = &snap->rects[best];
        if (rx0 < e->x0) e->x0 = rx0;
        if (ry0 < e->y0) e->y0 = ry0;
        if (rx1 > e->x1) e->x1 = rx1;
        if (ry1 > e->y1) e->y1 = ry1;
    }
}

int s2_ui_rect_hit_test(const s2_ui_rect_snapshot_t *snap, int gx, int gy) {
    if (!snap || !snap->valid) return 0;
    if (snap->full_ui) return 1;
    if (snap->game_w > 0 && (gx < 0 || gx >= snap->game_w)) return 0;
    if (snap->game_h > 0 && (gy < 0 || gy >= snap->game_h)) return 0;
    for (int i = 0; i < snap->count; ++i) {
        const s2_ui_rect_t *r = &snap->rects[i];
        if (gx >= r->x0 && gx < r->x1 && gy >= r->y0 && gy < r->y1) return 1;
    }
    return 0;
}
