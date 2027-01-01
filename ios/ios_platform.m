#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#include "host.h"
#include "input.h"
#include "sims2_settings.h"
#include "ios_release_core.h"
#include "../../android/render/s2r_internal.h"
#include <fcntl.h>
#include <mach/mach.h>
#include <math.h>
#include <os/proc.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <time.h>
#include <string.h>
#include <sys/stat.h>

int void_game_main(const char *game, const char *data, const char *images, int selftest);
void void_process_exit(uint32_t code, int run_detach);
void void_registry_flush(void);
void s2r_set_cache_dir(const char *p);
void s2_ios_set_fps_limit(int fps);
int s2_ios_effective_fps_limit(void);
void s2_ios_set_render_scale(int pct);
void s2_ios_set_upscaler(int enabled);
void s2_ios_set_fxaa(int enabled);
void s2_ios_set_msaa(int samples);
void s2_ios_set_aspect_mode(int mode);
void s2_ios_set_ui_scale_mode(int large);
void s2_ios_update_physical_size(int w, int h);
void ios_audio_set_paused(int paused);
void s2_ios_framegen_set_display_hz(int hz);
void s2_ios_framegen_set_active(int active);
int s2_ios_framegen_supported(void);
int s2_ios_inv_tool_holding(void);
int s2_ios_town_tool_subkind(void);
int s2_ios_point_hits_game_ui(int gx, int gy);
extern const char *void_command_line;

static CAMetalLayer *g_metal_layer = nil;
static int g_native_w = 1280, g_native_h = 800;
static int g_win_w = 1280, g_win_h = 800;
static uint32_t g_window_serial = 1, g_window_acked = 0;
static _Atomic int g_game_started = 0;
static _Atomic uint64_t g_audio_pause_state = 0, g_preview_touch_state = 0;
static _Atomic int g_memory_trim_pending = 0;
static _Atomic int g_bg_trim_done = 0;
static _Atomic int g_bg_flush_done = 0;
/* Set while the app is resigning active / backgrounded (e.g. top-edge swipe on iPadOS): the render
 * thread must not encode, present or commit anything, so the window surface is withheld. */
static _Atomic int g_isAppSuspended = 0;
static __weak UIViewController *g_root_vc = nil;
static pthread_mutex_t g_win_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_win_cond = PTHREAD_COND_INITIALIZER;
static pthread_t g_game_thread;
static char g_game_dir[1024], g_data_dir[1024], g_images_dir[1024];
static FILE *g_input_log = NULL;

void ios_audio_ensure_session(void) {
    @autoreleasepool {
        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSError *err = nil;
        if (![session setCategory:AVAudioSessionCategoryPlayback
                             mode:AVAudioSessionModeDefault
                          options:0
                            error:&err]) {
            void_log("[audio] AVAudioSession setCategory failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        }
        err = nil;
        if (![session setActive:YES error:&err]) {
            void_log("[audio] AVAudioSession setActive failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        }
    }
}

void s2_ios_request_memory_trim(void) {
    atomic_store_explicit(&g_memory_trim_pending, 1, memory_order_release);
}

int s2_ios_consume_memory_trim(void) {
    return atomic_exchange_explicit(&g_memory_trim_pending, 0, memory_order_acq_rel);
}

static NSString * const kSims2PrefResScale = @"s2_ios_res_scale_v1";
static NSString * const kSims2PrefTargetFps = @"s2_ios_target_fps_v1";
static NSString * const kSims2PrefPerfMode = @"s2_ios_perf_mode_v1";            /* 0=60 Native, 1=30->60 FG, 2=30 Eco */
static NSString * const kSims2PrefAspectMode = @"s2_ios_aspect_mode_v1";        /* 0=Full Screen, 1=4:3, 2=16:9 */
static NSString * const kSims2PrefUpscaling = @"s2_ios_upscaling_v1";           /* Legacy bool fallback */
static NSString * const kSims2PrefUpscalingMode = @"s2_ios_upscaling_mode_v2";  /* 0=Off, 1=Ultra Quality..5=Ultra Performance */
static NSString * const kSims2PrefMsaa = @"s2_ios_msaa_v1";                     /* Legacy fallback */
static NSString * const kSims2PrefAaMode = @"s2_ios_aa_mode_v2";                /* 0=Off, 1=FXAA, 2=2x MSAA, 4=4x MSAA */
static NSString * const kSims2PrefUiScale = @"s2_ios_ui_scale_mode_v1";         /* 0=Normal (175%), 1=Large (235%) */
static NSString * const kSims2PrefToolbarOriginX = @"s2_ios_toolbar_origin_x_v2";
static NSString * const kSims2PrefToolbarOriginY = @"s2_ios_toolbar_origin_y_v2";

static s2_thermal_state_t current_thermal_state(void) {
    switch ([NSProcessInfo processInfo].thermalState) {
        case NSProcessInfoThermalStateNominal:  return S2_THERMAL_NOMINAL;
        case NSProcessInfoThermalStateFair:     return S2_THERMAL_FAIR;
        case NSProcessInfoThermalStateSerious:  return S2_THERMAL_SERIOUS;
        case NSProcessInfoThermalStateCritical: return S2_THERMAL_CRITICAL;
        default:                                return S2_THERMAL_NOMINAL;
    }
}

static int current_low_power_mode(void) {
    return [NSProcessInfo processInfo].isLowPowerModeEnabled ? 1 : 0;
}

static double load_saved_res_scale(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (![ud objectForKey:kSims2PrefResScale]) return 0.0; /* Native default */
    double v = [ud doubleForKey:kSims2PrefResScale];
    if (fabs(v - 1.0) < 0.05) return 1.0;
    if (fabs(v - 1.25) < 0.05) return 1.25;
    if (fabs(v - 1.5) < 0.05) return 1.5;
    return 0.0;
}

static int load_saved_target_fps(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSInteger v = [ud integerForKey:kSims2PrefTargetFps];
    if (v == 30 || v == 60 || v == 120) return (int)v;
    return 60;
}

static s2_perf_mode_t load_saved_perf_mode(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (![ud objectForKey:kSims2PrefPerfMode]) return S2_PERF_60_NATIVE;
    NSInteger v = [ud integerForKey:kSims2PrefPerfMode];
    if (v == S2_PERF_30_TO_60_FG) return S2_PERF_30_TO_60_FG;
    if (v == S2_PERF_30_ECO) return S2_PERF_30_ECO;
    return S2_PERF_60_NATIVE;
}

static int load_saved_aspect_mode(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSInteger v = [ud integerForKey:kSims2PrefAspectMode];
    if (v == 0 || v == 1 || v == 2) return (int)v;
    return 0; /* Full Screen default */
}

static int load_saved_upscaling_mode(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kSims2PrefUpscalingMode]) {
        NSInteger v = [ud integerForKey:kSims2PrefUpscalingMode];
        if (v >= 0 && v <= 5) return (int)v;
        return 2; /* Quality (0.70x native) default */
    }
    if ([ud objectForKey:kSims2PrefUpscaling]) {
        return [ud integerForKey:kSims2PrefUpscaling] ? 2 : 0;
    }
    return 2; /* MetalFX Quality (0.70x native) default */
}

static int load_saved_aa_mode(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kSims2PrefAaMode]) {
        NSInteger v = [ud integerForKey:kSims2PrefAaMode];
        if (v == 0 || v == 1 || v == 2 || v == 4) return (int)v;
        return 0;
    }
    NSInteger legacy = [ud integerForKey:kSims2PrefMsaa];
    if (legacy == 2 || legacy == 4) return (int)legacy;
    return 0; /* Off default */
}

static int load_saved_ui_scale_mode(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    return [ud integerForKey:kSims2PrefUiScale] ? 1 : 0; /* 0=Normal default, 1=Large */
}

static int res_scale_to_pct(double resScale) {
    CGFloat nativeScale = [UIScreen mainScreen].nativeScale;
    if (nativeScale <= 0.0) nativeScale = 2.0;
    if (resScale <= 0.0) return 100;
    CGFloat clamped = MIN((CGFloat)resScale, nativeScale);
    int pct = (int)lround((clamped / nativeScale) * 100.0);
    if (pct < 25) pct = 25;
    if (pct > 100) pct = 100;
    return pct;
}

static int load_effective_render_pct(void) {
    int mode = load_saved_upscaling_mode();
    if (mode > 0) return s2_ios_metalfx_mode_pct(mode);
    return res_scale_to_pct(load_saved_res_scale());
}

/* Cap runtime shader/blob cache disk footprint so long sessions never bloat device storage. */
static void trim_shader_cache_if_needed(NSString *dirPath, unsigned long long maxBytes) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *root = [NSURL fileURLWithPath:dirPath isDirectory:YES];
        NSArray<NSURLResourceKey> *keys = @[NSURLIsRegularFileKey, NSURLFileSizeKey, NSURLContentModificationDateKey];
        NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:root
                                      includingPropertiesForKeys:keys
                                                         options:NSDirectoryEnumerationSkipsHiddenFiles
                                                    errorHandler:nil];
        NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
        unsigned long long total = 0;
        for (NSURL *url in en) {
            NSNumber *isReg = nil, *sizeNum = nil;
            NSDate *mtime = nil;
            [url getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil];
            if (!isReg.boolValue) continue;
            [url getResourceValue:&sizeNum forKey:NSURLFileSizeKey error:nil];
            [url getResourceValue:&mtime forKey:NSURLContentModificationDateKey error:nil];
            unsigned long long sz = sizeNum.unsignedLongLongValue;
            total += sz;
            [files addObject:@{ @"url": url, @"size": @(sz), @"date": mtime ?: [NSDate distantPast] }];
        }
        if (total <= maxBytes) return;
        [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"date"] compare:b[@"date"]];
        }];
        unsigned long long target = (maxBytes * 3ULL) / 4ULL;
        for (NSDictionary *item in files) {
            if (total <= target) break;
            if ([fm removeItemAtURL:item[@"url"] error:nil]) {
                unsigned long long sz = [item[@"size"] unsignedLongLongValue];
                total = (total > sz) ? (total - sz) : 0;
            }
        }
    }
}

static void ilog(const char *fmt, ...) {
    if (!g_input_log) return;
    va_list ap; va_start(ap, fmt);
    vfprintf(g_input_log, fmt, ap);
    fprintf(g_input_log, "\n");
    fflush(g_input_log);
    va_end(ap);
}

int ios_window_width(void *window) { (void)window; return g_win_w; }
int ios_window_height(void *window) { (void)window; return g_win_h; }
uint64_t void_android_preview_idle_ns(void) {
    uint64_t state = atomic_load_explicit(&g_preview_touch_state, memory_order_acquire);
    if (!state) return UINT64_MAX;
    if (state & 1u) return 0;
    uint64_t now = void_monotonic_ns();
    return now >= state ? now - state : 0;
}
uint64_t void_audio_pause_state(void) { return atomic_load_explicit(&g_audio_pause_state, memory_order_acquire); }
void void_android_gpu_strings(const char *r, const char *v) { void_log("[ios-gpu] %s | %s", r ? r : "", v ? v : ""); }
void *void_android_window_current(uint32_t *serial, int wait) {
    pthread_mutex_lock(&g_win_lock);
    while (wait && (!g_metal_layer || atomic_load(&g_isAppSuspended))) pthread_cond_wait(&g_win_cond, &g_win_lock);
    if (serial) *serial = g_window_serial;
    /* Suspended: no window, so the renderer drops its surface and skips every present. */
    void *w = atomic_load(&g_isAppSuspended) ? NULL : (__bridge void *)g_metal_layer;
    pthread_mutex_unlock(&g_win_lock);
    return w;
}
void *void_android_window_acquire(uint32_t *serial) { return void_android_window_current(serial, 0); }
void void_android_window_ack(uint32_t serial) { pthread_mutex_lock(&g_win_lock); g_window_acked = serial; pthread_cond_broadcast(&g_win_cond); pthread_mutex_unlock(&g_win_lock); }
void void_android_screen_size(int *w, int *h) {
    pthread_mutex_lock(&g_win_lock);
    if (w) *w = g_native_w;
    if (h) *h = g_native_h;
    pthread_mutex_unlock(&g_win_lock);
}
int void_android_display_size(int *w, int *h) { void_android_screen_size(w, h); return 1; }
static _Atomic uint64_t g_perf_frames = 0;
static double g_perf_peak_mb = 0.0;
void void_android_frame_presented(void) { atomic_fetch_add_explicit(&g_perf_frames, 1, memory_order_relaxed); }

static void start_perf_logger(NSString *baseSims) {
    NSString *perfPath = [baseSims stringByAppendingPathComponent:@"perf.log"];
    FILE *pf = fopen(perfPath.UTF8String, "w");
    if (!pf) return;
    fprintf(pf, "sec,fps,ram_mb,peak_mb,avail_mb,thermal\n");
    fflush(pf);
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    __block uint64_t sec = 0;
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
            sec += 5;
            uint64_t frames = atomic_exchange_explicit(&g_perf_frames, 0, memory_order_relaxed);
            double fps = (double)frames / 5.0;
            task_vm_info_data_t vm;
            mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
            double ram_mb = 0.0;
            if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS) {
                ram_mb = (double)vm.phys_footprint / (1024.0 * 1024.0);
            }
            if (ram_mb > g_perf_peak_mb) g_perf_peak_mb = ram_mb;
            double avail_mb = (double)os_proc_available_memory() / (1024.0 * 1024.0);
            int therm = (int)[NSProcessInfo processInfo].thermalState;
            fprintf(pf, "%llu,%.1f,%.1f,%.1f,%.1f,%d\n", (unsigned long long)sec, fps, ram_mb, g_perf_peak_mb, avail_mb, therm);
            fflush(pf);
        }
    });
    dispatch_resume(timer);
}

int void_android_game_started(void) { return atomic_load(&g_game_started); }
void void_android_renderer_failed(const char *r, int l, int rec) { void_log("[ios-render-fail] %s (%d,%d)", r ? r : "", l, rec); }
void void_android_game_exited(int code) { exit(code); }
static int ios_vk_unavail(s2r_device *d) { (void)d; s2r_fail_note("iOS uses ANGLE Metal"); return 0; }
const s2r_backend s2r_vulkan_backend = { .init = ios_vk_unavail };
void s2r_set_vk_kind(int k) { (void)k; }
void s2r_set_vk_driver(int k, const char *p) { (void)k; (void)p; }
int s2r_vk_driver(void) { return S2R_VK_SYSTEM; }
int s2r_vk_active_driver(void) { return S2R_VK_SYSTEM; }

static void *game_thread_main(void *arg) {
    (void)arg;
    @autoreleasepool {
        atomic_store(&g_game_started, 1);
        int code = void_game_main(g_game_dir, g_data_dir, g_images_dir, 0);
        void_process_exit((uint32_t)code, 0);
    }
    return NULL;
}

static void start_game_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            ios_audio_ensure_session();

            NSString *docDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            NSString *cacheBase = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
            NSString *baseSims = [docDir stringByAppendingPathComponent:@"Sims2"];

            char gameBuf[1024], dataBuf[1024], rtBuf[1024];
            if (!s2_ios_build_save_paths(docDir.UTF8String, gameBuf, sizeof gameBuf, dataBuf, sizeof dataBuf, rtBuf, sizeof rtBuf)) {
                snprintf(gameBuf, sizeof gameBuf, "%s/Sims2/game", docDir.UTF8String);
                snprintf(dataBuf, sizeof dataBuf, "%s/Sims2/userdata", docDir.UTF8String);
                snprintf(rtBuf, sizeof rtBuf, "%s/Sims2/runtime", docDir.UTF8String);
            }
            NSString *gamePath = [NSString stringWithUTF8String:gameBuf];
            NSString *dataPath = [NSString stringWithUTF8String:dataBuf];
            NSString *extRuntime = [NSString stringWithUTF8String:rtBuf];
            NSString *shaderCache = [cacheBase stringByAppendingPathComponent:@"Sims2Shaders_v5"];

            NSFileManager *fm = [NSFileManager defaultManager];
            [fm createDirectoryAtPath:gamePath withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:dataPath withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:extRuntime withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:shaderCache withIntermediateDirectories:YES attributes:nil error:nil];
            trim_shader_cache_if_needed(shaderCache, 96ULL * 1024ULL * 1024ULL);
            s2r_set_cache_dir(shaderCache.UTF8String);
            setenv("S2_PROGRAM_CACHE", "1", 1);

            int maxHz = (int)[UIScreen mainScreen].maximumFramesPerSecond;
            if (maxHz < 60) maxHz = 60;
            s2_ios_framegen_set_display_hz(maxHz);

            s2_perf_mode_t bootPerf = load_saved_perf_mode();
            s2_perf_resolved_t perfRes = s2_ios_resolve_perf_mode(
                bootPerf, load_saved_target_fps(), maxHz, current_low_power_mode(),
                current_thermal_state(), s2_ios_framegen_supported());
            s2_ios_framegen_set_active(perfRes.frame_gen_active);

            int bootUpscalingMode = load_saved_upscaling_mode();
            if (perfRes.enforce_metalfx && bootUpscalingMode == 0) {
                bootUpscalingMode = 2; /* MetalFX Quality (0.70x) to prevent heat/drain while sustaining 60 FPS */
            }
            int bootUpscaling = (bootUpscalingMode > 0) ? 1 : 0;
            int bootPct = bootUpscaling ? s2_ios_metalfx_mode_pct(bootUpscalingMode) : res_scale_to_pct(load_saved_res_scale());

            int bootAspect = load_saved_aspect_mode();
            int bootAa = bootUpscaling ? 0 : load_saved_aa_mode();
            int bootFxaa = (bootAa == 1) ? 1 : 0;
            int bootMsaa = (bootAa == 2 || bootAa == 4) ? bootAa : 0;
            int bootUiScale = load_saved_ui_scale_mode() ? 235 : 175;
            char pctBuf[16], fpsBuf[16], aspBuf[16], upBuf[16], fxaaBuf[16], msaaBuf[16], uiBuf[16];
            snprintf(pctBuf, sizeof pctBuf, "%d", bootPct);
            snprintf(fpsBuf, sizeof fpsBuf, "%d", perfRes.base_sim_fps);
            snprintf(aspBuf, sizeof aspBuf, "%d", bootAspect);
            snprintf(upBuf, sizeof upBuf, "%d", bootUpscaling);
            snprintf(fxaaBuf, sizeof fxaaBuf, "%d", bootFxaa);
            snprintf(msaaBuf, sizeof msaaBuf, "%d", bootMsaa);
            snprintf(uiBuf, sizeof uiBuf, "%d", bootUiScale);
            setenv("S2_RENDER_SCALE", pctBuf, 1);
            setenv("S2_FPS_LIMIT", fpsBuf, 1);
            setenv("S2_ASPECT_MODE", aspBuf, 1);
            setenv("S2_UPSCALER", upBuf, 1);
            setenv("S2_FXAA", fxaaBuf, 1);
            setenv("S2_MSAA", msaaBuf, 1);
            setenv("S2_UI_SCALE", uiBuf, 1);
            setenv("PORT_OPTION_ADAPTIVE_UI", "1", 1);
            setenv("PORT_OPTION_UI_FSR", "1", 1);

            /* Release mode: keep storage lean by disabling unbounded boot.log unless opt-in flag exists. */
            if ([fm fileExistsAtPath:[baseSims stringByAppendingPathComponent:@"debug_log_enable"]]) {
                NSString *bootLogPath = [baseSims stringByAppendingPathComponent:@"boot.log"];
                freopen(bootLogPath.UTF8String, "w", stderr);
                freopen(bootLogPath.UTF8String, "a", stdout);
                setvbuf(stderr, NULL, _IOLBF, 4096);
                setvbuf(stdout, NULL, _IOLBF, 4096);
            }

            g_input_log = NULL;
            if ([fm fileExistsAtPath:[baseSims stringByAppendingPathComponent:@"perf_enable"]]) start_perf_logger(baseSims);

            NSString *zipFile = [baseSims stringByAppendingPathComponent:@"game.zip"];
            NSString *zmiFile = [baseSims stringByAppendingPathComponent:@"game.zmi"];
            if (![fm fileExistsAtPath:zipFile]) {
                zipFile = [gamePath stringByAppendingPathComponent:@"game.zip"];
                zmiFile = [gamePath stringByAppendingPathComponent:@"game.zmi"];
            }
            if ([fm fileExistsAtPath:zipFile] && [fm fileExistsAtPath:zmiFile]) {
                int zfd = open(zipFile.UTF8String, O_RDONLY);
                if (zfd >= 0) {
                    char fdBuf[32];
                    snprintf(fdBuf, sizeof(fdBuf), "%d", zfd);
                    setenv("PORT_MOUNT_GAME", zmiFile.UTF8String, 1);
                    setenv("PORT_MOUNT_FD_GAME", fdBuf, 1);
                }
            }
            NSString *tsBinPath = [gamePath stringByAppendingPathComponent:@"EP9/TSBin"];
            NSString *altBinPath = [baseSims stringByAppendingPathComponent:@"EP9/TSBin"];
            NSString *resPath = extRuntime;
            if ([fm fileExistsAtPath:[extRuntime stringByAppendingPathComponent:@"Sims2EP9.exe"]]) resPath = extRuntime;
            else if ([fm fileExistsAtPath:[tsBinPath stringByAppendingPathComponent:@"Sims2EP9.exe"]]) resPath = tsBinPath;
            else if ([fm fileExistsAtPath:[altBinPath stringByAppendingPathComponent:@"Sims2EP9.exe"]]) resPath = altBinPath;
            snprintf(g_game_dir, sizeof(g_game_dir), "%s", gamePath.UTF8String);
            snprintf(g_data_dir, sizeof(g_data_dir), "%s", dataPath.UTF8String);
            snprintf(g_images_dir, sizeof(g_images_dir), "%s", resPath.UTF8String);

            static char cmdline[2048];
            snprintf(cmdline, sizeof(cmdline), "\"%s/Sims2EP9.exe\"", g_images_dir);
            void_command_line = cmdline;
            pthread_create(&g_game_thread, NULL, game_thread_main, NULL);
        }
    });
}

@interface Sims2DisplayLinkProxy : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL selector;
- (instancetype)initWithTarget:(id)target selector:(SEL)selector;
- (void)handleTick:(CADisplayLink *)link;
@end

@implementation Sims2DisplayLinkProxy
- (instancetype)initWithTarget:(id)target selector:(SEL)selector {
    if ((self = [super init])) {
        _target = target;
        _selector = selector;
    }
    return self;
}
- (void)handleTick:(CADisplayLink *)link {
    id t = self.target;
    if (!t || !self.selector) {
        [link invalidate];
        return;
    }
    if ([t respondsToSelector:self.selector]) {
        ((void (*)(id, SEL, CADisplayLink *))objc_msgSend)(t, self.selector, link);
    }
}
@end

#import "ios_metalfx.m"
#import "ios_metal_view.m"
#import "ios_virtual_cursor.m"

@interface Sims2ViewController : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIVisualEffectView *toolbarContainer;
@property (nonatomic, strong) UIStackView *toolbar;
@property (nonatomic, strong) UIButton *orbitBtn;
@property (nonatomic, strong) UIButton *cheatsBtn;
@property (nonatomic, strong) UIButton *gfxBtn;
@property (nonatomic, strong) UIButton *perfBtn;
@property (nonatomic, strong) UIButton *padBtn;
@property (nonatomic, strong) UIButton *toggleBtn;
@property (nonatomic, strong) Sims2CursorOverlayView *cursorOverlay;
@property (nonatomic, strong) Sims2TouchpadOverlayView *touchpadOverlay;
@property (nonatomic, assign) BOOL padVisible;
@property (nonatomic, assign) s2_toolbar_sm_t toolbarSM;
@property (nonatomic, assign) BOOL toolbarInitializedPos;
@property (nonatomic, strong) NSLayoutConstraint *toolbarLeftConstraint;
@property (nonatomic, strong) NSLayoutConstraint *toolbarTopConstraint;
@property (nonatomic, assign) BOOL cheatConsoleOpen;
@property (nonatomic, assign) BOOL cheatObservedFocusedText;
@property (nonatomic, assign) uint32_t cheatToggleSeq;
@property (nonatomic, assign) double currentResScale;
@property (nonatomic, assign) int currentTargetFps;
@property (nonatomic, assign) s2_perf_mode_t currentPerfMode;
@property (nonatomic, assign) int appliedDisplayFps;
@property (nonatomic, assign) int currentAspectMode;
@property (nonatomic, assign) int currentUpscalingMode;
@property (nonatomic, assign) int currentAaMode;
@property (nonatomic, assign) int currentUiScaleMode;
@property (nonatomic, strong) CADisplayLink *displayLink;
- (void)setDisplayLinkPaused:(BOOL)paused;
- (void)handleAppDidPause;
@end

@implementation Sims2ViewController
- (void)loadView {
    Sims2MetalView *mv = [[Sims2MetalView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    mv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = mv;
    g_root_vc = self;
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeTop | UIRectEdgeBottom; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { (void)a; (void)b; return YES; }

static UIColor *s2_toolbar_emerald(void) {
    return [UIColor colorWithRed:74.0/255.0 green:222.0/255.0 blue:128.0/255.0 alpha:1.0];
}

- (UIButton *)makeToolbarIconBtn:(NSString *)symbolName accessibilityLabel:(NSString *)label tag:(NSInteger)tag {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = nil;
    cfg.image = [UIImage systemImageNamed:symbolName];
    cfg.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    cfg.baseForegroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.80];
    cfg.contentInsets = NSDirectionalEdgeInsetsZero;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleFixed;
    cfg.background.backgroundColor = [UIColor clearColor];
    cfg.background.cornerRadius = 11.0;
    cfg.background.strokeWidth = 0.75;
    cfg.background.strokeColor = [UIColor clearColor];

    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    b.accessibilityLabel = label;
    b.tag = tag;
    /* Universal iOS/iPadOS HIG 44x44pt compact icon-only touch target. */
    [b.widthAnchor constraintEqualToConstant:44.0].active = YES;
    [b.heightAnchor constraintEqualToConstant:44.0].active = YES;
    return b;
}

- (void)setBtnHighlighted:(UIButton *)btn active:(BOOL)active tint:(UIColor *)tint {
    UIButtonConfiguration *cfg = [btn.configuration copy];
    if (!cfg) return;
    cfg.title = nil;
    cfg.baseForegroundColor = active ? tint : [[UIColor whiteColor] colorWithAlphaComponent:0.80];
    cfg.background.backgroundColor = active
        ? [tint colorWithAlphaComponent:0.18]
        : [UIColor clearColor];
    cfg.background.strokeColor = active
        ? [tint colorWithAlphaComponent:0.42]
        : [UIColor clearColor];
    btn.configuration = cfg;
}

- (void)updateCheatsBtnAppearance {
    [self setBtnHighlighted:self.cheatsBtn active:self.cheatConsoleOpen tint:s2_toolbar_emerald()];
}

- (void)updateOrbitBtnAppearance {
    Sims2MetalView *v = (Sims2MetalView *)self.view;
    [self setBtnHighlighted:self.orbitBtn active:v.cameraOrbitMode tint:s2_toolbar_emerald()];
}

- (void)updatePerfBtnAppearanceWithResolved:(s2_perf_resolved_t)res {
    UIButtonConfiguration *cfg = [self.perfBtn.configuration copy];
    if (!cfg) return;
    cfg.title = nil; /* Strictly icon-only: zero text labels or numbers */
    UIColor *emerald = s2_toolbar_emerald();
    if (self.currentPerfMode == S2_PERF_30_TO_60_FG) {
        if (res.frame_gen_active) {
            cfg.image = [UIImage systemImageNamed:@"sparkles"];
            cfg.baseForegroundColor = [UIColor systemCyanColor];
            cfg.background.backgroundColor = [[UIColor systemCyanColor] colorWithAlphaComponent:0.18];
            cfg.background.strokeColor = [[UIColor systemCyanColor] colorWithAlphaComponent:0.42];
            self.perfBtn.accessibilityLabel = (res.display_fps >= 100)
                ? @"Frame Generation Active: 60 to 120 FPS"
                : @"Frame Generation Active: 30 to 60 FPS";
        } else {
            cfg.image = [UIImage systemImageNamed:@"flame"];
            cfg.baseForegroundColor = [UIColor systemOrangeColor];
            cfg.background.backgroundColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.20];
            cfg.background.strokeColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.45];
            self.perfBtn.accessibilityLabel = @"Frame Generation Bypassed for Power or Thermal";
        }
    } else if (self.currentPerfMode == S2_PERF_30_ECO) {
        cfg.image = [UIImage systemImageNamed:@"leaf.fill"];
        cfg.baseForegroundColor = emerald;
        cfg.background.backgroundColor = [emerald colorWithAlphaComponent:0.18];
        cfg.background.strokeColor = [emerald colorWithAlphaComponent:0.42];
        self.perfBtn.accessibilityLabel = @"Eco Battery Saver Mode";
    } else {
        cfg.image = [UIImage systemImageNamed:@"bolt"];
        cfg.baseForegroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.80];
        cfg.background.backgroundColor = [UIColor clearColor];
        cfg.background.strokeColor = [UIColor clearColor];
        self.perfBtn.accessibilityLabel = @"Native Performance Mode";
    }
    self.perfBtn.configuration = cfg;
}

- (int)displayMaxHz {
    NSInteger hz = [UIScreen mainScreen].maximumFramesPerSecond;
    return (hz >= 100) ? 120 : 60;
}

- (void)applyPerformanceMode {
    int maxHz = [self displayMaxHz];
    s2_ios_framegen_set_display_hz(maxHz);
    s2_perf_resolved_t res = s2_ios_resolve_perf_mode(
        self.currentPerfMode, self.currentTargetFps, maxHz,
        current_low_power_mode(), current_thermal_state(),
        s2_ios_framegen_supported());
    if (res.enforce_metalfx && self.currentUpscalingMode == 0) {
        /* Keep MetalFX Spatial Upscaling active to prevent overheating & battery drain at 60 FPS. */
        self.currentUpscalingMode = 2;
        [[NSUserDefaults standardUserDefaults] setInteger:2 forKey:kSims2PrefUpscalingMode];
        [[NSUserDefaults standardUserDefaults] setInteger:1 forKey:kSims2PrefUpscaling];
        s2_ios_set_upscaler(1);
        s2_ios_set_fxaa(0);
        s2_ios_set_msaa(0);
        [(Sims2MetalView *)self.view applyRenderScalePct:s2_ios_metalfx_mode_pct(2)];
    }
    s2_ios_set_fps_limit(res.base_sim_fps);
    s2_ios_framegen_set_active(res.frame_gen_active);
    [self applyDisplayLinkFrameRate:res.display_fps];
    [self updatePerfBtnAppearanceWithResolved:res];
    if (self.gfxBtn) self.gfxBtn.menu = [self buildGfxMenu];
    void_log("[perf] mode=%d maxHz=%d base=%d display=%d fg=%d mfx=%d bypass=%d",
             (int)self.currentPerfMode, maxHz, res.base_sim_fps, res.display_fps,
             res.frame_gen_active, res.enforce_metalfx, res.bypassed_for_power);
}

- (void)onThermalOrPowerStateChanged:(NSNotification *)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self applyPerformanceMode];
    });
}

- (void)updatePadStickBtnAppearances {
    [self setBtnHighlighted:self.padBtn active:self.padVisible tint:s2_toolbar_emerald()];
}

- (void)syncCursorOverlay {
    if (!self.cursorOverlay) return;
    Sims2MetalView *mv = (Sims2MetalView *)self.view;
    if ([mv isKindOfClass:[Sims2MetalView class]]) {
        [self.cursorOverlay updateForGameView:mv holdActive:mv.virtualHoldLeftDown];
        if (self.padVisible) {
            [self.touchpadOverlay updateHoldingObjectState:[mv isHoldingAnyObject]];
        }
    }
}

- (void)updateCursorOverlayVisibility {
    BOOL show = self.padVisible;
    self.cursorOverlay.hidden = !show;
    if (show) {
        self.cursorOverlay.lastViewPt = CGPointMake(-1, -1);
        [self syncCursorOverlay];
    }
}

- (void)stopAllVirtualControlsForReset {
    [self.touchpadOverlay cancelPendingClicksAndTouches];
    Sims2MetalView *mv = (Sims2MetalView *)self.view;
    if ([mv isKindOfClass:[Sims2MetalView class]]) {
        [mv releaseVirtualHoldIfNeeded];
    }
    [self syncCursorOverlay];
}

- (void)setTouchpadVisible:(BOOL)visible {
    self.padVisible = visible;
    self.touchpadOverlay.hidden = !visible;
    Sims2MetalView *mv = (Sims2MetalView *)self.view;
    BOOL isMetal = [mv isKindOfClass:[Sims2MetalView class]];
    if (isMetal) {
        mv.touchpadModeActive = visible;
    }
    if (visible) {
        if (isMetal) [mv resetTouchState];
        self.touchpadOverlay.frame = self.view.bounds;
        [self.touchpadOverlay flashZoneGuides];
        if (isMetal) [self.touchpadOverlay updateHoldingObjectState:[mv isHoldingAnyObject]];
    } else {
        [self.touchpadOverlay cancelPendingClicksAndTouches];
        [self.touchpadOverlay updateHoldingObjectState:NO];
        if (isMetal) [mv releaseVirtualHoldIfNeeded];
    }
    [self updatePadStickBtnAppearances];
    [self updateCursorOverlayVisibility];
}

- (void)onDisplayLinkTick:(CADisplayLink *)dl {
    (void)dl;
    @autoreleasepool {
        uint64_t now = void_monotonic_ns();
        if (s2_toolbar_sm_tick(&self->_toolbarSM, now)) {
            [self applyToolbarCollapsedStateAnimated:YES];
        }
        if (self.padVisible) {
            [self syncCursorOverlay];
        }
        if (!void_android_game_started()) return;
        if ([self.view isKindOfClass:[Sims2MetalView class]]) [(Sims2MetalView *)self.view syncInventoryBuyLikeMode];
        int maxHz = [self displayMaxHz];
        s2_perf_resolved_t res = s2_ios_resolve_perf_mode(
            self.currentPerfMode, self.currentTargetFps, maxHz,
            current_low_power_mode(), current_thermal_state(),
            s2_ios_framegen_supported());
        int eff = res.display_fps;
        if (eff <= 0) eff = 60;
        if (eff != self.appliedDisplayFps) {
            [self applyDisplayLinkFrameRate:eff];
        }
    }
}

- (void)applyDisplayLinkFrameRate:(int)fps {
    if (!self.displayLink) return;
    self.appliedDisplayFps = fps;
    NSInteger maxHz = [UIScreen mainScreen].maximumFramesPerSecond;
    if (maxHz < 60) maxHz = 60;
    float pref = (float)MIN(fps, (int)maxHz);
    float maxR = pref;
    float minR = (fps <= 30) ? 30.0f : ((fps >= 120 && maxHz >= 120) ? 80.0f : MIN(60.0f, pref));
    self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(minR, maxR, pref);
}

- (void)setDisplayLinkPaused:(BOOL)paused {
    self.displayLink.paused = paused;
}

- (void)handleAppDidPause {
    [self stopAllVirtualControlsForReset];
    Sims2MetalView *v = (Sims2MetalView *)self.view;
    if ([v isKindOfClass:[Sims2MetalView class]]) {
        [v resetTouchState];
    }
    [self setDisplayLinkPaused:YES];
}

- (void)noteToolbarActivity {
    s2_toolbar_sm_user_action(&self->_toolbarSM, void_monotonic_ns());
}

- (void)handleCanvasOutsideTap {
    if (s2_toolbar_sm_outside_tap(&self->_toolbarSM)) {
        [self applyToolbarCollapsedStateAnimated:YES];
    }
}

- (void)selectPerfMode:(s2_perf_mode_t)mode {
    [self noteToolbarActivity];
    self.currentPerfMode = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:(NSInteger)mode forKey:kSims2PrefPerfMode];
    [self applyPerformanceMode];
}

- (void)selectResolutionScale:(double)resScale {
    [self noteToolbarActivity];
    if (self.currentUpscalingMode > 0) return; /* Locked to Auto (MetalFX) while MetalFX is active */
    self.currentResScale = resScale;
    [[NSUserDefaults standardUserDefaults] setDouble:resScale forKey:kSims2PrefResScale];
    Sims2MetalView *v = (Sims2MetalView *)self.view;
    int pct = res_scale_to_pct(resScale);
    [v applyRenderScalePct:pct];
    self.gfxBtn.menu = [self buildGfxMenu];
    ilog("[hud] resolution scale=%.2f (pct=%d)", resScale, pct);
}

- (void)selectTargetFps:(int)fps {
    [self noteToolbarActivity];
    self.currentTargetFps = fps;
    [[NSUserDefaults standardUserDefaults] setInteger:fps forKey:kSims2PrefTargetFps];
    [self applyPerformanceMode];
    ilog("[hud] target fps=%d", fps);
}

- (void)selectAspectMode:(int)mode {
    [self noteToolbarActivity];
    self.currentAspectMode = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:kSims2PrefAspectMode];
    s2_ios_set_aspect_mode(mode);
    self.gfxBtn.menu = [self buildGfxMenu];
    ilog("[hud] aspect mode=%d", mode);
}

- (void)selectUpscalingMode:(int)mode {
    [self noteToolbarActivity];
    int clean = (mode >= 0 && mode <= 5) ? mode : 2;
    self.currentUpscalingMode = clean;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:clean forKey:kSims2PrefUpscalingMode];
    [ud setInteger:(clean > 0 ? 1 : 0) forKey:kSims2PrefUpscaling];

    Sims2MetalView *v = (Sims2MetalView *)self.view;
    if (clean > 0) {
        int pct = s2_ios_metalfx_mode_pct(clean);
        s2_ios_set_upscaler(1);
        s2_ios_set_fxaa(0);
        s2_ios_set_msaa(0);
        [v applyRenderScalePct:pct];
        ilog("[hud] upscaling_mode=%d (MetalFX pct=%d%%, AA locked Off)", clean, pct);
    } else {
        int pct = res_scale_to_pct(self.currentResScale);
        s2_ios_set_upscaler(0);
        [v applyRenderScalePct:pct];
        s2_ios_set_fxaa(self.currentAaMode == 1 ? 1 : 0);
        s2_ios_set_msaa((self.currentAaMode == 2 || self.currentAaMode == 4) ? self.currentAaMode : 0);
        ilog("[hud] upscaling_mode=0 (Off, manualPct=%d%%, aa_mode=%d)", pct, self.currentAaMode);
    }
    self.gfxBtn.menu = [self buildGfxMenu];
}

- (void)selectAaMode:(int)mode {
    [self noteToolbarActivity];
    if (self.currentUpscalingMode > 0) return; /* Locked Off while MetalFX is active */
    int clean = (mode == 1 || mode == 2 || mode == 4) ? mode : 0;
    self.currentAaMode = clean;
    [[NSUserDefaults standardUserDefaults] setInteger:clean forKey:kSims2PrefAaMode];
    s2_ios_set_fxaa(clean == 1 ? 1 : 0);
    s2_ios_set_msaa((clean == 2 || clean == 4) ? clean : 0);
    self.gfxBtn.menu = [self buildGfxMenu];
    ilog("[hud] aa_mode=%d", clean);
}

- (void)selectUiScaleMode:(int)mode {
    [self noteToolbarActivity];
    int clean = mode ? 1 : 0;
    self.currentUiScaleMode = clean;
    [[NSUserDefaults standardUserDefaults] setInteger:clean forKey:kSims2PrefUiScale];
    s2_ios_set_ui_scale_mode(clean);
    self.gfxBtn.menu = [self buildGfxMenu];
    ilog("[hud] ui_scale_mode=%d", clean);
}

- (UIMenu *)buildGfxMenu {
    __weak typeof(self) weakSelf = self;
    BOOL mfxActive = (self.currentUpscalingMode > 0);
    BOOL isPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
    NSString *fgTitle = ([self displayMaxHz] >= 120) ? @"FG 60→120 (MetalFX)" : @"FG 30→60 (MetalFX)";

    NSArray<NSDictionary *> *perfPresets = @[
        @{ @"title": @"Native FPS", @"val": @(S2_PERF_60_NATIVE) },
        @{ @"title": fgTitle,       @"val": @(S2_PERF_30_TO_60_FG) },
        @{ @"title": @"Eco 30",     @"val": @(S2_PERF_30_ECO) },
    ];
    NSMutableArray<UIAction *> *perfActions = [NSMutableArray array];
    for (NSDictionary *p in perfPresets) {
        s2_perf_mode_t val = (s2_perf_mode_t)[p[@"val"] intValue];
        UIAction *act = [UIAction actionWithTitle:p[@"title"] image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
            [weakSelf selectPerfMode:val];
        }];
        act.state = (self.currentPerfMode == val) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [perfActions addObject:act];
    }
    UIMenu *perfMenu = [UIMenu menuWithTitle:(self.currentPerfMode == S2_PERF_60_NATIVE ? @"Native" : (self.currentPerfMode == S2_PERF_30_TO_60_FG ? @"FG" : @"Eco"))
                                       image:[UIImage systemImageNamed:@"bolt.fill"]
                                  identifier:nil
                                     options:0
                                    children:perfActions];

    NSArray<NSDictionary *> *aspectPresets = @[
        @{ @"title": isPad ? @"Full iPad" : @"Full Screen", @"val": @0 },
        @{ @"title": @"4:3",                                @"val": @1 },
        @{ @"title": @"16:9",                               @"val": @2 },
    ];
    NSMutableArray<UIAction *> *aspectActions = [NSMutableArray array];
    for (NSDictionary *p in aspectPresets) {
        int val = [p[@"val"] intValue];
        UIAction *act = [UIAction actionWithTitle:p[@"title"] image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
            [weakSelf selectAspectMode:val];
        }];
        act.state = (self.currentAspectMode == val) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [aspectActions addObject:act];
    }
    NSString *aspectLabel = (self.currentAspectMode == 1) ? @"4:3" : ((self.currentAspectMode == 2) ? @"16:9" : (isPad ? @"Full" : @"Full"));
    UIMenu *aspectMenu = [UIMenu menuWithTitle:aspectLabel
                                         image:[UIImage systemImageNamed:@"aspectratio.fill"]
                                    identifier:nil
                                       options:0
                                      children:aspectActions];

    NSArray<NSDictionary *> *upscalePresets = @[
        @{ @"title": @"Off",                    @"val": @0 },
        @{ @"title": @"Ultra Quality (75%)",    @"val": @1 },
        @{ @"title": @"Quality (70%)",          @"val": @2 },
        @{ @"title": @"Balanced (65%)",         @"val": @3 },
        @{ @"title": @"Performance (55%)",      @"val": @4 },
        @{ @"title": @"Ultra Perf (45%)",       @"val": @5 },
    ];
    NSMutableArray<UIAction *> *upscaleActions = [NSMutableArray array];
    NSString *upscaleVal = @"Off";
    for (NSDictionary *p in upscalePresets) {
        int val = [p[@"val"] intValue];
        if (self.currentUpscalingMode == val) {
            upscaleVal = (val == 0) ? @"Off" : ((val == 1) ? @"75%" : ((val == 2) ? @"70%" : ((val == 3) ? @"65%" : ((val == 4) ? @"55%" : @"45%"))));
        }
        UIAction *act = [UIAction actionWithTitle:p[@"title"] image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
            [weakSelf selectUpscalingMode:val];
        }];
        act.state = (self.currentUpscalingMode == val) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [upscaleActions addObject:act];
    }
    UIMenu *upscaleMenu = [UIMenu menuWithTitle:upscaleVal
                                          image:[UIImage systemImageNamed:@"sparkles"]
                                     identifier:nil
                                        options:0
                                       children:upscaleActions];

    NSMutableArray<UIAction *> *resActions = [NSMutableArray array];
    NSString *resVal = mfxActive ? @"Auto" : @"Native";
    if (mfxActive) {
        UIAction *autoAct = [UIAction actionWithTitle:@"Auto (MetalFX)" image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
        }];
        autoAct.state = UIMenuElementStateOn;
        autoAct.attributes = UIMenuElementAttributesDisabled;
        [resActions addObject:autoAct];
    } else {
        NSArray<NSDictionary *> *resPresets = @[
            @{ @"title": @"1.0x",   @"val": @(1.0) },
            @{ @"title": @"1.25x",  @"val": @(1.25) },
            @{ @"title": @"1.5x",   @"val": @(1.5) },
            @{ @"title": @"Native", @"val": @(0.0) },
        ];
        for (NSDictionary *p in resPresets) {
            double val = [p[@"val"] doubleValue];
            BOOL selected = (val <= 0.0 && self.currentResScale <= 0.0) ||
                            (val > 0.0 && fabs(self.currentResScale - val) < 0.05);
            if (selected) resVal = p[@"title"];
            UIAction *act = [UIAction actionWithTitle:p[@"title"] image:nil identifier:nil handler:^(__kindof UIAction *action) {
                (void)action;
                [weakSelf selectResolutionScale:val];
            }];
            act.state = selected ? UIMenuElementStateOn : UIMenuElementStateOff;
            [resActions addObject:act];
        }
    }
    UIMenu *resMenu = [UIMenu menuWithTitle:resVal
                                      image:[UIImage systemImageNamed:@"viewfinder"]
                                 identifier:nil
                                    options:0
                                   children:resActions];

    NSArray<NSDictionary *> *aaPresets = @[
        @{ @"title": @"Off",     @"val": @0 },
        @{ @"title": @"FXAA",    @"val": @1 },
        @{ @"title": @"2x MSAA", @"val": @2 },
        @{ @"title": @"4x MSAA", @"val": @4 },
    ];
    NSMutableArray<UIAction *> *aaActions = [NSMutableArray array];
    NSString *aaVal = @"Off";
    for (NSDictionary *p in aaPresets) {
        int val = [p[@"val"] intValue];
        if (!mfxActive && self.currentAaMode == val) aaVal = p[@"title"];
        UIAction *act = [UIAction actionWithTitle:p[@"title"] image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
            [weakSelf selectAaMode:val];
        }];
        if (mfxActive) {
            act.state = (val == 0) ? UIMenuElementStateOn : UIMenuElementStateOff;
            act.attributes = UIMenuElementAttributesDisabled;
        } else {
            act.state = (self.currentAaMode == val) ? UIMenuElementStateOn : UIMenuElementStateOff;
        }
        [aaActions addObject:act];
    }
    UIMenu *aaMenu = [UIMenu menuWithTitle:aaVal
                                     image:[UIImage systemImageNamed:@"square.split.2x2.fill"]
                                identifier:nil
                                   options:0
                                  children:aaActions];

    NSArray<NSDictionary *> *uiScalePresets = @[
        @{ @"title": @"Normal", @"val": @0 },
        @{ @"title": @"Large",  @"val": @1 },
    ];
    NSMutableArray<UIAction *> *uiScaleActions = [NSMutableArray array];
    for (NSDictionary *p in uiScalePresets) {
        int val = [p[@"val"] intValue];
        UIAction *act = [UIAction actionWithTitle:p[@"title"] image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
            [weakSelf selectUiScaleMode:val];
        }];
        act.state = (self.currentUiScaleMode == val) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [uiScaleActions addObject:act];
    }
    UIMenu *uiScaleMenu = [UIMenu menuWithTitle:(self.currentUiScaleMode ? @"Large" : @"Normal")
                                          image:[UIImage systemImageNamed:@"textformat.size"]
                                     identifier:nil
                                        options:0
                                       children:uiScaleActions];

    NSInteger maxHz = [UIScreen mainScreen].maximumFramesPerSecond;
    NSArray<NSNumber *> *fpsPresets = @[@30, @60, @120];
    NSMutableArray<UIAction *> *fpsActions = [NSMutableArray array];
    for (NSNumber *n in fpsPresets) {
        int fps = n.intValue;
        NSString *label = (fps == 120 && maxHz < 120)
            ? [NSString stringWithFormat:@"%d FPS (Display %ldHz)", fps, (long)maxHz]
            : [NSString stringWithFormat:@"%d FPS", fps];
        UIAction *act = [UIAction actionWithTitle:label image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
            [weakSelf selectTargetFps:fps];
        }];
        act.state = (self.currentTargetFps == fps) ? UIMenuElementStateOn : UIMenuElementStateOff;
        if (self.currentPerfMode != S2_PERF_60_NATIVE) {
            act.attributes = UIMenuElementAttributesDisabled;
        }
        [fpsActions addObject:act];
    }
    UIMenu *fpsMenu = [UIMenu menuWithTitle:[NSString stringWithFormat:@"%d", self.currentTargetFps]
                                      image:[UIImage systemImageNamed:@"gauge.with.dots.needle.67percent"]
                                 identifier:nil
                                    options:0
                                   children:fpsActions];

    Sims2MetalView *mvForMenu = [self.view isKindOfClass:[Sims2MetalView class]] ? (Sims2MetalView *)self.view : nil;
    BOOL cheatsOn = mvForMenu ? mvForMenu.testingCheatsEnabled : [[NSUserDefaults standardUserDefaults] boolForKey:@"s2_ios_testing_cheats_v1"];
    UIAction *shiftToggle = [UIAction actionWithTitle:@"Shift (Testing Cheats)"
                                                image:[UIImage systemImageNamed:@"shift"]
                                           identifier:nil
                                              handler:^(__kindof UIAction *action) {
        (void)action;
        Sims2ViewController *ss = weakSelf;
        if (!ss || ![ss.view isKindOfClass:[Sims2MetalView class]]) return;
        Sims2MetalView *mv = (Sims2MetalView *)ss.view;
        BOOL next = !mv.testingCheatsEnabled;
        mv.testingCheatsEnabled = next;
        [[NSUserDefaults standardUserDefaults] setBool:next forKey:@"s2_ios_testing_cheats_v1"];
        if (mv.onTestingCheatsChanged) mv.onTestingCheatsChanged(next);
        ss.gfxBtn.menu = [ss buildGfxMenu];
    }];
    shiftToggle.state = cheatsOn ? UIMenuElementStateOn : UIMenuElementStateOff;

    return [UIMenu menuWithTitle:@"" children:@[perfMenu, upscaleMenu, resMenu, aaMenu, fpsMenu, aspectMenu, uiScaleMenu, shiftToggle]];
}

- (void)updateToggleBtnAppearance {
    UIButtonConfiguration *cfg = [self.toggleBtn.configuration copy];
    if (!cfg) return;
    BOOL collapsed = (self->_toolbarSM.collapsed != 0);
    UIColor *emerald = s2_toolbar_emerald();
    cfg.title = nil;
    cfg.image = [UIImage systemImageNamed:@"rhombus.fill"];
    cfg.baseForegroundColor = emerald;
    cfg.background.backgroundColor = collapsed
        ? [UIColor clearColor]
        : [emerald colorWithAlphaComponent:0.18];
    cfg.background.strokeColor = collapsed
        ? [UIColor clearColor]
        : [emerald colorWithAlphaComponent:0.42];
    self.toggleBtn.configuration = cfg;
    self.toggleBtn.accessibilityLabel = collapsed ? @"Show Toolbar" : @"Hide Toolbar";
}

- (void)applyToolbarCollapsedStateAnimated:(BOOL)animated {
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    CGFloat margin = 8.0;
    BOOL collapsing = (self->_toolbarSM.collapsed != 0);
    [self.view layoutIfNeeded];
    CGFloat curX = self.toolbarLeftConstraint.constant;
    CGFloat curY = self.toolbarTopConstraint.constant;
    CGSize curSize = self.toolbarContainer.bounds.size;
    CGFloat curMidX = curX + curSize.width * 0.5;
    BOOL snapRight = (safe.size.width > 0.0) && (curMidX > safe.size.width * 0.5);

    if (!collapsing) {
        [self.toolbar removeArrangedSubview:self.toggleBtn];
        if (snapRight) {
            [self.toolbar addArrangedSubview:self.toggleBtn];
        } else {
            [self.toolbar insertArrangedSubview:self.toggleBtn atIndex:0];
        }
    }
    for (UIView *sub in self.toolbar.arrangedSubviews) {
        if (sub != self.toggleBtn) sub.hidden = collapsing;
    }
    [self updateToggleBtnAppearance];

    CGSize targetSize = [self.toolbarContainer systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    if (targetSize.width <= 0 || targetSize.height <= 0) {
        targetSize = collapsing ? self.toggleBtn.bounds.size : curSize;
    }
    if (safe.size.width > 0 && safe.size.height > 0) {
        CGFloat maxX = MAX(margin, safe.size.width - targetSize.width - margin);
        CGFloat maxY = MAX(margin, safe.size.height - targetSize.height - margin);
        CGFloat targetX;
        if (collapsing) {
            targetX = snapRight ? maxX : margin;
        } else if (snapRight) {
            CGFloat rightEdge = curX + curSize.width;
            targetX = rightEdge - targetSize.width;
        } else {
            targetX = curX;
        }
        if (targetX < margin) targetX = margin;
        if (targetX > maxX) targetX = maxX;
        CGFloat targetY = curY;
        if (targetY < margin) targetY = margin;
        if (targetY > maxY) targetY = maxY;
        self.toolbarLeftConstraint.constant = targetX;
        self.toolbarTopConstraint.constant = targetY;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:targetX forKey:kSims2PrefToolbarOriginX];
        [ud setDouble:targetY forKey:kSims2PrefToolbarOriginY];
    }

    if (animated) {
        [UIView animateWithDuration:0.25
                              delay:0.0
                            options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState)
                         animations:^{
                             [self.view layoutIfNeeded];
                         }
                         completion:nil];
    } else {
        [self.view layoutIfNeeded];
    }
}

- (void)clampToolbarPosition {
    if (!self.toolbarContainer || !self.toolbarLeftConstraint || !self.toolbarTopConstraint) return;
    CGRect safe = self.view.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0 || safe.size.height <= 0) return;
    self.toolbar.spacing = (safe.size.width < 760.0) ? 2.0 : 5.0;
    CGSize tb = [self.toolbarContainer systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    if (tb.width <= 0 || tb.height <= 0) tb = self.toolbarContainer.bounds.size;
    CGFloat margin = 8.0;
    if (!self.toolbarInitializedPos) {
        self.toolbarInitializedPos = YES;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if (![ud objectForKey:kSims2PrefToolbarOriginX]) {
            /* Default hidden pill tucked cleanly at top-right safe-area margin. */
            self.toolbarLeftConstraint.constant = MAX(margin, safe.size.width - tb.width - margin);
        }
        if (![ud objectForKey:kSims2PrefToolbarOriginY]) {
            self.toolbarTopConstraint.constant = margin;
        }
    }
    CGFloat minX = margin;
    CGFloat maxX = MAX(margin, safe.size.width - tb.width - margin);
    CGFloat minY = margin;
    CGFloat maxY = MAX(margin, safe.size.height - tb.height - margin);
    CGFloat x = self.toolbarLeftConstraint.constant;
    CGFloat y = self.toolbarTopConstraint.constant;
    if (x < minX) x = minX;
    if (x > maxX) x = maxX;
    if (y < minY) y = minY;
    if (y > maxY) y = maxY;
    self.toolbarLeftConstraint.constant = x;
    self.toolbarTopConstraint.constant = y;
}

- (void)onToolbarPan:(UIPanGestureRecognizer *)gr {
    if (!self.toolbarLeftConstraint || !self.toolbarTopConstraint) return;
    [self noteToolbarActivity];
    if (gr.state == UIGestureRecognizerStateBegan || gr.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [gr translationInView:self.view];
        [gr setTranslation:CGPointZero inView:self.view];
        self.toolbarLeftConstraint.constant += t.x;
        self.toolbarTopConstraint.constant += t.y;
        [self clampToolbarPosition];
        [self.view layoutIfNeeded];
    } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        [self clampToolbarPosition];
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:self.toolbarLeftConstraint.constant forKey:kSims2PrefToolbarOriginX];
        [ud setDouble:self.toolbarTopConstraint.constant forKey:kSims2PrefToolbarOriginY];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.currentResScale = load_saved_res_scale();
    self.currentTargetFps = load_saved_target_fps();
    self.currentPerfMode = load_saved_perf_mode();
    self.currentAspectMode = load_saved_aspect_mode();
    self.currentUpscalingMode = load_saved_upscaling_mode();
    self.currentAaMode = load_saved_aa_mode();
    self.currentUiScaleMode = load_saved_ui_scale_mode();
    s2_toolbar_sm_init(&self->_toolbarSM); /* Collapsed / hidden by default on launch */
    self.toolbarInitializedPos = NO;

    /* Purely icon-only 44x44pt SF Symbol toolbar buttons (zero text labels or numbers). */
    self.toggleBtn = [self makeToolbarIconBtn:@"rhombus.fill" accessibilityLabel:@"Show Toolbar" tag:8];
    [self.toggleBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    [self updateToggleBtnAppearance];

    self.cheatsBtn = [self makeToolbarIconBtn:@"terminal" accessibilityLabel:@"Cheats" tag:10];
    [self.cheatsBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];

    self.perfBtn = [self makeToolbarIconBtn:@"bolt" accessibilityLabel:@"Performance Mode" tag:12];
    [self.perfBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];

    self.gfxBtn = [self makeToolbarIconBtn:@"slider.horizontal.3" accessibilityLabel:@"Graphics Settings" tag:11];
    self.gfxBtn.showsMenuAsPrimaryAction = YES;
    self.gfxBtn.menu = [self buildGfxMenu];

    self.orbitBtn = [self makeToolbarIconBtn:@"video" accessibilityLabel:@"Camera Orbit" tag:9];
    [self.orbitBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];

    self.padBtn = [self makeToolbarIconBtn:@"rectangle.split.2x1" accessibilityLabel:@"Pad" tag:13];
    [self.padBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];

    UIButton *wallsBtn = [self makeToolbarIconBtn:@"square.stack.3d.up.fill" accessibilityLabel:@"Walls Mode" tag:1];
    [wallsBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    UIButton *rotBtn = [self makeToolbarIconBtn:@"rotate.right.fill" accessibilityLabel:@"Rotate Object" tag:2];
    [rotBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    UIButton *pauseBtn = [self makeToolbarIconBtn:@"pause.fill" accessibilityLabel:@"Pause Simulation" tag:3];
    [pauseBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    UIButton *spd1Btn = [self makeToolbarIconBtn:@"play.fill" accessibilityLabel:@"Normal Speed" tag:4];
    [spd1Btn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    UIButton *spd2Btn = [self makeToolbarIconBtn:@"forward.fill" accessibilityLabel:@"Fast Speed" tag:5];
    [spd2Btn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    UIButton *spd3Btn = [self makeToolbarIconBtn:@"forward.end.fill" accessibilityLabel:@"Ultra Speed" tag:6];
    [spd3Btn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    UIButton *kbBtn = [self makeToolbarIconBtn:@"keyboard" accessibilityLabel:@"Virtual Keyboard" tag:7];
    [kbBtn addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];

    NSArray *items = @[
        self.toggleBtn,
        self.padBtn,
        self.orbitBtn,
        self.cheatsBtn,
        kbBtn,
        self.perfBtn,
        self.gfxBtn,
    ];
    for (UIView *sub in items) {
        if (sub != self.toggleBtn) sub.hidden = YES; /* Hidden by default on launch */
    }
    self.toolbar = [[UIStackView alloc] initWithArrangedSubviews:items];
    self.toolbar.axis = UILayoutConstraintAxisHorizontal;
    self.toolbar.alignment = UIStackViewAlignmentCenter;
    self.toolbar.spacing = 4.0;
    self.toolbar.translatesAutoresizingMaskIntoConstraints = NO;

    self.toolbarContainer = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    self.toolbarContainer.translatesAutoresizingMaskIntoConstraints = NO;
    self.toolbarContainer.layer.cornerRadius = 16.0;
    self.toolbarContainer.layer.masksToBounds = YES;
    self.toolbarContainer.layer.borderWidth = 0.75;
    self.toolbarContainer.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16].CGColor;
    [self.toolbarContainer.contentView addSubview:self.toolbar];
    [self.view addSubview:self.toolbarContainer];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat savedX = [ud objectForKey:kSims2PrefToolbarOriginX] ? (CGFloat)[ud doubleForKey:kSims2PrefToolbarOriginX] : 8.0;
    CGFloat savedY = [ud objectForKey:kSims2PrefToolbarOriginY] ? (CGFloat)[ud doubleForKey:kSims2PrefToolbarOriginY] : 8.0;

    self.toolbarLeftConstraint = [self.toolbarContainer.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:savedX];
    self.toolbarTopConstraint = [self.toolbarContainer.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:savedY];

    [NSLayoutConstraint activateConstraints:@[
        [self.toolbar.topAnchor constraintEqualToAnchor:self.toolbarContainer.contentView.topAnchor constant:4.0],
        [self.toolbar.bottomAnchor constraintEqualToAnchor:self.toolbarContainer.contentView.bottomAnchor constant:-4.0],
        [self.toolbar.leadingAnchor constraintEqualToAnchor:self.toolbarContainer.contentView.leadingAnchor constant:4.0],
        [self.toolbar.trailingAnchor constraintEqualToAnchor:self.toolbarContainer.contentView.trailingAnchor constant:-4.0],
        self.toolbarLeftConstraint,
        self.toolbarTopConstraint,
    ]];

    UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onToolbarPan:)];
    drag.cancelsTouchesInView = YES;
    drag.delaysTouchesBegan = NO;
    drag.maximumNumberOfTouches = 1;
    [self.toolbarContainer addGestureRecognizer:drag];

    __weak typeof(self) weakSelf = self;
    Sims2MetalView *mv = (Sims2MetalView *)self.view;
    mv.testingCheatsEnabled = [[NSUserDefaults standardUserDefaults] boolForKey:@"s2_ios_testing_cheats_v1"];

    /* Invisible full-screen Touchpad overlay (outside toolbar so toolbar auto-hide keeps it open). */
    self.touchpadOverlay = [[Sims2TouchpadOverlayView alloc] initWithGameView:mv];
    self.touchpadOverlay.hidden = YES;
    [self.touchpadOverlay updateTestingCheatsVisible:mv.testingCheatsEnabled];
    self.touchpadOverlay.onCloseRequested = ^{
        [weakSelf setTouchpadVisible:NO];
    };
    self.touchpadOverlay.onCursorMoved = ^{
        [weakSelf syncCursorOverlay];
    };
    self.touchpadOverlay.onCursorRipple = ^(UIColor *color) {
        [weakSelf.cursorOverlay pulseRippleWithColor:color];
    };
    self.touchpadOverlay.onOverlayTouchBegan = ^{
        [weakSelf handleCanvasOutsideTap];
    };
    [self.view addSubview:self.touchpadOverlay];

    self.cursorOverlay = [[Sims2CursorOverlayView alloc] initWithFrame:self.view.bounds];
    self.cursorOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.cursorOverlay.hidden = YES;
    [self.view addSubview:self.cursorOverlay];

    mv.onTestingCheatsChanged = ^(BOOL enabled) {
        Sims2ViewController *ss = weakSelf;
        if (!ss) return;
        [ss.touchpadOverlay updateTestingCheatsVisible:enabled];
        if (ss.gfxBtn) ss.gfxBtn.menu = [ss buildGfxMenu];
    };
    mv.onVirtualHoldChanged = ^(BOOL held) {
        (void)held;
        Sims2ViewController *ss = weakSelf;
        if (!ss) return;
        [ss syncCursorOverlay];
    };
    mv.onCanvasTouchBegan = ^{
        [weakSelf handleCanvasOutsideTap];
    };
    mv.onKeyboardFocusChanged = ^(BOOL focused) {
        Sims2ViewController *ss = weakSelf;
        if (!ss) return;
        s2_toolbar_sm_set_keyboard_focused(&ss->_toolbarSM, focused ? 1 : 0, void_monotonic_ns());
    };
    mv.onCheatBarDismissRequested = ^{
        Sims2ViewController *ss = weakSelf;
        if (!ss) return;
        if (ss.cheatConsoleOpen) {
            [ss onHudBtn:ss.cheatsBtn];
        } else {
            [(Sims2MetalView *)ss.view resignFirstResponder];
        }
    };

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(onThermalOrPowerStateChanged:) name:NSProcessInfoThermalStateDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(onThermalOrPowerStateChanged:) name:NSProcessInfoPowerStateDidChangeNotification object:nil];

    Sims2DisplayLinkProxy *proxy = [[Sims2DisplayLinkProxy alloc] initWithTarget:self selector:@selector(onDisplayLinkTick:)];
    self.displayLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(handleTick:)];
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    [self applyPerformanceMode];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.displayLink invalidate];
    self.displayLink = nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self clampToolbarPosition];
    self.touchpadOverlay.frame = self.view.bounds;
    self.cursorOverlay.frame = self.view.bounds;
    if (self.padVisible) {
        self.cursorOverlay.lastViewPt = CGPointMake(-1, -1);
        [self syncCursorOverlay];
    }
    [self.view bringSubviewToFront:self.touchpadOverlay];
    [self.view bringSubviewToFront:self.cursorOverlay];
    [self.view bringSubviewToFront:self.toolbarContainer];
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    /* Clear any held Touchpad action across interface rotation. */
    [self stopAllVirtualControlsForReset];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        (void)ctx;
        Sims2ViewController *ss = weakSelf;
        if (!ss) return;
        [ss clampToolbarPosition];
        ss.touchpadOverlay.frame = ss.view.bounds;
        ss.cursorOverlay.lastViewPt = CGPointMake(-1, -1);
        [ss syncCursorOverlay];
    }];
}

- (void)onHudBtn:(UIButton *)sender {
    Sims2MetalView *v = (Sims2MetalView *)self.view;
    if (sender.tag != 8) {
        [self noteToolbarActivity];
    }
    switch (sender.tag) {
        case 1: pulse_key(0x24); break;
        case 2: pulse_key(0xBE); break;
        case 3: pulse_key('P'); break;
        case 4: pulse_key('1'); break;
        case 5: pulse_key('2'); break;
        case 6: pulse_key('3'); break;
        case 7:
            if ([v isFirstResponder]) [v resignFirstResponder];
            else [v becomeFirstResponder];
            break;
        case 8:
            s2_toolbar_sm_toggle(&self->_toolbarSM, void_monotonic_ns());
            [self applyToolbarCollapsedStateAnimated:YES];
            break;
        case 9:
            v.cameraOrbitMode = !v.cameraOrbitMode;
            [self updateOrbitBtnAppearance];
            ilog("[hud] cameraOrbitMode=%d", v.cameraOrbitMode);
            break;
        case 13:
            [self setTouchpadVisible:!self.padVisible];
            ilog("[hud] virtual touchpad=%d", self.padVisible);
            break;
        case 12: {
            /* Quick toolbar cycle: 60 Native -> 30->60 FG -> 30 Eco -> 60 Native */
            s2_perf_mode_t next = (s2_perf_mode_t)(((int)self.currentPerfMode + 1) % 3);
            [self selectPerfMode:next];
            break;
        }
        case 10: {
            self.cheatConsoleOpen = !self.cheatConsoleOpen;
            uint32_t seq = ++self.cheatToggleSeq;
            if (self.cheatConsoleOpen) {
                self.cheatObservedFocusedText = NO;
                v.cheatReturnPressed = NO;
                [v clearCheatPreview];
                pulse_cheat_console();
                if (![v isFirstResponder]) {
                    [v becomeFirstResponder];
                } else {
                    [v reloadInputViews];
                }
                __weak typeof(self) weakSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    Sims2ViewController *ss = weakSelf;
                    if (ss && ss.cheatToggleSeq == seq && ss.cheatConsoleOpen && (s2_touch_context() & S2_TOUCH_FOCUSED_TEXT)) {
                        ss.cheatObservedFocusedText = YES;
                    }
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(380 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    Sims2ViewController *ss = weakSelf;
                    if (ss && ss.cheatToggleSeq == seq && ss.cheatConsoleOpen && (s2_touch_context() & S2_TOUCH_FOCUSED_TEXT)) {
                        ss.cheatObservedFocusedText = YES;
                    }
                });
            } else {
                BOOL observedFocused = self.cheatObservedFocusedText;
                BOOL returnPressed = v.cheatReturnPressed;
                self.cheatObservedFocusedText = NO;
                v.cheatReturnPressed = NO;
                if ([v isFirstResponder]) {
                    [v resignFirstResponder];
                }
                BOOL focusedNow = (s2_touch_context() & S2_TOUCH_FOCUSED_TEXT) != 0;
                if (!(observedFocused && !focusedNow)) {
                    pulse_key_ms(0x1B, 70);
                    __weak typeof(self) weakSelf = self;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        Sims2ViewController *ss = weakSelf;
                        if (!ss || ss.cheatToggleSeq != seq || ss.cheatConsoleOpen) return;
                        BOOL stillFocused = (s2_touch_context() & S2_TOUCH_FOCUSED_TEXT) != 0;
                        if (stillFocused) {
                            pulse_cheat_console();
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                                Sims2ViewController *ss2 = weakSelf;
                                if (!ss2 || ss2.cheatToggleSeq != seq || ss2.cheatConsoleOpen) return;
                                if (s2_touch_context() & S2_TOUCH_FOCUSED_TEXT) {
                                    void_input_key(0x11, 1);
                                    void_input_key('A', 1);
                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                                        void_input_key('A', 0);
                                        void_input_key(0x11, 0);
                                        pulse_key_ms(0x08, 30);
                                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                                            Sims2ViewController *ss3 = weakSelf;
                                            if (!ss3 || ss3.cheatToggleSeq != seq || ss3.cheatConsoleOpen) return;
                                            if (s2_touch_context() & S2_TOUCH_FOCUSED_TEXT) {
                                                static const uint16_t exitCmd[4] = {'e', 'x', 'i', 't'};
                                                void_input_text(exitCmd, 4);
                                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                                                    pulse_key_ms(0x0D, 60);
                                                });
                                            }
                                        });
                                    });
                                }
                            });
                        } else if (!observedFocused && !returnPressed) {
                            pulse_key_ms(0x0D, 60);
                        }
                    });
                }
            }
            [self updateCheatsBtnAppearance];
            ilog("[hud] cheats console open=%d", self.cheatConsoleOpen);
            break;
        }
    }
}

@end

/* Hand the renderer a "no window" state and wait (bounded) until it has dropped its surface. The
 * renderer's synchronous Metal work finishes before it acks, so nothing is in flight on return,
 * and while suspended nothing is encoded, presented or committed. */
static void ios_detach_window_for_suspend(void) {
    pthread_mutex_lock(&g_win_lock);
    uint32_t serial = ++g_window_serial;
    pthread_cond_broadcast(&g_win_cond);
    if (void_android_game_started()) {
        struct timespec dl;
        clock_gettime(CLOCK_REALTIME, &dl);
        dl.tv_nsec += 500 * 1000000L;
        dl.tv_sec += dl.tv_nsec / 1000000000L;
        dl.tv_nsec %= 1000000000L;
        while (g_window_acked != serial) {
            if (pthread_cond_timedwait(&g_win_cond, &g_win_lock, &dl) != 0) break;
        }
    }
    pthread_mutex_unlock(&g_win_lock);
}

static void set_app_paused(BOOL paused, UIWindow *window) {
    @autoreleasepool {
        int p = paused ? 1 : 0;
        UIViewController *rootVC = [window.rootViewController isKindOfClass:[Sims2ViewController class]] ? window.rootViewController : g_root_vc;
        int wasSuspended = atomic_exchange(&g_isAppSuspended, p);
        void_clock_pause(p);
        uint64_t state = atomic_load_explicit(&g_audio_pause_state, memory_order_acquire);
        uint64_t next;
        do {
            if ((state & 1u) == (uint64_t)p) break;
            next = ((state & ~UINT64_C(1)) + 2u) | (uint64_t)p;
        } while (!atomic_compare_exchange_weak_explicit(&g_audio_pause_state, &state, next,
                                                        memory_order_acq_rel, memory_order_acquire));

        if (paused) {
            ios_audio_set_paused(1);
            if ([rootVC isKindOfClass:[Sims2ViewController class]]) {
                /* Releases any held mouse button, resets primaryTouch and pauses the display link. */
                [(Sims2ViewController *)rootVC handleAppDidPause];
            }
            if (!wasSuspended) ios_detach_window_for_suspend();
            if (void_android_game_started() &&
                !atomic_exchange_explicit(&g_bg_flush_done, 1, memory_order_acq_rel)) {
                UIApplication *app = [UIApplication sharedApplication];
                __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
                bgTask = [app beginBackgroundTaskWithName:@"Sims2SaveFlush" expirationHandler:^{
                    if (bgTask != UIBackgroundTaskInvalid) {
                        [app endBackgroundTask:bgTask];
                        bgTask = UIBackgroundTaskInvalid;
                    }
                }];
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    @autoreleasepool {
                        void_files_flush_for_pause();
                        void_registry_flush();
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (bgTask != UIBackgroundTaskInvalid) {
                                [app endBackgroundTask:bgTask];
                                bgTask = UIBackgroundTaskInvalid;
                            }
                        });
                    }
                });
            }
            void_log("[lifecycle] app paused: flushed saves with background guard, paused clock/audio");
        } else {
            atomic_store_explicit(&g_bg_trim_done, 0, memory_order_release);
            atomic_store_explicit(&g_bg_flush_done, 0, memory_order_release);
            ios_audio_ensure_session();
            ios_audio_set_paused(0);
            /* Hand the window back (new serial) so the renderer recreates its surface, then resume. */
            if (wasSuspended) {
                pthread_mutex_lock(&g_win_lock);
                g_window_serial++;
                pthread_cond_broadcast(&g_win_cond);
                pthread_mutex_unlock(&g_win_lock);
            }
            if ([rootVC isKindOfClass:[Sims2ViewController class]]) {
                [(Sims2ViewController *)rootVC setDisplayLinkPaused:NO];
            }
            void_log("[lifecycle] app active: AVAudioSession playback active and game resumed");
        }
    }
}

@interface Sims2SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation Sims2SceneDelegate
- (void)scene:(UIScene *)s willConnectToSession:(UISceneSession *)sess options:(UISceneConnectionOptions *)opt {
    (void)sess; (void)opt;
    ios_audio_ensure_session();
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)s];
    self.window.rootViewController = [[Sims2ViewController alloc] init];
    [self.window makeKeyAndVisible];
    start_game_once();
}
- (void)sceneWillResignActive:(UIScene *)s {
    (void)s;
    set_app_paused(YES, self.window);
}
- (void)sceneDidEnterBackground:(UIScene *)s {
    (void)s;
    set_app_paused(YES, self.window);
    if (!atomic_exchange_explicit(&g_bg_trim_done, 1, memory_order_acq_rel)) {
        s2_ios_request_memory_trim();
    }
}
- (void)sceneDidBecomeActive:(UIScene *)s {
    (void)s;
    set_app_paused(NO, self.window);
}
@end

@interface Sims2AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation Sims2AppDelegate
- (void)onAudioInterruption:(NSNotification *)note {
    @autoreleasepool {
        NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
        if (!typeNum) return;
        AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)typeNum.unsignedIntegerValue;
        if (type == AVAudioSessionInterruptionTypeBegan) {
            ios_audio_set_paused(1);
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            ios_audio_ensure_session();
            if (!(void_audio_pause_state() & 1u)) {
                ios_audio_set_paused(0);
            }
        }
    }
}
- (void)onAudioRouteChange:(NSNotification *)note {
    (void)note;
    @autoreleasepool {
        if (!(void_audio_pause_state() & 1u)) {
            ios_audio_ensure_session();
            ios_audio_set_paused(0);
        }
    }
}
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
    (void)a; (void)o;
    ios_audio_ensure_session();
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(onAudioInterruption:) name:AVAudioSessionInterruptionNotification object:[AVAudioSession sharedInstance]];
    [nc addObserver:self selector:@selector(onAudioRouteChange:) name:AVAudioSessionRouteChangeNotification object:[AVAudioSession sharedInstance]];
    return YES;
}
- (void)applicationWillResignActive:(UIApplication *)a {
    (void)a;
    set_app_paused(YES, nil);
}
- (void)applicationDidEnterBackground:(UIApplication *)a {
    (void)a;
    set_app_paused(YES, nil);
    if (!atomic_exchange_explicit(&g_bg_trim_done, 1, memory_order_acq_rel)) {
        s2_ios_request_memory_trim();
    }
}
- (void)applicationDidBecomeActive:(UIApplication *)a {
    (void)a;
    set_app_paused(NO, nil);
}
- (void)applicationWillTerminate:(UIApplication *)a {
    (void)a;
    @autoreleasepool {
        void_clock_pause(1);
        ios_audio_set_paused(1);
        if (void_android_game_started()) {
            void_files_flush_for_pause();
            void_registry_flush();
        }
        void_log("[lifecycle] app terminating: synchronous save flush complete");
    }
}
- (void)applicationDidReceiveMemoryWarning:(UIApplication *)a {
    (void)a;
    s2_ios_request_memory_trim();
    void_log("[lifecycle] memory warning: requested Metal cache trim");
}
- (UISceneConfiguration *)application:(UIApplication *)a configurationForConnectingSceneSession:(UISceneSession *)s options:(UISceneConnectionOptions *)o {
    (void)a; (void)o;
    UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"Default Configuration" sessionRole:s.role];
    c.delegateClass = [Sims2SceneDelegate class];
    return c;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([Sims2AppDelegate class])); }
}
// build_stamp 1797734400
