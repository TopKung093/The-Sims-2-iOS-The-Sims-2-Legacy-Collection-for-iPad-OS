#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif
#include "../ios_release_core.h"

#include <assert.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <math.h>
#include <unistd.h>

static int g_tests_run = 0;
static int g_assertions = 0;

#define CHECK(cond) do { \
    g_assertions++; \
    if (!(cond)) { \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        exit(1); \
    } \
} while (0)

static void test_touch_inventory_drag_and_rotate(void) {
    g_tests_run++;
    s2_touch_sm_t sm;
    s2_touch_action_list_t acts;
    s2_tsm_init(&sm);

    const uintptr_t F1 = (uintptr_t)0x1001;
    const uintptr_t F2 = (uintptr_t)0x2002;
    const uintptr_t F3 = (uintptr_t)0x3003;
    const unsigned CTX_LIVE = 0x10u;
    const int PANEL_TOP_Y = 800;

    /* 1. Touch down on Inventory item inside bottom panel */
    s2_tsm_touch_began(&sm, F1, 300, 920, CTX_LIVE, 0, 1, 1, 0, &acts);
    CHECK(sm.phase == S2_TSM_PENDING);
    CHECK(acts.count == 1 && acts.items[0].kind == S2_TEV_WARP);
    CHECK(acts.items[0].x == 300 && acts.items[0].y == 920);

    /* Small jitter (< threshold) must not promote yet */
    s2_tsm_touch_moved(&sm, F1, 304, 918, 20, 0, &acts);
    CHECK(sm.phase == S2_TSM_PENDING && acts.count == 0);

    /* 2. Drag out of Inventory panel -> promotes to OBJECT_DRAG with pickup click + pure MouseMove */
    s2_tsm_touch_moved(&sm, F1, 360, 600, 20, 0, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);
    CHECK(acts.count == 2);
    CHECK(acts.items[0].kind == S2_TEV_LEFT_CLICK && acts.items[0].x == 300 && acts.items[0].y == 920);
    CHECK(acts.items[1].kind == S2_TEV_MOVE && acts.items[1].x == 360 && acts.items[1].y == 600);

    /* 3. Smooth drag on 3D floor -> pure MouseMove (NO buttons held) */
    s2_tsm_touch_moved(&sm, F1, 520, 480, 20, 0, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);
    CHECK(acts.count == 1 && acts.items[0].kind == S2_TEV_MOVE);
    CHECK(acts.items[0].x == 520 && acts.items[0].y == 480);
    CHECK(acts.items[0].dx == 160 && acts.items[0].dy == -120);

    /* 4. 2nd finger tap at distant corner (900, 100) while dragging -> MUST NOT jump cursor;
     * must warp to 1st finger (520, 480) and inject '.' (0xBE) rotation key! */
    s2_tsm_touch_began(&sm, F2, 900, 100, CTX_LIVE, 1, 1, 0, 0, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);
    CHECK(acts.count == 2);
    CHECK(acts.items[0].kind == S2_TEV_WARP && acts.items[0].x == 520 && acts.items[0].y == 480);
    CHECK(acts.items[1].kind == S2_TEV_ROTATE_KEY && acts.items[1].vk == 0xBEu);
    CHECK(acts.items[1].x == 520 && acts.items[1].y == 480);

    /* Moving 2nd finger must produce ZERO cursor movement */
    s2_tsm_touch_moved(&sm, F2, 950, 150, 20, 0, &acts);
    CHECK(acts.count == 0);
    CHECK(sm.primary_x == 520 && sm.primary_y == 480);

    /* 3rd finger touch & lift during drag must NOT drop object or jump cursor */
    s2_tsm_touch_began(&sm, F3, 50, 50, CTX_LIVE, 1, 1, 0, 0, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG && acts.count == 0);
    s2_tsm_touch_ended(&sm, F3, 50, 50, PANEL_TOP_Y, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG && acts.count == 0);

    /* Lifting 2nd finger must NOT place or drop object */
    s2_tsm_touch_ended(&sm, F2, 950, 150, PANEL_TOP_Y, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG && acts.count == 0);

    /* 2nd finger can tap again to rotate another 90 degrees */
    s2_tsm_touch_began(&sm, F2, 880, 120, CTX_LIVE, 1, 1, 0, 0, &acts);
    CHECK(acts.count == 2 && acts.items[1].kind == S2_TEV_ROTATE_KEY && acts.items[1].vk == 0xBEu);
    s2_tsm_touch_ended(&sm, F2, 880, 120, PANEL_TOP_Y, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);

    /* 5. 1st finger releases on valid lot tile (540, 490) -> clean LeftClick placement & full reset */
    s2_tsm_touch_ended(&sm, F1, 540, 490, PANEL_TOP_Y, &acts);
    CHECK(sm.phase == S2_TSM_IDLE);
    CHECK(sm.primary_id == 0 && sm.secondary_id == 0);
    CHECK(acts.count == 1 && acts.items[0].kind == S2_TEV_LEFT_CLICK);
    CHECK(acts.items[0].x == 540 && acts.items[0].y == 490);
}

static void test_touch_placed_object_cancel_and_mode_switch(void) {
    g_tests_run++;
    s2_touch_sm_t sm;
    s2_touch_action_list_t acts;
    s2_tsm_init(&sm);

    const uintptr_t F1 = (uintptr_t)0xA001;
    const uintptr_t F2 = (uintptr_t)0xA002;
    const unsigned CTX_BUY = 0x20u;
    const unsigned CTX_LIVE = 0x10u;

    /* 1. Already-placed object on 3D lot: pickup click + pure MouseMove + 2nd-finger rotate + release placement */
    s2_tsm_touch_began(&sm, F1, 600, 400, CTX_BUY, 0, 0, 0, 1, &acts);
    CHECK(sm.phase == S2_TSM_PENDING);
    s2_tsm_touch_moved(&sm, F1, 700, 420, 20, 0, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);
    CHECK(acts.count == 2);
    CHECK(acts.items[0].kind == S2_TEV_LEFT_CLICK && acts.items[0].x == 600 && acts.items[0].y == 400);
    CHECK(acts.items[1].kind == S2_TEV_MOVE && acts.items[1].x == 700 && acts.items[1].y == 420);

    s2_tsm_touch_began(&sm, F2, 100, 100, CTX_BUY, 1, 0, 0, 0, &acts);
    CHECK(acts.count == 2 && acts.items[1].kind == S2_TEV_ROTATE_KEY && acts.items[1].x == 700 && acts.items[1].y == 420);
    s2_tsm_touch_ended(&sm, F2, 100, 100, 800, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);

    s2_tsm_touch_ended(&sm, F1, 750, 450, 800, &acts);
    CHECK(sm.phase == S2_TSM_IDLE);
    CHECK(acts.count == 1 && acts.items[0].kind == S2_TEV_LEFT_CLICK && acts.items[0].x == 750 && acts.items[0].y == 450);

    /* 2. Dragging back inside bottom panel cancels placement cleanly without stray click */
    s2_tsm_touch_began(&sm, F1, 200, 900, CTX_BUY, 0, 0, 1, 0, &acts);
    s2_tsm_touch_moved(&sm, F1, 250, 850, 20, 0, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);
    s2_tsm_touch_ended(&sm, F1, 260, 860, 800, &acts);
    CHECK(sm.phase == S2_TSM_IDLE && acts.count == 0);

    /* 3. Camera pan lock & touchesCancelled reset */
    s2_tsm_touch_began(&sm, F1, 400, 300, CTX_BUY, 0, 0, 0, 0, &acts);
    s2_tsm_touch_moved(&sm, F1, 460, 300, 20, 1, &acts);
    CHECK(sm.phase == S2_TSM_CAMERA);
    CHECK(acts.count == 1 && acts.items[0].kind == S2_TEV_CAMERA_START);
    s2_tsm_touch_cancelled(&sm, &acts);
    CHECK(sm.phase == S2_TSM_IDLE);
    CHECK(acts.count == 1 && acts.items[0].kind == S2_TEV_CAMERA_STOP);

    /* 4. Mode switch (Buy -> Live) resets active drag state cleanly */
    s2_tsm_touch_began(&sm, F1, 400, 300, CTX_BUY, 1, 0, 0, 0, &acts);
    CHECK(sm.phase == S2_TSM_OBJECT_DRAG);
    s2_tsm_sync_context(&sm, CTX_LIVE, &acts);
    CHECK(sm.phase == S2_TSM_IDLE && sm.primary_id == 0);
}

static void test_upscaling_coords_and_framegen(void) {
    g_tests_run++;

    /* MetalFX render scale percentages: 0.65x-0.75x sweet spot across iPad (2x) and iPhone (3x) */
    CHECK(s2_ios_metalfx_mode_pct(1) == 75);
    CHECK(s2_ios_metalfx_mode_pct(2) == 70);
    CHECK(s2_ios_metalfx_mode_pct(3) == 65);
    CHECK(s2_ios_metalfx_mode_pct(4) == 55);
    CHECK(s2_ios_metalfx_mode_pct(5) == 45);
    CHECK(s2_ios_metalfx_mode_pct(0) == 100);

    /* Coordinate mapping: iPad Pro 12.9" full screen (1366x1024 -> 2732x2048) */
    int gx = -1, gy = -1;
    s2_ios_map_touch_to_game(0.0, 0.0, 1366.0, 1024.0, 2732, 2048, &gx, &gy);
    CHECK(gx == 0 && gy == 0);
    s2_ios_map_touch_to_game(683.0, 512.0, 1366.0, 1024.0, 2732, 2048, &gx, &gy);
    CHECK(gx == 1366 && gy == 1024);
    s2_ios_map_touch_to_game(1366.0, 1024.0, 1366.0, 1024.0, 2732, 2048, &gx, &gy);
    CHECK(gx == 2731 && gy == 2047);

    /* Coordinate mapping: iPhone 15 Pro Max full screen (932x430 -> 2796x1290) */
    s2_ios_map_touch_to_game(466.0, 215.0, 932.0, 430.0, 2796, 1290, &gx, &gy);
    CHECK(gx == 1398 && gy == 645);

    /* Coordinate mapping: iPhone 15 Pro Max in 4:3 pillarboxed mode (932x430 -> 1720x1290) */
    s2_ios_map_touch_to_game(10.0, 215.0, 932.0, 430.0, 1720, 1290, &gx, &gy);
    CHECK(gx == 0 && gy == 645); /* Left pillarbox clamps cleanly to 0 */
    s2_ios_map_touch_to_game(466.0, 215.0, 932.0, 430.0, 1720, 1290, &gx, &gy);
    CHECK(gx == 860 && gy == 645); /* Exact center with zero offset */
    s2_ios_map_touch_to_game(925.0, 215.0, 932.0, 430.0, 1720, 1290, &gx, &gy);
    CHECK(gx == 1719 && gy == 645); /* Right pillarbox clamps cleanly to game_w - 1 */

    /* Coordinate mapping: iPad Pro in 16:9 letterboxed mode (1366x1024 -> 2732x1536) */
    s2_ios_map_touch_to_game(683.0, 10.0, 1366.0, 1024.0, 2732, 1536, &gx, &gy);
    CHECK(gx == 1366 && gy == 0); /* Top letterbox clamps to 0 */
    s2_ios_map_touch_to_game(683.0, 512.0, 1366.0, 1024.0, 2732, 1536, &gx, &gy);
    CHECK(gx == 1366 && gy == 768); /* Exact center */

    /* Frame Gen + Low Power Mode + Thermal bypass resolution (auto half-rate lock: 30->60 / 60->120) */
    s2_perf_resolved_t r;

    /* 60Hz display: locks base to 30 FPS -> 60 FPS interpolated output + MetalFX enforced */
    r = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 60, 0, S2_THERMAL_NOMINAL, 1);
    CHECK(r.base_sim_fps == 30 && r.display_fps == 60 && r.frame_gen_active == 1 && r.enforce_metalfx == 1 && r.bypassed_for_power == 0);

    /* 120Hz ProMotion display: locks base to 60 FPS -> 120 FPS interpolated output + MetalFX enforced */
    r = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 120, 0, S2_THERMAL_NOMINAL, 1);
    CHECK(r.base_sim_fps == 60 && r.display_fps == 120 && r.frame_gen_active == 1 && r.enforce_metalfx == 1 && r.bypassed_for_power == 0);

    /* Low Power Mode: bypasses FG cleanly while keeping smooth 60 FPS + MetalFX */
    r = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 120, 1, S2_THERMAL_NOMINAL, 1);
    CHECK(r.base_sim_fps == 60 && r.display_fps == 60 && r.frame_gen_active == 0 && r.enforce_metalfx == 1 && r.bypassed_for_power == 1);

    /* Serious thermal: bypasses FG cleanly while keeping 60 FPS + MetalFX */
    r = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 120, 0, S2_THERMAL_SERIOUS, 1);
    CHECK(r.base_sim_fps == 60 && r.display_fps == 60 && r.frame_gen_active == 0 && r.bypassed_for_power == 1);

    /* Critical thermal: drops to 30 FPS for device safety */
    r = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 120, 0, S2_THERMAL_CRITICAL, 1);
    CHECK(r.base_sim_fps == 30 && r.display_fps == 30 && r.frame_gen_active == 0 && r.bypassed_for_power == 1);

    /* Unsupported GPU: stays smooth 60 FPS without FG */
    r = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 60, 0, S2_THERMAL_NOMINAL, 0);
    CHECK(r.base_sim_fps == 60 && r.display_fps == 60 && r.frame_gen_active == 0 && r.bypassed_for_power == 0);

    r = s2_ios_resolve_perf_mode(S2_PERF_30_ECO, 60, 60, 0, S2_THERMAL_NOMINAL, 1);
    CHECK(r.base_sim_fps == 30 && r.display_fps == 30 && r.frame_gen_active == 0 && r.enforce_metalfx == 1);

    r = s2_ios_resolve_perf_mode(S2_PERF_60_NATIVE, 120, 120, 0, S2_THERMAL_SERIOUS, 1);
    CHECK(r.base_sim_fps == 60 && r.display_fps == 60 && r.frame_gen_active == 0);

    r = s2_ios_resolve_perf_mode(S2_PERF_60_NATIVE, 60, 60, 0, S2_THERMAL_CRITICAL, 1);
    CHECK(r.base_sim_fps == 30 && r.display_fps == 30 && r.frame_gen_active == 0);

    /* 60Hz display: manual 120 FPS target must clamp to display max_hz (60) */
    r = s2_ios_resolve_perf_mode(S2_PERF_60_NATIVE, 120, 60, 0, S2_THERMAL_NOMINAL, 1);
    CHECK(r.base_sim_fps == 60 && r.display_fps == 60 && r.frame_gen_active == 0);

    /* 120Hz display: manual 120 FPS target stays 120 FPS under nominal thermals */
    r = s2_ios_resolve_perf_mode(S2_PERF_60_NATIVE, 120, 120, 0, S2_THERMAL_NOMINAL, 1);
    CHECK(r.base_sim_fps == 120 && r.display_fps == 120 && r.frame_gen_active == 0);
}

static void test_toolbar_autohide_timer(void) {
    g_tests_run++;
    s2_toolbar_sm_t tb;
    s2_toolbar_sm_init(&tb);

    const uint64_t SEC = 1000000000ULL;

    /* Hidden by default on launch */
    CHECK(tb.collapsed == 1);
    CHECK(s2_toolbar_sm_tick(&tb, 10 * SEC) == 0);
    CHECK(s2_toolbar_sm_outside_tap(&tb) == 0);

    /* Expand at t = 10s */
    s2_toolbar_sm_toggle(&tb, 10 * SEC);
    CHECK(tb.collapsed == 0);

    /* Stays open at 5.999s after expand */
    CHECK(s2_toolbar_sm_tick(&tb, 16 * SEC - 1ULL) == 0);
    CHECK(tb.collapsed == 0);

    /* User taps a toolbar button at t = 15s -> resets 6s timer */
    s2_toolbar_sm_user_action(&tb, 15 * SEC);
    CHECK(s2_toolbar_sm_tick(&tb, 20 * SEC) == 0);
    CHECK(tb.collapsed == 0);

    /* Auto-collapses at t = 21s (6s after last activity at 15s) */
    CHECK(s2_toolbar_sm_tick(&tb, 21 * SEC) == 1);
    CHECK(tb.collapsed == 1);

    /* Expand again, lock via cheat keyboard focus -> must NEVER auto-hide or close on outside tap */
    s2_toolbar_sm_toggle(&tb, 30 * SEC);
    s2_toolbar_sm_set_keyboard_focused(&tb, 1, 31 * SEC);
    CHECK(s2_toolbar_sm_tick(&tb, 90 * SEC) == 0);
    CHECK(tb.collapsed == 0);
    CHECK(s2_toolbar_sm_outside_tap(&tb) == 0);
    CHECK(tb.collapsed == 0);

    /* Dismiss keyboard at t = 100s -> 6s timer resumes cleanly from 100s */
    s2_toolbar_sm_set_keyboard_focused(&tb, 0, 100 * SEC);
    CHECK(s2_toolbar_sm_tick(&tb, 105 * SEC) == 0);
    CHECK(tb.collapsed == 0);
    CHECK(s2_toolbar_sm_tick(&tb, 106 * SEC) == 1);
    CHECK(tb.collapsed == 1);

    /* Expand and tap outside canvas -> collapses immediately */
    s2_toolbar_sm_toggle(&tb, 120 * SEC);
    CHECK(tb.collapsed == 0);
    CHECK(s2_toolbar_sm_outside_tap(&tb) == 1);
    CHECK(tb.collapsed == 1);
}

static void test_save_paths_and_atomic_flush(void) {
    g_tests_run++;

    char gdir[256], ddir[256], rdir[256];
    CHECK(s2_ios_build_save_paths("/var/mobile/Containers/Data/Application/UUID/Documents/",
                                  gdir, sizeof gdir, ddir, sizeof ddir, rdir, sizeof rdir) == 1);
    CHECK(strcmp(gdir, "/var/mobile/Containers/Data/Application/UUID/Documents/Sims2/game") == 0);
    CHECK(strcmp(ddir, "/var/mobile/Containers/Data/Application/UUID/Documents/Sims2/userdata") == 0);
    CHECK(strcmp(rdir, "/var/mobile/Containers/Data/Application/UUID/Documents/Sims2/runtime") == 0);
    CHECK(s2_ios_build_save_paths("", gdir, sizeof gdir, ddir, sizeof ddir, rdir, sizeof rdir) == 0);
    CHECK(s2_ios_build_save_paths("/docs", gdir, 4, ddir, sizeof ddir, rdir, sizeof rdir) == 0);

    /* Atomic write + fsync verification on a real temporary directory */
    char tmp_dir[] = "/tmp/s2_ios_save_test_XXXXXX";
    CHECK(mkdtemp(tmp_dir) != NULL);

    char pkg_path[512];
    snprintf(pkg_path, sizeof pkg_path, "%s/N001_Neighborhood.package", tmp_dir);

    const char payload1[] = "DBPF\x01\x00\x00\x00initial_neighborhood_save_v1";
    CHECK(s2_ios_atomic_write_file(pkg_path, payload1, sizeof(payload1) - 1) == 1);

    const char payload2[] = "DBPF\x01\x00\x00\x00updated_neighborhood_save_v2_durable";
    CHECK(s2_ios_atomic_write_file(pkg_path, payload2, sizeof(payload2) - 1) == 1);

    /* Verify exact bytes on disk */
    FILE *f = fopen(pkg_path, "rb");
    CHECK(f != NULL);
    char buf[128];
    size_t got = fread(buf, 1, sizeof buf, f);
    fclose(f);
    CHECK(got == sizeof(payload2) - 1);
    CHECK(memcmp(buf, payload2, got) == 0);

    /* Verify zero leftover .tmp.* sibling files in directory */
    DIR *d = opendir(tmp_dir);
    CHECK(d != NULL);
    int tmp_leftovers = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strstr(ent->d_name, ".tmp.") != NULL) tmp_leftovers++;
    }
    closedir(d);
    CHECK(tmp_leftovers == 0);

    unlink(pkg_path);
    rmdir(tmp_dir);
}

static void test_virtual_cursor_math_helpers(void) {
    g_tests_run++;

    /* Inverse mapping round-trip across iPad full screen, pillarbox, and letterbox */
    double vx = -1.0, vy = -1.0;
    s2_ios_map_game_to_touch(0, 0, 2732, 2048, 1366.0, 1024.0, &vx, &vy);
    CHECK(vx == 0.0 && vy == 0.0);

    s2_ios_map_game_to_touch(2731, 2047, 2732, 2048, 1366.0, 1024.0, &vx, &vy);
    CHECK(vx > 1365.9 && vx <= 1366.0 && vy > 1023.9 && vy <= 1024.0);

    /* iPhone 4:3 pillarboxed mode (932x430 -> 1720x1290): center & left/right edges */
    s2_ios_map_game_to_touch(0, 645, 1720, 1290, 932.0, 430.0, &vx, &vy);
    CHECK(vx > 179.0 && vx < 180.0); /* (932 - 573.33) / 2 = 179.33 */
    s2_ios_map_game_to_touch(860, 645, 1720, 1290, 932.0, 430.0, &vx, &vy);
    CHECK(vx > 465.5 && vx < 466.5 && vy > 214.5 && vy < 215.5);

    /* iPad 16:9 letterboxed mode (1366x1024 -> 2732x1536): top edge > 0 */
    s2_ios_map_game_to_touch(1366, 0, 2732, 1536, 1366.0, 1024.0, &vx, &vy);
    CHECK(vx > 682.5 && vx < 683.5 && vy > 127.5 && vy < 128.5);

    /* Invalid dimensions safely return (0, 0) */
    s2_ios_map_game_to_touch(10, 10, 0, 100, 500.0, 500.0, &vx, &vy);
    CHECK(vx == 0.0 && vy == 0.0);

    /* Overflow-safe clamped relative cursor moves */
    int ox = -1, oy = -1;
    s2_ios_clamp_move(100, 200, 25, -50, 1280, 720, &ox, &oy);
    CHECK(ox == 125 && oy == 150);
    s2_ios_clamp_move(5, 5, -100, -100, 1280, 720, &ox, &oy);
    CHECK(ox == 0 && oy == 0);
    s2_ios_clamp_move(1270, 710, 100, 100, 1280, 720, &ox, &oy);
    CHECK(ox == 1279 && oy == 719);
    s2_ios_clamp_move(1000, 500, 0x7FFFFFFF, -0x7FFFFFFF, 1280, 720, &ox, &oy);
    CHECK(ox == 1279 && oy == 0);
    s2_ios_clamp_move(100, 100, 10, 10, 0, 0, &ox, &oy);
    CHECK(ox == 0 && oy == 0);

    /* Analog stick deadzone + curve */
    s2_analog_out_t a;
    a = s2_ios_analog_stick_eval(0.0, 0.0, 38.0, 0.15, 1.6);
    CHECK(a.active == 0 && a.mag == 0.0f && a.nx == 0.0f && a.ny == 0.0f);

    /* Inside 15% deadzone (5.0 / 38.0 = 0.131 < 0.15) */
    a = s2_ios_analog_stick_eval(5.0, 0.0, 38.0, 0.15, 1.6);
    CHECK(a.active == 0 && a.mag == 0.0f);

    /* Mid deflection vs full deflection: strictly monotonic curve */
    s2_analog_out_t mid = s2_ios_analog_stick_eval(21.85, 0.0, 38.0, 0.15, 1.6);
    CHECK(mid.active == 1 && mid.nx > 0.0f && mid.ny == 0.0f && mid.mag > 0.25f && mid.mag < 0.40f);

    /* Beyond max radius clamps cleanly to magnitude 1.0 */
    a = s2_ios_analog_stick_eval(0.0, -80.0, 38.0, 0.15, 1.6);
    CHECK(a.active == 1 && a.mag > 0.999f && a.mag <= 1.001f && a.nx == 0.0f && a.ny < -0.999f);

    /* Invalid radius returns inactive */
    a = s2_ios_analog_stick_eval(10.0, 10.0, 0.0, 0.15, 1.6);
    CHECK(a.active == 0);

    /* Top system-edge guard (Control Center / Notification Center pull-down) */
    CHECK(s2_ios_is_top_system_edge(8.0, 1024.0, 0.0) == 1);
    CHECK(s2_ios_is_top_system_edge(23.9, 1024.0, 0.0) == 1);
    CHECK(s2_ios_is_top_system_edge(24.0, 1024.0, 0.0) == 0);
    CHECK(s2_ios_is_top_system_edge(28.0, 1024.0, 24.0) == 1); /* safe_top=24 -> guard=30 */
    CHECK(s2_ios_is_top_system_edge(31.0, 1024.0, 24.0) == 0);
    CHECK(s2_ios_is_top_system_edge(10.0, 0.0, 0.0) == 0);
}

static void test_inventory_holding_state_transitions(void) {
    g_tests_run++;

    /* 1. 1-finger camera pan permission:
     *    - tool == 8 empty-handed allows pan1 even though base is_pan1_allowed_state() is 0
     *    - tool == 8 holding blocks pan1
     *    - tool == 2 (Buy/Build/Live held object) always blocks pan1
     *    - Buy/Build tool 0/1 (base == 1) stays allowed; tool 3..7 (base == 0) stays blocked */
    CHECK(s2_inv_can_pan1(0, 8, 0) == 1);
    CHECK(s2_inv_can_pan1(0, 8, 1) == 0);
    CHECK(s2_inv_can_pan1(0, 2, 0) == 0);
    CHECK(s2_inv_can_pan1(0, 2, 1) == 0);
    CHECK(s2_inv_can_pan1(1, 0, 0) == 1);
    CHECK(s2_inv_can_pan1(1, 1, 0) == 1);
    CHECK(s2_inv_can_pan1(0, 3, 0) == 0);
    CHECK(s2_inv_can_pan1(0, 5, 0) == 0);
    CHECK(s2_inv_can_pan1(0, 7, 0) == 0);

    /* 2. Dragging an item out of Inventory (moved >= 10pt):
     *    sets invHoldingItem in Live Mode (even while tool == 1), tool == 8, or inv-buy-like,
     *    but NOT in regular Buy/Build catalog drags. */
    CHECK(s2_inv_should_hold_on_drag_out(1, 1, 0) == 1);
    CHECK(s2_inv_should_hold_on_drag_out(0, 8, 1) == 1);
    CHECK(s2_inv_should_hold_on_drag_out(0, 8, 0) == 1);
    CHECK(s2_inv_should_hold_on_drag_out(0, 2, 1) == 1);
    CHECK(s2_inv_should_hold_on_drag_out(0, 1, 0) == 0);
    CHECK(s2_inv_should_hold_on_drag_out(0, 2, 0) == 0);
    CHECK(s2_inv_should_hold_on_drag_out(0, 0, 0) == 0);

    /* 3. Anchoring world touches in touchesBegan:
     *    locks to buyAnchorTouch only when tool == 8, outside catalog region, and holding. */
    CHECK(s2_inv_should_anchor_world_touch(8, 0, 1) == 1);
    CHECK(s2_inv_should_anchor_world_touch(8, 0, 0) == 0);
    CHECK(s2_inv_should_anchor_world_touch(8, 1, 1) == 0);
    CHECK(s2_inv_should_anchor_world_touch(1, 0, 1) == 0);
    CHECK(s2_inv_should_anchor_world_touch(2, 0, 0) == 0);

    /* 4. Lifting buyAnchorTouch:
     *    - wasCancel clears immediately even during flushedPickup
     *    - normal lift (!flushedPickup) clears immediately (placed / rotated / tapped)
     *    - flushedPickup with moved >= 10pt delays clear until 16ms placement click fires
     *    - flushedPickup with moved < 10pt keeps holding (pickup-only) */
    CHECK(s2_inv_on_buy_anchor_lift(1, 0, 0) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift(1, 1, 0) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift(1, 1, 1) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift(0, 0, 0) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift(0, 0, 1) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift(0, 1, 1) == S2_INV_LIFT_CLEAR_DELAYED);
    CHECK(s2_inv_on_buy_anchor_lift(0, 1, 0) == S2_INV_LIFT_KEEP);

    /* 5. Direct taps / releases (non-buyAnchorTouch):
     *    Flags: 1 = UI widget, 2 = 3D world, 64 = catalog/inventory/reward thumb, 8192 = PAN_BACKGROUND */
    /* Entering Inventory tab / Hand Tool / Pause-Play / normal UI buttons MUST stay 0 */
    CHECK(s2_inv_on_direct_tap(0, 1, 1, 1, 1, 1) == 0);
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 1, 1) == 0);
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 1 | 256, 1) == 0);
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 1 | 512, 1) == 0);
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 1 | 8 | 32, 1) == 0);
    /* Pick not finished yet MUST NOT falsely set holding on button taps */
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 0, 0, 1) == 0);
    CHECK(s2_inv_on_direct_tap(0, 1, 1, 0, 0, 1) == 0);
    /* Quick-tapping an Inventory thumbnail (bit 64) sets holding in Live (tool 1) and Inventory (tool 8) */
    CHECK(s2_inv_on_direct_tap(0, 1, 1, 1, 1 | 64, 1) == 1);
    CHECK(s2_inv_on_direct_tap(0, 1, 1, 1, 1 | 8 | 64, 1) == 1);
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 1 | 64, 1) == 1);
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 1, 1 | 64, 1) == 1); /* swap to another thumbnail keeps holding */
    /* Regular Buy/Build/Town (in_inv_context == 0) never sets or keeps invHoldingItem */
    CHECK(s2_inv_on_direct_tap(0, 0, 1, 1, 1 | 64, 1) == 0);
    CHECK(s2_inv_on_direct_tap(1, 0, 1, 1, 1 | 64, 1) == 0);
    /* Quick-tapping placed object on 3D world while tool == 8 empty-handed sets holding */
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 2, 1) == 1);
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 1 | 8192, 1) == 1);
    /* In Live Mode tool == 1, tapping 3D world MUST stay 0 */
    CHECK(s2_inv_on_direct_tap(0, 1, 1, 1, 2, 1) == 0);
    CHECK(s2_inv_on_direct_tap(0, 1, 1, 1, 1 | 8192, 1) == 0);
    /* While holding, tapping non-thumbnail button or placing on lower 3D world strip clears holding */
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 1, 1, 1) == 0);
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 1, 1 | 256, 1) == 0);
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 1, 2, 1) == 0);
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 1, 1 | 8192, 1) == 0);
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 0, 0, 1) == 0);
    /* Non-tap release (moved >= 10pt without pan1/buyAnchor): clears on world, preserves on panel scroll */
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 1, 1 | 8, 0) == 1);
    CHECK(s2_inv_on_direct_tap(1, 1, 8, 1, 2, 0) == 0);
    CHECK(s2_inv_on_direct_tap(0, 1, 8, 1, 2, 0) == 0);

    /* 6. syncInventoryBuyLikeMode transitions */
    CHECK(s2_inv_on_mode_sync(1, 1, 0, 1, 1) == 0); /* left tool 8/2 -> Live tool 1 */
    CHECK(s2_inv_on_mode_sync(1, 1, 0, 0, 3) == 0); /* left tool 8/2 -> Build tool 3 */
    CHECK(s2_inv_on_mode_sync(1, 1, 0, 0, 8) == 0); /* left inv-buy-like -> Build tool 8 */
    CHECK(s2_inv_on_mode_sync(1, 1, 1, 1, 8) == 1); /* stayed in Live tool 8 */
    CHECK(s2_inv_on_mode_sync(1, 1, 1, 0, 8) == 1); /* stayed in Buy tool 8 */
    CHECK(s2_inv_on_mode_sync(1, 0, 0, 1, 1) == 1); /* rapid 2nd touch in Live before tool updates */
    CHECK(s2_inv_on_mode_sync(1, 0, 0, 0, 1) == 0); /* exited Live into Buy tool 1 */
    CHECK(s2_inv_on_mode_sync(1, 0, 0, 0, 0) == 0); /* exited Live into Town/CAS */
    CHECK(s2_inv_on_mode_sync(1, 0, 0, 0, 8) == 1); /* Build tool 8 without prior inv-buy-like */
    CHECK(s2_inv_on_mode_sync(0, 0, 1, 1, 8) == 0); /* entered Inventory empty-handed -> MUST stay 0 */
    CHECK(s2_inv_on_mode_sync(0, 0, 1, 0, 8) == 0); /* entered Buy tool 8 empty-handed -> MUST stay 0 */

    /* 7. Pending quick-tap pick guard for 1-finger camera pan */
    CHECK(s2_inv_can_pan1_with_pending(0, 8, 0, 1) == 0); /* tool 8 blocks pan1 while quick-tap pick unresolved */
    CHECK(s2_inv_can_pan1_with_pending(0, 8, 0, 0) == 1); /* tool 8 empty-handed pans once resolved */
    CHECK(s2_inv_can_pan1_with_pending(0, 8, 1, 0) == 0); /* tool 8 holding stays blocked */
    CHECK(s2_inv_can_pan1_with_pending(1, 1, 0, 1) == 1); /* base allowed non-tool-8 stays allowed */
    CHECK(s2_inv_can_pan1_with_pending(1, 0, 0, 1) == 1);

    /* 8. Extended buyAnchorTouch lift decision (bottom-panel flushed flick) */
    CHECK(s2_inv_on_buy_anchor_lift_ex(1, 1, 1, 1) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift_ex(0, 0, 1, 1) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift_ex(0, 0, 0, 1) == S2_INV_LIFT_CLEAR_NOW);
    CHECK(s2_inv_on_buy_anchor_lift_ex(0, 1, 0, 0) == S2_INV_LIFT_KEEP);
    CHECK(s2_inv_on_buy_anchor_lift_ex(0, 1, 1, 1) == S2_INV_LIFT_KEEP); /* flick stayed inside bottom panel */
    CHECK(s2_inv_on_buy_anchor_lift_ex(0, 1, 1, 0) == S2_INV_LIFT_CLEAR_DELAYED); /* flick left panel onto floor */

    /* 9. Late async s2_touch_pick resolution after quick-tap touchesEnded */
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 1, 1, 1 | 64) == 1); /* Live thumbnail picked */
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 8, 8, 1 | 64) == 1); /* Inventory thumbnail picked */
    CHECK(s2_inv_on_pending_pick_resolved(1, 1, 8, 8, 1 | 64) == 1); /* swap to another thumbnail */
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 8, 8, 2) == 1);      /* placed object picked (cur_tool=8) */
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 1, 8, 2) == 1);      /* placed object picked (tap_tool=8) */
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 1, 8, 1 | 8192) == 1);
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 1, 1, 2) == 0);      /* Live tool=1 world tap is not holding */
    CHECK(s2_inv_on_pending_pick_resolved(1, 1, 8, 8, 2) == 0);      /* world tap while holding places item */
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 8, 8, 1) == 0);      /* UI button does not hold */
    CHECK(s2_inv_on_pending_pick_resolved(1, 1, 8, 8, 1) == 0);      /* UI button clears hold */
    CHECK(s2_inv_on_pending_pick_resolved(0, 1, 8, 8, 0) == 0);      /* timeout/empty does not hold */
    CHECK(s2_inv_on_pending_pick_resolved(1, 1, 8, 8, 0) == 0);      /* timeout/empty clears hold */
    CHECK(s2_inv_on_pending_pick_resolved(0, 0, 1, 1, 1 | 64) == 0); /* outside inv context stays 0 */
    CHECK(s2_inv_on_pending_pick_resolved(1, 0, 8, 8, 1 | 64) == 0);

    /* 10. Engine-fused Inventory holding ground truth + pickup grace window */
    CHECK(s2_inv_effective_holding(1, 0, 0) == 1);  /* engine holding ALWAYS wins (fixes red-tile drop!) */
    CHECK(s2_inv_effective_holding(1, 1, 0) == 1);
    CHECK(s2_inv_effective_holding(0, 0, 0) == 0);  /* engine empty -> allows 1-finger pan */
    CHECK(s2_inv_effective_holding(0, 1, 0) == 0);  /* engine empty outside grace clears stale client hold */
    CHECK(s2_inv_effective_holding(0, 1, 1) == 1);  /* inside 220ms pickup grace keeps client hold */
    CHECK(s2_inv_effective_holding(0, 0, 1) == 0);  /* inside grace with client=0 stays 0 */
    CHECK(s2_inv_effective_holding(-1, 1, 0) == 1); /* unknown engine falls back to client hold */
    CHECK(s2_inv_effective_holding(-1, 0, 0) == 0);
}

static void test_split_touchpad_helpers(void) {
    g_tests_run++;

    /* 1. Split-screen zone classification (default 60% right / 40% left, swappable) */
    CHECK(s2_touchpad_point_is_cursor(399.0, 1000.0, 1, 0.60) == 0); /* left 40% = Camera */
    CHECK(s2_touchpad_point_is_cursor(400.0, 1000.0, 1, 0.60) == 1); /* right 60% = Cursor */
    CHECK(s2_touchpad_point_is_cursor(950.0, 1000.0, 1, 0.60) == 1);
    CHECK(s2_touchpad_point_is_cursor(599.0, 1000.0, 0, 0.60) == 1); /* swapped: left 60% = Cursor */
    CHECK(s2_touchpad_point_is_cursor(600.0, 1000.0, 0, 0.60) == 0); /* swapped: right 40% = Camera */
    CHECK(s2_touchpad_point_is_cursor(10.0, 0.0, 1, 0.60) == 1);     /* zero width fallback */

    /* 2. Zero-drift fixed gain (1.25x) vs smooth clamped acceleration (0.75x..2.20x) */
    CHECK(fabs(s2_touchpad_pointer_gain(50.0, 0) - 1.25) < 1e-6);
    CHECK(fabs(s2_touchpad_pointer_gain(1000.0, 0) - 1.25) < 1e-6);
    CHECK(fabs(s2_touchpad_pointer_gain(80.0, 1) - 0.75) < 1e-6);
    CHECK(fabs(s2_touchpad_pointer_gain(900.0, 1) - 2.20) < 1e-6);
    double midGain = s2_touchpad_pointer_gain(450.0, 1);
    CHECK(midGain > 0.75 && midGain < 2.20);

    /* 3. Symmetric relative delta-to-game-pixel mapping (zero diagonal skew across aspect modes) */
    double gx = 0.0, gy = 0.0;
    /* Full iPad 1366x1024 -> 2732x2048 (2x retina), gain=1.80 => 10pt -> 36 game px on both X and Y */
    s2_touchpad_rel_delta_to_game(10.0, 10.0, 1366.0, 1024.0, 2732, 2048, 1.80, &gx, &gy);
    CHECK(fabs(gx - 36.0) < 1e-4 && fabs(gy - 36.0) < 1e-4);
    /* Letterboxed 16:9 (2732x1536) on 1366x1024 iPad: fitted width=1366, height=768 -> unit=2.0 on both axes */
    s2_touchpad_rel_delta_to_game(10.0, -10.0, 1366.0, 1024.0, 2732, 1536, 1.80, &gx, &gy);
    CHECK(fabs(gx - 36.0) < 1e-4 && fabs(gy + 36.0) < 1e-4);
    /* Pillarbox 4:3 (1720x1290) on iPhone 932x430: fitted height=430, width=573.33 -> unit=3.0 on both axes */
    s2_touchpad_rel_delta_to_game(5.0, 5.0, 932.0, 430.0, 1720, 1290, 1.0, &gx, &gy);
    CHECK(fabs(gx - 15.0) < 1e-4 && fabs(gy - 15.0) < 1e-4);
    /* Degenerate inputs produce zero safely */
    s2_touchpad_rel_delta_to_game(10.0, 10.0, 0.0, 1024.0, 2732, 2048, 1.80, &gx, &gy);
    CHECK(gx == 0.0 && gy == 0.0);

    /* 4. 2nd-finger classification (relaxed camera gesture vs object rotate tap vs active drag ignore) */
    CHECK(s2_touchpad_classify_second_finger(0, 40, 2.0) == S2_TP_SECOND_TWO_FINGER);   /* simultaneous -> cam2/R-click */
    CHECK(s2_touchpad_classify_second_finger(0, 320, 6.0) == S2_TP_SECOND_TWO_FINGER);  /* rested 1st finger -> still cam2! */
    CHECK(s2_touchpad_classify_second_finger(1, 50, 3.0) == S2_TP_SECOND_TWO_FINGER);   /* simultaneous holding -> cam2 */
    CHECK(s2_touchpad_classify_second_finger(1, 200, 3.0) == S2_TP_SECOND_ROTATE_TAP);  /* held >=180ms + holding -> rotate */
    CHECK(s2_touchpad_classify_second_finger(1, 80, 15.0) == S2_TP_SECOND_ROTATE_TAP);  /* dragged >=12pt + holding -> rotate */
    CHECK(s2_touchpad_classify_second_finger(0, 220, 26.0) == S2_TP_SECOND_IGNORE);     /* active cursor drag -> ignore */

    /* 4b. testingCheatsEnabled cheat console command parser */
    CHECK(s2_cheat_parse_testing_cheats("boolProp testingCheatsEnabled true") == 1);
    CHECK(s2_cheat_parse_testing_cheats("  BOOLPROP   TESTINGCHEATSENABLED   TRUE ") == 1);
    CHECK(s2_cheat_parse_testing_cheats("testingcheatsenabled 1") == 1);
    CHECK(s2_cheat_parse_testing_cheats("boolprop testingcheatsenabled on") == 1);
    CHECK(s2_cheat_parse_testing_cheats("boolProp testingCheatsEnabled false") == 0);
    CHECK(s2_cheat_parse_testing_cheats("testingcheatsenabled 0") == 0);
    CHECK(s2_cheat_parse_testing_cheats("boolProp testingCheatsEnabled off") == 0);
    CHECK(s2_cheat_parse_testing_cheats("motherlode") == -1);
    CHECK(s2_cheat_parse_testing_cheats("boolProp snapObjectsToGrid false") == -1);
    CHECK(s2_cheat_parse_testing_cheats("testingcheatsenabled") == -1);
    CHECK(s2_cheat_parse_testing_cheats(NULL) == -1);

    /* 5. 2-finger camera pinch vs twist separation (close span, wide iPad span, heavy thumb arc) */
    CHECK(s2_touchpad_classify_cam2(220.0, 200.0, 0.105, 0.0, 0.0, 8.0, -8.0) == S2_TP_CAM2_PINCH);  /* wide pinch + 6° tilt */
    CHECK(s2_touchpad_classify_cam2(220.0, 195.0, 0.140, 0.0, 0.0, 10.0, -10.0) == S2_TP_CAM2_PINCH);/* wide pinch + 8° thumb arc */
    CHECK(s2_touchpad_classify_cam2(120.0, 124.0, 0.210, 0.0, 0.0, 12.0, -12.0) == S2_TP_CAM2_ROTATE);/* deliberate 12° twist */
    CHECK(s2_touchpad_classify_cam2(90.0, 100.0, 0.244, 0.0, 0.0, 10.0, -10.0) == S2_TP_CAM2_ROTATE); /* 14° twist + slight spread */
    CHECK(s2_touchpad_classify_cam2(30.0, 36.0, 0.450, 0.0, 0.0, 2.0, -2.0) == S2_TP_CAM2_NONE);      /* close-finger atan2 noise blocked */
    CHECK(s2_touchpad_classify_cam2(30.0, 50.0, 0.100, 0.0, 0.0, 10.0, -10.0) == S2_TP_CAM2_PINCH);   /* close fingers spread -> zoom */
    CHECK(s2_touchpad_classify_cam2(110.0, 112.0, 0.040, 0.0, -18.0, -18.0, -16.0) == S2_TP_CAM2_PITCH); /* parallel vertical pitch */
    CHECK(s2_touchpad_classify_cam2(110.0, 112.0, 0.030, 26.0, 4.0, 4.0, 4.0) == S2_TP_CAM2_PAN);        /* parallel pan */

    /* 6. Direct-touch bottom game UI passthrough band (Live HUD vs Buy/Build/Inventory catalog) */
    CHECK(fabs(s2_touchpad_bottom_hud_clear(834.0, 0) - (834.0 * 0.145)) < 1e-4);
    CHECK(fabs(s2_touchpad_bottom_hud_clear(1024.0, 0) - 148.0) < 1e-4);
    CHECK(fabs(s2_touchpad_bottom_hud_clear(744.0, 0) - 118.0) < 1e-4);
    CHECK(fabs(s2_touchpad_bottom_hud_clear(393.0, 0) - (393.0 * 0.21)) < 1e-4);
    CHECK(fabs(s2_touchpad_bottom_hud_clear(834.0, 1) - (834.0 * 0.32)) < 1e-4);
    CHECK(fabs(s2_touchpad_bottom_hud_clear(393.0, 1) - (393.0 * 0.32)) < 1e-4);
    CHECK(s2_touchpad_bottom_hud_clear(0.0, 0) == 0.0);

    /* iPad Pro 11" (834pt, safeMaxY=814): Live passes y >= 693.1; Buy/Inv passes y >= 567.1 */
    CHECK(s2_touchpad_is_bottom_hud_passthrough(680.0, 834.0, 814.0, 0) == 0);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(700.0, 834.0, 814.0, 0) == 1);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(600.0, 834.0, 814.0, 0) == 0);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(600.0, 834.0, 814.0, 1) == 1);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(550.0, 834.0, 814.0, 1) == 0);
    /* iPhone 15 Pro (393pt, safeMaxY=372): Live passes y >= 289.5; Buy/Inv passes y >= 267.2 */
    CHECK(s2_touchpad_is_bottom_hud_passthrough(280.0, 393.0, 372.0, 0) == 0);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(295.0, 393.0, 372.0, 0) == 1);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(272.0, 393.0, 372.0, 1) == 1);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(260.0, 393.0, 372.0, 1) == 0);
    CHECK(s2_touchpad_is_bottom_hud_passthrough(400.0, 393.0, 372.0, 0) == 0); /* out of bounds */

    /* 7. Exact game-UI anchored rect snapshot (no fake full-width bottom bar!) */
    s2_ui_rect_snapshot_t snap;
    s2_ui_rect_reset(&snap, 1280, 720, 0, 0);
    CHECK(s2_ui_rect_hit_test(&snap, 100, 680) == 0); /* invalid snapshot stays Touchpad */

    s2_ui_rect_reset(&snap, 1280, 720, 1, 0);
    /* Two adjacent buttons in bottom-left Live HUD row merge cleanly */
    s2_ui_rect_add_merged(&snap, 20, 650, 70, 700, 6);
    s2_ui_rect_add_merged(&snap, 72, 650, 122, 700, 6);
    CHECK(snap.count == 1);
    CHECK(s2_ui_rect_hit_test(&snap, 71, 675) == 1);  /* tiny gap between buttons hits HUD */
    CHECK(s2_ui_rect_hit_test(&snap, 900, 675) == 0); /* un-stretched bottom-right stays Touchpad! */

    /* Vertical panel on top-left does NOT L-merge with bottom-left HUD row */
    s2_ui_rect_add_merged(&snap, 20, 20, 70, 90, 6);
    CHECK(snap.count == 2);
    CHECK(s2_ui_rect_hit_test(&snap, 45, 50) == 1);
    CHECK(s2_ui_rect_hit_test(&snap, 45, 350) == 0);  /* empty middle stays Touchpad! */

    /* Full-screen chooser menu passes everywhere */
    s2_ui_rect_reset(&snap, 1280, 720, 1, 1);
    CHECK(s2_ui_rect_hit_test(&snap, 640, 360) == 1);
    /* Out-of-bounds clamped away when not full_ui */
    s2_ui_rect_reset(&snap, 1280, 720, 1, 0);
    s2_ui_rect_add_merged(&snap, 0, 700, 50, 740, 4);
    CHECK(snap.rects[0].x0 == 0 && snap.rects[0].y1 == 720);
    CHECK(s2_ui_rect_hit_test(&snap, 1300, 710) == 0);
}

int main(void) {
    test_touch_inventory_drag_and_rotate();
    test_touch_placed_object_cancel_and_mode_switch();
    test_upscaling_coords_and_framegen();
    test_toolbar_autohide_timer();
    test_save_paths_and_atomic_flush();
    test_virtual_cursor_math_helpers();
    test_inventory_holding_state_transitions();
    test_split_touchpad_helpers();
    printf("PASS: %d test suites, %d assertions passed with 0 failures.\n", g_tests_run, g_assertions);
    return 0;
}
