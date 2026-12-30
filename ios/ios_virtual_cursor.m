/* Virtual Cursor Overlay, Invisible Split-Screen Touchpad Mode, and Analog Stick Panel for iOS/iPadOS.
 * Included directly from ios/ios_platform.m (tracked by tools/build_ios.py ios_included_fragments).
 * Reuses void_input_mouse_move_to (single-lock atomic move) and Sims2DisplayLinkProxy (weak CADisplayLink proxy). */

static NSString * const kSims2PrefTouchpadCursorRight = @"s2_ios_touchpad_cursor_right_v1";
static NSString * const kSims2PrefTouchpadAccel       = @"s2_ios_touchpad_accel_v2";
static NSString * const kSims2PrefTouchpadTapClick    = @"s2_ios_touchpad_tap_click_v1";

typedef NS_ENUM(NSInteger, Sims2CursorVisualState) {
    Sims2CursorVisualStateNormal = 0,
    Sims2CursorVisualStateHoldingObject = 1,
    Sims2CursorVisualStateDragHold = 2
};

@interface Sims2CursorOverlayView : UIView
@property (nonatomic, strong) CALayer *cursorRoot;
@property (nonatomic, strong) CAGradientLayer *arrowGrad;
@property (nonatomic, strong) CAShapeLayer *arrowOutline;
@property (nonatomic, strong) CALayer *plumbobGroup;
@property (nonatomic, strong) CAShapeLayer *pbTopLeft;
@property (nonatomic, strong) CAShapeLayer *pbTopRight;
@property (nonatomic, strong) CAShapeLayer *pbBotLeft;
@property (nonatomic, strong) CAShapeLayer *pbBotRight;
@property (nonatomic, strong) CAShapeLayer *pbOutline;
@property (nonatomic, assign) Sims2CursorVisualState visualState;
@property (nonatomic, assign) BOOL holdActive;
@property (nonatomic, assign) CGPoint lastViewPt;
- (void)updateForGameView:(Sims2MetalView *)mv holdActive:(BOOL)hold;
- (void)pulseRippleWithColor:(UIColor *)color;
@end

@implementation Sims2CursorOverlayView
static CAShapeLayer *s2_make_facet(CGPoint a, CGPoint b, CGPoint c) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:a];
    [p addLineToPoint:b];
    [p addLineToPoint:c];
    [p closePath];
    CAShapeLayer *l = [CAShapeLayer layer];
    l.path = p.CGPath;
    l.lineWidth = 0.0;
    return l;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.lastViewPt = CGPointMake(-1, -1);
        _visualState = Sims2CursorVisualStateNormal;

        /* Hotspot tip is pinned at exactly (0, 0) inside cursorRoot. */
        CALayer *root = [CALayer layer];
        root.bounds = CGRectMake(0, 0, 1, 1);
        root.anchorPoint = CGPointZero;
        root.position = CGPointMake(-100, -100);
        [self.layer addSublayer:root];
        self.cursorRoot = root;

        /* Compact tailless Sims 2 pearl-chrome triangle pointer (~11x13pt). */
        UIBezierPath *arrow = [UIBezierPath bezierPath];
        [arrow moveToPoint:CGPointMake(0.0, 0.0)];
        [arrow addLineToPoint:CGPointMake(0.4, 12.2)];
        [arrow addQuadCurveToPoint:CGPointMake(1.8, 12.7) controlPoint:CGPointMake(0.4, 13.4)];
        [arrow addQuadCurveToPoint:CGPointMake(10.8, 8.2) controlPoint:CGPointMake(6.2, 8.6)];
        [arrow addQuadCurveToPoint:CGPointMake(10.8, 6.7) controlPoint:CGPointMake(11.7, 7.6)];
        [arrow addLineToPoint:CGPointMake(1.2, 0.1)];
        [arrow addQuadCurveToPoint:CGPointMake(0.0, 0.0) controlPoint:CGPointMake(0.4, -0.4)];
        [arrow closePath];

        CAShapeLayer *shadowMask = [CAShapeLayer layer];
        shadowMask.path = arrow.CGPath;
        shadowMask.fillColor = [UIColor whiteColor].CGColor;
        shadowMask.shadowColor = [UIColor colorWithRed:0.02 green:0.08 blue:0.18 alpha:1.0].CGColor;
        shadowMask.shadowOpacity = 0.46f;
        shadowMask.shadowRadius = 2.6f;
        shadowMask.shadowOffset = CGSizeMake(0.0, 1.3);
        [root addSublayer:shadowMask];

        CAGradientLayer *grad = [CAGradientLayer layer];
        grad.frame = CGRectMake(-1, -1, 14, 16);
        grad.startPoint = CGPointMake(0.10, 0.05);
        grad.endPoint = CGPointMake(0.88, 0.92);
        CAShapeLayer *clipMask = [CAShapeLayer layer];
        UIBezierPath *shiftedArrow = [arrow copy];
        [shiftedArrow applyTransform:CGAffineTransformMakeTranslation(1.0, 1.0)];
        clipMask.path = shiftedArrow.CGPath;
        grad.mask = clipMask;
        [root addSublayer:grad];
        self.arrowGrad = grad;

        /* Glossy Sims-UI top-left inner bevel highlight. */
        UIBezierPath *sheen = [UIBezierPath bezierPath];
        [sheen moveToPoint:CGPointMake(1.3, 10.6)];
        [sheen addLineToPoint:CGPointMake(1.1, 1.5)];
        [sheen addLineToPoint:CGPointMake(8.8, 6.8)];
        CAShapeLayer *sheenLayer = [CAShapeLayer layer];
        sheenLayer.path = sheen.CGPath;
        sheenLayer.fillColor = [UIColor clearColor].CGColor;
        sheenLayer.strokeColor = [[UIColor whiteColor] colorWithAlphaComponent:0.86].CGColor;
        sheenLayer.lineWidth = 0.85;
        sheenLayer.lineCap = kCALineCapRound;
        sheenLayer.lineJoin = kCALineJoinRound;
        [root addSublayer:sheenLayer];

        CAShapeLayer *outline = [CAShapeLayer layer];
        outline.path = arrow.CGPath;
        outline.fillColor = [UIColor clearColor].CGColor;
        outline.lineWidth = 1.1;
        outline.lineJoin = kCALineJoinRound;
        [root addSublayer:outline];
        self.arrowOutline = outline;

        /* Signature faceted mini Sims 2 Plumbob jewel beside the triangle. */
        CGFloat cx = 11.4, cy = 11.8;
        CGPoint pTop = CGPointMake(cx, cy - 5.2);
        CGPoint pRight = CGPointMake(cx + 3.3, cy);
        CGPoint pBot = CGPointMake(cx, cy + 5.2);
        CGPoint pLeft = CGPointMake(cx - 3.3, cy);
        CGPoint pMid = CGPointMake(cx - 0.45, cy - 0.30);

        CALayer *pb = [CALayer layer];
        pb.bounds = CGRectMake(0, 0, 1, 1);
        pb.anchorPoint = CGPointZero;
        pb.position = CGPointZero;

        UIBezierPath *pbPath = [UIBezierPath bezierPath];
        [pbPath moveToPoint:pTop];
        [pbPath addLineToPoint:pRight];
        [pbPath addLineToPoint:pBot];
        [pbPath addLineToPoint:pLeft];
        [pbPath closePath];

        CAShapeLayer *pbGlow = [CAShapeLayer layer];
        pbGlow.path = pbPath.CGPath;
        pbGlow.fillColor = [UIColor colorWithRed:0.16 green:0.85 blue:0.25 alpha:1.0].CGColor;
        pbGlow.shadowOpacity = 0.72f;
        pbGlow.shadowRadius = 3.2f;
        pbGlow.shadowOffset = CGSizeZero;
        [pb addSublayer:pbGlow];

        self.pbTopLeft = s2_make_facet(pTop, pMid, pLeft);
        self.pbTopRight = s2_make_facet(pTop, pRight, pMid);
        self.pbBotLeft = s2_make_facet(pLeft, pMid, pBot);
        self.pbBotRight = s2_make_facet(pMid, pRight, pBot);
        [pb addSublayer:self.pbTopLeft];
        [pb addSublayer:self.pbTopRight];
        [pb addSublayer:self.pbBotLeft];
        [pb addSublayer:self.pbBotRight];

        CAShapeLayer *pbOut = [CAShapeLayer layer];
        pbOut.path = pbPath.CGPath;
        pbOut.fillColor = [UIColor clearColor].CGColor;
        pbOut.lineWidth = 0.7;
        pbOut.lineJoin = kCALineJoinRound;
        [pb addSublayer:pbOut];
        self.pbOutline = pbOut;

        CAShapeLayer *glint = [CAShapeLayer layer];
        glint.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(cx - 1.9, cy - 3.3, 1.5, 2.3)].CGPath;
        glint.fillColor = [[UIColor whiteColor] colorWithAlphaComponent:0.78].CGColor;
        [pb addSublayer:glint];

        [root addSublayer:pb];
        self.plumbobGroup = pb;

        [self applyVisualState:Sims2CursorVisualStateNormal];
    }
    return self;
}

- (void)applyVisualState:(Sims2CursorVisualState)state {
    _visualState = state;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CAShapeLayer *pbGlow = (CAShapeLayer *)self.plumbobGroup.sublayers.firstObject;
    if (state == Sims2CursorVisualStateDragHold) {
        self.arrowGrad.colors = @[
            (id)[UIColor colorWithRed:1.00 green:0.99 blue:0.88 alpha:0.98].CGColor,
            (id)[UIColor colorWithRed:1.00 green:0.86 blue:0.42 alpha:0.98].CGColor,
            (id)[UIColor colorWithRed:0.98 green:0.62 blue:0.12 alpha:0.98].CGColor
        ];
        self.arrowOutline.strokeColor = [UIColor colorWithRed:0.38 green:0.18 blue:0.00 alpha:0.92].CGColor;
        self.pbTopLeft.fillColor = [UIColor colorWithRed:1.00 green:0.96 blue:0.62 alpha:1.0].CGColor;
        self.pbTopRight.fillColor = [UIColor colorWithRed:1.00 green:0.78 blue:0.14 alpha:1.0].CGColor;
        self.pbBotLeft.fillColor = [UIColor colorWithRed:0.88 green:0.53 blue:0.00 alpha:1.0].CGColor;
        self.pbBotRight.fillColor = [UIColor colorWithRed:0.56 green:0.29 blue:0.00 alpha:1.0].CGColor;
        self.pbOutline.strokeColor = [UIColor colorWithRed:0.46 green:0.24 blue:0.00 alpha:0.90].CGColor;
        if ([pbGlow isKindOfClass:[CAShapeLayer class]]) {
            pbGlow.shadowColor = [UIColor colorWithRed:1.0 green:0.78 blue:0.18 alpha:1.0].CGColor;
            pbGlow.fillColor = [UIColor colorWithRed:1.0 green:0.75 blue:0.12 alpha:1.0].CGColor;
        }
    } else if (state == Sims2CursorVisualStateHoldingObject) {
        self.arrowGrad.colors = @[
            (id)[UIColor colorWithRed:0.95 green:1.00 blue:1.00 alpha:0.98].CGColor,
            (id)[UIColor colorWithRed:0.70 green:0.95 blue:1.00 alpha:0.98].CGColor,
            (id)[UIColor colorWithRed:0.28 green:0.78 blue:1.00 alpha:0.98].CGColor
        ];
        self.arrowOutline.strokeColor = [UIColor colorWithRed:0.00 green:0.24 blue:0.42 alpha:0.92].CGColor;
        self.pbTopLeft.fillColor = [UIColor colorWithRed:0.74 green:0.98 blue:1.00 alpha:1.0].CGColor;
        self.pbTopRight.fillColor = [UIColor colorWithRed:0.08 green:0.78 blue:1.00 alpha:1.0].CGColor;
        self.pbBotLeft.fillColor = [UIColor colorWithRed:0.00 green:0.52 blue:0.80 alpha:1.0].CGColor;
        self.pbBotRight.fillColor = [UIColor colorWithRed:0.00 green:0.30 blue:0.52 alpha:1.0].CGColor;
        self.pbOutline.strokeColor = [UIColor colorWithRed:0.00 green:0.28 blue:0.48 alpha:0.92].CGColor;
        if ([pbGlow isKindOfClass:[CAShapeLayer class]]) {
            pbGlow.shadowColor = [UIColor colorWithRed:0.20 green:0.86 blue:1.0 alpha:1.0].CGColor;
            pbGlow.fillColor = [UIColor colorWithRed:0.08 green:0.78 blue:1.0 alpha:1.0].CGColor;
        }
    } else {
        self.arrowGrad.colors = @[
            (id)[UIColor colorWithRed:1.00 green:1.00 blue:1.00 alpha:0.98].CGColor,
            (id)[UIColor colorWithRed:0.88 green:0.95 blue:1.00 alpha:0.98].CGColor,
            (id)[UIColor colorWithRed:0.62 green:0.82 blue:1.00 alpha:0.98].CGColor
        ];
        self.arrowOutline.strokeColor = [UIColor colorWithRed:0.05 green:0.15 blue:0.30 alpha:0.90].CGColor;
        self.pbTopLeft.fillColor = [UIColor colorWithRed:0.68 green:1.00 blue:0.44 alpha:1.0].CGColor;
        self.pbTopRight.fillColor = [UIColor colorWithRed:0.16 green:0.86 blue:0.23 alpha:1.0].CGColor;
        self.pbBotLeft.fillColor = [UIColor colorWithRed:0.07 green:0.62 blue:0.15 alpha:1.0].CGColor;
        self.pbBotRight.fillColor = [UIColor colorWithRed:0.04 green:0.38 blue:0.10 alpha:1.0].CGColor;
        self.pbOutline.strokeColor = [UIColor colorWithRed:0.04 green:0.30 blue:0.08 alpha:0.92].CGColor;
        if ([pbGlow isKindOfClass:[CAShapeLayer class]]) {
            pbGlow.shadowColor = [UIColor colorWithRed:0.26 green:1.00 blue:0.38 alpha:1.0].CGColor;
            pbGlow.fillColor = [UIColor colorWithRed:0.16 green:0.86 blue:0.23 alpha:1.0].CGColor;
        }
    }
    [CATransaction commit];
}

- (void)setHoldActive:(BOOL)holdActive {
    _holdActive = holdActive;
}

- (void)pulseRippleWithColor:(UIColor *)color {
    if (self.hidden || self.lastViewPt.x < 0 || self.lastViewPt.y < 0) return;
    UIColor *c = (color && ![color isEqual:[UIColor whiteColor]])
        ? color
        : [UIColor colorWithRed:0.22 green:0.92 blue:0.36 alpha:1.0];
    /* Iconic Plumbob-shaped diamond pulse radiating from exact pointer tip. */
    UIBezierPath *diamond = [UIBezierPath bezierPath];
    [diamond moveToPoint:CGPointMake(0, -14)];
    [diamond addLineToPoint:CGPointMake(9.5, 0)];
    [diamond addLineToPoint:CGPointMake(0, 14)];
    [diamond addLineToPoint:CGPointMake(-9.5, 0)];
    [diamond closePath];

    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.path = diamond.CGPath;
    ring.position = self.lastViewPt;
    ring.fillColor = [c colorWithAlphaComponent:0.20].CGColor;
    ring.strokeColor = [c colorWithAlphaComponent:0.95].CGColor;
    ring.lineWidth = 1.8;
    ring.lineJoin = kCALineJoinRound;
    [self.layer addSublayer:ring];

    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @(0.32);
    scale.toValue = @(1.75);

    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @(0.96);
    fade.toValue = @(0.0);

    CAAnimationGroup *grp = [CAAnimationGroup animation];
    grp.animations = @[scale, fade];
    grp.duration = 0.34;
    grp.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    grp.fillMode = kCAFillModeForwards;
    grp.removedOnCompletion = NO;
    [ring addAnimation:grp forKey:@"cursorRipple"];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(380 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [ring removeFromSuperlayer];
    });
}

- (void)updateForGameView:(Sims2MetalView *)mv holdActive:(BOOL)hold {
    if (!mv) return;
    self.holdActive = hold;
    Sims2CursorVisualState nextState = hold
        ? Sims2CursorVisualStateDragHold
        : ([mv isHoldingAnyObject] ? Sims2CursorVisualStateHoldingObject : Sims2CursorVisualStateNormal);
    if (nextState != self.visualState) {
        [self applyVisualState:nextState];
    }
    if (self.hidden) return;
    int gw = 0, gh = 0;
    void_input_screen_size(&gw, &gh);
    if (gw <= 0 || gh <= 0) return;
    uint32_t ux = 0, uy = 0;
    if (mv.hasSavedDirectUiCursor) {
        ux = (uint32_t)mv.savedDirectCursorX;
        uy = (uint32_t)mv.savedDirectCursorY;
    } else {
        void_input_cursor(&ux, &uy);
    }
    double vx = 0.0, vy = 0.0;
    s2_ios_map_game_to_touch((int)ux, (int)uy, gw, gh, mv.bounds.size.width, mv.bounds.size.height, &vx, &vy);
    CGPoint pt = CGPointMake((CGFloat)vx, (CGFloat)vy);
    if (fabs(pt.x - self.lastViewPt.x) < 0.25 && fabs(pt.y - self.lastViewPt.y) < 0.25) return;
    self.lastViewPt = pt;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.cursorRoot.position = pt;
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
    if (is_holding_object()) unfreeze_held_object();
    uint32_t ux = 0, uy = 0;
    void_input_cursor(&ux, &uy);
    int curX = (int)ux, curY = (int)uy;
    int nextX = curX, nextY = curY;
    s2_ios_clamp_move(curX, curY, dx, dy, gw, gh, &nextX, &nextY);
    void_input_mouse_move_to(curX, curY, nextX, nextY);
}

typedef NS_ENUM(NSInteger, Sims2TpCam2Mode) {
    Sims2TpCam2ModeNone = 0,
    Sims2TpCam2ModePan = 1,
    Sims2TpCam2ModeRotate = 3,
    Sims2TpCam2ModePitch = 4
};

@interface Sims2EdgeAxisStripView : UIView
@property (nonatomic, assign) BOOL horizontal;
@property (nonatomic, strong) UIView *trackView;
@property (nonatomic, strong) UIView *thumbView;
@property (nonatomic, strong) UIView *startDot;
@property (nonatomic, strong) UIView *endDot;
@property (nonatomic, strong) UITouch *activeTouch;
@property (nonatomic, assign) CGFloat lastCoord;
@property (nonatomic, assign) CGFloat startCoord;
@property (nonatomic, copy) void (^onTouchBegan)(void);
@property (nonatomic, copy) void (^onAxisDelta)(CGFloat delta, CGFloat trackLen);
@property (nonatomic, copy) void (^onTouchEnded)(void);
- (instancetype)initWithFrame:(CGRect)frame horizontal:(BOOL)horizontal;
- (void)resetAnimated:(BOOL)animated;
@end

@implementation Sims2EdgeAxisStripView
- (instancetype)initWithFrame:(CGRect)frame horizontal:(BOOL)horizontal {
    if ((self = [super initWithFrame:frame])) {
        _horizontal = horizontal;
        self.backgroundColor = [UIColor clearColor];
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = YES;
        self.alpha = 0.46;

        UIView *track = [[UIView alloc] initWithFrame:CGRectZero];
        track.userInteractionEnabled = NO;
        track.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.24];
        track.layer.cornerRadius = 2.0;
        track.layer.shadowColor = [UIColor blackColor].CGColor;
        track.layer.shadowOpacity = 0.35f;
        track.layer.shadowRadius = 2.5f;
        track.layer.shadowOffset = CGSizeMake(0, 1.0);
        [self addSubview:track];
        self.trackView = track;

        UIView *sd = [[UIView alloc] initWithFrame:CGRectZero];
        sd.userInteractionEnabled = NO;
        sd.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.65];
        sd.layer.cornerRadius = 2.0;
        [self addSubview:sd];
        self.startDot = sd;

        UIView *ed = [[UIView alloc] initWithFrame:CGRectZero];
        ed.userInteractionEnabled = NO;
        ed.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.65];
        ed.layer.cornerRadius = 2.0;
        [self addSubview:ed];
        self.endDot = ed;

        UIView *thumb = [[UIView alloc] initWithFrame:(horizontal ? CGRectMake(0, 0, 26.0, 10.0) : CGRectMake(0, 0, 10.0, 26.0))];
        thumb.userInteractionEnabled = NO;
        thumb.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.86];
        thumb.layer.cornerRadius = 5.0;
        thumb.layer.borderWidth = 0.75;
        thumb.layer.borderColor = [[UIColor colorWithRed:0.06 green:0.09 blue:0.16 alpha:0.35] CGColor];
        thumb.layer.shadowColor = [UIColor blackColor].CGColor;
        thumb.layer.shadowOpacity = 0.40f;
        thumb.layer.shadowRadius = 3.0f;
        thumb.layer.shadowOffset = CGSizeMake(0, 1.0);
        [self addSubview:thumb];
        self.thumbView = thumb;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w <= 0 || h <= 0) return;
    if (self.horizontal) {
        CGFloat cy = h * 0.5;
        CGFloat trackW = MAX(40.0, w - 22.0);
        self.trackView.frame = CGRectMake((w - trackW) * 0.5, cy - 2.0, trackW, 4.0);
        self.startDot.frame = CGRectMake((w - trackW) * 0.5 - 8.0, cy - 2.0, 4.0, 4.0);
        self.endDot.frame = CGRectMake((w + trackW) * 0.5 + 4.0, cy - 2.0, 4.0, 4.0);
        if (!self.activeTouch) self.thumbView.center = CGPointMake(w * 0.5, cy);
    } else {
        CGFloat cx = w * 0.5;
        CGFloat trackH = MAX(40.0, h - 22.0);
        self.trackView.frame = CGRectMake(cx - 2.0, (h - trackH) * 0.5, 4.0, trackH);
        self.startDot.frame = CGRectMake(cx - 2.0, (h - trackH) * 0.5 - 8.0, 4.0, 4.0);
        self.endDot.frame = CGRectMake(cx - 2.0, (h + trackH) * 0.5 + 4.0, 4.0, 4.0);
        if (!self.activeTouch) self.thumbView.center = CGPointMake(cx, h * 0.5);
    }
}

- (void)resetAnimated:(BOOL)animated {
    self.activeTouch = nil;
    CGPoint home = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    void (^apply)(void) = ^{
        self.alpha = 0.46;
        self.thumbView.center = home;
        self.thumbView.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.86];
        self.trackView.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.24];
    };
    if (animated) {
        [UIView animateWithDuration:0.20
                              delay:0
             usingSpringWithDamping:0.72
              initialSpringVelocity:0.3
                            options:(UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction)
                         animations:apply
                         completion:nil];
    } else {
        apply();
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    UITouch *t = [ts anyObject];
    if (!t) return;
    self.activeTouch = t;
    CGPoint pt = [t locationInView:self];
    CGFloat c = self.horizontal ? pt.x : pt.y;
    self.startCoord = c;
    self.lastCoord = c;
    if (self.onTouchBegan) self.onTouchBegan();
    [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 0.94;
        self.thumbView.backgroundColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.95];
        self.trackView.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.38];
    } completion:nil];
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    if (!self.activeTouch || ![ts containsObject:self.activeTouch]) return;
    CGPoint pt = [self.activeTouch locationInView:self];
    CGFloat c = self.horizontal ? pt.x : pt.y;
    CGFloat delta = c - self.lastCoord;
    self.lastCoord = c;

    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    CGFloat span = self.horizontal ? w : h;
    CGFloat trackLen = MAX(40.0, span - 22.0);
    CGFloat maxOff = MAX(10.0, trackLen * 0.5 - 13.0);
    CGFloat off = c - self.startCoord;
    if (off < -maxOff) off = -maxOff;
    if (off > maxOff) off = maxOff;
    self.thumbView.center = self.horizontal
        ? CGPointMake(w * 0.5 + off, h * 0.5)
        : CGPointMake(w * 0.5, h * 0.5 + off);

    if (fabs(delta) >= 0.35 && self.onAxisDelta) {
        self.onAxisDelta(delta, trackLen);
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    if (self.activeTouch && [ts containsObject:self.activeTouch]) {
        [self resetAnimated:YES];
        if (self.onTouchEnded) self.onTouchEnded();
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    [self resetAnimated:YES];
    if (self.onTouchEnded) self.onTouchEnded();
}
@end

@interface Sims2TouchpadOverlayView : UIView
@property (nonatomic, weak) Sims2MetalView *gameView;
@property (nonatomic, assign) BOOL cursorOnRight;
@property (nonatomic, assign) BOOL accelEnabled;
@property (nonatomic, assign) BOOL tapToClickEnabled;
@property (nonatomic, assign) BOOL testingCheatsVisible;
@property (nonatomic, assign) NSInteger shiftMode; /* 0=OFF, 1=1x One-Shot, 2=LOCK */
@property (nonatomic, assign) BOOL shiftKeyHeld;
@property (nonatomic, assign) uint32_t shiftSeq;
@property (nonatomic, assign) BOOL guidesAmbient;
@property (nonatomic, assign) BOOL holdingPillVisible;
@property (nonatomic, assign) uint32_t guideFadeSeq;

@property (nonatomic, strong) CAGradientLayer *dividerLayer;
@property (nonatomic, strong) CAGradientLayer *cursorEdgeGlow;
@property (nonatomic, strong) UIView *cameraCueView;
@property (nonatomic, strong) UIView *cursorCueView;
@property (nonatomic, strong) UIVisualEffectView *topPill;
@property (nonatomic, strong) UIButton *tapModeBtn;
@property (nonatomic, strong) UIButton *speedBtn;
@property (nonatomic, strong) UIVisualEffectView *rotatePill;
@property (nonatomic, strong) UIVisualEffectView *clickCapsule;
@property (nonatomic, strong) UIButton *leftClickBtn;
@property (nonatomic, strong) UIButton *rightClickBtn;
@property (nonatomic, strong) UIVisualEffectView *shiftPill;
@property (nonatomic, strong) UIButton *shiftBtn;
@property (nonatomic, strong) UILabel *shiftStateLabel;
@property (nonatomic, strong) Sims2EdgeAxisStripView *pitchStrip;

@property (nonatomic, strong) NSMutableArray<UITouch *> *cursorTouches;
@property (nonatomic, strong) UITouch *cursorPrimaryTouch;
@property (nonatomic, strong) UITouch *cursorRotateTapTouch;
@property (nonatomic, assign) CGPoint cursorStartPt;
@property (nonatomic, assign) CGPoint cursorLastPt;
@property (nonatomic, assign) uint64_t cursorStartNs;
@property (nonatomic, assign) uint64_t cursorLastMoveNs;
@property (nonatomic, assign) BOOL cursorDidDrag;
@property (nonatomic, assign) CGFloat cursorMovedTotal;
@property (nonatomic, assign) BOOL cursorDoubleTapHold;
@property (nonatomic, assign) BOOL cursorTwoFinger;
@property (nonatomic, assign) BOOL cursorTwoFingerScrolled;
@property (nonatomic, assign) uint64_t cursorTwoFingerStartNs;
@property (nonatomic, assign) CGPoint cursorTwoFingerStart0;
@property (nonatomic, assign) CGPoint cursorTwoFingerStart1;
@property (nonatomic, assign) CGFloat cursorTwoFingerLastY;
@property (nonatomic, assign) CGFloat cursorScrollAccum;
@property (nonatomic, assign) uint64_t cursorRotateTapStartNs;
@property (nonatomic, assign) CGPoint cursorRotateTapStartPt;
@property (nonatomic, assign) uint64_t lastCursorTapNs;
@property (nonatomic, assign) CGPoint lastCursorTapPt;
@property (nonatomic, assign) double cursorAccumX;
@property (nonatomic, assign) double cursorAccumY;

@property (nonatomic, assign) uint32_t clickSeq;
@property (nonatomic, assign) BOOL pendingTapDown;
@property (nonatomic, assign) int pendingTapBtn;

@property (nonatomic, assign) BOOL camContactActive;
@property (nonatomic, assign) Sims2TpCam2Mode cam2Mode;
@property (nonatomic, assign) CGPoint cam2Start0;
@property (nonatomic, assign) CGPoint cam2Start1;
@property (nonatomic, assign) CGPoint cam2StartCenter;
@property (nonatomic, assign) CGPoint cam2LastNorm;
@property (nonatomic, assign) CGFloat cam2InitialDist;
@property (nonatomic, assign) double cam2LastAngle;
@property (nonatomic, assign) double cam2AngleAccum;
@property (nonatomic, assign) CGFloat cam2LastY;

@property (nonatomic, strong) UIVisualEffectView *zoomPill;
@property (nonatomic, strong) UIButton *zoomInBtn;
@property (nonatomic, strong) UIButton *zoomOutBtn;
@property (nonatomic, strong) NSTimer *zoomRepeatTimer;
@property (nonatomic, assign) int zoomRepeatDir;

@property (nonatomic, copy) void (^onCloseRequested)(void);
@property (nonatomic, copy) void (^onCursorMoved)(void);
@property (nonatomic, copy) void (^onCursorRipple)(UIColor *color);
@property (nonatomic, copy) void (^onOverlayTouchBegan)(void);

- (instancetype)initWithGameView:(Sims2MetalView *)gv;
- (void)flashZoneGuides;
- (void)updateHoldingObjectState:(BOOL)holding;
- (void)updateTestingCheatsVisible:(BOOL)visible;
- (void)cancelPendingClicksAndTouches;
@end

@implementation Sims2TouchpadOverlayView

- (UIButton *)makePillIconBtn:(NSString *)symbol size:(CGFloat)ptSize accessibility:(NSString *)label action:(SEL)sel {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.image = [UIImage systemImageNamed:symbol];
    cfg.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:ptSize weight:UIImageSymbolWeightSemibold];
    cfg.baseForegroundColor = [UIColor whiteColor];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(0, 0, 0, 0);
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.accessibilityLabel = label;
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (UIButton *)makePillTextBtn:(NSString *)title size:(CGFloat)ptSize action:(SEL)sel {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *inAttr) {
        NSMutableDictionary *m = [inAttr mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:ptSize weight:UIFontWeightSemibold];
        return m;
    };
    cfg.baseForegroundColor = [UIColor whiteColor];
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(4, 10, 4, 10);
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (UIView *)makeZoneCueBadgeWithSymbol:(NSString *)symbol tint:(UIColor *)tint {
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 44, 44)];
    box.userInteractionEnabled = NO;
    box.backgroundColor = [tint colorWithAlphaComponent:0.20];
    box.layer.cornerRadius = 22.0;
    box.layer.borderWidth = 1.0;
    box.layer.borderColor = [tint colorWithAlphaComponent:0.42].CGColor;
    UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol]];
    iv.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    iv.tintColor = [UIColor whiteColor];
    iv.contentMode = UIViewContentModeCenter;
    iv.frame = box.bounds;
    [box addSubview:iv];
    return box;
}

- (instancetype)initWithGameView:(Sims2MetalView *)gv {
    if ((self = [super initWithFrame:gv ? gv.bounds : CGRectZero])) {
        _gameView = gv;
        self.backgroundColor = [UIColor clearColor];
        self.multipleTouchEnabled = YES;
        self.exclusiveTouch = NO;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _cursorOnRight = [ud objectForKey:kSims2PrefTouchpadCursorRight] ? [ud boolForKey:kSims2PrefTouchpadCursorRight] : YES;
        _accelEnabled = [ud objectForKey:kSims2PrefTouchpadAccel] ? [ud boolForKey:kSims2PrefTouchpadAccel] : YES;
        _tapToClickEnabled = [ud objectForKey:kSims2PrefTouchpadTapClick] ? [ud boolForKey:kSims2PrefTouchpadTapClick] : NO;
        _cursorTouches = [NSMutableArray array];

        /* Legacy split-zone layers kept hidden (one-handed mode uses the full 3D world uniformly). */
        CAGradientLayer *glow = [CAGradientLayer layer];
        glow.colors = @[
            (id)[[UIColor colorWithRed:0.35 green:0.76 blue:1.0 alpha:0.20] CGColor],
            (id)[[UIColor clearColor] CGColor]
        ];
        glow.opacity = 0.0f;
        [self.layer addSublayer:glow];
        self.cursorEdgeGlow = glow;

        CAGradientLayer *div = [CAGradientLayer layer];
        div.colors = @[
            (id)[[UIColor clearColor] CGColor],
            (id)[[UIColor colorWithWhite:1.0 alpha:0.65] CGColor],
            (id)[[UIColor colorWithWhite:1.0 alpha:0.65] CGColor],
            (id)[[UIColor clearColor] CGColor]
        ];
        div.locations = @[@0.0, @0.22, @0.78, @1.0];
        div.startPoint = CGPointMake(0.5, 0.0);
        div.endPoint = CGPointMake(0.5, 1.0);
        div.opacity = 0.0f;
        [self.layer addSublayer:div];
        self.dividerLayer = div;

        self.cameraCueView = [self makeZoneCueBadgeWithSymbol:@"arrow.up.and.down.and.arrow.left.and.right" tint:[UIColor whiteColor]];
        self.cameraCueView.alpha = 0.0;
        [self addSubview:self.cameraCueView];

        self.cursorCueView = [self makeZoneCueBadgeWithSymbol:@"cursorarrow.motionlines" tint:[UIColor systemTealColor]];
        self.cursorCueView.alpha = 0.0;
        [self addSubview:self.cursorCueView];

        /* Top-center compact floating pill (Tap mode | Speed mode | Swap sides | Close).
         * Anchored at top-center so it NEVER overlaps the main top-right toolbar. */
        UIVisualEffectView *pill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        pill.layer.cornerRadius = 17.0;
        pill.layer.masksToBounds = YES;
        pill.layer.borderWidth = 0.75;
        pill.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
        pill.alpha = 0.90;

        UIButton *tapBtn = [self makePillTextBtn:@"Tap: ปุ่มแยก" size:11.0 action:@selector(onTapModeTapped)];
        UIButton *speedBtn = [self makePillTextBtn:@"Smooth" size:11.0 action:@selector(onSpeedModeTapped)];
        UIButton *swapBtn = [self makePillIconBtn:@"arrow.left.arrow.right" size:12.0 accessibility:@"Swap Side Controls" action:@selector(onSwapSideTapped)];
        UIButton *closeBtn = [self makePillIconBtn:@"xmark" size:12.0 accessibility:@"Close Touchpad Mode" action:@selector(onCloseTapped)];
        self.tapModeBtn = tapBtn;
        self.speedBtn = speedBtn;

        UIStackView *pStack = [[UIStackView alloc] initWithArrangedSubviews:@[tapBtn, speedBtn, swapBtn, closeBtn]];
        pStack.translatesAutoresizingMaskIntoConstraints = NO;
        pStack.axis = UILayoutConstraintAxisHorizontal;
        pStack.alignment = UIStackViewAlignmentCenter;
        pStack.spacing = 2.0;
        [pill.contentView addSubview:pStack];
        [NSLayoutConstraint activateConstraints:@[
            [tapBtn.heightAnchor constraintEqualToConstant:28.0],
            [speedBtn.heightAnchor constraintEqualToConstant:28.0],
            [swapBtn.widthAnchor constraintEqualToConstant:30.0],
            [swapBtn.heightAnchor constraintEqualToConstant:30.0],
            [closeBtn.widthAnchor constraintEqualToConstant:30.0],
            [closeBtn.heightAnchor constraintEqualToConstant:30.0],
            [pStack.topAnchor constraintEqualToAnchor:pill.contentView.topAnchor constant:2.0],
            [pStack.bottomAnchor constraintEqualToAnchor:pill.contentView.bottomAnchor constant:-2.0],
            [pStack.leadingAnchor constraintEqualToAnchor:pill.contentView.leadingAnchor constant:5.0],
            [pStack.trailingAnchor constraintEqualToAnchor:pill.contentView.trailingAnchor constant:-5.0],
        ]];
        [self addSubview:pill];
        self.topPill = pill;

        /* Dedicated Left / Right click capsule (eliminates accidental tap-to-click!). */
        UIVisualEffectView *cpill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        cpill.layer.cornerRadius = 21.0;
        cpill.layer.masksToBounds = YES;
        cpill.layer.borderWidth = 0.75;
        cpill.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.20].CGColor;
        cpill.alpha = 0.94;

        UIButton *lBtn = [self makePillTextBtn:@"คลิกซ้าย" size:12.0 action:@selector(onLeftClickBtnTapped)];
        lBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.42 alpha:0.22];
        lBtn.layer.cornerRadius = 17.0;
        lBtn.layer.borderWidth = 0.75;
        lBtn.layer.borderColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.42 alpha:0.50].CGColor;
        lBtn.accessibilityLabel = @"Left Click";
        UIButtonConfiguration *lCfg = [lBtn.configuration copy];
        lCfg.baseForegroundColor = [UIColor colorWithRed:0.86 green:1.0 blue:0.90 alpha:1.0];
        lCfg.contentInsets = NSDirectionalEdgeInsetsMake(0, 14, 0, 14);
        lBtn.configuration = lCfg;

        UIButton *rBtn = [self makePillTextBtn:@"คลิกขวา" size:12.0 action:@selector(onRightClickBtnTapped)];
        rBtn.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.08];
        rBtn.layer.cornerRadius = 17.0;
        rBtn.accessibilityLabel = @"Right Click";
        UIButtonConfiguration *rCfg = [rBtn.configuration copy];
        rCfg.baseForegroundColor = [UIColor whiteColor];
        rCfg.contentInsets = NSDirectionalEdgeInsetsMake(0, 14, 0, 14);
        rBtn.configuration = rCfg;

        self.leftClickBtn = lBtn;
        self.rightClickBtn = rBtn;

        UIStackView *cStack = [[UIStackView alloc] initWithArrangedSubviews:@[lBtn, rBtn]];
        cStack.translatesAutoresizingMaskIntoConstraints = NO;
        cStack.axis = UILayoutConstraintAxisHorizontal;
        cStack.alignment = UIStackViewAlignmentCenter;
        cStack.spacing = 6.0;
        [cpill.contentView addSubview:cStack];
        [NSLayoutConstraint activateConstraints:@[
            [lBtn.heightAnchor constraintEqualToConstant:34.0],
            [rBtn.heightAnchor constraintEqualToConstant:34.0],
            [cStack.topAnchor constraintEqualToAnchor:cpill.contentView.topAnchor constant:4.0],
            [cStack.bottomAnchor constraintEqualToAnchor:cpill.contentView.bottomAnchor constant:-4.0],
            [cStack.leadingAnchor constraintEqualToAnchor:cpill.contentView.leadingAnchor constant:4.0],
            [cStack.trailingAnchor constraintEqualToAnchor:cpill.contentView.trailingAnchor constant:-4.0],
        ]];
        [self addSubview:cpill];
        self.clickCapsule = cpill;

        /* Contextual floating Rotate Pill (appears ONLY while holding an object in Buy/Build/Inventory). */
        UIVisualEffectView *rpill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
        rpill.layer.cornerRadius = 22.0;
        rpill.layer.masksToBounds = YES;
        rpill.layer.borderWidth = 0.85;
        rpill.layer.borderColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.45].CGColor;
        rpill.alpha = 0.0;
        rpill.hidden = YES;

        UIButton *rotL = [self makePillIconBtn:@"rotate.left.fill" size:15.5 accessibility:@"Rotate Counter-Clockwise" action:@selector(onRotateLeftTapped)];
        UIButton *rotR = [self makePillIconBtn:@"rotate.right.fill" size:15.5 accessibility:@"Rotate Clockwise" action:@selector(onRotateRightTapped)];
        UIStackView *rStack = [[UIStackView alloc] initWithArrangedSubviews:@[rotL, rotR]];
        rStack.translatesAutoresizingMaskIntoConstraints = NO;
        rStack.axis = UILayoutConstraintAxisHorizontal;
        rStack.alignment = UIStackViewAlignmentCenter;
        rStack.spacing = 4.0;
        [rpill.contentView addSubview:rStack];
        [NSLayoutConstraint activateConstraints:@[
            [rotL.widthAnchor constraintEqualToConstant:40.0],
            [rotL.heightAnchor constraintEqualToConstant:40.0],
            [rotR.widthAnchor constraintEqualToConstant:40.0],
            [rotR.heightAnchor constraintEqualToConstant:40.0],
            [rStack.topAnchor constraintEqualToAnchor:rpill.contentView.topAnchor constant:2.0],
            [rStack.bottomAnchor constraintEqualToAnchor:rpill.contentView.bottomAnchor constant:-2.0],
            [rStack.leadingAnchor constraintEqualToAnchor:rpill.contentView.leadingAnchor constant:4.0],
            [rStack.trailingAnchor constraintEqualToAnchor:rpill.contentView.trailingAnchor constant:-4.0],
        ]];
        [self addSubview:rpill];
        self.rotatePill = rpill;

        /* Ultra-slim translucent edge pitch strip on the side opposite Zoom (+ / -). */
        __weak typeof(self) weakSelf = self;
        void (^stripBegan)(void) = ^{
            Sims2TouchpadOverlayView *ss = weakSelf;
            if (!ss) return;
            if (ss.onOverlayTouchBegan) ss.onOverlayTouchBegan();
            if (!ss.guidesAmbient) [ss fadeGuidesToAmbientAnimated:YES];
            if (is_world_camera_context()) [ss ensureCamContact];
        };
        void (^stripEnded)(void) = ^{
            Sims2TouchpadOverlayView *ss = weakSelf;
            if (!ss) return;
            if (ss.cam2Mode == Sims2TpCam2ModeNone && !ss.pitchStrip.activeTouch) {
                [ss releaseCamContactIfNeeded];
            }
        };

        Sims2EdgeAxisStripView *ps = [[Sims2EdgeAxisStripView alloc] initWithFrame:CGRectMake(0, 0, 30, 128) horizontal:NO];
        ps.onTouchBegan = stripBegan;
        ps.onAxisDelta = ^(CGFloat dy, CGFloat trackH) {
            Sims2TouchpadOverlayView *ss = weakSelf;
            if (!ss || !is_world_camera_context() || trackH <= 0.0) return;
            float pitch = (float)(-dy / trackH) * 1.65f;
            if (pitch > 1.0f) pitch = 1.0f;
            if (pitch < -1.0f) pitch = -1.0f;
            [ss ensureCamContact];
            s2_touch_camera(0.0f, 0.0f, 0.0f, 0.0f, pitch);
        };
        ps.onTouchEnded = stripEnded;
        [self addSubview:ps];
        self.pitchStrip = ps;

        /* Compact Liquid Glass Zoom (+ / -) pill (replaces 2-finger pinch zoom). */
        UIVisualEffectView *zpill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        zpill.layer.cornerRadius = 16.0;
        zpill.layer.masksToBounds = YES;
        zpill.layer.borderWidth = 0.75;
        zpill.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18].CGColor;
        zpill.alpha = 0.90;

        UIButton *zIn = [self makePillIconBtn:@"plus" size:15.0 accessibility:@"Zoom In" action:@selector(onZoomInDown)];
        UIButton *zOut = [self makePillIconBtn:@"minus" size:15.0 accessibility:@"Zoom Out" action:@selector(onZoomOutDown)];
        [zIn removeTarget:self action:@selector(onZoomInDown) forControlEvents:UIControlEventTouchUpInside];
        [zOut removeTarget:self action:@selector(onZoomOutDown) forControlEvents:UIControlEventTouchUpInside];
        [zIn addTarget:self action:@selector(onZoomInDown) forControlEvents:UIControlEventTouchDown];
        [zIn addTarget:self action:@selector(stopZoomRepeat) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit)];
        [zOut addTarget:self action:@selector(onZoomOutDown) forControlEvents:UIControlEventTouchDown];
        [zOut addTarget:self action:@selector(stopZoomRepeat) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit)];
        self.zoomInBtn = zIn;
        self.zoomOutBtn = zOut;

        UIView *zSep = [[UIView alloc] initWithFrame:CGRectZero];
        zSep.translatesAutoresizingMaskIntoConstraints = NO;
        zSep.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];

        UIStackView *zStack = [[UIStackView alloc] initWithArrangedSubviews:@[zIn, zSep, zOut]];
        zStack.translatesAutoresizingMaskIntoConstraints = NO;
        zStack.axis = UILayoutConstraintAxisVertical;
        zStack.alignment = UIStackViewAlignmentCenter;
        zStack.spacing = 2.0;
        [zpill.contentView addSubview:zStack];
        [NSLayoutConstraint activateConstraints:@[
            [zIn.widthAnchor constraintEqualToConstant:40.0],
            [zIn.heightAnchor constraintEqualToConstant:40.0],
            [zSep.widthAnchor constraintEqualToConstant:20.0],
            [zSep.heightAnchor constraintEqualToConstant:0.75],
            [zOut.widthAnchor constraintEqualToConstant:40.0],
            [zOut.heightAnchor constraintEqualToConstant:40.0],
            [zStack.topAnchor constraintEqualToAnchor:zpill.contentView.topAnchor constant:4.0],
            [zStack.bottomAnchor constraintEqualToAnchor:zpill.contentView.bottomAnchor constant:-4.0],
            [zStack.leadingAnchor constraintEqualToAnchor:zpill.contentView.leadingAnchor constant:2.0],
            [zStack.trailingAnchor constraintEqualToAnchor:zpill.contentView.trailingAnchor constant:-2.0],
        ]];
        [self addSubview:zpill];
        self.zoomPill = zpill;

        /* Contextual Liquid Glass Shift pill (shown ONLY when testingCheatsEnabled is active). */
        UIVisualEffectView *spill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        spill.layer.cornerRadius = 15.0;
        spill.layer.masksToBounds = YES;
        spill.layer.borderWidth = 1.0;
        spill.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
        spill.alpha = 0.0;
        spill.hidden = YES;

        UIButtonConfiguration *sCfg = [UIButtonConfiguration plainButtonConfiguration];
        sCfg.image = [UIImage systemImageNamed:@"shift"];
        sCfg.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:14.0 weight:UIImageSymbolWeightSemibold];
        sCfg.contentInsets = NSDirectionalEdgeInsetsMake(5, 0, 0, 0);
        UIButton *sBtn = [UIButton buttonWithConfiguration:sCfg primaryAction:nil];
        sBtn.frame = CGRectMake(0, 0, 44, 44);
        sBtn.contentVerticalAlignment = UIControlContentVerticalAlignmentTop;
        sBtn.accessibilityLabel = @"Shift Modifier (Off, One-Shot, Lock)";
        sBtn.tintColor = [UIColor whiteColor];
        [sBtn addTarget:self action:@selector(onShiftPillTapped) forControlEvents:UIControlEventTouchUpInside];

        UILabel *sLbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 27, 44, 12)];
        sLbl.textAlignment = NSTextAlignmentCenter;
        sLbl.font = [UIFont systemFontOfSize:8.5 weight:UIFontWeightBold];
        sLbl.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.82];
        sLbl.text = @"OFF";
        sLbl.userInteractionEnabled = NO;
        [spill.contentView addSubview:sBtn];
        [spill.contentView addSubview:sLbl];
        self.shiftBtn = sBtn;
        self.shiftStateLabel = sLbl;
        [self addSubview:spill];
        self.shiftPill = spill;

        [self updateTapModeButtonAppearance];
        [self updateSpeedButtonAppearance];
        [self updateShiftButtonAppearance];
    }
    return self;
}

- (void)updateTapModeButtonAppearance {
    UIButtonConfiguration *cfg = [self.tapModeBtn.configuration copy];
    if (!cfg) return;
    if (self.tapToClickEnabled) {
        cfg.title = @"Tap: แตะได้";
        cfg.baseForegroundColor = [UIColor whiteColor];
        self.tapModeBtn.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
        self.tapModeBtn.accessibilityLabel = @"Tap to Click: Enabled";
        self.clickCapsule.alpha = 0.72;
    } else {
        cfg.title = @"Tap: ปุ่มแยก";
        cfg.baseForegroundColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.42 alpha:1.0];
        self.tapModeBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.42 alpha:0.18];
        self.tapModeBtn.accessibilityLabel = @"Tap to Click: Disabled (Dedicated Buttons)";
        self.clickCapsule.alpha = 0.94;
    }
    self.tapModeBtn.layer.cornerRadius = 14.0;
    self.tapModeBtn.layer.masksToBounds = YES;
    self.tapModeBtn.configuration = cfg;
    [self setNeedsLayout];
}

- (void)updateSpeedButtonAppearance {
    UIButtonConfiguration *cfg = [self.speedBtn.configuration copy];
    if (!cfg) return;
    if (self.accelEnabled) {
        cfg.title = @"Smooth";
        cfg.baseForegroundColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.42 alpha:1.0];
        self.speedBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.42 alpha:0.16];
        self.speedBtn.accessibilityLabel = @"Cursor Speed: Smooth 0.75x to 2.20x";
    } else {
        cfg.title = @"1.25×";
        cfg.baseForegroundColor = [UIColor whiteColor];
        self.speedBtn.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
        self.speedBtn.accessibilityLabel = @"Cursor Speed: Fixed 1.25x";
    }
    self.speedBtn.layer.cornerRadius = 14.0;
    self.speedBtn.layer.masksToBounds = YES;
    self.speedBtn.configuration = cfg;
    [self setNeedsLayout];
}

- (void)updateShiftButtonAppearance {
    if (!self.shiftPill || !self.shiftBtn || !self.shiftStateLabel) return;
    UIColor *fg = [UIColor whiteColor];
    if (self.shiftMode == 1) {
        fg = [UIColor colorWithRed:0.18 green:0.90 blue:0.42 alpha:1.0];
        self.shiftPill.layer.borderColor = [fg colorWithAlphaComponent:0.85].CGColor;
        self.shiftPill.contentView.backgroundColor = [fg colorWithAlphaComponent:0.22];
        self.shiftStateLabel.text = @"1×";
        self.shiftStateLabel.textColor = fg;
    } else if (self.shiftMode == 2) {
        fg = [UIColor colorWithRed:1.00 green:0.69 blue:0.18 alpha:1.0];
        self.shiftPill.layer.borderColor = [fg colorWithAlphaComponent:0.88].CGColor;
        self.shiftPill.contentView.backgroundColor = [fg colorWithAlphaComponent:0.24];
        self.shiftStateLabel.text = @"LOCK";
        self.shiftStateLabel.textColor = fg;
    } else {
        self.shiftPill.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.22].CGColor;
        self.shiftPill.contentView.backgroundColor = [UIColor clearColor];
        self.shiftStateLabel.text = @"OFF";
        self.shiftStateLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.82];
    }
    self.shiftBtn.tintColor = fg;
    UIButtonConfiguration *sc = [self.shiftBtn.configuration copy];
    if (sc) {
        sc.baseForegroundColor = fg;
        self.shiftBtn.configuration = sc;
    }
}

- (void)updateTestingCheatsVisible:(BOOL)visible {
    self.testingCheatsVisible = visible;
    if (!visible) {
        self.shiftMode = 0;
        [self releaseShiftKeyIfHeld];
        [self updateShiftButtonAppearance];
        self.shiftPill.hidden = YES;
        self.shiftPill.alpha = 0.0;
    } else {
        self.shiftPill.hidden = NO;
        self.shiftPill.alpha = 0.94;
        [self updateShiftButtonAppearance];
    }
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize b = self.bounds.size;
    if (b.width <= 0 || b.height <= 0) return;
    CGRect safe = self.safeAreaLayoutGuide.layoutFrame;
    if (safe.size.width <= 0 || safe.size.height <= 0) safe = self.bounds;

    CGFloat divX = b.width * 0.5;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.dividerLayer.frame = CGRectMake(divX - 0.6, b.height * 0.12, 1.2, b.height * 0.76);
    self.dividerLayer.opacity = 0.0f;
    self.cursorEdgeGlow.opacity = 0.0f;
    [CATransaction commit];

    self.cameraCueView.alpha = 0.0;
    self.cursorCueView.alpha = 0.0;

    /* Anchor topPill at top-center so it NEVER collides with the main toolbar at top-right. */
    CGSize pillFit = [self.topPill systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    CGFloat pillW = MAX(212.0, MIN(pillFit.width, safe.size.width - 120.0));
    CGFloat pillH = 34.0;
    CGFloat pillX = CGRectGetMidX(safe) - pillW * 0.5;
    CGFloat maxPillRight = CGRectGetMaxX(safe) - 66.0;
    if (pillX + pillW > maxPillRight) pillX = MAX(safe.origin.x + 8.0, maxPillRight - pillW);
    if (pillX < safe.origin.x + 8.0) pillX = safe.origin.x + 8.0;
    self.topPill.frame = CGRectMake(pillX, safe.origin.y + 10.0, pillW, pillH);

    /* Keep floating mini controls cleanly above the bottom Sims 2 HUD on both iPad and iPhone. */
    CGFloat hudClear = (CGFloat)s2_touchpad_bottom_hud_clear(b.height, 0);

    /* Dedicated Left / Right click capsule (opposite side from zoomPill / rotatePill). */
    CGSize capFit = [self.clickCapsule systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    CGFloat cpW = MAX(146.0, capFit.width), cpH = 42.0;
    CGFloat cpX = self.cursorOnRight ? (safe.origin.x + 14.0) : (CGRectGetMaxX(safe) - cpW - 14.0);
    CGFloat cpY = MAX(safe.origin.y + 56.0, CGRectGetMaxY(safe) - cpH - hudClear - 8.0);
    self.clickCapsule.frame = CGRectMake(cpX, cpY, cpW, cpH);

    CGFloat rpW = 92.0, rpH = 44.0;
    CGFloat rpX = self.cursorOnRight ? (CGRectGetMaxX(safe) - rpW - 14.0) : (safe.origin.x + 14.0);
    CGFloat rpY = MAX(safe.origin.y + 56.0, CGRectGetMaxY(safe) - rpH - hudClear - 8.0);
    self.rotatePill.frame = CGRectMake(rpX, rpY, rpW, rpH);

    /* Minimal outer-edge pitchStrip opposite the Liquid Glass + / - Zoom pill (+ Shift pill). */
    CGFloat usableTop = safe.origin.y + 56.0;
    CGFloat usableBot = MAX(usableTop + 104.0, CGRectGetMaxY(safe) - hudClear - 12.0);
    CGFloat camMidY = (usableTop + usableBot) * 0.5;

    CGFloat psW = 28.0;
    CGFloat psH = MIN(144.0, MAX(92.0, (usableBot - usableTop) * 0.50));
    CGFloat psY = camMidY - psH * 0.5;
    CGFloat psX = self.cursorOnRight ? (safe.origin.x + 12.0) : (CGRectGetMaxX(safe) - psW - 12.0);
    self.pitchStrip.frame = CGRectMake(psX, psY, psW, psH);

    CGFloat zpW = 44.0, zpH = 93.0;
    CGFloat spW = 44.0, spH = 44.0;
    CGFloat stackH = self.testingCheatsVisible ? (zpH + 8.0 + spH) : zpH;
    CGFloat stackY = MAX(usableTop, MIN(camMidY - stackH * 0.5, usableBot - stackH));
    CGFloat zpX = self.cursorOnRight ? (CGRectGetMaxX(safe) - zpW - 12.0) : (safe.origin.x + 12.0);
    self.zoomPill.frame = CGRectMake(zpX, stackY, zpW, zpH);
    self.shiftPill.frame = CGRectMake(zpX, stackY + zpH + 8.0, spW, spH);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.userInteractionEnabled || self.alpha < 0.01) return nil;
    CGPoint pTop = [self.topPill convertPoint:point fromView:self];
    if (CGRectContainsPoint(self.topPill.bounds, pTop)) {
        UIView *hit = [self.topPill hitTest:pTop withEvent:event];
        return hit ? hit : self.topPill;
    }
    if (!self.clickCapsule.hidden && self.clickCapsule.alpha > 0.05) {
        CGPoint pCap = [self.clickCapsule convertPoint:point fromView:self];
        if (CGRectContainsPoint(self.clickCapsule.bounds, pCap)) {
            UIView *hit = [self.clickCapsule hitTest:pCap withEvent:event];
            return hit ? hit : self.clickCapsule;
        }
    }
    if (!self.zoomPill.hidden && self.zoomPill.alpha > 0.05) {
        CGPoint pZp = [self.zoomPill convertPoint:point fromView:self];
        if (CGRectContainsPoint(self.zoomPill.bounds, pZp)) {
            UIView *hit = [self.zoomPill hitTest:pZp withEvent:event];
            return hit ? hit : self.zoomPill;
        }
    }
    if (!self.shiftPill.hidden && self.shiftPill.alpha > 0.05) {
        CGPoint pSp = [self.shiftPill convertPoint:point fromView:self];
        if (CGRectContainsPoint(self.shiftPill.bounds, pSp)) {
            UIView *hit = [self.shiftPill hitTest:pSp withEvent:event];
            return hit ? hit : self.shiftPill;
        }
    }
    CGPoint pPs = [self.pitchStrip convertPoint:point fromView:self];
    if (!self.pitchStrip.hidden && CGRectContainsPoint(CGRectInset(self.pitchStrip.bounds, -4.0, -4.0), pPs)) {
        return self.pitchStrip;
    }
    if (!self.rotatePill.hidden && self.rotatePill.alpha > 0.05) {
        CGPoint pRot = [self.rotatePill convertPoint:point fromView:self];
        if (CGRectContainsPoint(self.rotatePill.bounds, pRot)) {
            UIView *hit = [self.rotatePill hitTest:pRot withEvent:event];
            return hit ? hit : self.rotatePill;
        }
    }
    /* Let direct finger touches pass through strictly where the live game UI
     * actually exists (never stretching across empty 3D world or letterbox bars). */
    if (self.gameView && [self.gameView isPointInsideGameViewport:point]) {
        int gx = 0, gy = 0;
        [self.gameView mapPoint:point toX:&gx y:&gy];
        if (s2_ios_point_hits_game_ui(gx, gy)) {
            return nil;
        }
    }
    return [super hitTest:point withEvent:event];
}

- (void)fadeGuidesToAmbientAnimated:(BOOL)animated {
    if (self.guidesAmbient) return;
    self.guidesAmbient = YES;
    self.guideFadeSeq++;
    void (^apply)(void) = ^{
        self.cameraCueView.alpha = 0.0;
        self.cursorCueView.alpha = 0.0;
    };
    if (animated) {
        [UIView animateWithDuration:0.42 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:apply completion:nil];
        [CATransaction begin];
        [CATransaction setAnimationDuration:0.42];
        self.dividerLayer.opacity = 0.0f;
        self.cursorEdgeGlow.opacity = 0.0f;
        [CATransaction commit];
    } else {
        apply();
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.dividerLayer.opacity = 0.0f;
        self.cursorEdgeGlow.opacity = 0.0f;
        [CATransaction commit];
    }
}

- (void)flashZoneGuides {
    self.guidesAmbient = YES;
    self.guideFadeSeq++;
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.dividerLayer.opacity = 0.0f;
    self.cursorEdgeGlow.opacity = 0.0f;
    [CATransaction commit];
    self.cameraCueView.alpha = 0.0;
    self.cursorCueView.alpha = 0.0;
}

- (void)updateHoldingObjectState:(BOOL)holding {
    if (self.holdingPillVisible == holding) return;
    self.holdingPillVisible = holding;
    if (holding) {
        self.rotatePill.hidden = NO;
        self.rotatePill.transform = CGAffineTransformMakeTranslation(0, 8);
        [UIView animateWithDuration:0.20 delay:0 options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState) animations:^{
            self.rotatePill.alpha = 1.0;
            self.rotatePill.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.18 delay:0 options:(UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState) animations:^{
            self.rotatePill.alpha = 0.0;
            self.rotatePill.transform = CGAffineTransformMakeTranslation(0, 8);
        } completion:^(BOOL finished) {
            (void)finished;
            Sims2TouchpadOverlayView *ss = weakSelf;
            if (ss && !ss.holdingPillVisible) ss.rotatePill.hidden = YES;
        }];
    }
}

- (void)pulseFingerFeedbackAt:(CGPoint)pt {
    CAShapeLayer *dot = [CAShapeLayer layer];
    dot.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-12, -12, 24, 24)].CGPath;
    dot.position = pt;
    dot.fillColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10].CGColor;
    dot.strokeColor = [[UIColor whiteColor] colorWithAlphaComponent:0.42].CGColor;
    dot.lineWidth = 1.2;
    [self.layer addSublayer:dot];

    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @(0.65);
    scale.toValue = @(1.45);
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue = @(0.55);
    fade.toValue = @(0.0);
    CAAnimationGroup *grp = [CAAnimationGroup animation];
    grp.animations = @[scale, fade];
    grp.duration = 0.25;
    grp.fillMode = kCAFillModeForwards;
    grp.removedOnCompletion = NO;
    [dot addAnimation:grp forKey:@"fingerTap"];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(280 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [dot removeFromSuperlayer];
    });
}

- (void)onTapModeTapped {
    self.tapToClickEnabled = !self.tapToClickEnabled;
    [[NSUserDefaults standardUserDefaults] setBool:self.tapToClickEnabled forKey:kSims2PrefTouchpadTapClick];
    [self updateTapModeButtonAppearance];
    ilog("[touchpad] tapToClickEnabled=%d", self.tapToClickEnabled ? 1 : 0);
}

- (void)onShiftPillTapped {
    self.shiftMode = (self.shiftMode + 1) % 3;
    [self updateShiftButtonAppearance];
    ilog("[touchpad] shiftMode=%ld", (long)self.shiftMode);
}

- (void)onLeftClickBtnTapped {
    if (self.onOverlayTouchBegan) self.onOverlayTouchBegan();
    [self sendHoverThenClick:0];
}

- (void)onRightClickBtnTapped {
    if (self.onOverlayTouchBegan) self.onOverlayTouchBegan();
    [self sendHoverThenClick:1];
}

- (void)onSwapSideTapped {
    [self cancelPendingClicksAndTouches];
    self.cursorOnRight = !self.cursorOnRight;
    [[NSUserDefaults standardUserDefaults] setBool:self.cursorOnRight forKey:kSims2PrefTouchpadCursorRight];
    [self flashZoneGuides];
    ilog("[touchpad] cursorOnRight=%d", self.cursorOnRight ? 1 : 0);
}

- (void)onSpeedModeTapped {
    self.accelEnabled = !self.accelEnabled;
    [[NSUserDefaults standardUserDefaults] setBool:self.accelEnabled forKey:kSims2PrefTouchpadAccel];
    [self updateSpeedButtonAppearance];
    ilog("[touchpad] accelEnabled=%d", self.accelEnabled ? 1 : 0);
}

- (void)onRotateLeftTapped {
    if (is_holding_object()) unfreeze_held_object();
    pulse_key(0xBC); /* ',' rotates counter-clockwise */
    if (self.onCursorRipple) self.onCursorRipple([UIColor systemTealColor]);
}

- (void)onRotateRightTapped {
    if (is_holding_object()) unfreeze_held_object();
    pulse_key(0xBE); /* '.' rotates clockwise */
    if (self.onCursorRipple) self.onCursorRipple([UIColor systemTealColor]);
}

- (void)onCloseTapped {
    [self cancelPendingClicksAndTouches];
    if (self.onCloseRequested) self.onCloseRequested();
}

- (void)ensureCamContact {
    if (!self.camContactActive) {
        self.camContactActive = YES;
        s2_touch_camera_contact(1);
    }
}

- (void)releaseCamContactIfNeeded {
    if (self.camContactActive) {
        self.camContactActive = NO;
        s2_touch_camera_contact(0);
    }
}

- (void)releaseShiftKeyIfHeld {
    self.shiftSeq++;
    if (self.shiftKeyHeld) {
        self.shiftKeyHeld = NO;
        void_input_key(0x10, 0); /* VK_SHIFT up */
    }
}

- (void)dealloc {
    [self stopZoomRepeat];
    [self releaseShiftKeyIfHeld];
}

- (void)resetCameraSideState {
    self.cam2Mode = Sims2TpCam2ModeNone;
    self.cam2AngleAccum = 0.0;
    [self releaseCamContactIfNeeded];
}

- (void)resetCursorSideState {
    [self.cursorTouches removeAllObjects];
    self.cursorPrimaryTouch = nil;
    self.cursorRotateTapTouch = nil;
    self.cursorDidDrag = NO;
    self.cursorMovedTotal = 0.0;
    self.cursorTwoFinger = NO;
    self.cursorTwoFingerScrolled = NO;
    self.cursorScrollAccum = 0.0;
    self.cursorAccumX = 0.0;
    self.cursorAccumY = 0.0;
    if (self.cursorDoubleTapHold) {
        self.cursorDoubleTapHold = NO;
        [self.gameView setVirtualHoldLeftDownState:NO];
    }
}

- (void)flushPendingTapDownIfNeeded {
    if (self.pendingTapDown) {
        self.pendingTapDown = NO;
        if (self.pendingTapBtn == 1 || !self.gameView.virtualHoldLeftDown) {
            void_input_mouse_button(self.pendingTapBtn, 0);
        }
    }
    [self releaseShiftKeyIfHeld];
}

- (void)fireZoomStep:(int)dir {
    if (!is_world_camera_context()) return;
    void_input_mouse_wheel(dir > 0 ? 120 : -120);
}

- (void)startZoomRepeatWithDir:(int)dir {
    [self stopZoomRepeat];
    self.zoomRepeatDir = dir;
    [self fireZoomStep:dir];
    if (self.onOverlayTouchBegan) self.onOverlayTouchBegan();
    __weak typeof(self) weakSelf = self;
    self.zoomRepeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.09 repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        Sims2TouchpadOverlayView *ss = weakSelf;
        if (!ss || ss.hidden || ss.zoomRepeatDir == 0) {
            [ss stopZoomRepeat];
            return;
        }
        [ss fireZoomStep:ss.zoomRepeatDir];
    }];
}

- (void)onZoomInDown { [self startZoomRepeatWithDir:1]; }
- (void)onZoomOutDown { [self startZoomRepeatWithDir:-1]; }

- (void)stopZoomRepeat {
    self.zoomRepeatDir = 0;
    if (self.zoomRepeatTimer) {
        [self.zoomRepeatTimer invalidate];
        self.zoomRepeatTimer = nil;
    }
}

- (void)cancelPendingClicksAndTouches {
    self.clickSeq++;
    [self stopZoomRepeat];
    [self.pitchStrip resetAnimated:NO];
    [self flushPendingTapDownIfNeeded];
    [self resetCursorSideState];
    [self resetCameraSideState];
}

- (void)sendHoverThenClick:(int)button {
    Sims2MetalView *gv = self.gameView;
    if (!gv) return;
    if (button == 0 && gv.virtualHoldLeftDown) {
        [gv setVirtualHoldLeftDownState:NO];
        return;
    }
    /* Always flush an earlier pending down before starting a new click so rapid double-clicks never stick. */
    [self flushPendingTapDownIfNeeded];
    if (gv.hasSavedDirectUiCursor) {
        [gv flushPendingAutoButtonUps];
    }

    int gx = 0, gy = 0;
    if (gv.hasSavedDirectUiCursor) {
        gx = gv.savedDirectCursorX;
        gy = gv.savedDirectCursorY;
        void_input_set_cursor(gx, gy);
    } else {
        uint32_t ux = 0, uy = 0;
        void_input_cursor(&ux, &uy);
        gx = (int)ux;
        gy = (int)uy;
    }

    BOOL useShift = (button == 0 && self.shiftMode > 0 && !gv.virtualHoldLeftDown);
    if (useShift && self.shiftMode == 1) {
        self.shiftMode = 0;
        [self updateShiftButtonAppearance];
    }

    /* Keep cursor stationary at exact (gx, gy) and post hover ~18ms before click so pie menus / UI buttons never dismiss. */
    void_input_mouse_move_to(gx, gy, gx, gy);
    if (self.onCursorMoved) self.onCursorMoved();
    if (self.onCursorRipple) {
        UIColor *rc = useShift
            ? [UIColor colorWithRed:1.00 green:0.70 blue:0.18 alpha:1.0]
            : ((button == 1)
                ? [UIColor colorWithRed:1.00 green:0.64 blue:0.12 alpha:1.0]
                : [UIColor colorWithRed:0.22 green:0.92 blue:0.36 alpha:1.0]);
        self.onCursorRipple(rc);
    }
    if (button == 0) {
        [gv notifyVirtualLeftClickAtGameX:gx y:gy];
    }

    uint32_t seq = ++self.clickSeq;
    uint32_t shSeq = self.shiftSeq;
    if (useShift) {
        shSeq = ++self.shiftSeq;
        self.shiftKeyHeld = YES;
        void_input_key(0x10, 1); /* VK_SHIFT down */
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        Sims2TouchpadOverlayView *ss = weakSelf;
        if (!ss || ss.clickSeq != seq || ss.hidden) return;
        Sims2MetalView *mgv = ss.gameView;
        if (!mgv || (button == 0 && mgv.virtualHoldLeftDown)) return;
        ss.pendingTapDown = YES;
        ss.pendingTapBtn = button;
        void_input_mouse_button(button, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(35 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            Sims2TouchpadOverlayView *ss2 = weakSelf;
            if (!ss2 || ss2.clickSeq != seq || !ss2.pendingTapDown) return;
            ss2.pendingTapDown = NO;
            if (button == 1 || !ss2.gameView.virtualHoldLeftDown) {
                void_input_mouse_button(button, 0);
            }
            if (useShift) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(24 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    Sims2TouchpadOverlayView *ss3 = weakSelf;
                    if (!ss3 || ss3.shiftSeq != shSeq) return;
                    if (ss3.shiftKeyHeld) {
                        ss3.shiftKeyHeld = NO;
                        void_input_key(0x10, 0); /* VK_SHIFT up */
                    }
                });
            }
        });
    });
}

- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    uint64_t now = void_monotonic_ns();
    atomic_store(&g_preview_touch_state, (now & ~UINT64_C(1)) | 1u);
    if (self.onOverlayTouchBegan) self.onOverlayTouchBegan();

    Sims2MetalView *gv = self.gameView;
    if (!gv) return;
    CGFloat vh = self.bounds.size.height;
    CGFloat safeTop = self.safeAreaInsets.top;

    for (UITouch *t in ts) {
        if (@available(iOS 13.4, *)) {
            if (t.type == UITouchTypeIndirectPointer) continue;
        }
        CGPoint pt = [t locationInView:self];
        if (s2_ios_is_top_system_edge(pt.y, vh, safeTop)) continue;
        /* One-handed full-screen Touchpad: entire 3D world acts as a unified trackpad. */
        if (![self.cursorTouches containsObject:t]) [self.cursorTouches addObject:t];
        if (self.cursorTouches.count == 1) {
            self.cursorPrimaryTouch = t;
            self.cursorRotateTapTouch = nil;
            self.cursorTwoFinger = NO;
            self.cursorTwoFingerScrolled = NO;
            self.cursorDidDrag = NO;
            self.cursorMovedTotal = 0.0;
            self.cursorAccumX = 0.0;
            self.cursorAccumY = 0.0;
            self.cursorStartPt = pt;
            self.cursorLastPt = pt;
            self.cursorStartNs = now;
            self.cursorLastMoveNs = now;

            /* Double-tap & Drag engages Left Hold only when Tap-to-Click is enabled (never warps!). */
            if (self.tapToClickEnabled) {
                uint64_t sinceTapMs = (self.lastCursorTapNs > 0 && now >= self.lastCursorTapNs)
                    ? ((now - self.lastCursorTapNs) / 1000000ull) : UINT64_MAX;
                if (sinceTapMs < 280ull &&
                    hypot(pt.x - self.lastCursorTapPt.x, pt.y - self.lastCursorTapPt.y) < 28.0 &&
                    !gv.virtualHoldLeftDown) {
                    self.cursorDoubleTapHold = YES;
                    self.lastCursorTapNs = 0;
                    [self flushPendingTapDownIfNeeded];
                    [gv setVirtualHoldLeftDownState:YES];
                }
            }
        } else if (self.cursorTouches.count == 2 && self.cursorPrimaryTouch) {
            uint64_t heldMs = (now >= self.cursorStartNs) ? ((now - self.cursorStartNs) / 1000000ull) : 0;
            s2_tp_second_finger_mode_t mode = s2_touchpad_classify_second_finger(
                [gv isHoldingAnyObject] ? 1 : 0, heldMs, (double)self.cursorMovedTotal);
            if (mode == S2_TP_SECOND_TWO_FINGER) {
                if (self.cursorDoubleTapHold) {
                    self.cursorDoubleTapHold = NO;
                    [gv setVirtualHoldLeftDownState:NO];
                }
                self.cursorTwoFinger = YES;
                self.cursorTwoFingerScrolled = NO;
                self.cursorScrollAccum = 0.0;
                self.cursorTwoFingerStartNs = now;
                CGPoint p0 = [self.cursorTouches[0] locationInView:self];
                CGPoint p1 = [self.cursorTouches[1] locationInView:self];
                self.cursorTwoFingerStart0 = p0;
                self.cursorTwoFingerStart1 = p1;
                self.cursorTwoFingerLastY = (p0.y + p1.y) * 0.5;
                self.cam2Mode = Sims2TpCam2ModeNone;
                self.cam2Start0 = p0;
                self.cam2Start1 = p1;
                self.cam2StartCenter = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
                self.cam2LastNorm = [gv normPoint:self.cam2StartCenter];
                self.cam2InitialDist = hypot(p1.x - p0.x, p1.y - p0.y);
                self.cam2LastAngle = atan2(p1.y - p0.y, p1.x - p0.x);
                self.cam2AngleAccum = 0.0;
                self.cam2LastY = self.cam2StartCenter.y;
            } else if (mode == S2_TP_SECOND_ROTATE_TAP) {
                self.cursorRotateTapTouch = t;
                self.cursorRotateTapStartNs = now;
                self.cursorRotateTapStartPt = pt;
            }
        }
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    Sims2MetalView *gv = self.gameView;
    if (!gv) return;
    uint64_t now = void_monotonic_ns();

    /* One-handed Touchpad: 1-finger moves cursor (pure relative delta, zero warp),
     * 2-finger controls camera pan / twist / pitch (pinch-to-zoom completely disabled; use + / - buttons). */
    if (self.cursorTwoFinger && self.cursorTouches.count >= 2) {
        UITouch *c0 = self.cursorTouches[0], *c1 = self.cursorTouches[1];
        if ([ts containsObject:c0] || [ts containsObject:c1]) {
            if (!is_world_camera_context()) return;
            CGPoint p0 = [c0 locationInView:self];
            CGPoint p1 = [c1 locationInView:self];
            CGPoint center = CGPointMake((p0.x + p1.x) * 0.5, (p0.y + p1.y) * 0.5);
            CGFloat dist = hypot(p1.x - p0.x, p1.y - p0.y);
            CGFloat vx = center.x - self.cam2StartCenter.x;
            CGFloat vy = center.y - self.cam2StartCenter.y;

            double angle = atan2(p1.y - p0.y, p1.x - p0.x);
            double dAng = angle - self.cam2LastAngle;
            while (dAng > M_PI) dAng -= 2.0 * M_PI;
            while (dAng < -M_PI) dAng += 2.0 * M_PI;
            self.cam2LastAngle = angle;
            /* Ignore atan2 singularities when fingers are nearly touching (<38pt). */
            if (self.cam2InitialDist >= 42.0 && dist >= 38.0) {
                self.cam2AngleAccum += dAng;
            }

            if (self.cam2Mode == Sims2TpCam2ModeNone) {
                CGFloat d0y = p0.y - self.cam2Start0.y;
                CGFloat d1y = p1.y - self.cam2Start1.y;
                BOOL sameVertDir = (d0y * d1y > 0.0) && (fabs(d0y) > 8.0) && (fabs(d1y) > 8.0);
                double absAng = fabs(self.cam2AngleAccum);
                double moveDelta = hypot(vx, vy);
                double distDelta = fabs(dist - self.cam2InitialDist);
                /* Pinch/spread zoom is intentionally removed in Touchpad Mode (use Liquid Glass + / - buttons).
                 * Ignore pure pinch/spread so it neither zooms nor accidentally engages pan. */
                if (distDelta > 18.0 && distDelta > moveDelta * 1.15 && absAng < 0.20) {
                    return;
                }
                if (self.cam2InitialDist >= 42.0 && dist >= 38.0 && absAng > 0.12 && (absAng * MAX(dist, 40.0)) > 16.0) {
                    self.cam2Mode = Sims2TpCam2ModeRotate;
                    self.cursorTwoFingerScrolled = YES;
                    [self ensureCamContact];
                    if (!self.guidesAmbient) [self fadeGuidesToAmbientAnimated:YES];
                } else if (sameVertDir && fabs(vy) > 14.0 && fabs(vy) > fabs(vx) * 1.2 && absAng < 0.18) {
                    self.cam2Mode = Sims2TpCam2ModePitch;
                    self.cursorTwoFingerScrolled = YES;
                    self.cam2LastY = center.y;
                    [self ensureCamContact];
                    if (!self.guidesAmbient) [self fadeGuidesToAmbientAnimated:YES];
                } else if (moveDelta > 16.0 && absAng < 0.22) {
                    self.cam2Mode = Sims2TpCam2ModePan;
                    self.cursorTwoFingerScrolled = YES;
                    self.cam2LastNorm = [gv normPoint:center];
                    [self ensureCamContact];
                    if (!self.guidesAmbient) [self fadeGuidesToAmbientAnimated:YES];
                }
                return;
            }

            if (self.cam2Mode == Sims2TpCam2ModeRotate) {
                if (dist >= 32.0 && fabs(dAng) >= 0.0015) {
                    float yaw = (float)(dAng * 1.55);
                    if (yaw > 1.5f) yaw = 1.5f;
                    if (yaw < -1.5f) yaw = -1.5f;
                    s2_touch_camera(0.0f, 0.0f, yaw, 0.0f, 0.0f);
                }
            } else if (self.cam2Mode == Sims2TpCam2ModePitch) {
                CGFloat dy = center.y - self.cam2LastY;
                self.cam2LastY = center.y;
                CGFloat h = gv.bounds.size.height;
                if (h > 0 && fabs(dy) >= 0.5) {
                    float pitch = (float)(-dy / h) * 2.2f;
                    if (pitch > 1.0f) pitch = 1.0f;
                    if (pitch < -1.0f) pitch = -1.0f;
                    s2_touch_camera(0.0f, 0.0f, 0.0f, 0.0f, pitch);
                }
            } else if (self.cam2Mode == Sims2TpCam2ModePan) {
                CGPoint curNorm = [gv normPoint:center];
                float dx = (float)(curNorm.x - self.cam2LastNorm.x);
                float dy = (float)(curNorm.y - self.cam2LastNorm.y);
                if (fabsf(dx) > 0.0015f || fabsf(dy) > 0.0015f) {
                    if (s2_touch_camera(dx, dy, 0.0f, 0.0f, 0.0f)) {
                        self.cam2LastNorm = curNorm;
                    }
                }
            }
        }
    } else if (self.cursorPrimaryTouch && [ts containsObject:self.cursorPrimaryTouch]) {
        CGPoint cur = [self.cursorPrimaryTouch locationInView:self];
        if (!self.cursorDidDrag) {
            if (hypot(cur.x - self.cursorStartPt.x, cur.y - self.cursorStartPt.y) < 5.0) {
                self.cursorLastPt = cur;
                return;
            }
            self.cursorDidDrag = YES;
            self.cursorLastPt = cur;
            self.cursorLastMoveNs = now;
            return;
        }
        CGFloat dx = cur.x - self.cursorLastPt.x;
        CGFloat dy = cur.y - self.cursorLastPt.y;
        self.cursorLastPt = cur;
        CGFloat stepDist = hypot(dx, dy);
        self.cursorMovedTotal += stepDist;
        if (!self.guidesAmbient && self.cursorMovedTotal >= 16.0) {
            [self fadeGuidesToAmbientAnimated:YES];
        }
        double dt = (now > self.cursorLastMoveNs) ? ((double)(now - self.cursorLastMoveNs) / 1e9) : (1.0 / 60.0);
        self.cursorLastMoveNs = now;
        if (dt < 0.004) dt = 0.004;
        if (dt > 0.05) dt = 0.05;
        double speed = (double)stepDist / dt;
        double gain = s2_touchpad_pointer_gain(speed, self.accelEnabled ? 1 : 0);

        int gw = 0, gh = 0;
        void_input_screen_size(&gw, &gh);
        if (gw <= 0) gw = g_native_w;
        if (gh <= 0) gh = g_native_h;
        double gdx = 0.0, gdy = 0.0;
        s2_touchpad_rel_delta_to_game((double)dx, (double)dy,
                                      (double)gv.bounds.size.width, (double)gv.bounds.size.height,
                                      gw, gh, gain, &gdx, &gdy);
        if (gv.hasSavedDirectUiCursor) {
            self->_cursorAccumX += gdx;
            self->_cursorAccumY += gdy;
            int idx = (int)trunc(self->_cursorAccumX);
            int idy = (int)trunc(self->_cursorAccumY);
            if (idx != 0 || idy != 0) {
                self->_cursorAccumX -= (double)idx;
                self->_cursorAccumY -= (double)idy;
                int nextX = gv.savedDirectCursorX, nextY = gv.savedDirectCursorY;
                s2_ios_clamp_move(gv.savedDirectCursorX, gv.savedDirectCursorY, idx, idy, gw, gh, &nextX, &nextY);
                gv.savedDirectCursorX = nextX;
                gv.savedDirectCursorY = nextY;
            }
        } else {
            s2_vc_move_cursor_rel(&self->_cursorAccumX, &self->_cursorAccumY, gdx, gdy);
        }
        if (self.onCursorMoved) self.onCursorMoved();
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)e;
    uint64_t now = void_monotonic_ns();
    atomic_store(&g_preview_touch_state, now & ~UINT64_C(1));

    for (UITouch *t in ts) {
        if ([self.cursorTouches containsObject:t]) {
            CGPoint endPt = [t locationInView:self];
            [self.cursorTouches removeObject:t];

            if (t == self.cursorRotateTapTouch) {
                self.cursorRotateTapTouch = nil;
                uint64_t tapMs = (now >= self.cursorRotateTapStartNs) ? ((now - self.cursorRotateTapStartNs) / 1000000ull) : 999;
                CGFloat tapMoved = hypot(endPt.x - self.cursorRotateTapStartPt.x, endPt.y - self.cursorRotateTapStartPt.y);
                if (tapMs < 240ull && tapMoved < 15.0) {
                    [self onRotateRightTapped];
                    [self pulseFingerFeedbackAt:endPt];
                }
                continue;
            }

            if (self.cursorTwoFinger) {
                if (self.cursorTouches.count == 0) {
                    uint64_t elapsedMs = (now >= self.cursorTwoFingerStartNs) ? ((now - self.cursorTwoFingerStartNs) / 1000000ull) : 999;
                    if (self.tapToClickEnabled && !self.cursorTwoFingerScrolled && elapsedMs >= 25ull && elapsedMs < 240ull) {
                        [self sendHoverThenClick:1];
                        [self pulseFingerFeedbackAt:endPt];
                    }
                    [self resetCameraSideState];
                    [self resetCursorSideState];
                }
                continue;
            }

            if (t == self.cursorPrimaryTouch) {
                uint64_t elapsedMs = (now >= self.cursorStartNs) ? ((now - self.cursorStartNs) / 1000000ull) : 999;
                CGFloat moved = hypot(endPt.x - self.cursorStartPt.x, endPt.y - self.cursorStartPt.y);
                if (self.cursorDoubleTapHold) {
                    self.cursorDoubleTapHold = NO;
                    [self.gameView setVirtualHoldLeftDownState:NO];
                } else if (self.tapToClickEnabled && !self.cursorDidDrag && moved < 12.0 && self.cursorMovedTotal < 12.0 &&
                           elapsedMs >= 25ull && elapsedMs < 220ull) {
                    self.lastCursorTapNs = now;
                    self.lastCursorTapPt = endPt;
                    [self sendHoverThenClick:0];
                    [self pulseFingerFeedbackAt:endPt];
                }
                if (self.cursorTouches.count == 0) {
                    [self resetCursorSideState];
                } else {
                    self.cursorPrimaryTouch = nil;
                }
            }
        }
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    (void)ts; (void)e;
    atomic_store(&g_preview_touch_state, void_monotonic_ns() & ~UINT64_C(1));
    [self cancelPendingClicksAndTouches];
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
