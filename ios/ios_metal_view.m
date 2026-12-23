extern void s2_ios_set_catalog_hover_popup(int allow);

static BOOL is_buy_or_build_mode(void) {
    unsigned ctx = s2_touch_context() & ~S2_TOUCH_FOCUSED_TEXT;
    return ctx == S2_TOUCH_BUY || ctx == S2_TOUCH_BUILD;
}

static BOOL is_holding_object(void) {
    return is_buy_or_build_mode() && s2_touch_tool() == 2;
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
@property (nonatomic, assign) double renderScaleMultiplier;
@property (nonatomic, assign) BOOL cheatReturnPressed;
@property (nonatomic, assign) BOOL multiTouchActive;
@property (nonatomic, assign) BOOL pan1Engaged;
@property (nonatomic, assign) BOOL pan1PickDone;
@property (nonatomic, assign) int pan1PickResult;
@property (nonatomic, assign) CGPoint pan1LastNorm;
@property (nonatomic, assign) BOOL catalogThumbPending;
@property (nonatomic, assign) BOOL catalogRegionTouch;
@property (nonatomic, assign) BOOL catalogDragStarted;
@property (nonatomic, assign) BOOL catalogHoverActive;
@property (nonatomic, assign) uint32_t catalogHoverSeq;
@property (nonatomic, assign) CGPoint catalogHoverPt;
@property (nonatomic, assign) uint64_t touchStartNs;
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
- (void)applyRenderScaleMultiplier:(double)scale;
@end

@implementation Sims2MetalView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }
- (void)insertText:(NSString *)text {
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar ch = [text characterAtIndex:i];
        if (ch == '\n' || ch == '\r') {
            self.cheatReturnPressed = YES;
            pulse_key(0x0D);
        } else {
            uint16_t u = (uint16_t)ch;
            void_input_text(&u, 1);
        }
    }
}
- (void)deleteBackward { pulse_key(0x08); }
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
        self.renderScaleMultiplier = load_effective_res_scale();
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
- (void)applyRenderScaleMultiplier:(double)scale {
    self.renderScaleMultiplier = scale;
    [self updateDrawableSize];
}
- (void)updateDrawableSize {
    CGFloat nativeScale = [UIScreen mainScreen].nativeScale;
    if (nativeScale <= 0.0) nativeScale = 2.0;
    int nw = MAX(640, (int)lround(self.bounds.size.width * nativeScale));
    int nh = MAX(480, (int)lround(self.bounds.size.height * nativeScale));
    nw &= ~1;
    nh &= ~1;

    int pct = res_scale_to_pct(self.renderScaleMultiplier);

    /* Keep CAMetalLayer at native pixel resolution so MetalFX / CAS upscales lower render scales crisply to full Retina pixels. */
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
    CGRect vp = [self fittedViewportRectForGameW:sw h:sh];
    double fx = vp.size.width > 0 ? (pt.x - vp.origin.x) / vp.size.width : 0.0;
    double fy = vp.size.height > 0 ? (pt.y - vp.origin.y) / vp.size.height : 0.0;
    if (fx < 0.0) fx = 0.0; if (fx > 1.0) fx = 1.0;
    if (fy < 0.0) fy = 0.0; if (fy > 1.0) fy = 1.0;
    int x = (int)lround(fx * (double)(sw - 1));
    int y = (int)lround(fy * (double)(sh - 1));
    if (x < 0) x = 0; if (x >= sw) x = sw - 1;
    if (y < 0) y = 0; if (y >= sh) y = sh - 1;
    *gx = x;
    *gy = y;
}
- (void)moveCursorTo:(CGPoint)pt {
    int x = 0, y = 0; [self mapPoint:pt toX:&x y:&y];
    void_input_set_cursor(x, y);
    void_input_mouse_warp(x, y);
    void_input_mouse_move(1, 0);
    void_input_mouse_move(-1, 0);
}
- (void)sendCatalogHoverJiggleAt:(CGPoint)pt {
    int gx = 0, gy = 0, sw = 0, sh = 0;
    [self mapPoint:pt toX:&gx y:&gy];
    void_input_screen_size(&sw, &sh);
    if (sw <= 0) sw = g_native_w;
    if (sh <= 0) sh = g_native_h;
    int jx = (gx + 1 < sw) ? 1 : -1;
    uint32_t hseq = ++self.catalogHoverSeq;
    self.catalogHoverPt = pt;
    /* Unlock full item description card (sub_A07495DA) during stationary long-press. */
    s2_ios_set_catalog_hover_popup(1);
    /* Single 1-pixel MouseMove wake-up jiggle from (gx, gy) -> (gx + 1, gy) -> (gx, gy),
     * then keep cursor completely stationary at (gx, gy) while finger stays held down. */
    void_input_set_cursor(gx, gy);
    void_input_mouse_warp(gx, gy);
    void_input_mouse_move(jx, 0);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        Sims2MetalView *s = weakSelf;
        if (!s || s.catalogHoverSeq != hseq) return;
        void_input_set_cursor(gx + jx, gy);
        void_input_mouse_move(-jx, 0);
        int csw = 0, csh = 0;
        void_input_screen_size(&csw, &csh);
        unsigned cctx = s2_touch_context();
        unsigned cepoch = s2_touch_layout_epoch();
        uint64_t csize = ((uint64_t)(uint32_t)csh << 32) | (uint32_t)csw;
        dispatch_async(s.pickQueue, ^{
            int ok = s2_touch_catalog_info(gx, gy, cctx, csize, cepoch);
            ilog("[catalog] full-card info at %d,%d -> %d (ctx=0x%X)", gx, gy, ok, cctx);
        });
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
    self.catalogThumbPending = NO;
    self.catalogRegionTouch = NO;
    self.catalogDragStarted = NO;
    self.catalogHoverActive = NO;
    self.pan2Engaged = NO;
    self.pinch2Engaged = NO;
    self.rot2Engaged = NO;
    self.rot2Used = NO;
    self.tilt2Used = NO;
    self.suppressTap2 = NO;
}
- (void)onCameraRotate:(UIRotationGestureRecognizer *)gr {
    if (self.buyAnchorTouch || self.tilt2Engaged || self.cameraOrbitMode || !is_world_camera_context()) {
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
            self.catalogThumbPending = NO;
            self.catalogHoverActive = NO;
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
    self.touchSeq++;
    self.catalogHoverSeq++;
    s2_ios_set_catalog_hover_popup(0);
    if (@available(iOS 13.4, *)) {
        UITouch *ptTouch = [ts anyObject];
        if (ptTouch && ptTouch.type == UITouchTypeIndirectPointer) {
            if (is_holding_object()) unfreeze_held_object();
            CGPoint pt = [ptTouch locationInView:self];
            [self moveCursorTo:pt];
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
        self.catalogThumbPending = NO;
        self.catalogRegionTouch = NO;
        self.catalogDragStarted = NO;
        self.catalogHoverActive = NO;
        self.suppressTap2 = YES;
        if (self.draggingLeft) { void_input_mouse_button(0, 0); self.draggingLeft = NO; }
        return;
    }
    if (all.count == 2 && self.buyAnchorTouch && !self.buyCancelled) {
        uint64_t heldMs = (void_monotonic_ns() - self.buyAnchorStartNs) / 1000000ull;
        CGPoint cur = [self.buyAnchorTouch locationInView:self];
        CGFloat moved = hypot(cur.x - self.startPt.x, cur.y - self.startPt.y);
        if (heldMs >= 150 || moved >= 15.0) {
            unfreeze_held_object();
            [self moveCursorTo:cur];
            pulse_key(0xBE); /* '.' rotates furniture 90 deg clockwise */
            return;
        }
        /* Both fingers landed together: fall through to normal 2-finger camera tilt/zoom/rotate */
        self.buyAnchorTouch = nil;
    }
    if (all.count == 2) {
        BOOL wasPan1 = self.pan1Engaged || self.catalogHoverActive;
        self.pan1Engaged = NO;
        self.catalogThumbPending = NO;
        self.catalogRegionTouch = NO;
        self.catalogDragStarted = NO;
        self.catalogHoverActive = NO;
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
    self.pan1Engaged = NO;
    self.pan1PickDone = NO;
    self.pan1PickResult = 0;
    self.catalogThumbPending = NO;
    self.catalogDragStarted = NO;
    self.catalogHoverActive = NO;
    self.startPt = pt;
    self.lastTouchPt = pt;
    self.touchStartNs = void_monotonic_ns();
    BOOL buyBuild = is_buy_or_build_mode();
    self.catalogRegionTouch = buyBuild && (pt.y >= self.bounds.size.height * 0.62);
    if (is_holding_object()) {
        unfreeze_held_object();
        [self moveCursorTo:pt];
        self.buyAnchorTouch = t;
        self.buyAnchorStartNs = self.touchStartNs;
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        return;
    }
    if (self.catalogRegionTouch) {
        int gx = 0, gy = 0;
        [self mapPoint:pt toX:&gx y:&gy];
        void_input_set_cursor(gx, gy);
        void_input_mouse_warp(gx, gy);
    } else {
        [self moveCursorTo:pt];
    }
    self.buyAnchorTouch = nil;
    uint32_t seq = self.touchSeq;
    if (is_pan1_allowed_state() || buyBuild) {
        int gx = 0, gy = 0;
        [self mapPoint:pt toX:&gx y:&gy];
        __weak typeof(self) weakSelf = self;
        dispatch_async(self.pickQueue, ^{
            int kind = s2_touch_pick(gx, gy);
            dispatch_async(dispatch_get_main_queue(), ^{
                Sims2MetalView *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.touchSeq != seq) return;
                strongSelf.pan1PickResult = kind;
                strongSelf.pan1PickDone = YES;
                if (is_buy_or_build_mode()) {
                    if ((kind & 64) != 0) {
                        strongSelf.catalogThumbPending = YES;
                        strongSelf.catalogRegionTouch = YES;
                    } else if (((kind & 3) == 2) || ((kind & 8192) != 0)) {
                        /* Explicitly picked 3D world floor/object rather than bottom catalog UI. */
                        strongSelf.catalogRegionTouch = NO;
                        strongSelf.catalogThumbPending = NO;
                    } else if ((kind & 4) != 0) {
                        strongSelf.catalogThumbPending = NO;
                    } else if (((kind & 3) == 1) && strongSelf.startPt.y >= strongSelf.bounds.size.height * 0.62) {
                        strongSelf.catalogThumbPending = YES;
                    }
                }
            });
        });
    }
    if (buyBuild) {
        /* Stationary Long-Press (>= 0.50s, movement < 10pt) in bottom catalog UI ->
         * single 1px MouseMove wake-up jiggle + stationary cursor for full item description card (NO click). */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (self.touchSeq != seq || self.multiTouchActive || self.pan1Engaged ||
                self.draggingLeft || self.catalogDragStarted || self.buyAnchorTouch) return;
            if (hypot(self.lastTouchPt.x - self.startPt.x, self.lastTouchPt.y - self.startPt.y) >= 10.0) return;
            BOOL isCatalogUi = ((self.pan1PickResult & 64) != 0) ||
                ((self.catalogRegionTouch || self.catalogThumbPending) &&
                 !(self.pan1PickResult & 8192) && !(self.pan1PickResult & 4));
            if (!isCatalogUi) return;
            self.catalogHoverActive = YES;
            [self sendCatalogHoverJiggleAt:self.startPt];
            int cgx = 0, cgy = 0;
            [self mapPoint:self.startPt toX:&cgx y:&cgy];
            ilog("[catalog] stationary 0.50s long-press hover at %d,%d (pick=%d)", cgx, cgy, self.pan1PickResult);
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(160 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        BOOL inCatalog = buyBuild && (self.catalogRegionTouch || self.catalogThumbPending) &&
            !(self.pan1PickResult & 8192) && !(self.pan1PickResult & 4);
        if (self.touchSeq == seq && !self.multiTouchActive && !self.draggingLeft && !self.pan1Engaged &&
            !self.rot2Engaged && !self.tilt2Engaged && !self.catalogHoverActive && !inCatalog) {
            void_input_mouse_button(0, 1);
            self.draggingLeft = YES;
        }
    });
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
        if (!self.buyCancelled) {
            unfreeze_held_object();
            CGPoint cur = [self.buyAnchorTouch locationInView:self];
            if (self.buyRotateLocked) {
                int x0 = 0, y0 = 0, x1 = 0, y1 = 0;
                [self mapPoint:self.lastBuyPt toX:&x0 y:&y0];
                [self mapPoint:cur toX:&x1 y:&y1];
                self.lastBuyPt = cur;
                void_input_set_cursor(x1, y1);
                void_input_mouse_warp(x1, y1);
                if (x1 != x0 || y1 != y0) void_input_mouse_move(x1 - x0, y1 - y0);
            } else {
                [self moveCursorTo:cur];
            }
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
                if (fabs(distDelta) > 26.0 && fabs(distDelta) > moveDelta * 1.2) {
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
    UITouch *t = [ts anyObject]; if (!t) return;
    CGPoint pt = [t locationInView:self];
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
    if (self.catalogHoverActive) {
        /* Keep cursor completely stationary while finger remains held (< 10pt) so the full item description card opens and stays open. */
        if (hypot(pt.x - self.catalogHoverPt.x, pt.y - self.catalogHoverPt.y) >= 10.0) {
            [self sendCatalogHoverJiggleAt:pt];
        }
        return;
    }
    if (self.draggingLeft && is_holding_object() && hypot(pt.x - self.startPt.x, pt.y - self.startPt.y) >= 10.0) {
        /* Finish the pickup click and promote this finger to Buy-mode anchor dragging. */
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
        unfreeze_held_object();
        self.buyAnchorTouch = t;
        self.buyAnchorStartNs = void_monotonic_ns();
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        [self moveCursorTo:pt];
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
    uint64_t elapsedMs = (void_monotonic_ns() - self.touchStartNs) / 1000000ull;
    BOOL inCatalog = (self.catalogRegionTouch || self.catalogThumbPending) &&
        !(self.pan1PickDone && (((self.pan1PickResult & 3) == 2) || ((self.pan1PickResult & 8192) != 0)));
    if (inCatalog && !self.draggingLeft && !is_holding_object()) {
        if (moved1 >= 10.0 && elapsedMs < 450) {
            /* Drag (>= 10pt before 0.45s): cancel hover timer, send LeftDown at initial touch point, then MouseMove. */
            self.catalogDragStarted = YES;
            self.catalogHoverSeq++;
            s2_ios_set_catalog_hover_popup(0);
            int sx = 0, sy = 0, cx = 0, cy = 0;
            [self mapPoint:self.startPt toX:&sx y:&sy];
            [self mapPoint:pt toX:&cx y:&cy];
            void_input_set_cursor(sx, sy);
            void_input_mouse_warp(sx, sy);
            void_input_mouse_button(0, 1);
            self.draggingLeft = YES;
            void_input_set_cursor(cx, cy);
            void_input_mouse_warp(cx, cy);
            if (cx != sx || cy != sy) void_input_mouse_move(cx - sx, cy - sy);
            ilog("[catalog] drag started at %d,%d -> %d,%d (%llu ms)", sx, sy, cx, cy, (unsigned long long)elapsedMs);
            return;
        }
        /* Keep cursor stationary at startPt while movement < 10pt to avoid jittering taps or long-presses. */
        return;
    }
    if (moved1 >= 14.0 && !is_holding_object() && !self.catalogThumbPending && is_pan1_allowed_state() && self.pan1PickDone) {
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
            s2_touch_camera_contact(1);
            ilog("[pan1] 1-finger camera pan engaged (pick=%d)", self.pan1PickResult);
            return;
        }
    }
    [self moveCursorTo:pt];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    self.touchSeq++;
    if (self.pointerButtonDown) {
        UITouch *ptTouch = [ts anyObject];
        if (ptTouch) [self moveCursorTo:[ptTouch locationInView:self]];
        void_input_mouse_button(self.pointerButtonIndex, 0);
        self.pointerButtonDown = NO;
        return;
    }
    if (self.buyAnchorTouch) {
        if (![ts containsObject:self.buyAnchorTouch]) {
            /* 2nd/3rd finger lifted while primary anchor is still down */
            return;
        }
        CGPoint pt = [self.buyAnchorTouch locationInView:self];
        BOOL wasRot = self.buyRotateLocked;
        BOOL wasCancel = self.buyCancelled;
        BOOL wasCatalogTap = self.catalogRegionTouch && hypot(pt.x - self.startPt.x, pt.y - self.startPt.y) < 10.0;
        self.buyAnchorTouch = nil;
        self.buyRotateLocked = NO;
        self.buyCancelled = NO;
        self.catalogRegionTouch = NO;
        if (wasCancel) return;
        unfreeze_held_object();
        if (wasRot) {
            [self moveCursorTo:pt];
            void_input_mouse_button(0, 0);
            ilog("[buy] anchor lifted -> placed after rotation");
        } else if (wasCatalogTap) {
            /* Clean immediate click on color swatch / catalog button while holding an item. */
            int gx = 0, gy = 0;
            [self mapPoint:self.startPt toX:&gx y:&gy];
            void_input_set_cursor(gx, gy);
            void_input_mouse_warp(gx, gy);
            void_input_mouse_button(0, 1);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                void_input_mouse_button(0, 0);
            });
        } else {
            [self moveCursorTo:pt];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                void_input_mouse_button(0, 1);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    void_input_mouse_button(0, 0);
                });
            });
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
                [self moveCursorTo:self.pan2StartCenter];
                void_input_mouse_button(1, 1);
                ilog("[tap2] right click (%d ms)", (int)elapsedMs);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    void_input_mouse_button(1, 0);
                });
            }
            [self endAllCameraGestures];
            self.multiTouchActive = NO;
            ilog("[multi] all fingers lifted");
        }
        return;
    }
    if (self.catalogHoverActive) {
        /* Stationary long-press ended: keep cursor stationary at hover point and NEVER send a click. */
        self.catalogHoverActive = NO;
        self.catalogThumbPending = NO;
        self.catalogRegionTouch = NO;
        self.catalogDragStarted = NO;
        self.pan1PickDone = NO;
        self.pan1PickResult = 0;
        ilog("[catalog] stationary hover finger lifted without click");
        return;
    }
    if (self.pan1Engaged) {
        [self endAllCameraGestures];
        ilog("[pan1] 1-finger camera pan ended");
        return;
    }
    BOOL wasCatalogTouch = self.catalogRegionTouch || self.catalogThumbPending;
    self.catalogThumbPending = NO;
    self.catalogRegionTouch = NO;
    self.catalogDragStarted = NO;
    self.pan1PickDone = NO;
    self.pan1PickResult = 0;
    UITouch *t = [ts anyObject];
    CGPoint pt = t ? [t locationInView:self] : self.startPt;
    CGFloat moved = hypot(pt.x - self.startPt.x, pt.y - self.startPt.y);
    if (self.draggingLeft) {
        [self moveCursorTo:pt];
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
    } else if (wasCatalogTouch && moved < 10.0) {
        /* Quick Tap (< 0.45s, movement < 10pt) in bottom catalog UI: immediately send a clean Left Click
         * at the exact initial tap coordinate so color swatches and item pickups work 100% reliably. */
        self.catalogHoverSeq++;
        s2_ios_set_catalog_hover_popup(0);
        int gx = 0, gy = 0;
        [self mapPoint:self.startPt toX:&gx y:&gy];
        void_input_set_cursor(gx, gy);
        void_input_mouse_warp(gx, gy);
        void_input_mouse_button(0, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            void_input_mouse_button(0, 0);
        });
        ilog("[catalog] quick tap click at %d,%d", gx, gy);
    } else {
        [self moveCursorTo:pt];
        int64_t hoverMs = is_buy_or_build_mode() ? 20 : 18;
        int64_t holdMs = is_buy_or_build_mode() ? 35 : 30;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, hoverMs * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            void_input_mouse_button(0, 1);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, holdMs * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                void_input_mouse_button(0, 0);
            });
        });
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    self.touchSeq++;
    self.catalogHoverSeq++;
    s2_ios_set_catalog_hover_popup(0);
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
    if (self.cameraOrbitMode) s2_touch_camera_contact(0);
    [self endAllCameraGestures];
    self.multiTouchActive = NO;
}
@end
