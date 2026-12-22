#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#include "host.h"
#include "input.h"
#include "sims2_settings.h"
#include "../../android/render/s2r_internal.h"
#include <fcntl.h>
#include <mach/mach.h>
#include <os/proc.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

int void_game_main(const char *game, const char *data, const char *images, int selftest);
void void_process_exit(uint32_t code, int run_detach);
void s2r_set_cache_dir(const char *p);
extern const char *void_command_line;

static CAMetalLayer *g_metal_layer = nil;
static int g_win_w = 1280, g_win_h = 800;
static uint32_t g_window_serial = 1, g_window_acked = 0;
static _Atomic int g_game_started = 0;
static _Atomic uint64_t g_audio_pause_state = 0, g_preview_touch_state = 0;
static pthread_mutex_t g_win_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_win_cond = PTHREAD_COND_INITIALIZER;
static pthread_t g_game_thread;
static char g_game_dir[1024], g_data_dir[1024], g_images_dir[1024];
static FILE *g_input_log = NULL;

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
    while (wait && !g_metal_layer) pthread_cond_wait(&g_win_cond, &g_win_lock);
    if (serial) *serial = g_window_serial;
    void *w = (__bridge void *)g_metal_layer;
    pthread_mutex_unlock(&g_win_lock);
    return w;
}
void *void_android_window_acquire(uint32_t *serial) { return void_android_window_current(serial, 0); }
void void_android_window_ack(uint32_t serial) { pthread_mutex_lock(&g_win_lock); g_window_acked = serial; pthread_mutex_unlock(&g_win_lock); }
void void_android_screen_size(int *w, int *h) { if (w) *w = g_win_w; if (h) *h = g_win_h; }
int void_android_display_size(int *w, int *h) { if (w) *w = g_win_w; if (h) *h = g_win_h; return 1; }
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
    atomic_store(&g_game_started, 1);
    int code = void_game_main(g_game_dir, g_data_dir, g_images_dir, 0);
    void_process_exit((uint32_t)code, 0);
    return NULL;
}

static void start_game_once(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docDir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *cacheBase = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        NSString *baseSims = [docDir stringByAppendingPathComponent:@"Sims2"];
        NSString *gamePath = [baseSims stringByAppendingPathComponent:@"game"];
        NSString *dataPath = [baseSims stringByAppendingPathComponent:@"userdata"];
        NSString *extRuntime = [baseSims stringByAppendingPathComponent:@"runtime"];
        NSString *shaderCache = [cacheBase stringByAppendingPathComponent:@"Sims2Shaders_v2"];
        NSString *bundleRuntime = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"runtime"];

        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:gamePath withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:dataPath withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:extRuntime withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:shaderCache withIntermediateDirectories:YES attributes:nil error:nil];
        setenv("S2_PROGRAM_CACHE", "0", 1);

        NSString *bootLogPath = [baseSims stringByAppendingPathComponent:@"boot.log"];
        freopen(bootLogPath.UTF8String, "w", stderr);
        freopen(bootLogPath.UTF8String, "a", stdout);
        setvbuf(stderr, NULL, _IOLBF, 4096);
        setvbuf(stdout, NULL, _IOLBF, 4096);

        NSString *inLogPath = [baseSims stringByAppendingPathComponent:@"input.log"];
        g_input_log = NULL; (void)inLogPath;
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
    });
}

#import "ios_metal_view.m"

@interface Sims2ViewController : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIStackView *toolbar;
@property (nonatomic, strong) UIButton *orbitBtn;
@property (nonatomic, strong) UIButton *cheatsBtn;
@property (nonatomic, assign) CGPoint lastPan;
@end

@implementation Sims2ViewController
- (void)loadView { self.view = [[Sims2MetalView alloc] initWithFrame:[UIScreen mainScreen].bounds]; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { (void)a; (void)b; return YES; }

- (UIButton *)makeHudBtn:(NSString *)title tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    b.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    b.layer.cornerRadius = 10;
    b.layer.borderWidth = 1;
    b.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.25].CGColor;
    b.tag = tag;
    [b addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    [b.heightAnchor constraintEqualToConstant:34].active = YES;
    return b;
}

- (UIButton *)makeCheatsBtnWithTag:(NSInteger)tag {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = @"Cheats";
    cfg.image = [UIImage systemImageNamed:@"chevron.left.forwardslash.chevron.right"];
    cfg.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold];
    cfg.imagePadding = 6;
    cfg.baseForegroundColor = [UIColor whiteColor];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(0, 12, 0, 12);
    cfg.cornerStyle = UIButtonConfigurationCornerStyleFixed;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary<NSAttributedStringKey, id> *attrs = incoming ? [incoming mutableCopy] : [NSMutableDictionary dictionary];
        attrs[NSFontAttributeName] = [UIFont boldSystemFontOfSize:14];
        return attrs;
    };
    cfg.background.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
    cfg.background.cornerRadius = 12;
    cfg.background.strokeWidth = 1.25;
    cfg.background.strokeColor = [[UIColor whiteColor] colorWithAlphaComponent:0.45];
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.layer.zPosition = 999;
    b.tag = tag;
    [b addTarget:self action:@selector(onHudBtn:) forControlEvents:UIControlEventTouchUpInside];
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:96].active = YES;
    [b.heightAnchor constraintEqualToConstant:36].active = YES;
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];




    self.orbitBtn = [self makeHudBtn:@"🎥" tag:9];
    NSArray *items = @[
        self.orbitBtn,
        [self makeHudBtn:@"🧱" tag:1], [self makeHudBtn:@"↻" tag:2], [self makeHudBtn:@"⏸" tag:3],
        [self makeHudBtn:@"1x" tag:4], [self makeHudBtn:@"2x" tag:5], [self makeHudBtn:@"3x" tag:6],
        [self makeHudBtn:@"⌨️" tag:7], [self makeHudBtn:@"👁" tag:8],
    ];
    self.toolbar = [[UIStackView alloc] initWithArrangedSubviews:items];
    self.toolbar.axis = UILayoutConstraintAxisHorizontal;
    self.toolbar.spacing = 6;
    self.toolbar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.toolbar];

    self.cheatsBtn = [self makeCheatsBtnWithTag:10];
    [self.view addSubview:self.cheatsBtn];

    [NSLayoutConstraint activateConstraints:@[
        [self.toolbar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [self.toolbar.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [self.cheatsBtn.topAnchor constraintEqualToAnchor:self.toolbar.bottomAnchor constant:12],
        [self.cheatsBtn.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self.view bringSubviewToFront:self.toolbar];
    [self.view bringSubviewToFront:self.cheatsBtn];
}

- (void)onHudBtn:(UIButton *)sender {
    Sims2MetalView *v = (Sims2MetalView *)self.view;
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
            for (UIView *sub in self.toolbar.arrangedSubviews) { if (sub != sender) sub.hidden = !sub.hidden; }
            break;
        case 9:
            v.cameraOrbitMode = !v.cameraOrbitMode;
            sender.backgroundColor = v.cameraOrbitMode
                ? [[UIColor systemBlueColor] colorWithAlphaComponent:0.8]
                : [[UIColor blackColor] colorWithAlphaComponent:0.55];
            ilog("[hud] cameraOrbitMode=%d", v.cameraOrbitMode);
            break;
        case 10:
            pulse_cheat_console();
            if (![v isFirstResponder]) {
                [v becomeFirstResponder];
            } else {
                [v reloadInputViews];
            }
            ilog("[hud] cheats console triggered");
            break;
    }
}




@end

@interface Sims2SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation Sims2SceneDelegate
- (void)scene:(UIScene *)s willConnectToSession:(UISceneSession *)sess options:(UISceneConnectionOptions *)opt {
    (void)sess; (void)opt;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)s];
    self.window.rootViewController = [[Sims2ViewController alloc] init];
    [self.window makeKeyAndVisible];
    start_game_once();
}
- (void)sceneWillResignActive:(UIScene *)s { (void)s; atomic_fetch_add(&g_audio_pause_state, 1); }
- (void)sceneDidBecomeActive:(UIScene *)s { (void)s; atomic_fetch_add(&g_audio_pause_state, 1); }
@end

@interface Sims2AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation Sims2AppDelegate
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o { (void)a; (void)o; return YES; }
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
// build_stamp 1797734350
