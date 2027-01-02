static BOOL is_buy_or_build_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD;
}

static BOOL is_lot_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_LIVE || ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD;
}

static BOOL is_live_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_LIVE;
}

static BOOL is_town_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_TOWN;
}

static BOOL is_town_placement_mode(void) {
    if (!is_town_mode()) return NO;
    int tool = s2_touch_tool();
    return tool == 2 || tool == 7;
}

static BOOL is_inventory_buy_like_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    int tool = s2_touch_tool();
    return (ctx == S2_TOUCH_LIVE && (tool == 8 || tool == 2)) ||
           (ctx == S2_TOUCH_BUY && tool == 8);
}

static BOOL is_object_placement_mode(void) {
    return is_buy_or_build_mode() || is_inventory_buy_like_mode() || is_town_placement_mode();
}

static BOOL is_holding_object(void) {
    return is_object_placement_mode() && s2_touch_tool() == 2;
}

static BOOL is_world_camera_context(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_TOWN || ctx == S2_TOUCH_LIVE || ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD;
}

static BOOL is_build_place_rotate_tool(void) {
    return is_buy_or_build_mode() && s2_ios_build_tool_subkind() == 1;
}

static BOOL is_build_drag_or_rotate_tool(void) {
    if (!is_buy_or_build_mode() || is_build_place_rotate_tool()) return NO;
    int tool = s2_touch_tool();
    return tool == 3 || tool == 4 || tool == 5 || (tool == 0 && s2_ios_unlisted_build_tool() != 0);
}

static BOOL is_build_rotatable_tool(void) {
    if (!is_buy_or_build_mode()) return NO;
    if (is_build_place_rotate_tool()) return YES;
    int tool = s2_touch_tool();
    return tool == 3 || (tool == 0 && s2_ios_unlisted_build_tool() != 0);
}

static BOOL is_pan1_allowed_state(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    int tool = s2_touch_tool();
    if (tool == 2 || tool == 8) {
        /* Never 1-finger camera pan while holding an object (2) or using the Inventory
         * Hand/Object tool (8); use 2-finger pan/twist/pinch/tilt for camera control. */
        return NO;
    }
    if (ctx == S2_TOUCH_TOWN) {
        /* Allow 1-finger camera pan with navigation/default (0/1) and empty-handed MoveLot
         * (7, subkind 2; gated further by townMoveLotHeld once a lot is picked up).
         * Preserve 1-finger drag for PlaceNewLot/PlaceLotFromInventory (7, subkind 1),
         * neighborhood decor (2), bulldoze/evict/package (5), etc. */
        if (tool == 7) return (s2_ios_town_tool_subkind() == 2);
        return (tool == 0 || tool == 1);
    }
    if (ctx == S2_TOUCH_LIVE) return YES;
    if (ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD) {
        /* Allow 1-finger camera pan only with navigation/empty-hand (1) or default (0)
         * when no unlisted Build/Buy cTSUserTool* is active.
         * Preserve native drag for held objects (2), walls/floors/pools/roofs/fences (3),
         * terrain brushes (4), sledgehammer (5), eyedropper/design (6), lot (7), and unlisted tools. */
        return (tool == 1) || (tool == 0 && !s2_ios_unlisted_build_tool());
    }
    return NO;
}

static void unfreeze_held_object(void) {
    uint64_t tok = s2_touch_tool_token();
    if ((uint32_t)tok == 2) {
        s2_touch_object_preview(tok);
    }
}

static void pulse_key_ms(uint32_t vk, int64_t holdMs) {
    void_input_key(vk, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, holdMs * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        void_input_key(vk, 0);
    });
}

static void pulse_key(uint32_t vk) {
    pulse_key_ms(vk, 40);
}

static uint32_t hid_to_vk(UIKeyboardHIDUsage code) API_AVAILABLE(ios(13.4)) {
    if (code >= UIKeyboardHIDUsageKeyboardA && code <= UIKeyboardHIDUsageKeyboardZ)
        return (uint32_t)('A' + (code - UIKeyboardHIDUsageKeyboardA));
    if (code >= UIKeyboardHIDUsageKeyboard1 && code <= UIKeyboardHIDUsageKeyboard9)
        return (uint32_t)('1' + (code - UIKeyboardHIDUsageKeyboard1));
    if (code == UIKeyboardHIDUsageKeyboard0) return '0';
    if (code >= UIKeyboardHIDUsageKeyboardF1 && code <= UIKeyboardHIDUsageKeyboardF12)
        return (uint32_t)(0x70 + (code - UIKeyboardHIDUsageKeyboardF1));
    switch (code) {
        case UIKeyboardHIDUsageKeyboardReturnOrEnter:
        case UIKeyboardHIDUsageKeypadEnter:          return 0x0D;
        case UIKeyboardHIDUsageKeyboardEscape:       return 0x1B;
        case UIKeyboardHIDUsageKeyboardDeleteOrBackspace: return 0x08;
        case UIKeyboardHIDUsageKeyboardTab:          return 0x09;
        case UIKeyboardHIDUsageKeyboardSpacebar:     return 0x20;
        case UIKeyboardHIDUsageKeyboardHyphen:       return 0xBD;
        case UIKeyboardHIDUsageKeyboardEqualSign:    return 0xBB;
        case UIKeyboardHIDUsageKeyboardOpenBracket:  return 0xDB;
        case UIKeyboardHIDUsageKeyboardCloseBracket: return 0xDD;
        case UIKeyboardHIDUsageKeyboardBackslash:    return 0xDC;
        case UIKeyboardHIDUsageKeyboardSemicolon:    return 0xBA;
        case UIKeyboardHIDUsageKeyboardQuote:        return 0xDE;
        case UIKeyboardHIDUsageKeyboardGraveAccentAndTilde: return 0xC0;
        case UIKeyboardHIDUsageKeyboardComma:        return 0xBC;
        case UIKeyboardHIDUsageKeyboardPeriod:       return 0xBE;
        case UIKeyboardHIDUsageKeyboardSlash:        return 0xBF;
        case UIKeyboardHIDUsageKeyboardCapsLock:     return 0x14;
        case UIKeyboardHIDUsageKeyboardPause:        return 0x13;
        case UIKeyboardHIDUsageKeyboardInsert:       return 0x2D;
        case UIKeyboardHIDUsageKeyboardHome:         return 0x24;
        case UIKeyboardHIDUsageKeyboardPageUp:       return 0x21;
        case UIKeyboardHIDUsageKeyboardDeleteForward: return 0x2E;
        case UIKeyboardHIDUsageKeyboardEnd:          return 0x23;
        case UIKeyboardHIDUsageKeyboardPageDown:     return 0x22;
        case UIKeyboardHIDUsageKeyboardRightArrow:   return 0x27;
        case UIKeyboardHIDUsageKeyboardLeftArrow:    return 0x25;
        case UIKeyboardHIDUsageKeyboardDownArrow:    return 0x28;
        case UIKeyboardHIDUsageKeyboardUpArrow:      return 0x26;
        case UIKeyboardHIDUsageKeyboardLeftControl:
        case UIKeyboardHIDUsageKeyboardRightControl: return 0x11;
        case UIKeyboardHIDUsageKeyboardLeftShift:
        case UIKeyboardHIDUsageKeyboardRightShift:   return 0x10;
        case UIKeyboardHIDUsageKeyboardLeftAlt:
        case UIKeyboardHIDUsageKeyboardRightAlt:     return 0x12;
        case UIKeyboardHIDUsageKeypadPlus:           return 0x6B;
        case UIKeyboardHIDUsageKeypadHyphen:         return 0x6D;
        default: return 0;
    }
}

@interface Sims2MetalView : UIView <UIKeyInput, UIGestureRecognizerDelegate>
@property (nonatomic, assign) int renderScalePct;
@property (nonatomic, assign) int lastSentRenderScalePct;
@property (nonatomic, copy) void (^onCanvasTouchBegan)(void);
@property (nonatomic, copy) void (^onKeyboardFocusChanged)(BOOL focused);
@property (nonatomic, copy) void (^onCheatBarDismissRequested)(void);
@property (nonatomic, strong) UIView *cheatAccessoryBar;
@property (nonatomic, strong) UILabel *cheatPreviewLabel;
@property (nonatomic, strong) NSMutableString *cheatBuffer;

@property (nonatomic, assign) BOOL multiTouchActive;
@property (nonatomic, assign) BOOL pan1Engaged;
@property (nonatomic, assign) BOOL pan1PickDone;
@property (nonatomic, assign) int pan1PickResult;
@property (nonatomic, assign) CGPoint pan1LastNorm;
@property (nonatomic, assign) BOOL catalogRegionTouch;
@property (nonatomic, assign) BOOL topEdgeGuardTouch;
@property (nonatomic, assign) BOOL invHoldingItem;
@property (nonatomic, assign) uint64_t invPickupGraceUntilNs;
@property (nonatomic, assign) uint32_t pan1PickSeq;
@property (nonatomic, assign) uint32_t pendingInvTapSeq;
@property (nonatomic, assign) int pendingInvTapTool;
@property (nonatomic, assign) BOOL pickupClickPending;
@property (nonatomic, assign) uint32_t pickupClickSeq;
@property (nonatomic, assign) BOOL pendingAutoLeftUp;
@property (nonatomic, assign) uint32_t pendingAutoLeftUpSeq;
@property (nonatomic, assign) BOOL pendingAutoRightUp;
@property (nonatomic, assign) uint32_t pendingAutoRightUpSeq;
@property (nonatomic, assign) BOOL virtualHoldLeftDown;
@property (nonatomic, assign) BOOL touchpadModeActive;
@property (nonatomic, assign) BOOL testingCheatsEnabled;
@property (nonatomic, copy) void (^onTestingCheatsChanged)(BOOL enabled);
@property (nonatomic, assign) uint32_t longPressShiftSeq;
@property (nonatomic, assign) BOOL longPressShiftFired;
@property (nonatomic, assign) uint32_t shiftClickSeq;
@property (nonatomic, assign) BOOL shiftKeyHeldByDirect;
@property (nonatomic, assign) BOOL hasSavedDirectUiCursor;
@property (nonatomic, assign) int savedDirectCursorX;
@property (nonatomic, assign) int savedDirectCursorY;
@property (nonatomic, copy) void (^onVirtualHoldChanged)(BOOL held);
@property (nonatomic, assign) CGPoint lastTouchPt;
@property (nonatomic, strong) dispatch_queue_t pickQueue;
@property (nonatomic, assign) BOOL pan2Engaged;
@property (nonatomic, assign) BOOL pinch2Engaged;
@property (nonatomic, assign) BOOL rot2Engaged;
@property (nonatomic, assign) BOOL rot2Used;
@property (nonatomic, assign) BOOL tilt2Engaged;
@property (nonatomic, assign) BOOL tilt2Used;
@property (nonatomic, assign) CGFloat tilt2LastY;
@property (nonatomic, assign) CGFloat tilt2AccumY;
@property (nonatomic, assign) BOOL suppressTap2;
@property (nonatomic, assign) BOOL draggingLeft;
@property (nonatomic, strong) UITouch *primaryDragTouch;
@property (nonatomic, assign) uint64_t primaryTouchStartNs;
@property (nonatomic, strong) UITouch *secondFingerTouch;
@property (nonatomic, assign) uint64_t secondFingerStartNs;
@property (nonatomic, assign) CGPoint secondFingerStartPt;
@property (nonatomic, assign) BOOL wasInventoryBuyLikeMode;
@property (nonatomic, assign) BOOL townMoveLotHeld;
@property (nonatomic, assign) uint64_t lastTownToolToken;
@property (nonatomic, assign) uint64_t lastTownLotMoveNs;
@property (nonatomic, assign) BOOL cameraOrbitMode;
@property (nonatomic, assign) BOOL pointerButtonDown;
@property (nonatomic, assign) int pointerButtonIndex;
@property (nonatomic, strong) UITouch *buyAnchorTouch;
@property (nonatomic, assign) uint64_t buyAnchorStartNs;
@property (nonatomic, assign) BOOL buyRotateLocked;
@property (nonatomic, assign) BOOL buyCancelled;
@property (nonatomic, assign) CGPoint lastBuyPt;
@property (nonatomic, assign) uint32_t touchSeq;
@property (nonatomic, assign) uint64_t twoFingerStartNs;
@property (nonatomic, assign) CGPoint startPt;
@property (nonatomic, assign) CGPoint lastOrbitPt;
@property (nonatomic, assign) CGPoint pan2StartCenter;
@property (nonatomic, assign) CGPoint pan2LastNorm;
@property (nonatomic, assign) CGFloat initialPinchDist;
@property (nonatomic, assign) CGFloat lastPinchDist;
- (void)applyRenderScalePct:(int)pct;
- (void)resetTouchState;
- (void)syncInventoryBuyLikeMode;
- (void)syncTownToolState;
- (CGPoint)normPoint:(CGPoint)pt;
- (void)mapPoint:(CGPoint)pt toX:(int *)gx y:(int *)gy;
- (BOOL)isPointInsideGameViewport:(CGPoint)pt;
- (BOOL)isEffectivelyHoldingInventoryObject;
- (BOOL)isEffectivelyHoldingTownLot;
- (BOOL)isHoldingAnyObject;
- (BOOL)isObjectPlacementModeActive;
- (void)armInventoryPickupGrace;
- (void)notifyVirtualLeftClickAtGameX:(int)gx y:(int)gy;
- (void)clearCheatPreview;
- (void)setVirtualHoldLeftDownState:(BOOL)hold;
- (void)releaseVirtualHoldIfNeeded;
@end

@implementation Sims2MetalView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }

- (BOOL)becomeFirstResponder {
    BOOL ok = [super becomeFirstResponder];
    if (ok && self.onKeyboardFocusChanged) self.onKeyboardFocusChanged(YES);
    return ok;
}

- (BOOL)resignFirstResponder {
    BOOL ok = [super resignFirstResponder];
    if (ok) {
        [self clearCheatPreview];
        if (self.onKeyboardFocusChanged) self.onKeyboardFocusChanged(NO);
    }
    return ok;
}

- (UIView *)inputAccessoryView {
    if (!self.cheatAccessoryBar) {
        UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
        bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        bar.backgroundColor = [UIColor clearColor];

        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        blur.translatesAutoresizingMaskIntoConstraints = NO;
        [bar addSubview:blur];

        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectZero];
        lbl.translatesAutoresizingMaskIntoConstraints = NO;
        lbl.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightMedium];
        lbl.textColor = [UIColor whiteColor];
        lbl.text = @"Type text...";
        lbl.alpha = 0.65;
        lbl.lineBreakMode = NSLineBreakByTruncatingHead;
        self.cheatPreviewLabel = lbl;

        UIButtonConfiguration *sendCfg = [UIButtonConfiguration filledButtonConfiguration];
        sendCfg.image = [UIImage systemImageNamed:@"return"];
        sendCfg.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
        sendCfg.baseBackgroundColor = [UIColor systemBlueColor];
        sendCfg.baseForegroundColor = [UIColor whiteColor];
        sendCfg.cornerStyle = UIButtonConfigurationCornerStyleMedium;
        UIButton *sendBtn = [UIButton buttonWithConfiguration:sendCfg primaryAction:nil];
        sendBtn.translatesAutoresizingMaskIntoConstraints = NO;
        sendBtn.accessibilityLabel = @"Send";
        [sendBtn addTarget:self action:@selector(onAccessorySend) forControlEvents:UIControlEventTouchUpInside];

        UIButtonConfiguration *doneCfg = [UIButtonConfiguration tintedButtonConfiguration];
        doneCfg.image = [UIImage systemImageNamed:@"keyboard.chevron.compact.down"];
        doneCfg.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
        doneCfg.baseForegroundColor = [UIColor whiteColor];
        doneCfg.cornerStyle = UIButtonConfigurationCornerStyleMedium;
        UIButton *doneBtn = [UIButton buttonWithConfiguration:doneCfg primaryAction:nil];
        doneBtn.translatesAutoresizingMaskIntoConstraints = NO;
        doneBtn.accessibilityLabel = @"Dismiss Keyboard";
        [doneBtn addTarget:self action:@selector(onAccessoryDismiss) forControlEvents:UIControlEventTouchUpInside];

        [blur.contentView addSubview:lbl];
        [blur.contentView addSubview:sendBtn];
        [blur.contentView addSubview:doneBtn];

        [NSLayoutConstraint activateConstraints:@[
            [blur.topAnchor constraintEqualToAnchor:bar.topAnchor],
            [blur.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
            [blur.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
            [blur.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],

            [lbl.leadingAnchor constraintEqualToAnchor:blur.contentView.safeAreaLayoutGuide.leadingAnchor constant:12],
            [lbl.centerYAnchor constraintEqualToAnchor:blur.contentView.centerYAnchor],
            [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sendBtn.leadingAnchor constant:-8],

            [sendBtn.trailingAnchor constraintEqualToAnchor:doneBtn.leadingAnchor constant:-6],
            [sendBtn.centerYAnchor constraintEqualToAnchor:blur.contentView.centerYAnchor],
            [sendBtn.widthAnchor constraintGreaterThanOrEqualToConstant:44],
            [sendBtn.heightAnchor constraintEqualToConstant:34],

            [doneBtn.trailingAnchor constraintEqualToAnchor:blur.contentView.safeAreaLayoutGuide.trailingAnchor constant:-10],
            [doneBtn.centerYAnchor constraintEqualToAnchor:blur.contentView.centerYAnchor],
            [doneBtn.widthAnchor constraintGreaterThanOrEqualToConstant:44],
            [doneBtn.heightAnchor constraintEqualToConstant:34],
        ]];
        self.cheatAccessoryBar = bar;
    }
    return self.cheatAccessoryBar;
}

- (void)updateCheatPreviewLabel {
    if (!self.cheatPreviewLabel) return;
    if (self.cheatBuffer.length > 0) {
        self.cheatPreviewLabel.text = self.cheatBuffer;
        self.cheatPreviewLabel.alpha = 1.0;
    } else {
        self.cheatPreviewLabel.text = @"Type text...";
        self.cheatPreviewLabel.alpha = 0.65;
    }
}

- (void)clearCheatPreview {
    [self.cheatBuffer setString:@""];
    [self updateCheatPreviewLabel];
}

- (void)evaluateCheatCommand:(NSString *)raw {
    if (!raw || raw.length == 0) return;
    int parsed = s2_cheat_parse_testing_cheats(raw.UTF8String);
    if (parsed == 0 || parsed == 1) {
        BOOL enabled = (parsed == 1);
        self.testingCheatsEnabled = enabled;
        [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:@"s2_ios_testing_cheats_v1"];
        ilog("[cheat] testingCheatsEnabled=%d", enabled ? 1 : 0);
        if (self.onTestingCheatsChanged) self.onTestingCheatsChanged(enabled);
    }
}

- (void)onAccessorySend {
    [self evaluateCheatCommand:self.cheatBuffer];
    pulse_key(0x0D);
    [self clearCheatPreview];
}

- (void)onAccessoryDismiss {
    if (self.onCheatBarDismissRequested) {
        self.onCheatBarDismissRequested();
    } else {
        [self resignFirstResponder];
    }
}

- (void)insertText:(NSString *)text {
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar ch = [text characterAtIndex:i];
        if (ch == '\n' || ch == '\r') {
            [self evaluateCheatCommand:self.cheatBuffer];
            pulse_key(0x0D);
            [self clearCheatPreview];
        } else {
            uint16_t u = (uint16_t)ch;
            void_input_text(&u, 1);
            [self.cheatBuffer appendFormat:@"%C", ch];
        }
    }
    [self updateCheatPreviewLabel];
}

- (void)deleteBackward {
    pulse_key(0x08);
    if (self.cheatBuffer.length > 0) {
        [self.cheatBuffer deleteCharactersInRange:NSMakeRange(self.cheatBuffer.length - 1, 1)];
        [self updateCheatPreviewLabel];
    }
}

- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
- (UITextAutocorrectionType)autocorrectionType { return UITextAutocorrectionTypeNo; }
- (UITextSpellCheckingType)spellCheckingType { return UITextSpellCheckingTypeNo; }
- (UITextSmartQuotesType)smartQuotesType { return UITextSmartQuotesTypeNo; }
- (UITextSmartDashesType)smartDashesType { return UITextSmartDashesTypeNo; }
- (UITextSmartInsertDeleteType)smartInsertDeleteType { return UITextSmartInsertDeleteTypeNo; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { (void)a; (void)b; return YES; }

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.renderScalePct = load_effective_render_pct();
        self.lastSentRenderScalePct = -1;
        self.cheatBuffer = [NSMutableString string];
        self.pickQueue = dispatch_queue_create("com.sims2.ios.touchpick", DISPATCH_QUEUE_SERIAL);
        if (@available(iOS 13.4, *)) {
            UIHoverGestureRecognizer *hover = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(onPointerHover:)];
            [self addGestureRecognizer:hover];
            UIPanGestureRecognizer *scroll = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onTrackpadScroll:)];
            scroll.allowedTouchTypes = @[];
            scroll.allowedScrollTypesMask = UIScrollTypeMaskAll;
            [self addGestureRecognizer:scroll];
        }
        UIRotationGestureRecognizer *rot = [[UIRotationGestureRecognizer alloc] initWithTarget:self action:@selector(onCameraRotate:)];
        rot.cancelsTouchesInView = NO;
        rot.delaysTouchesBegan = NO;
        rot.delaysTouchesEnded = NO;
        rot.delegate = self;
        [self addGestureRecognizer:rot];

        CAMetalLayer *ml = (CAMetalLayer *)self.layer;
        ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
        {
            const char *env_be = getenv("S2_IOS_BACKEND");
            BOOL want_metal = (env_be && !strcmp(env_be, "metal"));
            if (want_metal) {
                id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
                if (dev) ml.device = dev;
                ml.framebufferOnly = NO;
            } else {
                ml.framebufferOnly = YES;
            }
        }
        ml.maximumDrawableCount = 3;
        [self updateDrawableSize];
        pthread_mutex_lock(&g_win_lock);
        g_metal_layer = ml; g_window_serial++;
        pthread_cond_broadcast(&g_win_cond);
        pthread_mutex_unlock(&g_win_lock);
    }
    return self;
}

- (void)layoutSubviews { [super layoutSubviews]; [self updateDrawableSize]; }

- (void)applyRenderScalePct:(int)pct {
    if (pct < 25) pct = 25;
    if (pct > 100) pct = 100;
    self.renderScalePct = pct;
    self.lastSentRenderScalePct = -1;
    [self updateDrawableSize];
}

- (void)updateDrawableSize {
    CGFloat nativeScale = [UIScreen mainScreen].nativeScale;
    if (nativeScale <= 0.0) nativeScale = 2.0;
    int nw = MAX(640, (int)lround(self.bounds.size.width * nativeScale));
    int nh = MAX(480, (int)lround(self.bounds.size.height * nativeScale));
    nw &= ~1;
    nh &= ~1;

    int pct = self.renderScalePct;
    if (pct < 25) pct = 25;
    if (pct > 100) pct = 100;

    /* Keep CAMetalLayer at native pixel resolution so MetalFX / EASU+RCAS upscales lower render scales crisply. */
    self.contentScaleFactor = nativeScale;
    CAMetalLayer *ml = (CAMetalLayer *)self.layer;
    ml.contentsScale = nativeScale;
    ml.drawableSize = CGSizeMake(nw, nh);

    BOOL nativeChanged = NO;
    pthread_mutex_lock(&g_win_lock);
    if (nw != g_native_w || nh != g_native_h) {
        g_native_w = nw;
        g_native_h = nh;
        nativeChanged = YES;
    }
    if (nw != g_win_w || nh != g_win_h) {
        g_win_w = nw;
        g_win_h = nh;
        g_window_serial++;
    }
    pthread_mutex_unlock(&g_win_lock);
    if (self.lastSentRenderScalePct != pct || s2_render_scale() != pct) {
        self.lastSentRenderScalePct = pct;
        s2_ios_set_render_scale(pct);
    }
    if (nativeChanged && void_android_game_started()) {
        s2_ios_update_physical_size(nw, nh);
    }
}

- (CGRect)fittedViewportRectForGameW:(int)sw h:(int)sh {
    CGSize b = self.bounds.size;
    if (b.width <= 0 || b.height <= 0 || sw <= 0 || sh <= 0) return self.bounds;
    double scale = MIN(b.width / (double)sw, b.height / (double)sh);
    double fw = (double)sw * scale;
    double fh = (double)sh * scale;
    if (fw + 2.0 >= b.width && fh + 2.0 >= b.height) {
        return CGRectMake(0.0, 0.0, b.width, b.height);
    }
    return CGRectMake((b.width - fw) * 0.5, (b.height - fh) * 0.5, fw, fh);
}

- (CGPoint)normPoint:(CGPoint)pt {
    int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
    if (sw <= 0) sw = g_native_w; if (sh <= 0) sh = g_native_h;
    CGRect vp = [self fittedViewportRectForGameW:sw h:sh];
    float nx = vp.size.width > 0 ? (float)((pt.x - vp.origin.x) / vp.size.width) : 0.5f;
    float ny = vp.size.height > 0 ? (float)((pt.y - vp.origin.y) / vp.size.height) : 0.5f;
    if (nx < 0.0f) nx = 0.0f; if (nx > 1.0f) nx = 1.0f;
    if (ny < 0.0f) ny = 0.0f; if (ny > 1.0f) ny = 1.0f;
    return CGPointMake(nx, ny);
}

- (void)mapPoint:(CGPoint)pt toX:(int *)gx y:(int *)gy {
    int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
    if (sw <= 0) sw = g_native_w; if (sh <= 0) sh = g_native_h;
    s2_ios_map_touch_to_game(pt.x, pt.y, self.bounds.size.width, self.bounds.size.height, sw, sh, gx, gy);
}

- (BOOL)isPointInsideGameViewport:(CGPoint)pt {
    int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
    if (sw <= 0) sw = g_native_w; if (sh <= 0) sh = g_native_h;
    if (sw <= 0 || sh <= 0) return NO;
    CGRect vp = [self fittedViewportRectForGameW:sw h:sh];
    return CGRectContainsPoint(vp, pt);
}

- (void)saveDirectUiCursorIfNeeded {
    if (self.touchpadModeActive && !self.hasSavedDirectUiCursor) {
        uint32_t sx = 0, sy = 0;
        void_input_cursor(&sx, &sy);
        self.savedDirectCursorX = (int)sx;
        self.savedDirectCursorY = (int)sy;
        self.hasSavedDirectUiCursor = YES;
    }
}

- (void)restoreSavedDirectUiCursorIfIdle {
    if (!self.hasSavedDirectUiCursor) return;
    if (self.draggingLeft || self.buyAnchorTouch || self.pendingAutoLeftUp || self.pendingAutoRightUp ||
        self.virtualHoldLeftDown || self.pickupClickPending) {
        return;
    }
    int rx = self.savedDirectCursorX;
    int ry = self.savedDirectCursorY;
    self.hasSavedDirectUiCursor = NO;
    if (self.touchpadModeActive) {
        void_input_set_cursor(rx, ry);
        void_input_mouse_warp(rx, ry);
    }
}

- (void)warpCursorTo:(CGPoint)pt {
    [self saveDirectUiCursorIfNeeded];
    int x = 0, y = 0; [self mapPoint:pt toX:&x y:&y];
    void_input_set_cursor(x, y);
    void_input_mouse_warp(x, y);
}

- (void)moveCursorFrom:(CGPoint)prevPt to:(CGPoint)pt {
    [self saveDirectUiCursorIfNeeded];
    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    [self mapPoint:prevPt toX:&x0 y:&y0];
    [self mapPoint:pt toX:&x1 y:&y1];
    if (x0 == x1 && y0 == y1) return;
    /* Single-lock atomic move: clamps both endpoints against live screen size and never doubles the delta. */
    void_input_mouse_move_to(x0, y0, x1, y1);
}

- (void)scheduleAutoButtonUp:(int)btn afterMs:(int64_t)ms {
    __weak typeof(self) weakSelf = self;
    if (btn == 0) {
        if (self.virtualHoldLeftDown) return;
        uint32_t seq = ++self.pendingAutoLeftUpSeq;
        self.pendingAutoLeftUp = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            Sims2MetalView *ss = weakSelf;
            if (!ss || ss.pendingAutoLeftUpSeq != seq || !ss.pendingAutoLeftUp) return;
            ss.pendingAutoLeftUp = NO;
            if (!ss.virtualHoldLeftDown) {
                void_input_mouse_button(0, 0);
            }
            [ss restoreSavedDirectUiCursorIfIdle];
        });
    } else if (btn == 1) {
        uint32_t seq = ++self.pendingAutoRightUpSeq;
        self.pendingAutoRightUp = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            Sims2MetalView *ss = weakSelf;
            if (!ss || ss.pendingAutoRightUpSeq != seq || !ss.pendingAutoRightUp) return;
            ss.pendingAutoRightUp = NO;
            void_input_mouse_button(1, 0);
            [ss restoreSavedDirectUiCursorIfIdle];
        });
    }
}

- (void)flushPendingAutoButtonUps {
    if (self.pendingAutoLeftUp) {
        self.pendingAutoLeftUpSeq++;
        self.pendingAutoLeftUp = NO;
        if (!self.virtualHoldLeftDown) {
            void_input_mouse_button(0, 0);
        }
    }
    if (self.pendingAutoRightUp) {
        self.pendingAutoRightUpSeq++;
        self.pendingAutoRightUp = NO;
        void_input_mouse_button(1, 0);
    }
    [self restoreSavedDirectUiCursorIfIdle];
}

- (void)setVirtualHoldLeftDownState:(BOOL)hold {
    if (self.virtualHoldLeftDown == hold) return;
    if (hold) {
        /* Cancel any pending auto-release so normal taps cannot drop the Touchpad Hold. */
        self.pendingAutoLeftUpSeq++;
        self.pendingAutoLeftUp = NO;
        self.virtualHoldLeftDown = YES;
        void_input_mouse_button(0, 1);
    } else {
        self.virtualHoldLeftDown = NO;
        self.pendingAutoLeftUpSeq++;
        self.pendingAutoLeftUp = NO;
        void_input_mouse_button(0, 0);
    }
    if (self.onVirtualHoldChanged) self.onVirtualHoldChanged(hold);
}

- (void)releaseVirtualHoldIfNeeded {
    if (self.virtualHoldLeftDown) {
        [self setVirtualHoldLeftDownState:NO];
    }
}

- (void)releaseDirectShiftIfHeld {
    self.shiftClickSeq++;
    if (self.shiftKeyHeldByDirect) {
        self.shiftKeyHeldByDirect = NO;
        void_input_key(0x10, 0); /* VK_SHIFT up */
    }
}

- (void)pulseLongPressShiftRingAt:(CGPoint)pt {
    UIColor *gold = [UIColor colorWithRed:1.00 green:0.70 blue:0.18 alpha:1.0];
    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-24, -24, 48, 48)].CGPath;
    ring.position = pt;
    ring.fillColor = [gold colorWithAlphaComponent:0.18].CGColor;
    ring.strokeColor = [gold colorWithAlphaComponent:0.95].CGColor;
    ring.lineWidth = 2.4;
    [self.layer addSublayer:ring];

    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @(0.55);
    scale.toValue = @(1.55);
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @(1.0);
    fade.toValue = @(0.0);
    CAAnimationGroup *grp = [CAAnimationGroup animation];
    grp.animations = @[scale, fade];
    grp.duration = 0.36;
    grp.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    grp.fillMode = kCAFillModeForwards;
    grp.removedOnCompletion = NO;
    [ring addAnimation:grp forKey:@"longPressShiftRing"];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [ring removeFromSuperlayer];
    });
}

- (void)sendShiftLeftClickAt:(CGPoint)pt {
    [self flushPendingAutoButtonUps];
    [self releaseDirectShiftIfHeld];
    [self warpCursorTo:pt];
    uint32_t seq = ++self.shiftClickSeq;
    self.shiftKeyHeldByDirect = YES;
    void_input_key(0x10, 1); /* VK_SHIFT down */
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        Sims2MetalView *ss = weakSelf;
        if (!ss || ss.shiftClickSeq != seq) return;
        void_input_mouse_button(0, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            Sims2MetalView *ss2 = weakSelf;
            if (!ss2 || ss2.shiftClickSeq != seq) return;
            if (!ss2.virtualHoldLeftDown) {
                void_input_mouse_button(0, 0);
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(24 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                Sims2MetalView *ss3 = weakSelf;
                if (!ss3 || ss3.shiftClickSeq != seq) return;
                if (ss3.shiftKeyHeldByDirect) {
                    ss3.shiftKeyHeldByDirect = NO;
                    void_input_key(0x10, 0); /* VK_SHIFT up */
                }
            });
        });
    });
}

- (void)sendTrackedLeftClickAt:(CGPoint)pt releaseAfterMs:(int64_t)ms {
    [self flushPendingAutoButtonUps];
    [self warpCursorTo:pt];
    if (!self.virtualHoldLeftDown) {
        void_input_mouse_button(0, 1);
        [self scheduleAutoButtonUp:0 afterMs:ms];
    }
}

- (void)releasePendingPickupClickIfNeeded {
    if (self.pickupClickPending) {
        self.pickupClickSeq++;
        self.pickupClickPending = NO;
        if (!self.virtualHoldLeftDown) {
            void_input_mouse_button(0, 0);
        }
    }
}

- (void)moveCursorTo:(CGPoint)pt {
    int x = 0, y = 0; [self mapPoint:pt toX:&x y:&y];
    void_input_set_cursor(x, y);
    void_input_mouse_warp(x, y);
    void_input_mouse_move(1, 0);
    void_input_mouse_move(-1, 0);
}

- (void)endTilt2IfNeeded {
    if (self.tilt2Engaged) {
        void_input_mouse_button(2, 0); /* MiddleUp */
        self.tilt2Engaged = NO;
        self.tilt2AccumY = 0.0;
        ilog("[tilt2] 2-finger middle-mouse vertical tilt ended");
    }
}

- (void)endAllCameraGestures {
    [self endTilt2IfNeeded];
    if (self.pan1Engaged || self.pan2Engaged || self.pinch2Engaged || self.rot2Engaged) {
        s2_touch_camera_contact(0);
    }
    self.pan1Engaged = NO;
    self.pan1PickDone = NO;
    self.pan1PickResult = 0;
    self.catalogRegionTouch = NO;
    self.pan2Engaged = NO;
    self.pinch2Engaged = NO;
    self.rot2Engaged = NO;
    self.rot2Used = NO;
    self.tilt2Used = NO;
    self.suppressTap2 = NO;
}

- (void)resetTouchState {
    self.touchSeq++;
    self.longPressShiftSeq++;
    self.longPressShiftFired = NO;
    [self releaseDirectShiftIfHeld];
    [self releasePendingPickupClickIfNeeded];
    [self flushPendingAutoButtonUps];
    if (self.pointerButtonDown) {
        void_input_mouse_button(self.pointerButtonIndex, 0);
        self.pointerButtonDown = NO;
    }
    if (self.buyAnchorTouch) {
        if (self.buyRotateLocked) void_input_mouse_button(0, 0);
        self.buyAnchorTouch = nil;
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
    }
    if (self.draggingLeft) {
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
    }
    [self releaseVirtualHoldIfNeeded];
    self.topEdgeGuardTouch = NO;
    [self setInvHolding:NO reason:"reset"];
    self.townMoveLotHeld = NO;
    self.lastTownLotMoveNs = 0;
    self.invPickupGraceUntilNs = 0;
    self.pan1PickSeq = 0;
    self.pendingInvTapSeq = 0;
    self.primaryDragTouch = nil;
    self.secondFingerTouch = nil;
    self.hasSavedDirectUiCursor = NO;
    if (self.cameraOrbitMode) s2_touch_camera_contact(0);
    [self endAllCameraGestures];
    self.multiTouchActive = NO;
}

- (void)armInventoryPickupGrace {
    self.invPickupGraceUntilNs = void_monotonic_ns() + 220ull * NSEC_PER_MSEC;
}

- (void)setInvHolding:(BOOL)hold reason:(const char *)reason {
    if (self.invHoldingItem != hold) {
        ilog("[inv-state] hold %d->%d reason=%s tool=%d eng=%d ctx=%X",
             self.invHoldingItem ? 1 : 0, hold ? 1 : 0, reason,
             s2_touch_tool(), s2_ios_inv_tool_holding(), s2_touch_context());
        self.invHoldingItem = hold;
        if (hold) {
            [self armInventoryPickupGrace];
        }
    }
}

- (void)syncTownToolState {
    int sub = is_town_mode() ? s2_ios_town_tool_subkind() : 0;
    uint64_t tok = s2_touch_tool_token();
    if (sub != 2 || tok != self.lastTownToolToken) {
        self.townMoveLotHeld = NO;
        self.lastTownToolToken = tok;
    }
}

- (BOOL)isEffectivelyHoldingTownLot {
    if (!is_town_mode() || s2_touch_tool() != 7) return NO;
    int sub = s2_ios_town_tool_subkind();
    if (sub == 1) return YES; /* PlaceNewLot / PlaceLotFromInventory */
    if (sub == 2) return self.townMoveLotHeld; /* MoveLot only after picking up a lot */
    return NO;
}

- (BOOL)isEffectivelyHoldingInventoryObject {
    int eng = s2_ios_inv_tool_holding();
    BOOL inGrace = self.pickupClickPending || (self.pendingInvTapSeq != 0) ||
                   (void_monotonic_ns() < self.invPickupGraceUntilNs);
    return s2_inv_effective_holding(eng, self.invHoldingItem ? 1 : 0, inGrace ? 1 : 0) != 0;
}

- (BOOL)isHoldingAnyObject {
    if (is_holding_object() || [self isEffectivelyHoldingTownLot] || is_build_rotatable_tool()) return YES;
    return (s2_touch_tool() == 8 || is_inventory_buy_like_mode()) && [self isEffectivelyHoldingInventoryObject];
}

- (BOOL)isObjectPlacementModeActive {
    return is_object_placement_mode();
}

- (void)notifyVirtualLeftClickAtGameX:(int)gx y:(int)gy {
    if (![self isFirstResponder] && s2_ios_focused_text_editable()) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(self.pickQueue, ^{
            int kind = s2_touch_pick(gx, gy);
            if ((kind & 16) == 0) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                Sims2MetalView *ss = weakSelf;
                if (ss && ![ss isFirstResponder]) {
                    [ss clearCheatPreview];
                    [ss becomeFirstResponder];
                }
            });
        });
    }
    int curTool = s2_touch_tool();
    BOOL inInvCtx = is_live_mode() || curTool == 8 || is_inventory_buy_like_mode();
    if (!inInvCtx) return;
    if (self.invHoldingItem || curTool == 8) {
        [self armInventoryPickupGrace];
    }
    int tapTool = curTool;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.pickQueue, ^{
        int kind = s2_touch_pick(gx, gy);
        dispatch_async(dispatch_get_main_queue(), ^{
            Sims2MetalView *ss = weakSelf;
            if (!ss) return;
            int resolvedTool = s2_touch_tool();
            BOOL resolvedCtx = is_live_mode() || resolvedTool == 8 || is_inventory_buy_like_mode();
            BOOL nextHold = (s2_inv_on_pending_pick_resolved(ss.invHoldingItem,
                                                             resolvedCtx,
                                                             resolvedTool,
                                                             tapTool,
                                                             kind) != 0);
            [ss setInvHolding:nextHold reason:"virtual_click"];
        });
    });
}

- (void)syncInventoryBuyLikeMode {
    BOOL nowInvBuyLike = is_inventory_buy_like_mode();
    if (self.wasInventoryBuyLikeMode && !nowInvBuyLike) {
        [self releasePendingPickupClickIfNeeded];
        if (self.buyRotateLocked || self.draggingLeft) {
            void_input_mouse_button(0, 0);
        }
        self.buyAnchorTouch = nil;
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        self.draggingLeft = NO;
        self.secondFingerTouch = nil;
        self.catalogRegionTouch = NO;
        self.pan1PickSeq = 0;
        self.pendingInvTapSeq = 0;
        self.invPickupGraceUntilNs = 0;
    }
    int curTool = s2_touch_tool();
    BOOL nextHold = (s2_inv_on_mode_sync(self.invHoldingItem,
                                         self.wasInventoryBuyLikeMode,
                                         nowInvBuyLike,
                                         is_live_mode(),
                                         curTool) != 0);
    if (curTool == 8) {
        int eng = s2_ios_inv_tool_holding();
        BOOL inGrace = self.pickupClickPending || (self.pendingInvTapSeq != 0) ||
                       (void_monotonic_ns() < self.invPickupGraceUntilNs);
        nextHold = (s2_inv_effective_holding(eng, nextHold ? 1 : 0, inGrace ? 1 : 0) != 0);
    }
    [self setInvHolding:nextHold reason:"mode_sync"];
    self.wasInventoryBuyLikeMode = nowInvBuyLike;
}

- (void)handleSecondFingerLifted:(NSSet<UITouch *> *)ts allowUnfreeze:(BOOL)allowUnfreeze {
    if (!self.secondFingerTouch || ![ts containsObject:self.secondFingerTouch]) return;
    UITouch *second = self.secondFingerTouch;
    uint64_t tapMs = (void_monotonic_ns() - self.secondFingerStartNs) / 1000000ull;
    CGPoint endPt = [second locationInView:self];
    CGFloat tapMoved = hypot(endPt.x - self.secondFingerStartPt.x, endPt.y - self.secondFingerStartPt.y);
    BOOL didRotateCam = self.rot2Used;
    self.secondFingerTouch = nil;
    if (self.rot2Engaged) {
        self.rot2Engaged = NO;
        if (!self.pan1Engaged && !self.pan2Engaged && !self.pinch2Engaged) {
            s2_touch_camera_contact(0);
        }
    }
    self.rot2Used = NO;
    if (!didRotateCam && tapMs < 250 && tapMoved < 15.0) {
        /* Finish any in-flight pickup click before warping and rotating so LeftDown is never held during 0xBE. */
        [self releasePendingPickupClickIfNeeded];
        if (allowUnfreeze && !self.buyCancelled) {
            unfreeze_held_object();
        }
        if (!allowUnfreeze || !self.buyCancelled) {
            [self warpCursorTo:self.lastTouchPt];
            pulse_key(0xBE); /* '.' rotates furniture 90 deg clockwise */
        }
    }
}

- (void)onCameraRotate:(UIRotationGestureRecognizer *)gr {
    BOOL itemHeld = (self.buyAnchorTouch != nil) || (self.draggingLeft && self.primaryDragTouch != nil);
    BOOL holdingItemWithSecond = itemHeld && (self.secondFingerTouch != nil);
    if (self.touchpadModeActive || (itemHeld && !self.secondFingerTouch) || self.tilt2Engaged || self.cameraOrbitMode || !is_world_camera_context()) {
        if (self.rot2Engaged) {
            self.rot2Engaged = NO;
            if (!self.pan1Engaged && !self.pan2Engaged && !self.pinch2Engaged) {
                s2_touch_camera_contact(0);
            }
        }
        gr.rotation = 0.0;
        return;
    }
    if (gr.state == UIGestureRecognizerStateBegan) {
        self.rot2Engaged = NO;
        return;
    }
    if (gr.state == UIGestureRecognizerStateChanged) {
        if (!self.rot2Engaged) {
            if (fabs(gr.rotation) < 0.08) return;
            self.rot2Engaged = YES;
            self.rot2Used = YES;
            if (!holdingItemWithSecond) {
                self.multiTouchActive = YES;
                self.pan1Engaged = NO;
                self.catalogRegionTouch = NO;
                if (self.draggingLeft) {
                    void_input_mouse_button(0, 0);
                    self.draggingLeft = NO;
                }
            }
            s2_touch_camera_contact(1);
            gr.rotation = 0.0;
            ilog("[rot2] 2-finger camera rotation engaged");
            return;
        }
        CGFloat delta = gr.rotation;
        if (fabs(delta) >= 0.002) {
            if (s2_touch_camera(0.0f, 0.0f, (float)delta, 0.0f, 0.0f)) {
                gr.rotation = 0.0;
            }
        }
        return;
    }
    if (gr.state == UIGestureRecognizerStateEnded ||
        gr.state == UIGestureRecognizerStateCancelled ||
        gr.state == UIGestureRecognizerStateFailed) {
        if (self.rot2Engaged) {
            self.rot2Engaged = NO;
            if (!self.pan1Engaged && !self.pan2Engaged && !self.pinch2Engaged) {
                s2_touch_camera_contact(0);
            }
            ilog("[rot2] 2-finger camera rotation ended");
        }
    }
}

- (void)onPointerHover:(UIHoverGestureRecognizer *)gr API_AVAILABLE(ios(13.4)) {
    if (gr.state == UIGestureRecognizerStateBegan || gr.state == UIGestureRecognizerStateChanged) {
        if (is_holding_object()) unfreeze_held_object();
        [self moveCursorTo:[gr locationInView:self]];
    }
}

- (void)onTrackpadScroll:(UIPanGestureRecognizer *)gr API_AVAILABLE(ios(13.4)) {
    if (gr.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [gr translationInView:self];
        if (fabs(t.y) >= 2.0) {
            void_input_mouse_wheel((int)(t.y * 4.0));
            [gr setTranslation:CGPointZero inView:self];
        }
    }
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;
    if (@available(iOS 13.4, *)) {
        for (UIPress *pr in presses) {
            if (!pr.key) continue;
            uint32_t vk = hid_to_vk(pr.key.keyCode);
            if (vk) {
                if (vk == 0x0D) {
                    [self evaluateCheatCommand:self.cheatBuffer];
                }
                void_input_key(vk, 1);
                handled = YES;
            }
        }
    }
    if (!handled) [super pressesBegan:presses withEvent:event];
}

- (void)pressesEnded:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    BOOL handled = NO;
    if (@available(iOS 13.4, *)) {
        for (UIPress *pr in presses) {
            if (!pr.key) continue;
            uint32_t vk = hid_to_vk(pr.key.keyCode);
            if (vk) {
                void_input_key(vk, 0);
                handled = YES;
            }
        }
    }
    if (!handled) [super pressesEnded:presses withEvent:event];
}

- (void)pressesCancelled:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    [self pressesEnded:presses withEvent:event];
}

- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    atomic_store(&g_preview_touch_state, (void_monotonic_ns() & ~UINT64_C(1)) | 1u);
    if (self.onCanvasTouchBegan) self.onCanvasTouchBegan();
    [self syncInventoryBuyLikeMode];
    [self syncTownToolState];
    self.touchSeq++;
    self.longPressShiftSeq++;
    self.longPressShiftFired = NO;
    if (@available(iOS 13.4, *)) {
        UITouch *ptTouch = [ts anyObject];
        if (ptTouch && ptTouch.type == UITouchTypeIndirectPointer) {
            if (is_holding_object()) unfreeze_held_object();
            CGPoint pt = [ptTouch locationInView:self];
            [self warpCursorTo:pt];
            int btn = (e.buttonMask & UIEventButtonMaskSecondary) ? 1 : 0;
            self.pointerButtonIndex = btn;
            self.pointerButtonDown = YES;
            void_input_mouse_button(btn, 1);
            return;
        }
    }
    NSArray<UITouch *> *all = e.allTouches.allObjects;
    if (self.buyAnchorTouch && all.count >= 3) {
        self.buyCancelled = YES;
        [self setInvHolding:NO reason:"3finger_cancel"];
        self.townMoveLotHeld = NO;
        self.pan1PickSeq = 0;
        self.pendingInvTapSeq = 0;
        [self releasePendingPickupClickIfNeeded];
        self.secondFingerTouch = nil;
        if (self.rot2Engaged) {
            self.rot2Engaged = NO;
            if (!self.pan1Engaged && !self.pan2Engaged && !self.pinch2Engaged) {
                s2_touch_camera_contact(0);
            }
        }
        self.rot2Used = NO;
        if (self.buyRotateLocked) { void_input_mouse_button(0, 0); self.buyRotateLocked = NO; }
        pulse_key(0x1B); /* Esc to cancel placement */
        ilog("[buy] 3-finger cancel");
        return;
    }
    if (all.count >= 3) {
        /* 3-finger camera rotation gesture removed: cleanly release active drags/gestures without rotating. */
        [self endTilt2IfNeeded];
        if (self.pan1Engaged || self.pan2Engaged || self.pinch2Engaged || self.rot2Engaged) {
            s2_touch_camera_contact(0);
        }
        self.multiTouchActive = YES;
        self.pan1Engaged = NO;
        self.pan2Engaged = NO;
        self.pinch2Engaged = NO;
        self.rot2Engaged = NO;
        self.catalogRegionTouch = NO;
        self.suppressTap2 = YES;
        [self setInvHolding:NO reason:"3finger_reset"];
        self.townMoveLotHeld = NO;
        self.pan1PickSeq = 0;
        self.pendingInvTapSeq = 0;
        self.secondFingerTouch = nil;
        if (self.draggingLeft) {
            if (is_build_drag_or_rotate_tool() || is_build_place_rotate_tool()) pulse_key(0x1B);
            void_input_mouse_button(0, 0);
            self.draggingLeft = NO;
        }
        return;
    }
    if (all.count == 2 && self.buyAnchorTouch && !self.buyCancelled) {
        uint64_t heldMs = (void_monotonic_ns() - self.buyAnchorStartNs) / 1000000ull;
        CGPoint cur = self.lastTouchPt;
        CGFloat moved = hypot(cur.x - self.startPt.x, cur.y - self.startPt.y);
        if (heldMs >= 150 || moved >= 15.0) {
            UITouch *second = (all[0] == self.buyAnchorTouch) ? all[1] : all[0];
            self.secondFingerTouch = second;
            self.secondFingerStartNs = void_monotonic_ns();
            self.secondFingerStartPt = [second locationInView:self];
            self.rot2Used = NO;
            return;
        }
        /* Both fingers landed together: fall through to normal 2-finger camera tilt/zoom/rotate */
        [self releasePendingPickupClickIfNeeded];
        self.buyAnchorTouch = nil;
    }
    if (all.count == 2 && self.draggingLeft && self.primaryDragTouch && !self.pan1Engaged &&
        (is_holding_object() || is_inventory_buy_like_mode() || self.catalogRegionTouch ||
         is_build_rotatable_tool())) {
        uint64_t heldMs = (void_monotonic_ns() - self.primaryTouchStartNs) / 1000000ull;
        CGPoint cur = self.lastTouchPt;
        CGFloat moved = hypot(cur.x - self.startPt.x, cur.y - self.startPt.y);
        if (heldMs >= 150 || moved >= 15.0) {
            /* 2nd-finger landed while dragging an item in Live Mode / Inventory: defer rotate vs twist
             * until 2nd finger lifts so 2-finger camera twist does not accidentally rotate the item. */
            UITouch *second = (all[0] == self.primaryDragTouch) ? all[1] : all[0];
            self.secondFingerTouch = second;
            self.secondFingerStartNs = void_monotonic_ns();
            self.secondFingerStartPt = [second locationInView:self];
            self.rot2Used = NO;
            return;
        }
    }
    if (all.count == 2) {
        BOOL wasPan1 = self.pan1Engaged;
        self.pan1Engaged = NO;
        self.catalogRegionTouch = NO;
        self.topEdgeGuardTouch = NO;
        self.primaryDragTouch = nil;
        self.secondFingerTouch = nil;
        self.multiTouchActive = YES;
        self.pan2Engaged = NO;
        self.pinch2Engaged = NO;
        self.rot2Engaged = NO;
        self.rot2Used = NO;
        [self endTilt2IfNeeded];
        self.tilt2Used = NO;
        self.suppressTap2 = wasPan1;
        self.twoFingerStartNs = void_monotonic_ns();
        if (self.draggingLeft) { void_input_mouse_button(0, 0); self.draggingLeft = NO; }
        CGPoint p0 = [all[0] locationInView:self], p1 = [all[1] locationInView:self];
        self.pan2StartCenter = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
        self.pan2LastNorm = [self normPoint:self.pan2StartCenter];
        self.tilt2LastY = self.pan2StartCenter.y;
        self.tilt2AccumY = 0.0;
        self.initialPinchDist = hypot(p1.x - p0.x, p1.y - p0.y);
        self.lastPinchDist = self.initialPinchDist;
        ilog("[pan2] 2-finger start");
        return;
    }
    UITouch *t = [ts anyObject]; if (!t) return;
    CGPoint pt = [t locationInView:self];
    if (self.cameraOrbitMode) {
        self.lastOrbitPt = pt;
        s2_touch_camera_contact(1);
        return;
    }
    self.multiTouchActive = NO;
    self.draggingLeft = NO;
    self.primaryDragTouch = t;
    self.secondFingerTouch = nil;
    self.primaryTouchStartNs = void_monotonic_ns();
    self.pan1Engaged = NO;
    self.pan1PickDone = NO;
    self.pan1PickResult = 0;
    self.pan1PickSeq = 0;
    self.startPt = pt;
    self.lastTouchPt = pt;
    self.topEdgeGuardTouch = (s2_ios_is_top_system_edge(pt.y, self.bounds.size.height, self.safeAreaInsets.top) != 0);
    if (self.topEdgeGuardTouch) {
        /* Top system bezel (Control Center / Notification Center pull-down):
         * prevent immediate camera pan or drag before iPadOS delivers touchesCancelled. */
        self.catalogRegionTouch = NO;
        self.buyAnchorTouch = nil;
        return;
    }
    BOOL placementMode = is_object_placement_mode();
    self.catalogRegionTouch = placementMode && (pt.y >= self.bounds.size.height * 0.62);
    BOOL effInvHold = [self isEffectivelyHoldingInventoryObject];
    BOOL isInvWorldTouch = (s2_inv_should_anchor_world_touch(s2_touch_tool(), self.catalogRegionTouch, effInvHold) != 0);
    BOOL isTownLotWorldTouch = [self isEffectivelyHoldingTownLot] && !self.catalogRegionTouch;
    BOOL isBuildPlaceWorldTouch = is_build_place_rotate_tool() && !self.catalogRegionTouch;
    if (is_holding_object() || isInvWorldTouch || isTownLotWorldTouch || isBuildPlaceWorldTouch) {
        unfreeze_held_object();
        [self warpCursorTo:pt];
        self.buyAnchorTouch = t;
        self.buyAnchorStartNs = void_monotonic_ns();
        self.lastTownLotMoveNs = 0;
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        return;
    }
    [self warpCursorTo:pt];
    self.buyAnchorTouch = nil;
    uint32_t seq = self.touchSeq;
    if (is_pan1_allowed_state() || placementMode) {
        self.pan1PickSeq = seq;
        int gx = 0, gy = 0;
        [self mapPoint:pt toX:&gx y:&gy];
        __weak typeof(self) weakSelf = self;
        dispatch_async(self.pickQueue, ^{
            int kind = s2_touch_pick(gx, gy);
            dispatch_async(dispatch_get_main_queue(), ^{
                Sims2MetalView *strongSelf = weakSelf;
                if (!strongSelf) return;
                if (strongSelf.pendingInvTapSeq == seq) {
                    int tapTool = strongSelf.pendingInvTapTool;
                    strongSelf.pendingInvTapSeq = 0;
                    int resolvedTool = s2_touch_tool();
                    BOOL resolvedCtx = is_live_mode() || resolvedTool == 8 || is_inventory_buy_like_mode();
                    BOOL nextHold = (s2_inv_on_pending_pick_resolved(strongSelf.invHoldingItem,
                                                                     resolvedCtx,
                                                                     resolvedTool,
                                                                     tapTool,
                                                                     kind) != 0);
                    [strongSelf setInvHolding:nextHold reason:"pending_pick"];
                }
                if (strongSelf.touchSeq != seq) return;
                strongSelf.pan1PickResult = kind;
                strongSelf.pan1PickDone = YES;
                if (is_object_placement_mode()) {
                    if ((kind & 64) != 0) {
                        strongSelf.catalogRegionTouch = YES;
                    } else if (((kind & 3) == 2) || ((kind & 8192) != 0)) {
                        /* Explicitly picked 3D world floor/object rather than bottom catalog/inventory UI. */
                        strongSelf.catalogRegionTouch = NO;
                    }
                }
            });
        });
    }
    int curTool = s2_touch_tool();
    BOOL canLongPressShift = !self.touchpadModeActive && self.testingCheatsEnabled && is_live_mode() &&
                             !placementMode && curTool != 8 && !is_holding_object() &&
                             !is_inventory_buy_like_mode() && !self.catalogRegionTouch;
    if (canLongPressShift) {
        uint32_t lpSeq = self.longPressShiftSeq;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(450 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            Sims2MetalView *ss = weakSelf;
            if (!ss || ss.longPressShiftSeq != lpSeq || ss.touchSeq != seq || ss.primaryDragTouch != t) return;
            if (ss.touchpadModeActive || !ss.testingCheatsEnabled || !is_live_mode() ||
                ss.multiTouchActive || ss.pan1Engaged || ss.rot2Engaged || ss.tilt2Engaged ||
                ss.draggingLeft || is_holding_object() || is_object_placement_mode() ||
                is_inventory_buy_like_mode() || s2_touch_tool() == 8) {
                return;
            }
            if (hypot(ss.lastTouchPt.x - ss.startPt.x, ss.lastTouchPt.y - ss.startPt.y) >= 10.0) {
                return;
            }
            ss.longPressShiftFired = YES;
            UIImpactFeedbackGenerator *h = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [h impactOccurred];
            [ss pulseLongPressShiftRingAt:ss.startPt];
            [ss sendShiftLeftClickAt:ss.startPt];
            ilog("[cheat] direct long-press Shift+click fired");
        });
    } else {
        BOOL allowAutoDrag = !placementMode || is_build_drag_or_rotate_tool() || (curTool == 7 && !is_town_mode());
        if (allowAutoDrag) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(160 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                int laterTool = s2_touch_tool();
                BOOL laterAllow = !is_object_placement_mode() || is_build_drag_or_rotate_tool() || (laterTool == 7 && !is_town_mode());
                if (self.touchSeq == seq && laterAllow && !self.multiTouchActive && !self.draggingLeft && !self.pan1Engaged &&
                    !self.rot2Engaged && !self.tilt2Engaged) {
                    [self warpCursorTo:self.startPt];
                    void_input_mouse_button(0, 1);
                    self.draggingLeft = YES;
                }
            });
        }
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.pointerButtonDown) {
        if (is_holding_object()) unfreeze_held_object();
        UITouch *ptTouch = [ts anyObject];
        if (ptTouch) [self moveCursorTo:[ptTouch locationInView:self]];
        return;
    }
    NSArray<UITouch *> *all = e.allTouches.allObjects;
    if (self.buyAnchorTouch) {
        if (![ts containsObject:self.buyAnchorTouch]) return;
        if (self.pickupClickPending) {
            self.lastTouchPt = [self.buyAnchorTouch locationInView:self];
            return;
        }
        if (self.rot2Engaged) return;
        if (!self.buyCancelled) {
            unfreeze_held_object();
            CGPoint cur = [self.buyAnchorTouch locationInView:self];
            if ([self isEffectivelyHoldingTownLot]) {
                uint64_t nowNs = void_monotonic_ns();
                if (nowNs - self.lastTownLotMoveNs < 16ull * NSEC_PER_MSEC) {
                    if (self.buyRotateLocked) self.lastBuyPt = cur;
                    self.lastTouchPt = cur;
                    return;
                }
                self.lastTownLotMoveNs = nowNs;
            }
            if (self.buyRotateLocked) {
                [self moveCursorFrom:self.lastBuyPt to:cur];
                self.lastBuyPt = cur;
            } else {
                [self moveCursorFrom:self.lastTouchPt to:cur];
            }
            self.lastTouchPt = cur;
        }
        return;
    }
    if (self.draggingLeft && self.primaryDragTouch && all.count == 2 && !self.multiTouchActive) {
        /* 2nd finger landed during an active Live Mode / Inventory drag:
         * pause item movement while twisting the camera, and keep cursor locked to primaryDragTouch. */
        if (self.rot2Engaged) return;
        if ([ts containsObject:self.primaryDragTouch]) {
            CGPoint cur = [self.primaryDragTouch locationInView:self];
            [self moveCursorFrom:self.lastTouchPt to:cur];
            self.lastTouchPt = cur;
        }
        return;
    }
    if (all.count >= 3) {
        return;
    }
    if (all.count == 2 || self.multiTouchActive) {
        if (all.count == 2) {
            CGPoint p0 = [all[0] locationInView:self], p1 = [all[1] locationInView:self];
            CGFloat dist = hypot(p1.x - p0.x, p1.y - p0.y);
            CGPoint c = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
            CGFloat distDelta = dist - self.initialPinchDist;
            CGFloat vx = c.x - self.pan2StartCenter.x;
            CGFloat vy = c.y - self.pan2StartCenter.y;
            CGFloat moveDelta = hypot(vx, vy);

            if (!self.pan2Engaged && !self.pinch2Engaged && !self.tilt2Engaged) {
                if (!self.touchpadModeActive && fabs(distDelta) > 26.0 && fabs(distDelta) > moveDelta * 1.2) {
                    self.pinch2Engaged = YES;
                    self.lastPinchDist = dist;
                    s2_touch_camera_contact(1);
                    ilog("[pinch2] zoom engaged");
                } else if (!self.rot2Engaged && is_world_camera_context() &&
                           fabs(vy) > 16.0 && fabs(vy) > fabs(vx) * 1.15 && fabs(distDelta) < 26.0) {
                    /* Emulate Middle-Mouse-Button vertical drag from screen center for smooth pitch/tilt. */
                    int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
                    if (sw <= 0) sw = g_native_w; if (sh <= 0) sh = g_native_h;
                    void_input_set_cursor(sw / 2, sh / 2);
                    void_input_mouse_warp(sw / 2, sh / 2);
                    void_input_mouse_button(2, 1); /* MiddleDown */
                    self.tilt2Engaged = YES;
                    self.tilt2Used = YES;
                    self.tilt2LastY = c.y;
                    self.tilt2AccumY = 0.0;
                    ilog("[tilt2] 2-finger middle-mouse vertical tilt engaged");
                } else if (!self.rot2Engaged && fabs(vx) > 22.0 && fabs(vx) > fabs(vy) * 1.3) {
                    self.pan2Engaged = YES;
                    self.pan2LastNorm = [self normPoint:c];
                    s2_touch_camera_contact(1);
                    ilog("[pan2] native 1:1 pan engaged");
                }
                return;
            }
            if (self.tilt2Engaged) {
                CGFloat dyPt = c.y - self.tilt2LastY;
                self.tilt2LastY = c.y;
                int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
                if (sh <= 0) sh = g_native_h;
                CGFloat scaleY = self.bounds.size.height > 0 ? ((CGFloat)sh / self.bounds.size.height) : 1.0;
                self.tilt2AccumY += dyPt * scaleY * 0.85;
                int stepY = (int)trunc(self.tilt2AccumY);
                if (stepY != 0) {
                    self.tilt2AccumY -= (CGFloat)stepY;
                    void_input_mouse_move(0, stepY); /* Pure vertical MMB drag */
                }
                return;
            }
            if (self.pinch2Engaged) {
                CGFloat d = dist - self.lastPinchDist;
                if (fabs(d) >= 4.0) {
                    void_input_mouse_wheel((int)(d * 3.0));
                    self.lastPinchDist = dist;
                }
                return;
            }
            if (self.pan2Engaged) {
                CGPoint curNorm = [self normPoint:c];
                float dx = (float)(curNorm.x - self.pan2LastNorm.x);
                float dy = (float)(curNorm.y - self.pan2LastNorm.y);
                if (fabsf(dx) > 0.0015f || fabsf(dy) > 0.0015f) {
                    if (s2_touch_camera(dx, dy, 0.0f, 0.0f, 0.0f)) {
                        self.pan2LastNorm = curNorm;
                    }
                }
            }
        }
        return;
    }
    UITouch *t = self.primaryDragTouch ? self.primaryDragTouch : [ts anyObject];
    if (!t || ![ts containsObject:t]) return;
    CGPoint pt = [t locationInView:self];
    CGPoint prevPt = self.lastTouchPt;
    self.lastTouchPt = pt;
    if (self.topEdgeGuardTouch) {
        return;
    }
    if (self.cameraOrbitMode) {
        CGSize b = self.bounds.size;
        CGFloat rawDx = pt.x - self.lastOrbitPt.x, rawDy = pt.y - self.lastOrbitPt.y;
        self.lastOrbitPt = pt;
        float radians = (fabs(rawDx) > fabs(rawDy) * 1.3 && b.width > 0) ? (float)(rawDx / b.width) * 4.5f : 0.0f;
        float pitch = (fabs(rawDy) > fabs(rawDx) * 1.3 && b.height > 0) ? (float)(-rawDy / b.height) * 2.2f : 0.0f;
        if (radians != 0.0f || pitch != 0.0f) s2_touch_camera(0.0f, 0.0f, radians, 0.0f, pitch);
        return;
    }
    if (self.draggingLeft && (is_holding_object() || is_inventory_buy_like_mode() || is_build_place_rotate_tool()) && hypot(pt.x - self.startPt.x, pt.y - self.startPt.y) >= 10.0) {
        /* Finish the pickup click and promote this finger to Buy-mode anchor dragging. */
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
        unfreeze_held_object();
        self.buyAnchorTouch = t;
        self.buyAnchorStartNs = void_monotonic_ns();
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        if (s2_inv_should_hold_on_drag_out(0, s2_touch_tool(), is_inventory_buy_like_mode())) {
            [self setInvHolding:YES reason:"drag_promote"];
        }
        [self moveCursorFrom:prevPt to:pt];
        return;
    }
    if (self.pan1Engaged) {
        CGPoint curNorm = [self normPoint:pt];
        float dx = (float)(curNorm.x - self.pan1LastNorm.x);
        float dy = (float)(curNorm.y - self.pan1LastNorm.y);
        if (fabsf(dx) > 0.0012f || fabsf(dy) > 0.0012f) {
            if (s2_touch_camera(dx, dy, 0.0f, 0.0f, 0.0f)) {
                self.pan1LastNorm = curNorm;
            }
        }
        return;
    }
    CGFloat moved1 = hypot(pt.x - self.startPt.x, pt.y - self.startPt.y);
    BOOL placementMode = is_object_placement_mode();
    BOOL pickIsWorld = self.pan1PickDone && (((self.pan1PickResult & 3) == 2) || ((self.pan1PickResult & 8192) != 0));
    BOOL pickIsCatalogUI = self.pan1PickDone && (
        ((self.pan1PickResult & 64) != 0) ||
        (((self.pan1PickResult & 3) == 1) && !(self.pan1PickResult & 8192) && (self.startPt.y >= self.bounds.size.height * 0.62))
    );
    BOOL pickIsCatalogThumb = self.pan1PickDone && (is_live_mode() || is_town_mode()) && ((self.pan1PickResult & 64) != 0);
    BOOL inBottomZone = (self.startPt.y >= self.bounds.size.height * 0.62);
    BOOL inCatalog = !pickIsWorld && ((placementMode && pickIsCatalogUI) || pickIsCatalogThumb);
    static uint32_t lastDiagSeq = UINT32_MAX;
    if (inCatalog && !self.draggingLeft && !is_holding_object()) {
        if (moved1 >= 10.0) {
            /* Drag out of Catalog/Inventory: send clean pickup click (LeftDown -> 25ms -> LeftUp)
             * without moving cursor while LeftDown is held, then move to lastTouchPt. */
            uint32_t seq = self.touchSeq;
            uint32_t pseq = ++self.pickupClickSeq;
            self.pickupClickPending = YES;
            [self warpCursorTo:self.startPt];
            void_input_mouse_button(0, 1);
            self.draggingLeft = NO;
            self.buyAnchorTouch = t;
            self.buyAnchorStartNs = void_monotonic_ns();
            self.buyRotateLocked = NO;
            self.buyCancelled = NO;
            self.catalogRegionTouch = NO;
            if (s2_inv_should_hold_on_drag_out(is_live_mode(), s2_touch_tool(), is_inventory_buy_like_mode())) {
                [self setInvHolding:YES reason:"catalog_drag"];
                [self armInventoryPickupGrace];
            }
            if (self.touchSeq != lastDiagSeq) {
                lastDiagSeq = self.touchSeq;
                ilog("[inv-touch] ctx=%X tool=%d pickDone=%d pick=%d inCatalog=%d pan1=%d buyAnchor=%d",
                     s2_touch_context(), s2_touch_tool(), self.pan1PickDone, self.pan1PickResult,
                     inCatalog, 0, self.buyAnchorTouch != nil);
            }
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                Sims2MetalView *ss = weakSelf;
                if (!ss || ss.pickupClickSeq != pseq || !ss.pickupClickPending) return;
                ss.pickupClickPending = NO;
                if (!ss.virtualHoldLeftDown) {
                    void_input_mouse_button(0, 0);
                }
                if (ss.touchSeq == seq && ss.buyAnchorTouch) {
                    [ss moveCursorFrom:ss.startPt to:ss.lastTouchPt];
                }
            });
        }
        return;
    }
    if (placementMode && inBottomZone && !self.pan1PickDone && !self.draggingLeft && !is_holding_object()) {
        /* Wait for async s2_touch_pick to classify catalog/inventory UI vs lower 3D strip before moving cursor. */
        return;
    }
    BOOL effInvHold = [self isEffectivelyHoldingInventoryObject];
    BOOL effTownHold = [self isEffectivelyHoldingTownLot];
    if (((s2_touch_tool() == 8 && (effInvHold || self.pendingInvTapSeq != 0)) || effTownHold || is_build_place_rotate_tool()) &&
        pickIsWorld && !self.draggingLeft && !self.pan1Engaged && moved1 >= 10.0) {
        /* Inventory or Neighborhood Lot tool dragging on lower 3D world strip: promote to buyAnchorTouch so
         * 2nd-finger rotate (0xBE) and 3-finger cancel work identically across the whole map. */
        self.buyAnchorTouch = t;
        self.buyAnchorStartNs = self.primaryTouchStartNs;
        self.lastTownLotMoveNs = 0;
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        self.catalogRegionTouch = NO;
        [self moveCursorFrom:prevPt to:pt];
        return;
    }
    BOOL pickIsSliderOrDrag = self.pan1PickDone && ((self.pan1PickResult & 4) != 0);
    BOOL wantImmediateBuildDrag = is_build_drag_or_rotate_tool() && !inCatalog && (!inBottomZone || pickIsWorld);
    BOOL wantImmediateUiDrag = pickIsSliderOrDrag || !is_world_camera_context();
    if (!self.draggingLeft && !self.pan1Engaged && !self.multiTouchActive &&
        (wantImmediateBuildDrag || wantImmediateUiDrag) && moved1 >= 8.0) {
        /* Start Build tools (pools/walls/fences/floors/roofs/terrain/sledgehammer/unlisted),
         * sliders/scrollbars, and CAS/Options drags immediately on movement instead of waiting 160ms. */
        [self warpCursorTo:self.startPt];
        void_input_mouse_button(0, 1);
        self.draggingLeft = YES;
        [self moveCursorFrom:self.startPt to:pt];
        return;
    }
    BOOL townBlocked = effTownHold;
    BOOL pan1ToolAllowed = !townBlocked && (s2_inv_can_pan1_with_pending(is_pan1_allowed_state(), s2_touch_tool(), effInvHold, self.pendingInvTapSeq != 0) != 0);
    BOOL canPan1 = moved1 >= 14.0 &&
        !is_holding_object() &&
        !inCatalog &&
        pan1ToolAllowed &&
        (self.pan1PickDone ? (pickIsWorld || !pickIsCatalogUI) : (!inBottomZone || !is_world_camera_context()));
    if (canPan1) {
        if (self.draggingLeft) {
            void_input_mouse_button(0, 0);
            self.draggingLeft = NO;
        }
        self.pan1Engaged = YES;
        self.pan1LastNorm = [self normPoint:pt];
        s2_touch_camera_contact(1);
        if (self.touchSeq != lastDiagSeq) {
            lastDiagSeq = self.touchSeq;
            ilog("[inv-touch] ctx=%X tool=%d pickDone=%d pick=%d inCatalog=%d pan1=%d buyAnchor=%d eng=%d",
                 s2_touch_context(), s2_touch_tool(), self.pan1PickDone, self.pan1PickResult,
                 inCatalog, 1, self.buyAnchorTouch != nil, s2_ios_inv_tool_holding());
        }
        return;
    }
    if (moved1 >= 14.0 && self.touchSeq != lastDiagSeq) {
        lastDiagSeq = self.touchSeq;
        ilog("[inv-touch] ctx=%X tool=%d pickDone=%d pick=%d inCatalog=%d pan1=%d buyAnchor=%d eng=%d",
             s2_touch_context(), s2_touch_tool(), self.pan1PickDone, self.pan1PickResult,
             inCatalog, 0, self.buyAnchorTouch != nil, s2_ios_inv_tool_holding());
    }
    [self moveCursorFrom:prevPt to:pt];
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    self.touchSeq++;
    self.longPressShiftSeq++;
    if (self.pointerButtonDown) {
        UITouch *ptTouch = [ts anyObject];
        if (ptTouch) [self warpCursorTo:[ptTouch locationInView:self]];
        void_input_mouse_button(self.pointerButtonIndex, 0);
        self.pointerButtonDown = NO;
        return;
    }
    if (self.buyAnchorTouch) {
        if (![ts containsObject:self.buyAnchorTouch]) {
            /* 2nd/3rd finger lifted while primary anchor is still down */
            [self handleSecondFingerLifted:ts allowUnfreeze:YES];
            return;
        }
        BOOL flushedPickup = self.pickupClickPending;
        if (flushedPickup) {
            [self releasePendingPickupClickIfNeeded];
        }
        CGPoint pt = self.lastTouchPt;
        BOOL wasRot = self.buyRotateLocked;
        BOOL wasCancel = self.buyCancelled;
        CGFloat moved = hypot(pt.x - self.startPt.x, pt.y - self.startPt.y);
        self.buyAnchorTouch = nil;
        self.primaryDragTouch = nil;
        self.secondFingerTouch = nil;
        if (self.rot2Engaged) {
            self.rot2Engaged = NO;
            if (!self.pan1Engaged && !self.pan2Engaged && !self.pinch2Engaged) {
                s2_touch_camera_contact(0);
            }
        }
        self.rot2Used = NO;
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        self.catalogRegionTouch = NO;
        self.pan1PickDone = NO;
        self.pan1PickResult = 0;
        self.pan1PickSeq = 0;
        self.pendingInvTapSeq = 0;
        self.lastTownLotMoveNs = 0;
        BOOL liftInBottomPanel = (pt.y >= self.bounds.size.height * 0.62);
        s2_inv_lift_action_t liftAct = s2_inv_on_buy_anchor_lift_ex(wasCancel, flushedPickup, moved >= 10.0, liftInBottomPanel);
        if (liftAct == S2_INV_LIFT_CLEAR_NOW) {
            [self setInvHolding:NO reason:"buy_anchor_clear"];
            self.townMoveLotHeld = NO;
        } else if (liftAct == S2_INV_LIFT_KEEP && self.invHoldingItem) {
            ilog("[inv-state] hold=1 keep reason=buy_anchor_flushed_keep bottom=%d moved=%.1f tool=%d ctx=%X",
                 liftInBottomPanel ? 1 : 0, moved, s2_touch_tool(), s2_touch_context());
        }
        if (wasCancel) {
            self.townMoveLotHeld = NO;
            [self restoreSavedDirectUiCursorIfIdle];
            return;
        }
        unfreeze_held_object();
        if (wasRot) {
            [self warpCursorTo:pt];
            if (!self.virtualHoldLeftDown) void_input_mouse_button(0, 0);
            [self restoreSavedDirectUiCursorIfIdle];
            ilog("[buy] anchor lifted -> placed after rotation");
        } else if (flushedPickup) {
            /* Quick flick out of Catalog/Inventory before 25ms pickup completed:
             * finish pickup LeftUp first, then click at pt only if touchSeq is still current. */
            if (liftAct == S2_INV_LIFT_CLEAR_DELAYED) {
                uint32_t seq = self.touchSeq;
                __weak typeof(self) weakSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    Sims2MetalView *ss = weakSelf;
                    if (!ss || ss.touchSeq != seq) return;
                    [ss setInvHolding:NO reason:"buy_anchor_flushed_delayed"];
                    [ss sendTrackedLeftClickAt:pt releaseAfterMs:40];
                });
            }
        } else if (moved < 10.0) {
            /* Clean immediate Left Click at exact tap coordinates (works for color swatches,
             * switching catalog items, Hand Tool button, or tapping the 3D floor to place the held object). */
            [self sendTrackedLeftClickAt:self.startPt releaseAfterMs:35];
        } else {
            /* Dragged held object across 3D floor: lock to lastTouchPt and click immediately (no 16ms delay). */
            [self sendTrackedLeftClickAt:pt releaseAfterMs:40];
        }
        return;
    }
    if (self.draggingLeft && self.primaryDragTouch && ![ts containsObject:self.primaryDragTouch]) {
        /* 2nd finger lifted while primary finger is still dragging an item: rotate if quick tap, keep dragging. */
        [self handleSecondFingerLifted:ts allowUnfreeze:NO];
        return;
    }
    if (self.cameraOrbitMode) { s2_touch_camera_contact(0); return; }
    if (self.multiTouchActive) {
        NSUInteger remaining = e.allTouches.count > ts.count ? (e.allTouches.count - ts.count) : 0;
        if (remaining < 2) {
            [self endTilt2IfNeeded];
        }
        if (remaining == 0) {
            uint64_t elapsedMs = (void_monotonic_ns() - self.twoFingerStartNs) / 1000000ull;
            if (!self.pan2Engaged && !self.pinch2Engaged && !self.rot2Used && !self.tilt2Used && !self.suppressTap2 && elapsedMs < 300) {
                [self flushPendingAutoButtonUps];
                [self warpCursorTo:self.pan2StartCenter];
                void_input_mouse_button(1, 1);
                [self scheduleAutoButtonUp:1 afterMs:35];
                self.pendingInvTapSeq = 0;
                [self setInvHolding:NO reason:"tap2_right_click"];
                self.townMoveLotHeld = NO;
                ilog("[tap2] right click (%d ms)", (int)elapsedMs);
            }
            [self endAllCameraGestures];
            self.multiTouchActive = NO;
            self.primaryDragTouch = nil;
            self.secondFingerTouch = nil;
            ilog("[multi] all fingers lifted");
        }
        return;
    }
    if (self.pan1Engaged) {
        self.pan1PickSeq = 0;
        [self endAllCameraGestures];
        self.primaryDragTouch = nil;
        self.secondFingerTouch = nil;
        ilog("[pan1] 1-finger camera pan ended");
        return;
    }
    BOOL pickDone = self.pan1PickDone;
    int pickResult = self.pan1PickResult;
    uint32_t pickSeq = self.pan1PickSeq;
    self.pan1PickSeq = 0;
    self.catalogRegionTouch = NO;
    self.pan1PickDone = NO;
    self.pan1PickResult = 0;
    self.secondFingerTouch = nil;
    if (self.rot2Engaged) {
        self.rot2Engaged = NO;
        if (!self.pan1Engaged && !self.pan2Engaged && !self.pinch2Engaged) {
            s2_touch_camera_contact(0);
        }
    }
    self.rot2Used = NO;
    UITouch *t = self.primaryDragTouch ? self.primaryDragTouch : [ts anyObject];
    self.primaryDragTouch = nil;
    if (self.longPressShiftFired) {
        self.longPressShiftFired = NO;
        self.pendingInvTapSeq = 0;
        return;
    }
    CGPoint pt = t ? [t locationInView:self] : self.startPt;
    CGFloat moved = hypot(pt.x - self.startPt.x, pt.y - self.startPt.y);
    if (self.topEdgeGuardTouch) {
        self.topEdgeGuardTouch = NO;
        if (moved < 10.0) {
            [self sendTrackedLeftClickAt:self.startPt releaseAfterMs:35];
        }
        return;
    }
    int curTool = s2_touch_tool();
    if (is_town_mode() && curTool == 7 && s2_ios_town_tool_subkind() == 2 && moved < 10.0) {
        BOOL pickWorld = pickDone ? (((pickResult & 3) == 2) || ((pickResult & 8192) != 0))
                                  : (pt.y < self.bounds.size.height * 0.62);
        self.townMoveLotHeld = pickWorld;
        self.lastTownToolToken = s2_touch_tool_token();
    }
    BOOL inInvCtx = is_live_mode() || curTool == 8 || is_inventory_buy_like_mode();
    if (moved < 10.0 && !pickDone && inInvCtx && pickSeq != 0) {
        /* Async s2_touch_pick has not returned yet: keep current hold state and resolve on callback
         * while blocking tool == 8 pan1 so a fast tap-then-drag cannot pan the camera under a held item. */
        self.pendingInvTapSeq = pickSeq;
        self.pendingInvTapTool = curTool;
        ilog("[inv-state] pending_pick armed seq=%u tool=%d hold=%d ctx=%X",
             pickSeq, curTool, self.invHoldingItem ? 1 : 0, s2_touch_context());
    } else {
        if (pickDone || moved < 10.0 || !inInvCtx) {
            self.pendingInvTapSeq = 0;
        }
        BOOL nextHold = (s2_inv_on_direct_tap(self.invHoldingItem,
                                             inInvCtx,
                                             curTool,
                                             pickDone,
                                             pickResult,
                                             moved < 10.0) != 0);
        [self setInvHolding:nextHold reason:"direct_tap"];
    }
    if (self.draggingLeft) {
        [self moveCursorFrom:self.lastTouchPt to:pt];
        if (!self.virtualHoldLeftDown) void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
        [self restoreSavedDirectUiCursorIfIdle];
    } else {
        /* Direct Tap: immediately send a clean Left Click at the exact tap coordinates. */
        CGPoint clickPt = (moved < 10.0) ? self.startPt : pt;
        [self sendTrackedLeftClickAt:clickPt releaseAfterMs:35];
        if (moved < 10.0 && ![self isFirstResponder]) {
            if (pickDone && (pickResult & 16) != 0) {
                [self clearCheatPreview];
                [self becomeFirstResponder];
            } else if (s2_ios_focused_text_editable()) {
                /* Re-tapping an already-focused text box after dismissing the keyboard has no
                 * 0->1 focus transition: verify the tap actually hit an editable text field. */
                int gx = 0, gy = 0;
                [self mapPoint:clickPt toX:&gx y:&gy];
                uint32_t tapSeq = self.touchSeq;
                __weak typeof(self) weakSelf = self;
                dispatch_async(self.pickQueue, ^{
                    int kind = s2_touch_pick(gx, gy);
                    if ((kind & 16) == 0) return;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        Sims2MetalView *ss = weakSelf;
                        if (ss && ss.touchSeq == tapSeq && ![ss isFirstResponder]) {
                            [ss clearCheatPreview];
                            [ss becomeFirstResponder];
                        }
                    });
                });
            }
        }
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    BOOL hadSaved = self.hasSavedDirectUiCursor;
    int rx = self.savedDirectCursorX;
    int ry = self.savedDirectCursorY;
    [self resetTouchState];
    if (hadSaved && self.touchpadModeActive) {
        void_input_set_cursor(rx, ry);
        void_input_mouse_warp(rx, ry);
    }
}
@end
