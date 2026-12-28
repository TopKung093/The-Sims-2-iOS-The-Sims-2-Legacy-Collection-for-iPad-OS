/* Virtual Cursor Overlay, Touchpad Panel, and Analog Stick Panel for iOS/iPadOS.
 * Included directly from ios/ios_platform.m (tracked by tools/build_ios.py ios_included_fragments).
 * Reuses void_input_mouse_move_to (single-lock atomic move) and Sims2DisplayLinkProxy (weak CADisplayLink proxy). */

@interface Sims2CursorOverlayView : UIView
@property (nonatomic, strong) CAShapeLayer *arrowLayer;
@property (nonatomic, strong) CAShapeLayer *holdDotLayer;
@property (nonatomic, assign) BOOL holdActive;
@property (nonatomic, assign) CGPoint lastViewPt;
- (void)updateForGameView:(Sims2MetalView *)mv holdActive:(BOOL)hold;
@end

@implementation Sims2CursorOverlayView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.lastViewPt = CGPointMake(-1, -1);

        UIBezierPath *arrow = [UIBezierPath bezierPath];
        [arrow moveToPoint:CGPointMake(0, 0)];
        [arrow addLineToPoint:CGPointMake(0, 22)];
        [arrow addLineToPoint:CGPointMake(6, 17)];
        [arrow addLineToPoint:CGPointMake(11, 26)];
        [arrow addLineToPoint:CGPointMake(14, 24.5)];
        [arrow addLineToPoint:CGPointMake(9.2, 15.5)];
        [arrow addLineToPoint:CGPointMake(16, 15.5)];
        [arrow closePath];

        CAShapeLayer *al = [CAShapeLayer layer];
        al.path = arrow.CGPath;
        al.fillColor = [UIColor whiteColor].CGColor;
        al.strokeColor = [UIColor colorWithWhite:0.05 alpha:0.95].CGColor;
        al.lineWidth = 1.6;
        al.lineJoin = kCALineJoinRound;
        al.shadowColor = [UIColor blackColor].CGColor;
        al.shadowOpacity = 0.55f;
        al.shadowRadius = 2.0f;
        al.shadowOffset = CGSizeMake(0, 1);
        [self.layer addSublayer:al];
        self.arrowLayer = al;

        CAShapeLayer *dot = [CAShapeLayer layer];
        dot.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(14, -4, 9, 9)].CGPath;
        dot.fillColor = [UIColor systemOrangeColor].CGColor;
        dot.strokeColor = [UIColor whiteColor].CGColor;
        dot.lineWidth = 1.4;
        dot.hidden = YES;
        [self.layer addSublayer:dot];
        self.holdDotLayer = dot;
    }
    return self;
}

- (void)setHoldActive:(BOOL)holdActive {
    if (_holdActive == holdActive) return;
    _holdActive = holdActive;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (holdActive) {
        self.arrowLayer.fillColor = [UIColor systemOrangeColor].CGColor;
        self.arrowLayer.strokeColor = [UIColor whiteColor].CGColor;
        self.holdDotLayer.hidden = NO;
    } else {
        self.arrowLayer.fillColor = [UIColor whiteColor].CGColor;
        self.arrowLayer.strokeColor = [UIColor colorWithWhite:0.05 alpha:0.95].CGColor;
        self.holdDotLayer.hidden = YES;
    }
    [CATransaction commit];
}

- (void)updateForGameView:(Sims2MetalView *)mv holdActive:(BOOL)hold {
    if (!mv) return;
    self.holdActive = hold;
    if (self.hidden) return;
    int gw = 0, gh = 0;
    void_input_screen_size(&gw, &gh);
    if (gw <= 0 || gh <= 0) return;
    uint32_t ux = 0, uy = 0;
    void_input_cursor(&ux, &uy);
    double vx = 0.0, vy = 0.0;
    s2_ios_map_game_to_touch((int)ux, (int)uy, gw, gh, mv.bounds.size.width, mv.bounds.size.height, &vx, &vy);
    CGPoint pt = CGPointMake((CGFloat)vx, (CGFloat)vy);
    if (fabs(pt.x - self.lastViewPt.x) < 0.25 && fabs(pt.y - self.lastViewPt.y) < 0.25) return;
    self.lastViewPt = pt;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.arrowLayer.position = pt;
    self.holdDotLayer.position = pt;
    [CATransaction commit];
}
@end

static void s2_vc_move_cursor_rel(double *accumX, double *accumY, double dxRaw, double dyRaw) {
    *accumX += dxRaw;
    *accumY += dyRaw;
    int dx = (int)trunc(*accumX);
    int dy = (int)trunc(*accumY);
    if (dx == 0 && dy == 0) return;
    *accumX -= (double)dx;
    *accumY -= (double)dy;

    int gw = 0, gh = 0;
    void_input_screen_size(&gw, &gh);
    if (gw <= 0 || gh <= 0) return;
    uint32_t ux = 0, uy = 0;
    void_input_cursor(&ux, &uy);
    int curX = (int)ux, curY = (int)uy;
    int nextX = curX, nextY = curY;
    s2_ios_clamp_move(curX, curY, dx, dy, gw, gh, &nextX, &nextY);
    void_input_mouse_move_to(curX, curY, nextX, nextY);
}

@interface Sims2TouchpadSurfaceView : UIView
@property (nonatomic, weak) Sims2MetalView *gameView;
@property (nonatomic, copy) void (^onCursorMoved)(void);
@property (nonatomic, copy) void (^onRequestClick)(int button);
@property (nonatomic, strong) UITouch *primaryTouch;
@property (nonatomic, strong) UITouch *secondaryTouch;
@property (nonatomic, assign) CGPoint startPt;
@property (nonatomic, assign) CGPoint lastPt;
@property (nonatomic, assign) CGPoint secondStartPt;
@property (nonatomic, assign) CGFloat lastTwoFingerY;
@property (nonatomic, assign) CGFloat scrollAccum;
@property (nonatomic, assign) uint64_t touchStartNs;
@property (nonatomic, assign) BOOL didDrag;
@property (nonatomic, assign) BOOL twoFingerActive;
@property (nonatomic, assign) BOOL twoFingerScrolled;
@property (nonatomic, assign) double accumX;
@property (nonatomic, assign) double accumY;
- (void)cancelActiveTouches;
@end

@implementation Sims2TouchpadSurfaceView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = YES;
        self.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.06];
        self.layer.cornerRadius = 10.0;
        self.layer.borderWidth = 0.75;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16].CGColor;
    }
    return self;
}

- (void)cancelActiveTouches {
    self.primaryTouch = nil;
    self.secondaryTouch = nil;
    self.didDrag = NO;
    self.twoFingerActive = NO;
    self.twoFingerScrolled = NO;
    self.scrollAccum = 0.0;
    self.accumX = 0.0;
    self.accumY = 0.0;
}

- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    NSArray<UITouch *> *all = e.allTouches.allObjects;
    NSMutableArray<UITouch *> *ours = [NSMutableArray array];
    for (UITouch *t in all) {
        if (t.view == self) [ours addObject:t];
    }
    if (ours.count >= 2) {
        self.twoFingerActive = YES;
        self.twoFingerScrolled = NO;
        self.scrollAccum = 0.0;
        self.touchStartNs = void_monotonic_ns();
        self.primaryTouch = ours[0];
        self.secondaryTouch = ours[1];
        self.startPt = [ours[0] locationInView:self];
        self.secondStartPt = [ours[1] locationInView:self];
        self.lastTwoFingerY = (self.startPt.y + self.secondStartPt.y) * 0.5;
        return;
    }
    UITouch *t = [ts anyObject];
    if (!t) return;
    self.primaryTouch = t;
    self.secondaryTouch = nil;
    self.twoFingerActive = NO;
    self.twoFingerScrolled = NO;
    self.didDrag = NO;
    self.accumX = 0.0;
    self.accumY = 0.0;
    self.touchStartNs = void_monotonic_ns();
    self.startPt = [t locationInView:self];
    self.lastPt = self.startPt;
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts;
    if (self.twoFingerActive && self.primaryTouch && self.secondaryTouch) {
        CGPoint p0 = [self.primaryTouch locationInView:self];
        CGPoint p1 = [self.secondaryTouch locationInView:self];
        CGFloat avgY = (p0.y + p1.y) * 0.5;
        CGFloat dy = avgY - self.lastTwoFingerY;
        self.lastTwoFingerY = avgY;
        if (!self.twoFingerScrolled) {
            CGFloat m0 = hypot(p0.x - self.startPt.x, p0.y - self.startPt.y);
            CGFloat m1 = hypot(p1.x - self.secondStartPt.x, p1.y - self.secondStartPt.y);
            if (m0 >= 8.0 || m1 >= 8.0) self.twoFingerScrolled = YES;
        }
        if (self.twoFingerScrolled) {
            self.scrollAccum += dy * 3.2;
            int step = (int)trunc(self.scrollAccum);
            if (abs(step) >= 8) {
                self.scrollAccum -= (CGFloat)step;
                void_input_mouse_wheel(-step);
            }
        }
        return;
    }
    if (!self.primaryTouch || ![ts containsObject:self.primaryTouch]) return;
    CGPoint cur = [self.primaryTouch locationInView:self];
    CGFloat dx = cur.x - self.lastPt.x;
    CGFloat dy = cur.y - self.lastPt.y;
    self.lastPt = cur;
    if (!self.didDrag && hypot(cur.x - self.startPt.x, cur.y - self.startPt.y) >= 4.0) {
        self.didDrag = YES;
    }
    int gw = 0, gh = 0;
    void_input_screen_size(&gw, &gh);
    CGFloat baseScale = 1.35;
    if (self.gameView && self.gameView.bounds.size.width > 0 && gw > 0) {
        baseScale = ((CGFloat)gw / self.gameView.bounds.size.width) * 1.15;
    }
    s2_vc_move_cursor_rel(&self->_accumX, &self->_accumY, dx * baseScale, dy * baseScale);
    if (self.onCursorMoved) self.onCursorMoved();
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    uint64_t elapsedMs = (void_monotonic_ns() - self.touchStartNs) / 1000000ull;
    if (self.twoFingerActive) {
        NSUInteger rem = 0;
        for (UITouch *t in e.allTouches) {
            if (t.view == self && ![ts containsObject:t]) rem++;
        }
        if (rem == 0) {
            if (!self.twoFingerScrolled && elapsedMs < 280) {
                if (self.onRequestClick) self.onRequestClick(1);
            }
            [self cancelActiveTouches];
        }
        return;
    }
    if (self.primaryTouch && [ts containsObject:self.primaryTouch]) {
        CGPoint endPt = [self.primaryTouch locationInView:self];
        CGFloat moved = hypot(endPt.x - self.startPt.x, endPt.y - self.startPt.y);
        if (!self.didDrag && moved < 8.0 && elapsedMs < 250) {
            if (self.onRequestClick) self.onRequestClick(0);
        }
        [self cancelActiveTouches];
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    [self cancelActiveTouches];
}
@end

@interface Sims2TouchpadPanelView : UIVisualEffectView
@property (nonatomic, weak) Sims2MetalView *gameView;
@property (nonatomic, strong) Sims2TouchpadSurfaceView *surface;
@property (nonatomic, strong) UIButton *holdBtn;
@property (nonatomic, strong) UIView *headerBar;
@property (nonatomic, strong) UITouch *dragTouch;
@property (nonatomic, assign) CGPoint dragStartSuper;
@property (nonatomic, assign) CGPoint dragStartOrigin;
@property (nonatomic, assign) uint32_t clickSeq;
@property (nonatomic, assign) BOOL pendingTapDown;
@property (nonatomic, assign) int pendingTapBtn;
@property (nonatomic, copy) void (^onCloseRequested)(void);
@property (nonatomic, copy) void (^onCursorMoved)(void);
- (instancetype)initWithGameView:(Sims2MetalView *)gv;
- (void)updateHoldButtonState:(BOOL)held;
- (void)cancelPendingClicksAndTouches;
- (void)clampToSafeAreaInSuperview;
@end

@implementation Sims2TouchpadPanelView
- (UIButton *)makePadActionBtn:(NSString *)title tag:(NSInteger)tag {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.baseForegroundColor = [UIColor whiteColor];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(2, 4, 2, 4);
    cfg.cornerStyle = UIButtonConfigurationCornerStyleFixed;
    cfg.background.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    cfg.background.cornerRadius = 7.0;
    cfg.background.strokeWidth = 0.75;
    cfg.background.strokeColor = [[UIColor whiteColor] colorWithAlphaComponent:0.20];
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttrs) {
        NSMutableDictionary *d = [inAttrs mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        return d;
    };
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    b.tag = tag;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b addTarget:self action:@selector(onPadBtn:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (instancetype)initWithGameView:(Sims2MetalView *)gv {
    if ((self = [super initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]])) {
        _gameView = gv;
        self.frame = CGRectMake(24, 140, 232, 184);
        self.layer.cornerRadius = 16.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 0.85;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.24].CGColor;
        self.exclusiveTouch = YES;

        UIView *hdr = [[UIView alloc] initWithFrame:CGRectZero];
        hdr.translatesAutoresizingMaskIntoConstraints = NO;
        hdr.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.06];
        self.headerBar = hdr;

        UIView *grip = [[UIView alloc] initWithFrame:CGRectZero];
        grip.translatesAutoresizingMaskIntoConstraints = NO;
        grip.userInteractionEnabled = NO;
        grip.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.42];
        grip.layer.cornerRadius = 2.0;

        UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
        titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
        titleLbl.userInteractionEnabled = NO;
        titleLbl.text = @"Pad";
        titleLbl.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
        titleLbl.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.75];

        UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [closeBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
        closeBtn.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.85];
        closeBtn.accessibilityLabel = @"Close Touchpad";
        [closeBtn setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold] forImageInState:UIControlStateNormal];
        [closeBtn addTarget:self action:@selector(onCloseTapped) forControlEvents:UIControlEventTouchUpInside];

        [hdr addSubview:titleLbl];
        [hdr addSubview:grip];
        [hdr addSubview:closeBtn];

        Sims2TouchpadSurfaceView *surf = [[Sims2TouchpadSurfaceView alloc] initWithFrame:CGRectZero];
        surf.translatesAutoresizingMaskIntoConstraints = NO;
        surf.gameView = gv;
        __weak typeof(self) weakSelf = self;
        surf.onCursorMoved = ^{
            Sims2TouchpadPanelView *ss = weakSelf;
            if (ss && ss.onCursorMoved) ss.onCursorMoved();
        };
        surf.onRequestClick = ^(int button) {
            [weakSelf sendHoverThenClick:button];
        };
        self.surface = surf;

        UIButton *leftBtn = [self makePadActionBtn:@"L" tag:1];
        UIButton *holdBtn = [self makePadActionBtn:@"Hold" tag:2];
        UIButton *rightBtn = [self makePadActionBtn:@"R" tag:3];
        UIButton *rotBtn = [self makePadActionBtn:@"Rot" tag:4];
        self.holdBtn = holdBtn;

        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[leftBtn, holdBtn, rightBtn, rotBtn]];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.axis = UILayoutConstraintAxisHorizontal;
        row.distribution = UIStackViewDistributionFillEqually;
        row.spacing = 6.0;

        [self.contentView addSubview:hdr];
        [self.contentView addSubview:surf];
        [self.contentView addSubview:row];

        [NSLayoutConstraint activateConstraints:@[
            [hdr.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [hdr.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [hdr.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [hdr.heightAnchor constraintEqualToConstant:28.0],

            [titleLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor constant:10.0],
            [titleLbl.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],

            [grip.centerXAnchor constraintEqualToAnchor:hdr.centerXAnchor],
            [grip.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
            [grip.widthAnchor constraintEqualToConstant:36.0],
            [grip.heightAnchor constraintEqualToConstant:4.0],

            [closeBtn.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor constant:-4.0],
            [closeBtn.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
            [closeBtn.widthAnchor constraintEqualToConstant:28.0],
            [closeBtn.heightAnchor constraintEqualToConstant:28.0],

            [surf.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:6.0],
            [surf.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:8.0],
            [surf.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-8.0],
            [surf.bottomAnchor constraintEqualToAnchor:row.topAnchor constant:-6.0],

            [row.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:8.0],
            [row.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-8.0],
            [row.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-8.0],
            [row.heightAnchor constraintEqualToConstant:30.0],
        ]];
    }
    return self;
}

- (void)updateHoldButtonState:(BOOL)held {
    UIButtonConfiguration *cfg = [self.holdBtn.configuration copy];
    if (!cfg) return;
    cfg.background.backgroundColor = held
        ? [[UIColor systemOrangeColor] colorWithAlphaComponent:0.85]
        : [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    cfg.background.strokeColor = held
        ? [UIColor whiteColor]
        : [[UIColor whiteColor] colorWithAlphaComponent:0.20];
    self.holdBtn.configuration = cfg;
}

- (void)cancelPendingClicksAndTouches {
    self.clickSeq++;
    if (self.pendingTapDown) {
        self.pendingTapDown = NO;
        if (self.pendingTapBtn == 1 || !self.gameView.virtualHoldLeftDown) {
            void_input_mouse_button(self.pendingTapBtn, 0);
        }
    }
    self.dragTouch = nil;
    [self.surface cancelActiveTouches];
}

- (void)sendHoverThenClick:(int)button {
    Sims2MetalView *gv = self.gameView;
    if (!gv) return;
    if (button == 0 && gv.virtualHoldLeftDown) {
        /* While Hold is active, tapping L releases Hold cleanly rather than stacking clicks. */
        [gv setVirtualHoldLeftDownState:NO];
        return;
    }
    uint32_t ux = 0, uy = 0;
    void_input_cursor(&ux, &uy);
    int gx = (int)ux, gy = (int)uy;
    /* Hover update ~18ms before click prevents TS2 pie menus / UI buttons from immediately dismissing. */
    void_input_mouse_move_to(gx, gy, gx, gy);
    if (self.onCursorMoved) self.onCursorMoved();
    uint32_t seq = ++self.clickSeq;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        Sims2TouchpadPanelView *ss = weakSelf;
        if (!ss || ss.clickSeq != seq || ss.hidden) return;
        Sims2MetalView *mgv = ss.gameView;
        if (!mgv || (button == 0 && mgv.virtualHoldLeftDown)) return;
        ss.pendingTapDown = YES;
        ss.pendingTapBtn = button;
        void_input_mouse_button(button, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            Sims2TouchpadPanelView *ss2 = weakSelf;
            if (!ss2 || ss2.clickSeq != seq || !ss2.pendingTapDown) return;
            ss2.pendingTapDown = NO;
            if (button == 1 || !ss2.gameView.virtualHoldLeftDown) {
                void_input_mouse_button(button, 0);
            }
        });
    });
}

- (void)onPadBtn:(UIButton *)sender {
    Sims2MetalView *gv = self.gameView;
    if (!gv) return;
    switch (sender.tag) {
        case 1: [self sendHoverThenClick:0]; break;
        case 2: [gv setVirtualHoldLeftDownState:!gv.virtualHoldLeftDown]; break;
        case 3: [self sendHoverThenClick:1]; break;
        case 4: pulse_key(0xBE); break;
        default: break;
    }
}

- (void)onCloseTapped {
    [self cancelPendingClicksAndTouches];
    if (self.onCloseRequested) self.onCloseRequested();
}

- (void)clampToSafeAreaInSuperview {
    UIView *sv = self.superview;
    if (!sv) return;
    CGRect safe = sv.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0 || safe.size.height <= 0) return;
    CGRect f = self.frame;
    CGFloat minX = safe.origin.x + 8.0;
    CGFloat maxX = MAX(minX, CGRectGetMaxX(safe) - f.size.width - 8.0);
    CGFloat minY = safe.origin.y + 8.0;
    CGFloat maxY = MAX(minY, CGRectGetMaxY(safe) - f.size.height - 8.0);
    if (f.origin.x < minX) f.origin.x = minX;
    if (f.origin.x > maxX) f.origin.x = maxX;
    if (f.origin.y < minY) f.origin.y = minY;
    if (f.origin.y > maxY) f.origin.y = maxY;
    self.frame = f;
}

- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    UITouch *t = [ts anyObject];
    if (!t || !self.superview) return;
    CGPoint loc = [t locationInView:self];
    if (CGRectContainsPoint(self.headerBar.frame, loc)) {
        self.dragTouch = t;
        self.dragStartSuper = [t locationInView:self.superview];
        self.dragStartOrigin = self.frame.origin;
    }
    /* Swallow all touches on the panel so nothing leaks through to Sims2MetalView. */
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    if (!self.dragTouch || ![ts containsObject:self.dragTouch] || !self.superview) return;
    CGPoint cur = [self.dragTouch locationInView:self.superview];
    CGRect f = self.frame;
    f.origin.x = self.dragStartOrigin.x + (cur.x - self.dragStartSuper.x);
    f.origin.y = self.dragStartOrigin.y + (cur.y - self.dragStartSuper.y);
    self.frame = f;
    [self clampToSafeAreaInSuperview];
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    if (self.dragTouch && [ts containsObject:self.dragTouch]) self.dragTouch = nil;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    self.dragTouch = nil;
}
@end

@interface Sims2AnalogStickPanelView : UIVisualEffectView
@property (nonatomic, weak) Sims2MetalView *gameView;
@property (nonatomic, strong) UIView *headerBar;
@property (nonatomic, strong) UIView *ringView;
@property (nonatomic, strong) UIView *knobView;
@property (nonatomic, strong) UIButton *modeBtn;
@property (nonatomic, assign) BOOL cameraMode; /* NO = Cursor (default), YES = Cam */
@property (nonatomic, assign) BOOL camContactActive;
@property (nonatomic, strong) UITouch *stickTouch;
@property (nonatomic, strong) UITouch *dragTouch;
@property (nonatomic, assign) CGPoint dragStartSuper;
@property (nonatomic, assign) CGPoint dragStartOrigin;
@property (nonatomic, assign) CGPoint stickOffset;
@property (nonatomic, assign) double accumX;
@property (nonatomic, assign) double accumY;
@property (nonatomic, strong) CADisplayLink *stickDisplayLink;
@property (nonatomic, copy) void (^onCloseRequested)(void);
@property (nonatomic, copy) void (^onCursorMoved)(void);
- (instancetype)initWithGameView:(Sims2MetalView *)gv;
- (void)stopStickAndRelease;
- (void)invalidateDisplayLink;
- (void)clampToSafeAreaInSuperview;
@end

@implementation Sims2AnalogStickPanelView
- (instancetype)initWithGameView:(Sims2MetalView *)gv {
    if ((self = [super initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]])) {
        _gameView = gv;
        self.frame = CGRectMake(24, 340, 152, 186);
        self.layer.cornerRadius = 18.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 0.85;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.24].CGColor;
        self.exclusiveTouch = YES;

        UIView *hdr = [[UIView alloc] initWithFrame:CGRectZero];
        hdr.translatesAutoresizingMaskIntoConstraints = NO;
        hdr.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.06];
        self.headerBar = hdr;

        UILabel *titleLbl = [[UILabel alloc] initWithFrame:CGRectZero];
        titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
        titleLbl.userInteractionEnabled = NO;
        titleLbl.text = @"Stick";
        titleLbl.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
        titleLbl.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.75];

        UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        closeBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [closeBtn setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
        closeBtn.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.85];
        closeBtn.accessibilityLabel = @"Close Analog Stick";
        [closeBtn setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11 weight:UIImageSymbolWeightBold] forImageInState:UIControlStateNormal];
        [closeBtn addTarget:self action:@selector(onCloseTapped) forControlEvents:UIControlEventTouchUpInside];

        [hdr addSubview:titleLbl];
        [hdr addSubview:closeBtn];

        UIView *ring = [[UIView alloc] initWithFrame:CGRectZero];
        ring.translatesAutoresizingMaskIntoConstraints = NO;
        ring.userInteractionEnabled = NO;
        ring.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.07];
        ring.layer.cornerRadius = 56.0;
        ring.layer.borderWidth = 1.0;
        ring.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
        self.ringView = ring;

        UIView *knob = [[UIView alloc] initWithFrame:CGRectMake(34, 34, 44, 44)];
        knob.userInteractionEnabled = NO;
        knob.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35];
        knob.layer.cornerRadius = 22.0;
        knob.layer.borderWidth = 1.0;
        knob.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.75].CGColor;
        self.knobView = knob;
        [ring addSubview:knob];

        UIButtonConfiguration *mcfg = [UIButtonConfiguration plainButtonConfiguration];
        mcfg.title = @"Cursor";
        mcfg.baseForegroundColor = [UIColor whiteColor];
        mcfg.contentInsets = NSDirectionalEdgeInsetsMake(2, 8, 2, 8);
        mcfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        mcfg.background.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.65];
        mcfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttrs) {
            NSMutableDictionary *d = [inAttrs mutableCopy];
            d[NSFontAttributeName] = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
            return d;
        };
        UIButton *mbtn = [UIButton buttonWithConfiguration:mcfg primaryAction:nil];
        mbtn.translatesAutoresizingMaskIntoConstraints = NO;
        [mbtn addTarget:self action:@selector(onModeToggle) forControlEvents:UIControlEventTouchUpInside];
        self.modeBtn = mbtn;

        [self.contentView addSubview:hdr];
        [self.contentView addSubview:ring];
        [self.contentView addSubview:mbtn];

        [NSLayoutConstraint activateConstraints:@[
            [hdr.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [hdr.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [hdr.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [hdr.heightAnchor constraintEqualToConstant:28.0],

            [titleLbl.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor constant:10.0],
            [titleLbl.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],

            [closeBtn.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor constant:-4.0],
            [closeBtn.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
            [closeBtn.widthAnchor constraintEqualToConstant:28.0],
            [closeBtn.heightAnchor constraintEqualToConstant:28.0],

            [ring.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:8.0],
            [ring.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [ring.widthAnchor constraintEqualToConstant:112.0],
            [ring.heightAnchor constraintEqualToConstant:112.0],

            [mbtn.topAnchor constraintEqualToAnchor:ring.bottomAnchor constant:7.0],
            [mbtn.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [mbtn.heightAnchor constraintEqualToConstant:24.0],
        ]];
    }
    return self;
}

- (void)dealloc {
    [self invalidateDisplayLink];
}

- (void)invalidateDisplayLink {
    if (self.stickDisplayLink) {
        [self.stickDisplayLink invalidate];
        self.stickDisplayLink = nil;
    }
}

- (void)ensureDisplayLinkRunning {
    if (!self.stickDisplayLink) {
        Sims2DisplayLinkProxy *proxy = [[Sims2DisplayLinkProxy alloc] initWithTarget:self selector:@selector(onStickTick:)];
        CADisplayLink *dl = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(handleTick:)];
        [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        self.stickDisplayLink = dl;
    }
    self.stickDisplayLink.paused = NO;
}

- (void)pauseDisplayLink {
    if (self.stickDisplayLink) {
        self.stickDisplayLink.paused = YES;
    }
}

- (void)releaseCamContactIfNeeded {
    if (self.camContactActive) {
        self.camContactActive = NO;
        s2_touch_camera_contact(0);
    }
}

- (void)stopStickAndRelease {
    self.stickTouch = nil;
    self.dragTouch = nil;
    self.stickOffset = CGPointZero;
    self.accumX = 0.0;
    self.accumY = 0.0;
    self.knobView.center = CGPointMake(CGRectGetMidX(self.ringView.bounds), CGRectGetMidY(self.ringView.bounds));
    [self releaseCamContactIfNeeded];
    [self pauseDisplayLink];
}

- (void)onModeToggle {
    [self stopStickAndRelease];
    self.cameraMode = !self.cameraMode;
    UIButtonConfiguration *cfg = [self.modeBtn.configuration copy];
    cfg.title = self.cameraMode ? @"Cam" : @"Cursor";
    cfg.background.backgroundColor = self.cameraMode
        ? [[UIColor systemTealColor] colorWithAlphaComponent:0.72]
        : [[UIColor systemBlueColor] colorWithAlphaComponent:0.65];
    self.modeBtn.configuration = cfg;
}

- (void)onCloseTapped {
    [self stopStickAndRelease];
    [self invalidateDisplayLink];
    if (self.onCloseRequested) self.onCloseRequested();
}

- (void)onStickTick:(CADisplayLink *)dl {
    if (!self.stickTouch || self.hidden) {
        [self stopStickAndRelease];
        return;
    }
    double maxR = 38.0;
    s2_analog_out_t v = s2_ios_analog_stick_eval(self.stickOffset.x, self.stickOffset.y, maxR, 0.15, 1.6);
    if (!v.active) {
        [self releaseCamContactIfNeeded];
        return;
    }
    double dt = dl.targetTimestamp > dl.timestamp ? (dl.targetTimestamp - dl.timestamp) : (1.0 / 60.0);
    if (dt < 0.004) dt = 0.004;
    if (dt > 0.05) dt = 0.05;

    if (self.cameraMode) {
        if (!self.camContactActive) {
            self.camContactActive = YES;
            s2_touch_camera_contact(1);
        }
        /* Invert delta so pushing stick right pans camera view right naturally. */
        float dx = (float)(-v.nx * dt * 0.55);
        float dy = (float)(-v.ny * dt * 0.55);
        s2_touch_camera(dx, dy, 0.0f, 0.0f, 0.0f);
    } else {
        int gw = 0, gh = 0;
        void_input_screen_size(&gw, &gh);
        double speed = (gw > 0 ? (double)gw : 1280.0) * 0.42;
        s2_vc_move_cursor_rel(&self->_accumX, &self->_accumY, (double)v.nx * speed * dt, (double)v.ny * speed * dt);
        if (self.onCursorMoved) self.onCursorMoved();
    }
}

- (void)updateKnobForPointInRing:(CGPoint)pt {
    CGPoint center = CGPointMake(CGRectGetMidX(self.ringView.bounds), CGRectGetMidY(self.ringView.bounds));
    double dx = pt.x - center.x;
    double dy = pt.y - center.y;
    double maxR = 38.0;
    double dist = hypot(dx, dy);
    if (dist > maxR && dist > 1e-6) {
        dx = dx * maxR / dist;
        dy = dy * maxR / dist;
    }
    self.stickOffset = CGPointMake((CGFloat)dx, (CGFloat)dy);
    self.knobView.center = CGPointMake(center.x + (CGFloat)dx, center.y + (CGFloat)dy);
    s2_analog_out_t v = s2_ios_analog_stick_eval(dx, dy, maxR, 0.15, 1.6);
    if (v.active) {
        [self ensureDisplayLinkRunning];
    } else {
        [self releaseCamContactIfNeeded];
        [self pauseDisplayLink];
    }
}

- (void)clampToSafeAreaInSuperview {
    UIView *sv = self.superview;
    if (!sv) return;
    CGRect safe = sv.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0 || safe.size.height <= 0) return;
    CGRect f = self.frame;
    CGFloat minX = safe.origin.x + 8.0;
    CGFloat maxX = MAX(minX, CGRectGetMaxX(safe) - f.size.width - 8.0);
    CGFloat minY = safe.origin.y + 8.0;
    CGFloat maxY = MAX(minY, CGRectGetMaxY(safe) - f.size.height - 8.0);
    if (f.origin.x < minX) f.origin.x = minX;
    if (f.origin.x > maxX) f.origin.x = maxX;
    if (f.origin.y < minY) f.origin.y = minY;
    if (f.origin.y > maxY) f.origin.y = maxY;
    self.frame = f;
}

- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    UITouch *t = [ts anyObject];
    if (!t || !self.superview) return;
    CGPoint ptRing = [t locationInView:self.ringView];
    if (CGRectContainsPoint(CGRectInset(self.ringView.bounds, -6.0, -6.0), ptRing)) {
        self.stickTouch = t;
        [self updateKnobForPointInRing:ptRing];
    } else {
        self.dragTouch = t;
        self.dragStartSuper = [t locationInView:self.superview];
        self.dragStartOrigin = self.frame.origin;
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    if (self.stickTouch && [ts containsObject:self.stickTouch]) {
        [self updateKnobForPointInRing:[self.stickTouch locationInView:self.ringView]];
        return;
    }
    if (self.dragTouch && [ts containsObject:self.dragTouch] && self.superview) {
        CGPoint cur = [self.dragTouch locationInView:self.superview];
        CGRect f = self.frame;
        f.origin.x = self.dragStartOrigin.x + (cur.x - self.dragStartSuper.x);
        f.origin.y = self.dragStartOrigin.y + (cur.y - self.dragStartSuper.y);
        self.frame = f;
        [self clampToSafeAreaInSuperview];
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    if (self.stickTouch && [ts containsObject:self.stickTouch]) {
        [self stopStickAndRelease];
    }
    if (self.dragTouch && [ts containsObject:self.dragTouch]) {
        self.dragTouch = nil;
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    [self stopStickAndRelease];
}
@end
