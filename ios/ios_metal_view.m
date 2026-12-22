static void pulse_key(uint32_t vk) {
    void_input_key(vk, 1);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        void_input_key(vk, 0);
    });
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

@interface Sims2MetalView : UIView <UIKeyInput>
@property (nonatomic, assign) BOOL multiTouchActive;
@property (nonatomic, assign) BOOL pan2Engaged;
@property (nonatomic, assign) BOOL pinch2Engaged;
@property (nonatomic, assign) BOOL orbit3Locked;
@property (nonatomic, assign) BOOL draggingLeft;
@property (nonatomic, assign) BOOL cameraOrbitMode;
@property (nonatomic, assign) uint32_t touchSeq;
@property (nonatomic, assign) uint64_t twoFingerStartNs;
@property (nonatomic, assign) CGPoint startPt;
@property (nonatomic, assign) CGPoint lastOrbitPt;
@property (nonatomic, assign) CGPoint pan2StartCenter;
@property (nonatomic, assign) CGPoint pan2LastNorm;
@property (nonatomic, assign) CGFloat initialPinchDist;
@property (nonatomic, assign) CGFloat lastPinchDist;
@property (nonatomic, strong) NSMutableDictionary<NSValue *, NSValue *> *touchPrevPts;
@end

@implementation Sims2MetalView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }
- (void)insertText:(NSString *)text {
    for (NSUInteger i = 0; i < text.length; ++i) {
        unichar ch = [text characterAtIndex:i];
        if (ch == '\n' || ch == '\r') pulse_key(0x0D);
        else { uint16_t u = (uint16_t)ch; void_input_text(&u, 1); }
    }
}
- (void)deleteBackward { pulse_key(0x08); }
- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
- (UITextAutocorrectionType)autocorrectionType { return UITextAutocorrectionTypeNo; }
- (UITextSpellCheckingType)spellCheckingType { return UITextSpellCheckingTypeNo; }
- (UITextSmartQuotesType)smartQuotesType { return UITextSmartQuotesTypeNo; }
- (UITextSmartDashesType)smartDashesType { return UITextSmartDashesTypeNo; }
- (UITextSmartInsertDeleteType)smartInsertDeleteType { return UITextSmartInsertDeleteTypeNo; }

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.contentScaleFactor = [UIScreen mainScreen].nativeScale;
        self.touchPrevPts = [NSMutableDictionary dictionary];
        CAMetalLayer *ml = (CAMetalLayer *)self.layer;
        ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
        ml.framebufferOnly = YES;
        [self updateDrawableSize];
        pthread_mutex_lock(&g_win_lock);
        g_metal_layer = ml; g_window_serial++;
        pthread_cond_broadcast(&g_win_cond);
        pthread_mutex_unlock(&g_win_lock);
    }
    return self;
}
- (void)layoutSubviews { [super layoutSubviews]; [self updateDrawableSize]; }
- (void)updateDrawableSize {
    CGFloat s = self.contentScaleFactor;
    int w = MAX(640, (int)(self.bounds.size.width * s)), h = MAX(480, (int)(self.bounds.size.height * s));
    ((CAMetalLayer *)self.layer).drawableSize = CGSizeMake(w, h);
    pthread_mutex_lock(&g_win_lock);
    if (w != g_win_w || h != g_win_h) { g_win_w = w; g_win_h = h; g_window_serial++; }
    pthread_mutex_unlock(&g_win_lock);
}
- (CGPoint)normPoint:(CGPoint)pt {
    CGSize b = self.bounds.size;
    float nx = b.width > 0 ? (float)(pt.x / b.width) : 0.5f;
    float ny = b.height > 0 ? (float)(pt.y / b.height) : 0.5f;
    if (nx < 0.0f) nx = 0.0f; if (nx > 1.0f) nx = 1.0f;
    if (ny < 0.0f) ny = 0.0f; if (ny > 1.0f) ny = 1.0f;
    return CGPointMake(nx, ny);
}
- (void)mapPoint:(CGPoint)pt toX:(int *)gx y:(int *)gy {
    int sw = 0, sh = 0; void_input_screen_size(&sw, &sh);
    if (sw <= 0) sw = g_win_w; if (sh <= 0) sh = g_win_h;
    CGSize b = self.bounds.size;
    *gx = b.width > 0 ? (int)((pt.x / b.width) * sw) : 0;
    *gy = b.height > 0 ? (int)((pt.y / b.height) * sh) : 0;
}
- (void)moveCursorTo:(CGPoint)pt {
    int x = 0, y = 0; [self mapPoint:pt toX:&x y:&y];
    void_input_set_cursor(x, y);
    void_input_mouse_warp(x, y);
    void_input_mouse_move(1, 0);
    void_input_mouse_move(-1, 0);
}
- (void)endAllCameraGestures {
    if (self.pan2Engaged || self.orbit3Locked || self.pinch2Engaged) {
        s2_touch_camera_contact(0);
    }
    self.pan2Engaged = NO;
    self.pinch2Engaged = NO;
    self.orbit3Locked = NO;
    [self.touchPrevPts removeAllObjects];
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    atomic_store(&g_preview_touch_state, (void_monotonic_ns() & ~UINT64_C(1)) | 1u);
    self.touchSeq++;
    NSArray<UITouch *> *all = e.allTouches.allObjects;
    for (UITouch *item in all) {
        self.touchPrevPts[[NSValue valueWithPointer:(__bridge const void *)item]] =
            [NSValue valueWithCGPoint:[item locationInView:self]];
    }
    if (all.count >= 3) {
        self.multiTouchActive = YES;
        self.pan2Engaged = NO;
        self.pinch2Engaged = NO;
        if (self.draggingLeft) { void_input_mouse_button(0, 0); self.draggingLeft = NO; }
        if (!self.orbit3Locked) {
            self.orbit3Locked = YES;
            s2_touch_camera_contact(1);
            ilog("[orbit3] 3-finger orbit started");
        }
        return;
    }
    if (self.orbit3Locked) return;
    if (all.count == 2) {
        self.multiTouchActive = YES;
        self.pan2Engaged = NO;
        self.pinch2Engaged = NO;
        self.twoFingerStartNs = void_monotonic_ns();
        if (self.draggingLeft) { void_input_mouse_button(0, 0); self.draggingLeft = NO; }
        CGPoint p0 = [all[0] locationInView:self], p1 = [all[1] locationInView:self];
        self.pan2StartCenter = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
        self.pan2LastNorm = [self normPoint:self.pan2StartCenter];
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
    self.startPt = pt;
    [self moveCursorTo:pt];
    uint32_t seq = self.touchSeq;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(160 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        if (self.touchSeq == seq && !self.multiTouchActive && !self.draggingLeft) {
            void_input_mouse_button(0, 1);
            self.draggingLeft = YES;
        }
    });
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    NSArray<UITouch *> *all = e.allTouches.allObjects;
    if (self.orbit3Locked) {
        CGFloat bestMove = 0.0, bestDx = 0.0, bestDy = 0.0;
        for (UITouch *item in all) {
            NSValue *key = [NSValue valueWithPointer:(__bridge const void *)item];
            CGPoint cur = [item locationInView:self];
            NSValue *prevVal = self.touchPrevPts[key];
            if (prevVal) {
                CGPoint prev = [prevVal CGPointValue];
                CGFloat dx = cur.x - prev.x, dy = cur.y - prev.y, d = hypot(dx, dy);
                if (d > bestMove) { bestMove = d; bestDx = dx; bestDy = dy; }
            }
            self.touchPrevPts[key] = [NSValue valueWithCGPoint:cur];
        }
        CGSize b = self.bounds.size;
        float radians = 0.0f, pitch = 0.0f;
        if (fabs(bestDx) > fabs(bestDy) * 1.35 && b.width > 0) {
            radians = (float)(bestDx / b.width) * 4.5f;
        } else if (fabs(bestDy) > fabs(bestDx) * 1.35 && b.height > 0) {
            pitch = (float)(-bestDy / b.height) * 2.2f;
        }
        if (radians != 0.0f || pitch != 0.0f) {
            s2_touch_camera(0.0f, 0.0f, radians, 0.0f, pitch);
        }
        return;
    }
    if (all.count == 2 || self.multiTouchActive) {
        if (all.count >= 2) {
            CGPoint p0 = [all[0] locationInView:self], p1 = [all[1] locationInView:self];
            CGFloat dist = hypot(p1.x - p0.x, p1.y - p0.y);
            CGPoint c = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
            CGFloat distDelta = dist - self.initialPinchDist;
            CGFloat moveDelta = hypot(c.x - self.pan2StartCenter.x, c.y - self.pan2StartCenter.y);

            if (!self.pan2Engaged && !self.pinch2Engaged) {
                if (fabs(distDelta) > 26.0 && fabs(distDelta) > moveDelta * 1.2) {
                    self.pinch2Engaged = YES;
                    self.lastPinchDist = dist;
                    s2_touch_camera_contact(1);
                    ilog("[pinch2] zoom engaged");
                } else if (moveDelta > 20.0) {
                    self.pan2Engaged = YES;
                    self.pan2LastNorm = [self normPoint:c];
                    s2_touch_camera_contact(1);
                    ilog("[pan2] native 1:1 pan engaged");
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
    if (self.cameraOrbitMode) {
        CGSize b = self.bounds.size;
        CGFloat rawDx = pt.x - self.lastOrbitPt.x, rawDy = pt.y - self.lastOrbitPt.y;
        self.lastOrbitPt = pt;
        float radians = (fabs(rawDx) > fabs(rawDy) * 1.3 && b.width > 0) ? (float)(rawDx / b.width) * 4.5f : 0.0f;
        float pitch = (fabs(rawDy) > fabs(rawDx) * 1.3 && b.height > 0) ? (float)(-rawDy / b.height) * 2.2f : 0.0f;
        if (radians != 0.0f || pitch != 0.0f) s2_touch_camera(0.0f, 0.0f, radians, 0.0f, pitch);
        return;
    }
    [self moveCursorTo:pt];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    self.touchSeq++;
    if (self.cameraOrbitMode) { s2_touch_camera_contact(0); return; }
    if (self.multiTouchActive) {
        if (self.orbit3Locked && (e.allTouches.count - ts.count) >= 2) return;
        if (e.allTouches.count <= ts.count) {
            uint64_t elapsedMs = (void_monotonic_ns() - self.twoFingerStartNs) / 1000000ull;
            if (!self.pan2Engaged && !self.pinch2Engaged && !self.orbit3Locked && elapsedMs < 300) {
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
    UITouch *t = [ts anyObject];
    CGPoint pt = t ? [t locationInView:self] : self.startPt;
    [self moveCursorTo:pt];
    if (self.draggingLeft) {
        void_input_mouse_button(0, 0);
        self.draggingLeft = NO;
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            void_input_mouse_button(0, 1);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                void_input_mouse_button(0, 0);
            });
        });
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self touchesEnded:ts withEvent:e]; }
@end
