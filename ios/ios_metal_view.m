static BOOL is_buy_or_build_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD;
}

static BOOL is_buy_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_BUY;
}

static BOOL is_lot_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_LIVE || ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD;
}

static BOOL is_inventory_tool(void) {
    return is_lot_mode() && s2_touch_tool() == 8;
}

static BOOL is_holding_object(void) {
    return is_lot_mode() && s2_touch_tool() == 2;
}

static BOOL is_world_camera_context(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_TOWN || ctx == S2_TOUCH_LIVE || ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD;
}

static BOOL is_pan1_allowed_state(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    if (ctx == S2_TOUCH_TOWN) return YES;
    if (ctx == S2_TOUCH_LIVE || ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD) {
        int tool = s2_touch_tool();
        /* Allow 1-finger camera pan only with navigation/empty-hand (1) or default (0).
         * Preserve native drag for held objects (2), walls/floors/pools/roofs (3),
         * terrain brushes (4), sledgehammer/bulldoze (5), eyedropper/design (6), lot/inventory (7/8). */
        return (tool == 1 || tool == 0);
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

static void pulse_cheat_console(void) {
    static uint32_t cheat_seq = 0;
    uint32_t seq = ++cheat_seq;
    void_input_key(0x11, 1); /* VK_CONTROL down */
    void_input_key(0x10, 1); /* VK_SHIFT down */
    void_input_key('C', 1);  /* 'C' down */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (cheat_seq != seq) return;
        void_input_key('C', 0);  /* 'C' up */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (cheat_seq != seq) return;
            void_input_key(0x10, 0); /* VK_SHIFT up */
            void_input_key(0x11, 0); /* VK_CONTROL up */
        });
    });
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
@property (nonatomic, assign) BOOL cheatReturnPressed;
@property (nonatomic, copy) void (^onCanvasTouchBegan)(void);
@property (nonatomic, copy) void (^onKeyboardFocusChanged)(BOOL focused);
@property (nonatomic, copy) void (^onCheatBarDismissRequested)(void);
@property (nonatomic, strong) UIView *cheatAccessoryBar;
@property (nonatomic, strong) UILabel *cheatPreviewLabel;
@property (nonatomic, strong) NSMutableString *cheatBuffer;

@property (nonatomic, assign) s2_touch_sm_t tsm;
@property (nonatomic, strong) UITouch *primaryTouch;
@property (nonatomic, assign) BOOL pickupInFlight;
@property (nonatomic, assign) uint32_t pickupSeq;
@property (nonatomic, assign) BOOL multiTouchActive;
@property (nonatomic, assign) BOOL pan1Engaged;
@property (nonatomic, assign) BOOL pan1PickDone;
@property (nonatomic, assign) int pan1PickResult;
@property (nonatomic, assign) CGPoint pan1LastNorm;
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
@property (nonatomic, assign) BOOL cameraOrbitMode;
@property (nonatomic, assign) BOOL pointerButtonDown;
@property (nonatomic, assign) int pointerButtonIndex;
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
- (void)clearCheatPreview;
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
        lbl.text = @"Type cheat or text...";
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
        self.cheatPreviewLabel.text = @"Type cheat or text...";
        self.cheatPreviewLabel.alpha = 0.65;
    }
}

- (void)clearCheatPreview {
    [self.cheatBuffer setString:@""];
    [self updateCheatPreviewLabel];
}

- (void)onAccessorySend {
    self.cheatReturnPressed = YES;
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
            self.cheatReturnPressed = YES;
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
        self.cheatBuffer = [NSMutableString string];
        s2_tsm_init(&self->_tsm);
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
        ml.framebufferOnly = YES;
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

    /* Keep CAMetalLayer at native pixel resolution so MetalFX / EASU+RCAS upscales cleanly to 100% native pixels. */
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
    s2_ios_set_render_scale(pct);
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

- (int)panelTopGameY {
    int gx = 0, gy = 0;
    [self mapPoint:CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.62) toX:&gx y:&gy];
    return gy;
}

- (int)gameDragThresholdPx:(CGFloat)points {
    int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
    if (sw <= 0) sw = g_native_w; if (sh <= 0) sh = g_native_h;
    CGRect vp = [self fittedViewportRectForGameW:sw h:sh];
    double scale = (vp.size.width > 0.0) ? ((double)sw / vp.size.width) : 2.0;
    int px = (int)lround((double)points * scale);
    return px < 8 ? 8 : px;
}

- (void)warpGameX:(int)x y:(int)y {
    void_input_set_cursor(x, y);
    void_input_mouse_warp(x, y);
}

- (void)warpCursorTo:(CGPoint)pt {
    int x = 0, y = 0; [self mapPoint:pt toX:&x y:&y];
    [self warpGameX:x y:y];
}

- (void)moveCursorFrom:(CGPoint)prevPt to:(CGPoint)pt {
    int x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    [self mapPoint:prevPt toX:&x0 y:&y0];
    [self mapPoint:pt toX:&x1 y:&y1];
    [self warpGameX:x1 y:y1];
    if (x1 != x0 || y1 != y0) void_input_mouse_move(x1 - x0, y1 - y0);
}

- (void)moveCursorTo:(CGPoint)pt {
    int x = 0, y = 0; [self mapPoint:pt toX:&x y:&y];
    [self warpGameX:x y:y];
    void_input_mouse_move(1, 0);
    void_input_mouse_move(-1, 0);
}

- (void)sendCleanLeftClickAtGameX:(int)x y:(int)y holdMs:(int64_t)holdMs {
    [self warpGameX:x y:y];
    void_input_mouse_button(0, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, holdMs * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        void_input_mouse_button(0, 0);
    });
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
    self.pan2Engaged = NO;
    self.pinch2Engaged = NO;
    self.rot2Engaged = NO;
    self.rot2Used = NO;
    self.tilt2Used = NO;
    self.suppressTap2 = NO;
}

- (void)resetTouchState {
    self.touchSeq++;
    self.pickupSeq++;
    self.pickupInFlight = NO;
    self.primaryTouch = nil;
    if (self.pointerButtonDown) {
        void_input_mouse_button(self.pointerButtonIndex, 0);
        self.pointerButtonDown = NO;
    }
    if (self.draggingLeft) {
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
    }
    if (self.cameraOrbitMode) s2_touch_camera_contact(0);
    [self endAllCameraGestures];
    self.multiTouchActive = NO;
    s2_touch_action_list_t acts;
    s2_tsm_reset(&self->_tsm, &acts);
}

- (void)executeTouchActions:(const s2_touch_action_list_t *)acts isPickupPromotion:(BOOL)isPickup {
    if (!acts) return;
    for (int i = 0; i < acts->count; ++i) {
        const s2_touch_action_t *a = &acts->items[i];
        switch (a->kind) {
            case S2_TEV_WARP:
                if (is_holding_object()) unfreeze_held_object();
                [self warpGameX:a->x y:a->y];
                break;
            case S2_TEV_MOVE:
                if (self.pickupInFlight) break;
                if (is_holding_object()) unfreeze_held_object();
                [self warpGameX:a->x y:a->y];
                if (a->dx != 0 || a->dy != 0) void_input_mouse_move(a->dx, a->dy);
                break;
            case S2_TEV_LEFT_CLICK:
                if (isPickup) {
                    /* Unified pickup click: LeftDown -> 25ms -> LeftUp at origin, then resume pure MouseMove. */
                    uint32_t pseq = ++self.pickupSeq;
                    uint32_t tseq = self.touchSeq;
                    int ox = a->x, oy = a->y;
                    self.pickupInFlight = YES;
                    [self warpGameX:ox y:oy];
                    void_input_mouse_button(0, 1);
                    __weak typeof(self) weakSelf = self;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        Sims2MetalView *s = weakSelf;
                        if (!s || s.pickupSeq != pseq) {
                            void_input_mouse_button(0, 0);
                            return;
                        }
                        [s warpGameX:ox y:oy];
                        void_input_mouse_button(0, 0);
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                            Sims2MetalView *s2 = weakSelf;
                            if (!s2 || s2.pickupSeq != pseq) return;
                            s2.pickupInFlight = NO;
                            if (s2.touchSeq == tseq && s2->_tsm.phase == S2_TSM_OBJECT_DRAG) {
                                if (is_holding_object()) unfreeze_held_object();
                                [s2 warpGameX:s2->_tsm.primary_x y:s2->_tsm.primary_y];
                                int dx = s2->_tsm.primary_x - ox;
                                int dy = s2->_tsm.primary_y - oy;
                                if (dx != 0 || dy != 0) void_input_mouse_move(dx, dy);
                            }
                        });
                    });
                } else {
                    if (is_holding_object()) unfreeze_held_object();
                    [self sendCleanLeftClickAtGameX:a->x y:a->y holdMs:35];
                }
                break;
            case S2_TEV_ROTATE_KEY:
                if (is_holding_object()) unfreeze_held_object();
                [self warpGameX:a->x y:a->y];
                pulse_key(a->vk ? a->vk : 0xBEu);
                break;
            case S2_TEV_CAMERA_START:
                s2_touch_camera_contact(1);
                break;
            case S2_TEV_CAMERA_STOP:
                s2_touch_camera_contact(0);
                break;
            case S2_TEV_NONE:
            default:
                break;
        }
    }
}

- (void)onCameraRotate:(UIRotationGestureRecognizer *)gr {
    /* Strict state lock: camera rotation NEVER hijacks an active object drag. */
    if (self->_tsm.phase == S2_TSM_OBJECT_DRAG || self.tilt2Engaged || self.cameraOrbitMode || !is_world_camera_context()) {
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
            self.multiTouchActive = YES;
            self.pan1Engaged = NO;
            if (self.draggingLeft) {
                void_input_mouse_button(0, 0);
                self.draggingLeft = NO;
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
                if (vk == 0x0D) self.cheatReturnPressed = YES;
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

    /* Automatically reset any stale drag state if the game switched modes (Live <-> Buy <-> Build). */
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    if (self->_tsm.last_context != 0 && ctx != 0 && self->_tsm.last_context != ctx) {
        [self resetTouchState];
    }

    self.touchSeq++;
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

    /* STRICT OBJECT DRAG LOCK:
     * When dragging an object (Inventory, Buy Catalog, or placed lot object),
     * a 2nd distinct UITouch injects a single '.' rotation key while keeping cursor locked to 1st finger;
     * a 3rd finger is ignored without jumping cursor or dropping the object. */
    if (self->_tsm.phase == S2_TSM_OBJECT_DRAG && self.primaryTouch) {
        for (UITouch *nt in ts) {
            if (nt == self.primaryTouch) continue;
            CGPoint p = [nt locationInView:self];
            int gx = 0, gy = 0; [self mapPoint:p toX:&gx y:&gy];
            s2_touch_action_list_t acts;
            s2_tsm_touch_began(&self->_tsm, (uintptr_t)(__bridge void *)nt, gx, gy,
                               ctx, is_holding_object(), is_inventory_tool(), 0, 0, &acts);
            [self executeTouchActions:&acts isPickupPromotion:NO];
        }
        return;
    }

    NSArray<UITouch *> *all = e.allTouches.allObjects;
    if (all.count >= 3) {
        /* 3-finger camera rotation gesture removed: cleanly release non-drag camera gestures without rotating. */
        [self endTilt2IfNeeded];
        if (self.pan1Engaged || self.pan2Engaged || self.pinch2Engaged || self.rot2Engaged) {
            s2_touch_camera_contact(0);
        }
        self.multiTouchActive = YES;
        self.pan1Engaged = NO;
        self.pan2Engaged = NO;
        self.pinch2Engaged = NO;
        self.rot2Engaged = NO;
        self.suppressTap2 = YES;
        if (self.draggingLeft) { void_input_mouse_button(0, 0); self.draggingLeft = NO; }
        return;
    }

    if (all.count == 2) {
        BOOL wasPan1 = self.pan1Engaged;
        self.pan1Engaged = NO;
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

        UITouch *second = nil;
        for (UITouch *nt in ts) {
            if (nt != self.primaryTouch) { second = nt; break; }
        }
        if (second) {
            CGPoint sp = [second locationInView:self];
            int sgx = 0, sgy = 0; [self mapPoint:sp toX:&sgx y:&sgy];
            s2_touch_action_list_t acts;
            s2_tsm_touch_began(&self->_tsm, (uintptr_t)(__bridge void *)second, sgx, sgy,
                               ctx, 0, 0, 0, 0, &acts);
        }

        CGPoint p0 = [all[0] locationInView:self], p1 = [all[1] locationInView:self];
        self.pan2StartCenter = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
        self.pan2LastNorm = [self normPoint:self.pan2StartCenter];
        self.tilt2LastY = self.pan2StartCenter.y;
        self.tilt2AccumY = 0.0;
        self.initialPinchDist = hypot(p1.x - p0.x, p1.y - p0.y);
        self.lastPinchDist = self.initialPinchDist;
        ilog("[pan2] 2-finger camera start");
        return;
    }

    UITouch *t = [ts anyObject]; if (!t) return;
    CGPoint pt = [t locationInView:self];
    if (self.cameraOrbitMode) {
        self.lastOrbitPt = pt;
        s2_touch_camera_contact(1);
        return;
    }

    self.primaryTouch = t;
    self.multiTouchActive = NO;
    self.draggingLeft = NO;
    self.pickupInFlight = NO;
    self.pickupSeq++;
    self.pan1Engaged = NO;
    self.pan1PickDone = NO;
    self.pan1PickResult = 0;
    self.startPt = pt;
    self.lastTouchPt = pt;

    BOOL buyBuild = is_buy_or_build_mode();
    BOOL invTool = is_inventory_tool();
    BOOL holdingObj = is_holding_object();
    BOOL inPanel = (buyBuild || invTool) && (pt.y >= self.bounds.size.height * 0.62);

    int gx = 0, gy = 0;
    [self mapPoint:pt toX:&gx y:&gy];
    s2_touch_action_list_t acts;
    s2_tsm_touch_began(&self->_tsm, (uintptr_t)(__bridge void *)t, gx, gy,
                       ctx, holdingObj ? 1 : 0, invTool ? 1 : 0, inPanel ? 1 : 0, 0, &acts);
    [self executeTouchActions:&acts isPickupPromotion:NO];

    if (self->_tsm.phase == S2_TSM_OBJECT_DRAG) {
        return;
    }

    uint32_t seq = self.touchSeq;
    if (is_pan1_allowed_state() || buyBuild || invTool) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(self.pickQueue, ^{
            int kind = s2_touch_pick(gx, gy);
            dispatch_async(dispatch_get_main_queue(), ^{
                Sims2MetalView *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.touchSeq != seq) return;
                strongSelf.pan1PickResult = kind;
                strongSelf.pan1PickDone = YES;
                if (is_buy_or_build_mode() || is_inventory_tool()) {
                    if ((kind & 64) != 0) {
                        strongSelf->_tsm.started_in_panel = 1;
                    } else if (((kind & 3) == 2) || ((kind & 8192) != 0)) {
                        strongSelf->_tsm.started_in_panel = 0;
                    }
                }
            });
        });
    }

    if (!invTool) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(160 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            Sims2MetalView *s = weakSelf;
            if (!s || s.touchSeq != seq || s.multiTouchActive || s.draggingLeft || s.pan1Engaged ||
                s.rot2Engaged || s.tilt2Engaged || s->_tsm.phase != S2_TSM_PENDING) return;

            /* In Buy Mode on the 3D lot with the Hand tool: send a clean pickup click (LeftDown+LeftUp)
             * instead of leaving LMB held down, so picking up an already-placed object enters unified
             * OBJECT_DRAG (pure MouseMove with NO mouse buttons held, preventing spinning-in-place). */
            if (is_buy_mode() && !s->_tsm.started_in_panel && s2_touch_tool() == 1) {
                uint32_t pseq = ++s.pickupSeq;
                int ox = s->_tsm.start_x, oy = s->_tsm.start_y;
                s.pickupInFlight = YES;
                [s warpGameX:ox y:oy];
                void_input_mouse_button(0, 1);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    Sims2MetalView *s1 = weakSelf;
                    void_input_mouse_button(0, 0);
                    if (!s1 || s1.pickupSeq != pseq) return;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        Sims2MetalView *s2 = weakSelf;
                        if (!s2 || s2.pickupSeq != pseq) return;
                        s2.pickupInFlight = NO;
                        if (s2.touchSeq == seq && is_holding_object()) {
                            s2->_tsm.phase = S2_TSM_OBJECT_DRAG;
                            s2->_tsm.started_on_placed = 1;
                            unfreeze_held_object();
                            [s2 warpGameX:s2->_tsm.primary_x y:s2->_tsm.primary_y];
                            ilog("[buy] placed object promoted to unified OBJECT_DRAG");
                        }
                    });
                });
                return;
            }

            [s warpCursorTo:s.startPt];
            void_input_mouse_button(0, 1);
            s.draggingLeft = YES;
        });
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (self.pointerButtonDown) {
        if (is_holding_object()) unfreeze_held_object();
        UITouch *ptTouch = [ts anyObject];
        if (ptTouch) [self moveCursorTo:[ptTouch locationInView:self]];
        return;
    }

    /* STRICT OBJECT DRAG LOCK & UNIQUE UITOUCH IDENTITY:
     * Only the primary UITouch drives cursor movement; 2nd/3rd finger jitter is ignored completely. */
    if (self->_tsm.phase == S2_TSM_OBJECT_DRAG && self.primaryTouch) {
        if (![ts containsObject:self.primaryTouch]) return;
        CGPoint cur = [self.primaryTouch locationInView:self];
        self.lastTouchPt = cur;
        int gx = 0, gy = 0; [self mapPoint:cur toX:&gx y:&gy];
        s2_touch_action_list_t acts;
        s2_tsm_touch_moved(&self->_tsm, (uintptr_t)(__bridge void *)self.primaryTouch, gx, gy,
                           [self gameDragThresholdPx:10.0], 0, &acts);
        [self executeTouchActions:&acts isPickupPromotion:NO];
        return;
    }

    NSArray<UITouch *> *all = e.allTouches.allObjects;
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
                if (fabs(distDelta) > 26.0 && fabs(distDelta) > moveDelta * 1.2) {
                    self.pinch2Engaged = YES;
                    self.lastPinchDist = dist;
                    s2_touch_camera_contact(1);
                    ilog("[pinch2] zoom engaged");
                } else if (!self.rot2Engaged && is_world_camera_context() &&
                           fabs(vy) > 16.0 && fabs(vy) > fabs(vx) * 1.15 && fabs(distDelta) < 26.0) {
                    int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
                    if (sw <= 0) sw = g_native_w; if (sh <= 0) sh = g_native_h;
                    [self warpGameX:sw / 2 y:sh / 2];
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
                    void_input_mouse_move(0, stepY);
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

    UITouch *t = self.primaryTouch ? self.primaryTouch : [ts anyObject];
    if (!t || ![ts containsObject:t]) return;
    CGPoint pt = [t locationInView:self];
    CGPoint prevPt = self.lastTouchPt;
    self.lastTouchPt = pt;

    if (self.cameraOrbitMode) {
        CGSize b = self.bounds.size;
        CGFloat rawDx = pt.x - self.lastOrbitPt.x, rawDy = pt.y - self.lastOrbitPt.y;
        self.lastOrbitPt = pt;
        float radians = (fabs(rawDx) > fabs(rawDy) * 1.3 && b.width > 0) ? (float)(rawDx / b.width) * 4.5f : 0.0f;
        float pitch = (fabs(rawDy) > fabs(rawDx) * 1.3 && b.height > 0) ? (float)(-rawDy / b.height) * 2.2f : 0.0f;
        if (radians != 0.0f || pitch != 0.0f) s2_touch_camera(0.0f, 0.0f, radians, 0.0f, pitch);
        return;
    }

    if (self.draggingLeft && is_holding_object() && hypot(pt.x - self.startPt.x, pt.y - self.startPt.y) >= 10.0) {
        /* Finish native hold and promote cleanly into unified OBJECT_DRAG (no LMB held). */
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
        unfreeze_held_object();
        self->_tsm.phase = S2_TSM_OBJECT_DRAG;
        int gx = 0, gy = 0; [self mapPoint:pt toX:&gx y:&gy];
        self->_tsm.primary_x = gx;
        self->_tsm.primary_y = gy;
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

    int gx = 0, gy = 0; [self mapPoint:pt toX:&gx y:&gy];
    BOOL inCatalog = (self->_tsm.started_in_panel != 0) &&
        !(self.pan1PickDone && (((self.pan1PickResult & 3) == 2) || ((self.pan1PickResult & 8192) != 0)));
    if (inCatalog && !self.draggingLeft && !is_holding_object()) {
        s2_touch_action_list_t acts;
        s2_tsm_touch_moved(&self->_tsm, (uintptr_t)(__bridge void *)t, gx, gy,
                           [self gameDragThresholdPx:10.0], 0, &acts);
        if (self->_tsm.phase == S2_TSM_OBJECT_DRAG) {
            /* Unified drag from Buy Mode catalog OR Inventory panel: clean pickup click + pure MouseMove! */
            [self executeTouchActions:&acts isPickupPromotion:YES];
            ilog("[drag] unified catalog/inventory drag promoted");
        }
        return;
    }

    CGFloat moved1 = hypot(pt.x - self.startPt.x, pt.y - self.startPt.y);
    if (moved1 >= 14.0 && !is_holding_object() && !inCatalog && is_pan1_allowed_state() && self.pan1PickDone) {
        BOOL pickAllowsWorldPan =
            ((self.pan1PickResult & 3) == 2) ||
            ((self.pan1PickResult & 8192) != 0) ||
            (self.pan1PickResult == 0 && self.startPt.y < self.bounds.size.height * 0.72);
        if (pickAllowsWorldPan) {
            if (self.draggingLeft) {
                void_input_mouse_button(0, 0);
                self.draggingLeft = NO;
            }
            self.pan1Engaged = YES;
            self.pan1LastNorm = [self normPoint:pt];
            self->_tsm.phase = S2_TSM_CAMERA;
            s2_touch_camera_contact(1);
            ilog("[pan1] 1-finger camera pan engaged (pick=%d)", self.pan1PickResult);
            return;
        }
    }

    self->_tsm.primary_x = gx;
    self->_tsm.primary_y = gy;
    [self moveCursorFrom:prevPt to:pt];
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    self.touchSeq++;
    if (self.pointerButtonDown) {
        UITouch *ptTouch = [ts anyObject];
        if (ptTouch) [self warpCursorTo:[ptTouch locationInView:self]];
        void_input_mouse_button(self.pointerButtonIndex, 0);
        self.pointerButtonDown = NO;
        return;
    }

    if (self->_tsm.phase == S2_TSM_OBJECT_DRAG && self.primaryTouch) {
        /* Process non-primary lifts first (ignored for placement so 2nd-finger lift never drops object). */
        for (UITouch *nt in ts) {
            if (nt == self.primaryTouch) continue;
            s2_touch_action_list_t ign;
            s2_tsm_touch_ended(&self->_tsm, (uintptr_t)(__bridge void *)nt, 0, 0, [self panelTopGameY], &ign);
        }
        if (![ts containsObject:self.primaryTouch]) {
            return;
        }

        CGPoint pt = [self.primaryTouch locationInView:self];
        int gx = 0, gy = 0; [self mapPoint:pt toX:&gx y:&gy];
        BOOL inFlight = self.pickupInFlight;
        int panelTop = [self panelTopGameY];
        s2_touch_action_list_t acts;
        s2_tsm_touch_ended(&self->_tsm, (uintptr_t)(__bridge void *)self.primaryTouch, gx, gy, panelTop, &acts);
        self.primaryTouch = nil;
        self.pickupInFlight = NO;

        if (acts.count > 0 && acts.items[0].kind == S2_TEV_LEFT_CLICK) {
            int px = acts.items[0].x;
            int py = acts.items[0].y;
            int64_t waitMs = inFlight ? 55 : 16;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, waitMs * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                Sims2MetalView *s = weakSelf;
                if (!s) return;
                if (is_holding_object()) unfreeze_held_object();
                [s warpGameX:px y:py];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    [s sendCleanLeftClickAtGameX:px y:py holdMs:40];
                });
            });
            ilog("[drag] 1st finger released -> placed at %d,%d", px, py);
        }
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
                [self warpCursorTo:self.pan2StartCenter];
                void_input_mouse_button(1, 1);
                ilog("[tap2] right click (%d ms)", (int)elapsedMs);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    void_input_mouse_button(1, 0);
                });
            }
            [self endAllCameraGestures];
            self.multiTouchActive = NO;
            self.primaryTouch = nil;
            s2_tsm_reset(&self->_tsm, NULL);
            ilog("[multi] all fingers lifted");
        }
        return;
    }

    if (self.pan1Engaged) {
        [self endAllCameraGestures];
        self.primaryTouch = nil;
        s2_tsm_reset(&self->_tsm, NULL);
        ilog("[pan1] 1-finger camera pan ended");
        return;
    }

    self.pan1PickDone = NO;
    self.pan1PickResult = 0;
    UITouch *t = self.primaryTouch ? self.primaryTouch : [ts anyObject];
    CGPoint pt = t ? [t locationInView:self] : self.startPt;
    self.primaryTouch = nil;

    if (self.draggingLeft) {
        [self moveCursorFrom:self.lastTouchPt to:pt];
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
        s2_tsm_reset(&self->_tsm, NULL);
    } else if (t) {
        int gx = 0, gy = 0; [self mapPoint:pt toX:&gx y:&gy];
        s2_touch_action_list_t acts;
        s2_tsm_touch_ended(&self->_tsm, (uintptr_t)(__bridge void *)t, gx, gy, [self panelTopGameY], &acts);
        [self executeTouchActions:&acts isPickupPromotion:NO];
    } else {
        s2_tsm_reset(&self->_tsm, NULL);
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    [self resetTouchState];
}
@end
