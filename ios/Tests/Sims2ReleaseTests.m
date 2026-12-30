#import <XCTest/XCTest.h>
#include "../ios_release_core.h"

@interface Sims2ReleaseTests : XCTestCase
@end

@implementation Sims2ReleaseTests

- (void)testTouchStateMachineInventoryPlacedRotateAndCancel {
    s2_touch_sm_t sm;
    s2_touch_action_list_t acts;
    s2_tsm_init(&sm);

    const uintptr_t F1 = (uintptr_t)0x1001;
    const uintptr_t F2 = (uintptr_t)0x2002;
    const unsigned CTX_LIVE = 0x10u;
    const unsigned CTX_BUY = 0x20u;

    /* 1st finger drag from Inventory panel -> pickup click + pure MouseMove */
    s2_tsm_touch_began(&sm, F1, 300, 920, CTX_LIVE, 0, 1, 1, 0, &acts);
    XCTAssertEqual(sm.phase, S2_TSM_PENDING);

    s2_tsm_touch_moved(&sm, F1, 480, 500, 20, 0, &acts);
    XCTAssertEqual(sm.phase, S2_TSM_OBJECT_DRAG);
    XCTAssertEqual(acts.count, 2);
    XCTAssertEqual(acts.items[0].kind, S2_TEV_LEFT_CLICK);
    XCTAssertEqual(acts.items[1].kind, S2_TEV_MOVE);

    /* 2nd finger tap rotates without cursor coordinate jump */
    s2_tsm_touch_began(&sm, F2, 900, 100, CTX_LIVE, 1, 1, 0, 0, &acts);
    XCTAssertEqual(acts.count, 2);
    XCTAssertEqual(acts.items[0].x, 480);
    XCTAssertEqual(acts.items[0].y, 500);
    XCTAssertEqual(acts.items[1].kind, S2_TEV_ROTATE_KEY);
    XCTAssertEqual(acts.items[1].vk, 0xBEu);

    /* Lifting 2nd finger is ignored; lifting 1st finger places cleanly */
    s2_tsm_touch_ended(&sm, F2, 900, 100, 800, &acts);
    XCTAssertEqual(sm.phase, S2_TSM_OBJECT_DRAG);
    s2_tsm_touch_ended(&sm, F1, 500, 510, 800, &acts);
    XCTAssertEqual(sm.phase, S2_TSM_IDLE);
    XCTAssertEqual(acts.count, 1);
    XCTAssertEqual(acts.items[0].kind, S2_TEV_LEFT_CLICK);

    /* Placed object drag + touchesCancelled reset */
    s2_tsm_touch_began(&sm, F1, 600, 400, CTX_BUY, 0, 0, 0, 1, &acts);
    s2_tsm_touch_moved(&sm, F1, 650, 400, 20, 0, &acts);
    XCTAssertEqual(sm.phase, S2_TSM_OBJECT_DRAG);
    s2_tsm_touch_cancelled(&sm, &acts);
    XCTAssertEqual(sm.phase, S2_TSM_IDLE);
}

- (void)testUpscalingCoordinateMappingAndFrameGenBypass {
    XCTAssertEqual(s2_ios_metalfx_mode_pct(1), 75);
    XCTAssertEqual(s2_ios_metalfx_mode_pct(2), 70);
    XCTAssertEqual(s2_ios_metalfx_mode_pct(3), 65);

    int gx = 0, gy = 0;
    /* iPhone landscape pillarboxed 4:3 */
    s2_ios_map_touch_to_game(466.0, 215.0, 932.0, 430.0, 1720, 1290, &gx, &gy);
    XCTAssertEqual(gx, 860);
    XCTAssertEqual(gy, 645);

    /* iPad landscape full screen */
    s2_ios_map_touch_to_game(683.0, 512.0, 1366.0, 1024.0, 2732, 2048, &gx, &gy);
    XCTAssertEqual(gx, 1366);
    XCTAssertEqual(gy, 1024);

    /* Frame Gen active with auto half-rate base (30->60 on 60Hz, 60->120 on 120Hz ProMotion) */
    s2_perf_resolved_t ok60 = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 60, 0, S2_THERMAL_NOMINAL, 1);
    XCTAssertEqual(ok60.base_sim_fps, 30);
    XCTAssertEqual(ok60.display_fps, 60);
    XCTAssertEqual(ok60.frame_gen_active, 1);
    XCTAssertEqual(ok60.enforce_metalfx, 1);

    s2_perf_resolved_t ok = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 120, 0, S2_THERMAL_NOMINAL, 1);
    XCTAssertEqual(ok.base_sim_fps, 60);
    XCTAssertEqual(ok.display_fps, 120);
    XCTAssertEqual(ok.frame_gen_active, 1);
    XCTAssertEqual(ok.enforce_metalfx, 1);

    s2_perf_resolved_t lpm = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 120, 1, S2_THERMAL_NOMINAL, 1);
    XCTAssertEqual(lpm.base_sim_fps, 60);
    XCTAssertEqual(lpm.frame_gen_active, 0);
    XCTAssertEqual(lpm.bypassed_for_power, 1);

    s2_perf_resolved_t hot = s2_ios_resolve_perf_mode(S2_PERF_30_TO_60_FG, 60, 120, 0, S2_THERMAL_SERIOUS, 1);
    XCTAssertEqual(hot.base_sim_fps, 60);
    XCTAssertEqual(hot.frame_gen_active, 0);
    XCTAssertEqual(hot.bypassed_for_power, 1);
}

- (void)testToolbarAutoHideTimerAndKeyboardFocusLock {
    s2_toolbar_sm_t tb;
    s2_toolbar_sm_init(&tb);
    const uint64_t SEC = 1000000000ULL;

    XCTAssertEqual(tb.collapsed, 1);
    s2_toolbar_sm_toggle(&tb, 1 * SEC);
    XCTAssertEqual(tb.collapsed, 0);
    XCTAssertEqual(s2_toolbar_sm_tick(&tb, 6 * SEC), 0);
    XCTAssertEqual(s2_toolbar_sm_tick(&tb, 7 * SEC), 1);
    XCTAssertEqual(tb.collapsed, 1);

    s2_toolbar_sm_toggle(&tb, 10 * SEC);
    s2_toolbar_sm_set_keyboard_focused(&tb, 1, 11 * SEC);
    XCTAssertEqual(s2_toolbar_sm_tick(&tb, 60 * SEC), 0);
    XCTAssertEqual(s2_toolbar_sm_outside_tap(&tb), 0);
    s2_toolbar_sm_set_keyboard_focused(&tb, 0, 70 * SEC);
    XCTAssertEqual(s2_toolbar_sm_tick(&tb, 76 * SEC), 1);
    XCTAssertEqual(tb.collapsed, 1);

    s2_toolbar_sm_toggle(&tb, 80 * SEC);
    XCTAssertEqual(s2_toolbar_sm_outside_tap(&tb), 1);
    XCTAssertEqual(tb.collapsed, 1);
}

- (void)testSaveDirectoryResolutionAndAtomicFlush {
    char gdir[256], ddir[256], rdir[256];
    XCTAssertEqual(s2_ios_build_save_paths("/App/Documents", gdir, sizeof gdir, ddir, sizeof ddir, rdir, sizeof rdir), 1);
    XCTAssertEqual(strcmp(ddir, "/App/Documents/Sims2/userdata"), 0);

    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"s2_xctest_atomic.package"];
    const char payload[] = "DBPF_XCTEST_ATOMIC_SAVE_PAYLOAD";
    XCTAssertEqual(s2_ios_atomic_write_file(tmpPath.UTF8String, payload, sizeof(payload) - 1), 1);
    NSData *readBack = [NSData dataWithContentsOfFile:tmpPath];
    XCTAssertEqual(readBack.length, sizeof(payload) - 1);
    XCTAssertEqual(memcmp(readBack.bytes, payload, readBack.length), 0);
    [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
}

@end
