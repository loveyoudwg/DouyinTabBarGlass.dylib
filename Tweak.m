#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <stdlib.h>

// DouyinTabBarGlass.m — 抖音底栏液态玻璃效果 (iOS 16+ / TrollFools / Theos 纯 Runtime 注入)
// 参考：
//   - YanAndFish/liquid-glass (中心 64% 平坦清透 + 边缘厚透镜折射 + 135° 对角高光 + 边缘微色散)
//   - rdev/liquid-glass-react (按压弹性形变 elasticity + 边缘色散)
//   - DYins.dylib 抖音底栏类结构 (AWENormalModeTabBar / AWETabBar / AWEBaseTabBar / AWETabBarSkinView / AWENormalModeTabBarButton)

#pragma mark - Mesh Transform Structs (arm64 / arm64e)

typedef struct {
    CGPoint from;
    struct { CGFloat x, y, z; } to;
} DYMeshVertex;

typedef struct {
    unsigned int indices[4];
    float w[4];
} DYMeshFace;

typedef struct {
    float m[20];
} DYColorMatrix;

#pragma mark - Preference Keys & Defaults

static NSString *const kDYGlassEnabledKey      = @"DYTabGlass_Enabled";
static NSString *const kDYGlassAlphaKey        = @"DYTabGlass_Alpha";
static NSString *const kDYGlassBlurKey         = @"DYTabGlass_Blur";
static NSString *const kDYGlassRefractionKey   = @"DYTabGlass_Refraction";
static NSString *const kDYGlassMeshEnabledKey  = @"DYTabGlass_MeshEnabled";
static NSString *const kDYGlassChangedNote     = @"DYTabGlassSettingsDidChange";

static const NSInteger kDYFloatingBarTag       = 0x44594701;
static const NSInteger kDYSelectionLensTag     = 0x44594702;

static char kDYTabInitKey;
static char kDYHiddenByUsKey;
static char kDYOrigAlphaKey;
static char kDYOrigHiddenKey;
static char kDYOrigBgKey;
static char kDYElasticHookedKey;
static char kDYSwitchKey;

typedef struct {
    BOOL enabled;
    CGFloat alpha;
    CGFloat blurRadius;
    CGFloat refraction; // 0.0 ~ 1.0
    BOOL meshEnabled;
} DYGlassPrefs;

static DYGlassPrefs gDYPrefs;

static BOOL dy_udBool(NSUserDefaults *ud, NSString *key, BOOL def) {
    return ([ud objectForKey:key] == nil) ? def : [ud boolForKey:key];
}

static CGFloat dy_udFloat(NSUserDefaults *ud, NSString *key, CGFloat def) {
    return ([ud objectForKey:key] == nil) ? def : (CGFloat)[ud doubleForKey:key];
}

static void dy_loadPrefs(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    gDYPrefs.enabled     = dy_udBool(ud, kDYGlassEnabledKey, YES);
    gDYPrefs.alpha       = dy_udFloat(ud, kDYGlassAlphaKey, 0.22);
    gDYPrefs.blurRadius  = dy_udFloat(ud, kDYGlassBlurKey, 3.0);
    gDYPrefs.refraction  = dy_udFloat(ud, kDYGlassRefractionKey, 0.72);
    gDYPrefs.meshEnabled = dy_udBool(ud, kDYGlassMeshEnabledKey, YES);
}

static void dy_notifyChanged(void) {
    dy_loadPrefs();
    [[NSNotificationCenter defaultCenter] postNotificationName:kDYGlassChangedNote object:nil];
}

#pragma mark - Safe View & Runtime Helpers

static void dy_setViewHiddenByUs(UIView *v, BOOL hide) {
    if (!v) return;
    BOOL hiddenByUs = [objc_getAssociatedObject(v, &kDYHiddenByUsKey) boolValue];
    if (hide) {
        if (!hiddenByUs) {
            objc_setAssociatedObject(v, &kDYHiddenByUsKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(v, &kDYOrigAlphaKey, @(v.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(v, &kDYOrigHiddenKey, @(v.hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        v.hidden = YES;
        v.alpha = 0.0;
    } else if (hiddenByUs) {
        NSNumber *oa = objc_getAssociatedObject(v, &kDYOrigAlphaKey);
        NSNumber *oh = objc_getAssociatedObject(v, &kDYOrigHiddenKey);
        v.hidden = oh ? oh.boolValue : NO;
        v.alpha = oa ? (CGFloat)oa.doubleValue : 1.0;
        objc_setAssociatedObject(v, &kDYHiddenByUsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, &kDYOrigAlphaKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, &kDYOrigHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void dy_setBgClearedByUs(UIView *v, BOOL clear) {
    if (!v) return;
    id saved = objc_getAssociatedObject(v, &kDYOrigBgKey);
    if (clear) {
        if (![v.backgroundColor isEqual:[UIColor clearColor]]) {
            if (!saved) {
                objc_setAssociatedObject(v, &kDYOrigBgKey, v.backgroundColor ?: (id)[NSNull null], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            v.backgroundColor = [UIColor clearColor];
        }
    } else if (saved) {
        v.backgroundColor = (saved == (id)[NSNull null]) ? nil : (UIColor *)saved;
        objc_setAssociatedObject(v, &kDYOrigBgKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static UIViewController *dy_topViewController(void) {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive &&
            [scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { keyWindow = w; break; }
            }
        }
    }
    UIViewController *vc = keyWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

#pragma mark - CAFilter & CAMeshTransform Optical Refraction Engine

static id dy_createCAFilter(NSString *name) {
    Class cls = NSClassFromString(@"CAFilter");
    if (!cls || name.length == 0) return nil;
    SEL selType = NSSelectorFromString(@"filterWithType:");
    if ([cls respondsToSelector:selType]) {
        return ((id (*)(id, SEL, id))objc_msgSend)(cls, selType, name);
    }
    SEL selName = NSSelectorFromString(@"filterWithName:");
    if ([cls respondsToSelector:selName]) {
        return ((id (*)(id, SEL, id))objc_msgSend)(cls, selName, name);
    }
    return nil;
}

static id dy_buildSaturationFilter(float sat) {
    id f = dy_createCAFilter(@"colorMatrix");
    if (!f) return nil;
    float s = sat;
    float inv = 1.0f - s;
    float R = 0.2126f * inv;
    float G = 0.7152f * inv;
    float B = 0.0722f * inv;
    DYColorMatrix cm = {{
        R + s, G,     B,     0.0f, 0.0f,
        R,     G + s, B,     0.0f, 0.0f,
        R,     G,     B + s, 0.0f, 0.0f,
        0.0f,  0.0f,  0.0f,  1.0f, 0.0f
    }};
    @try {
        NSValue *val = [NSValue valueWithBytes:&cm objCType:"{CAColorMatrix=ffffffffffffffffffff}"];
        [f setValue:val forKey:@"inputColorMatrix"];
        return f;
    } @catch (NSException *e) {
        return nil;
    }
}

static id dy_buildMeshWithInvocation(const DYMeshVertex *verts, size_t vCount, const DYMeshFace *faces, size_t fCount) {
    Class meshCls = NSClassFromString(@"CAMeshTransform");
    if (!meshCls) return nil;

    id result = nil;
    SEL factorySel = NSSelectorFromString(@"meshTransformWithVertexCount:vertices:faceCount:faces:depthNormalization:");
    if ([meshCls respondsToSelector:factorySel]) {
        @try {
            NSMethodSignature *sig = [meshCls methodSignatureForSelector:factorySel];
            if (sig && sig.numberOfArguments == 7) {
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                [inv setTarget:meshCls];
                [inv setSelector:factorySel];
                size_t vc = vCount, fc = fCount;
                const void *vp = verts, *fp = faces;
                NSString *norm = @"none";
                [inv setArgument:&vc atIndex:2];
                [inv setArgument:&vp atIndex:3];
                [inv setArgument:&fc atIndex:4];
                [inv setArgument:&fp atIndex:5];
                [inv setArgument:&norm atIndex:6];
                [inv invoke];
                __unsafe_unretained id raw = nil;
                [inv getReturnValue:&raw];
                result = raw;
            }
        } @catch (NSException *e) {}
    }
    if (result) {
        @try { [result setValue:@0 forKey:@"subdivisionSteps"]; } @catch (NSException *e) {}
    }
    return result;
}

static id dy_cachedRefractionMesh(CGFloat strength, CGSize size, CGFloat cornerRadius, BOOL lensMode) {
    if (strength <= 0.01 || size.width < 12.0 || size.height < 12.0) return nil;
    NSInteger sBucket = (NSInteger)lround(MAX(0.0, MIN(1.0, strength)) * 20.0);
    if (sBucket <= 0) return nil;

    CGFloat aspect = MAX(0.35, MIN(10.0, size.width / MAX(size.height, 1.0)));
    NSInteger aBucket = (NSInteger)lround(aspect * 4.0);
    CGFloat rRatio = MAX(0.10, MIN(0.50, cornerRadius / MAX(MIN(size.width, size.height), 1.0)));
    NSInteger rBucket = (NSInteger)lround(rRatio * 10.0);
    NSNumber *cacheKey = @(((lensMode ? 2 : 1) << 24) | (sBucket << 16) | (aBucket << 8) | rBucket);

    static NSMutableDictionary<NSNumber *, id> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ cache = [NSMutableDictionary dictionary]; });

    @synchronized (cache) {
        id existing = cache[cacheKey];
        if (existing) return existing;
    }

    static const CGFloat kU[21] = {
        0.000, 0.014, 0.032, 0.058, 0.092, 0.135, 0.195, 0.275, 0.375, 0.440,
        0.500,
        0.560, 0.625, 0.725, 0.805, 0.865, 0.908, 0.942, 0.968, 0.986, 1.000
    };
    static const CGFloat kV[15] = {
        0.000, 0.018, 0.045, 0.082, 0.132, 0.205, 0.335,
        0.500,
        0.665, 0.795, 0.868, 0.918, 0.955, 0.982, 1.000
    };
    const int cols = 20, rows = 14;
    const size_t vCount = (size_t)((cols + 1) * (rows + 1));
    const size_t fCount = (size_t)(cols * rows);

    DYMeshVertex *verts = (DYMeshVertex *)calloc(vCount, sizeof(DYMeshVertex));
    DYMeshFace *faces = (DYMeshFace *)calloc(fCount, sizeof(DYMeshFace));
    if (!verts || !faces) {
        if (verts) free(verts);
        if (faces) free(faces);
        return nil;
    }

    CGFloat qStrength = (CGFloat)sBucket / 20.0;
    CGFloat H = 100.0;
    CGFloat W = H * ((CGFloat)aBucket / 4.0);
    CGFloat R = MIN(W, H) * ((CGFloat)rBucket / 10.0);
    CGFloat hx = W * 0.5, hy = H * 0.5;
    CGFloat bx = MAX(0.0, hx - R), by = MAX(0.0, hy - R);
    CGFloat bevel = lensMode ? MIN(MIN(hx, hy) * 0.22, MAX(9.0, R * 0.42))
                             : MIN(MIN(hx, hy) * 0.36, MAX(11.0, R * 0.58));
    CGFloat maxShiftPx = (lensMode ? 14.0 : 22.0) * qStrength;
    CGFloat centerMag  = (lensMode ? 0.030 : 0.018) * qStrength;

    size_t vi = 0;
    for (int y = 0; y <= rows; y++) {
        for (int x = 0; x <= cols; x++) {
            CGFloat u = kU[x], v = kV[y];
            CGFloat px = (u - 0.5) * W, py = (v - 0.5) * H;
            CGFloat qx = fabs(px) - bx, qy = fabs(py) - by;

            CGFloat nx = 0.0, ny = 0.0, distToEdge = 0.0;
            if (qx > 0.0 && qy > 0.0) {
                CGFloat len = hypot(qx, qy);
                distToEdge = MAX(0.0, R - len);
                if (len > 0.001) {
                    nx = copysign(qx / len, px);
                    ny = copysign(qy / len, py);
                }
            } else {
                CGFloat dxE = hx - fabs(px), dyE = hy - fabs(py);
                if (dxE < dyE) {
                    distToEdge = MAX(0.0, dxE);
                    nx = (px >= 0.0) ? 1.0 : -1.0;
                } else {
                    distToEdge = MAX(0.0, dyE);
                    ny = (py >= 0.0) ? 1.0 : -1.0;
                }
            }

            CGFloat su = 0.5 + (u - 0.5) * (1.0 - centerMag);
            CGFloat sv = 0.5 + (v - 0.5) * (1.0 - centerMag);
            if (distToEdge < bevel) {
                CGFloat t = 1.0 - (distToEdge / MAX(bevel, 1.0));
                CGFloat shift = pow(t, 1.80) * maxShiftPx;
                su -= (nx * shift) / MAX(W, 1.0);
                sv -= (ny * shift) / MAX(H, 1.0);
            }

            verts[vi].from = CGPointMake(MAX(0.003, MIN(0.997, su)), MAX(0.003, MIN(0.997, sv)));
            verts[vi].to.x = u;
            verts[vi].to.y = v;
            verts[vi].to.z = 0.0;
            vi++;
        }
    }

    size_t fi = 0;
    for (int y = 0; y < rows; y++) {
        for (int x = 0; x < cols; x++) {
            unsigned int tl = (unsigned int)(y * (cols + 1) + x);
            faces[fi].indices[0] = tl;
            faces[fi].indices[1] = tl + 1;
            faces[fi].indices[2] = tl + (unsigned int)(cols + 2);
            faces[fi].indices[3] = tl + (unsigned int)(cols + 1);
            fi++;
        }
    }

    id mesh = dy_buildMeshWithInvocation(verts, vCount, faces, fCount);
    free(verts);
    free(faces);

    if (mesh) {
        @synchronized (cache) {
            if (cache.count > 64) [cache removeAllObjects];
            cache[cacheKey] = mesh;
        }
    }
    return mesh;
}

#pragma mark - DYLiquidCapsuleView (液态玻璃光学容器)

@interface DYLiquidCapsuleView : UIView
@property (nonatomic, strong) CALayer *clipLayer;
@property (nonatomic, strong) CALayer *backdropLayer;
@property (nonatomic, strong) UIVisualEffectView *fallbackBlurView;
@property (nonatomic, strong) CALayer *tintOverlayLayer;
@property (nonatomic, strong) CAGradientLayer *topGlossLayer;
@property (nonatomic, strong) CAGradientLayer *bottomShadeLayer;
@property (nonatomic, strong) CAShapeLayer *cornerGlossLayer;
@property (nonatomic, strong) CAGradientLayer *directionalGlossLayer;
@property (nonatomic, strong) CAGradientLayer *rimHighlightLayer;
@property (nonatomic, strong) CAShapeLayer *rimHighlightMask;
@property (nonatomic, strong) CAGradientLayer *chromaticRimLayer;
@property (nonatomic, strong) CAShapeLayer *chromaticRimMask;

@property (nonatomic, assign) BOOL lensClearCenterMode;
@property (nonatomic, assign) BOOL darkSurfaceMode;
@property (nonatomic, assign) CGFloat maxCornerRadius;
@property (nonatomic, assign) CGFloat refractionNorm;
@property (nonatomic, assign) CGFloat blurRadius;
@property (nonatomic, assign) BOOL meshEnabled;
@property (nonatomic, assign) CGFloat highlightShift;
@property (nonatomic, strong) UIColor *glassTintColor;

@property (nonatomic, assign) CGRect appliedBounds;
@property (nonatomic, assign) CGFloat appliedRadius;
@property (nonatomic, assign) CGFloat appliedBlur;
@property (nonatomic, assign) BOOL appliedMeshState;
@property (nonatomic, assign) CGSize appliedMeshSize;
@property (nonatomic, assign) BOOL filtersPrepared;

- (void)refreshOpticalLayers;
- (void)applyBackdropEffectsIfNeeded;
@end

@implementation DYLiquidCapsuleView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;

        _maxCornerRadius = 28.0;
        _refractionNorm = 0.72;
        _blurRadius = 3.0;
        _meshEnabled = YES;
        _darkSurfaceMode = YES;
        _appliedBounds = CGRectNull;
        _appliedRadius = -1.0;
        _appliedBlur = -1.0;

        CGFloat scale = MAX([UIScreen mainScreen].scale, 2.0);
        _clipLayer = [CALayer layer];
        _clipLayer.masksToBounds = YES;
        _clipLayer.cornerCurve = kCACornerCurveCircular;
        _clipLayer.contentsScale = scale;
        [self.layer addSublayer:_clipLayer];

        Class backdropCls = NSClassFromString(@"CABackdropLayer");
        if (backdropCls) {
            @try {
                CALayer *bd = [[backdropCls alloc] init];
                if ([bd isKindOfClass:[CALayer class]]) {
                    bd.masksToBounds = YES;
                    bd.cornerCurve = kCACornerCurveCircular;
                    bd.allowsEdgeAntialiasing = YES;
                    bd.contentsScale = scale;
                    bd.rasterizationScale = scale;
                    @try { [bd setValue:@(1.0) forKey:@"scale"]; } @catch (NSException *e) {}
                    _backdropLayer = bd;
                    [_clipLayer addSublayer:_backdropLayer];
                }
            } @catch (NSException *e) {}
        }

        if (!_backdropLayer) {
            UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
            _fallbackBlurView = [[UIVisualEffectView alloc] initWithEffect:blur];
            _fallbackBlurView.clipsToBounds = YES;
            [self addSubview:_fallbackBlurView];
            [_clipLayer removeFromSuperlayer];
            [_fallbackBlurView.contentView.layer addSublayer:_clipLayer];
        }

        _tintOverlayLayer = [CALayer layer];
        [_clipLayer addSublayer:_tintOverlayLayer];

        _topGlossLayer = [CAGradientLayer layer];
        _topGlossLayer.locations = @[@0.0, @0.30, @1.0];
        _topGlossLayer.startPoint = CGPointMake(0.5, 0.0);
        _topGlossLayer.endPoint = CGPointMake(0.5, 0.50);
        [_clipLayer addSublayer:_topGlossLayer];

        _bottomShadeLayer = [CAGradientLayer layer];
        _bottomShadeLayer.locations = @[@0.0, @0.78, @1.0];
        _bottomShadeLayer.startPoint = CGPointMake(0.5, 0.65);
        _bottomShadeLayer.endPoint = CGPointMake(0.5, 1.0);
        [_clipLayer addSublayer:_bottomShadeLayer];

        _cornerGlossLayer = [CAShapeLayer layer];
        _cornerGlossLayer.fillColor = [UIColor clearColor].CGColor;
        _cornerGlossLayer.lineCap = kCALineCapRound;
        _cornerGlossLayer.shadowColor = [UIColor whiteColor].CGColor;
        _cornerGlossLayer.shadowOffset = CGSizeZero;
        _cornerGlossLayer.contentsScale = scale;
        [_clipLayer addSublayer:_cornerGlossLayer];

        _directionalGlossLayer = [CAGradientLayer layer];
        _directionalGlossLayer.type = kCAGradientLayerAxial;
        _directionalGlossLayer.startPoint = CGPointMake(0.0, 0.5);
        _directionalGlossLayer.endPoint = CGPointMake(1.0, 0.5);
        _directionalGlossLayer.locations = @[@0.0, @0.35, @0.5, @0.65, @1.0];
        _directionalGlossLayer.hidden = YES;
        [_clipLayer addSublayer:_directionalGlossLayer];

        _rimHighlightLayer = [CAGradientLayer layer];
        _rimHighlightLayer.startPoint = CGPointMake(0.0, 0.0);
        _rimHighlightLayer.endPoint = CGPointMake(1.0, 1.0);
        _rimHighlightLayer.locations = @[@0.0, @0.26, @0.50, @0.74, @1.0];
        _rimHighlightLayer.contentsScale = scale;
        _rimHighlightMask = [CAShapeLayer layer];
        _rimHighlightMask.fillColor = [UIColor clearColor].CGColor;
        _rimHighlightMask.strokeColor = [UIColor whiteColor].CGColor;
        _rimHighlightMask.contentsScale = scale;
        _rimHighlightLayer.mask = _rimHighlightMask;
        [_clipLayer addSublayer:_rimHighlightLayer];

        _chromaticRimLayer = [CAGradientLayer layer];
        _chromaticRimLayer.startPoint = CGPointMake(1.0, 0.0);
        _chromaticRimLayer.endPoint = CGPointMake(0.0, 1.0);
        _chromaticRimLayer.locations = @[@0.0, @0.32, @0.50, @0.68, @1.0];
        _chromaticRimLayer.contentsScale = scale;
        _chromaticRimMask = [CAShapeLayer layer];
        _chromaticRimMask.fillColor = [UIColor clearColor].CGColor;
        _chromaticRimMask.strokeColor = [UIColor whiteColor].CGColor;
        _chromaticRimMask.contentsScale = scale;
        _chromaticRimLayer.mask = _chromaticRimMask;
        [_clipLayer addSublayer:_chromaticRimLayer];

        [self refreshOpticalLayers];
    }
    return self;
}

- (void)setGlassTintColor:(UIColor *)glassTintColor {
    _glassTintColor = glassTintColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.tintOverlayLayer.backgroundColor = (glassTintColor ?: [UIColor clearColor]).CGColor;
    [CATransaction commit];
}

- (void)setHighlightShift:(CGFloat)shift {
    CGFloat c = MAX(-1.0, MIN(1.0, shift));
    _highlightShift = c;
    CGFloat peak = (self.darkSurfaceMode ? 0.45 : 0.72) * (0.35 + 0.65 * fabs(c));
    CGFloat mid = 0.5 + c * 0.36;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.directionalGlossLayer.hidden = !self.lensClearCenterMode;
    self.directionalGlossLayer.locations = @[@0.0, @(MAX(0.02, mid - 0.13)), @(mid), @(MIN(0.98, mid + 0.13)), @1.0];
    self.directionalGlossLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:peak * 0.15].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:peak].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:peak * 0.15].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
    ];
    [CATransaction commit];
}

- (void)refreshOpticalLayers {
    CGFloat r = MAX(0.30, MIN(1.0, self.refractionNorm));
    BOOL dark = self.darkSurfaceMode;
    CGFloat scale = MAX([UIScreen mainScreen].scale, 2.0);

    CGFloat topAlpha = (dark ? 0.12 : 0.22) * r;
    CGFloat botShade = (dark ? 0.18 : 0.06);
    CGFloat arcAlpha = (dark ? 0.46 : 0.82) * r;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.topGlossLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:topAlpha].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:topAlpha * 0.25].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
    ];
    self.bottomShadeLayer.colors = @[
        (id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:botShade * 0.35].CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:botShade].CGColor
    ];
    self.cornerGlossLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:arcAlpha].CGColor;
    self.cornerGlossLayer.lineWidth = 2.0;
    self.cornerGlossLayer.shadowOpacity = (float)MIN(1.0, (dark ? 0.58 : 0.92) * r);
    self.cornerGlossLayer.shadowRadius = 3.0;

    self.clipLayer.borderColor = dark
        ? [UIColor colorWithWhite:1.0 alpha:(self.lensClearCenterMode ? 0.32 : 0.20)].CGColor
        : [UIColor colorWithWhite:1.0 alpha:(self.lensClearCenterMode ? 0.68 : 0.44)].CGColor;
    self.clipLayer.borderWidth = (self.lensClearCenterMode ? 1.2 : 1.0) / scale;

    CGFloat rimPeak = (dark ? 0.70 : 0.94) * (self.lensClearCenterMode ? 1.0 : (0.72 + 0.28 * r));
    CGFloat rimMid  = (dark ? 0.14 : 0.22) * r;
    self.rimHighlightLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:rimPeak].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:rimMid].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:rimMid * 0.35].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:rimMid * 1.15].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:rimPeak * 0.82].CGColor
    ];

    CGFloat abAlpha = (dark ? 0.24 : 0.26) * (0.55 + 0.45 * r);
    self.chromaticRimLayer.colors = @[
        (id)[UIColor colorWithRed:0.48 green:0.90 blue:1.00 alpha:abAlpha].CGColor,
        (id)[UIColor colorWithRed:0.48 green:0.90 blue:1.00 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithRed:0.84 green:0.64 blue:1.00 alpha:0.0].CGColor,
        (id)[UIColor colorWithRed:0.84 green:0.64 blue:1.00 alpha:abAlpha * 0.90].CGColor
    ];

    self.layer.shadowOpacity = dark ? 0.32f : 0.12f;
    [CATransaction commit];
}

- (void)applyBackdropEffectsIfNeeded {
    if (!self.backdropLayer || CGRectIsEmpty(self.bounds)) return;
    CGFloat desiredBlur = MAX(0.0, MIN(20.0, self.blurRadius));

    if (!self.filtersPrepared || fabs(self.appliedBlur - desiredBlur) > 0.08) {
        NSMutableArray *filters = [NSMutableArray array];
        if (!self.lensClearCenterMode && desiredBlur > 0.05) {
            id blurFilter = dy_createCAFilter(@"gaussianBlur");
            if (blurFilter) {
                @try {
                    [blurFilter setValue:@(desiredBlur) forKey:@"inputRadius"];
                    [blurFilter setValue:@YES forKey:@"inputNormalizeEdges"];
                    [filters addObject:blurFilter];
                } @catch (NSException *e) {}
            }
        }
        id satFilter = dy_buildSaturationFilter(self.darkSurfaceMode ? 1.40f : 1.45f);
        if (satFilter) [filters addObject:satFilter];

        @try {
            [self.backdropLayer setValue:filters forKey:@"filters"];
            [self.backdropLayer setValue:@(1.0) forKey:@"scale"];
            self.filtersPrepared = YES;
            self.appliedBlur = desiredBlur;
        } @catch (NSException *e) {}
    }

    BOOL wantMesh = self.meshEnabled && self.refractionNorm > 0.02;
    BOOL sizeChanged = (fabs(self.bounds.size.width - self.appliedMeshSize.width) > 6.0 ||
                        fabs(self.bounds.size.height - self.appliedMeshSize.height) > 6.0);
    if (wantMesh) {
        if (!self.appliedMeshState || sizeChanged) {
            CGFloat radius = MIN(self.maxCornerRadius, MIN(self.bounds.size.width, self.bounds.size.height) * 0.5);
            id mesh = dy_cachedRefractionMesh(self.refractionNorm, self.bounds.size, radius, self.lensClearCenterMode);
            if (mesh) {
                @try {
                    [self.backdropLayer setValue:mesh forKey:@"meshTransform"];
                    self.appliedMeshState = YES;
                    self.appliedMeshSize = self.bounds.size;
                } @catch (NSException *e) {}
            }
        }
    } else if (self.appliedMeshState) {
        @try { [self.backdropLayer setValue:nil forKey:@"meshTransform"]; } @catch (NSException *e) {}
        self.appliedMeshState = NO;
        self.appliedMeshSize = CGSizeZero;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (CGRectIsEmpty(self.bounds)) return;
    CGFloat radius = MIN(self.maxCornerRadius, MIN(self.bounds.size.width, self.bounds.size.height) * 0.5);
    if (!CGRectEqualToRect(self.bounds, self.appliedBounds) || fabs(radius - self.appliedRadius) > 0.1) {
        self.appliedBounds = self.bounds;
        self.appliedRadius = radius;

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (self.fallbackBlurView) {
            self.fallbackBlurView.frame = self.bounds;
            self.fallbackBlurView.layer.cornerRadius = radius;
        }
        self.clipLayer.frame = self.bounds;
        self.clipLayer.cornerRadius = radius;
        if (self.backdropLayer) {
            self.backdropLayer.frame = self.bounds;
            self.backdropLayer.cornerRadius = radius;
        }
        self.tintOverlayLayer.frame = self.bounds;
        self.topGlossLayer.frame = self.bounds;
        self.bottomShadeLayer.frame = self.bounds;
        self.cornerGlossLayer.frame = self.bounds;
        self.directionalGlossLayer.frame = self.bounds;

        CGFloat w = CGRectGetWidth(self.bounds);
        CGFloat arcR = MAX(4.0, radius - 2.5);
        UIBezierPath *glossPath = [UIBezierPath bezierPath];
        if (radius >= 8.0 && w >= radius * 2.0) {
            CGPoint lc = CGPointMake(radius, radius);
            [glossPath moveToPoint:CGPointMake(lc.x + arcR * cos(M_PI * 1.12), lc.y + arcR * sin(M_PI * 1.12))];
            [glossPath addArcWithCenter:lc radius:arcR startAngle:(CGFloat)(M_PI * 1.12) endAngle:(CGFloat)(M_PI * 1.38) clockwise:YES];
            CGPoint rc = CGPointMake(w - radius, radius);
            [glossPath moveToPoint:CGPointMake(rc.x + arcR * cos(M_PI * 1.62), rc.y + arcR * sin(M_PI * 1.62))];
            [glossPath addArcWithCenter:rc radius:arcR startAngle:(CGFloat)(M_PI * 1.62) endAngle:(CGFloat)(M_PI * 1.88) clockwise:YES];
        }
        self.cornerGlossLayer.path = glossPath.CGPath;

        self.rimHighlightLayer.frame = self.bounds;
        self.rimHighlightMask.frame = self.bounds;
        self.chromaticRimLayer.frame = self.bounds;
        self.chromaticRimMask.frame = self.bounds;
        CGFloat rimW = self.lensClearCenterMode ? 1.5 : 1.15;
        self.rimHighlightMask.lineWidth = rimW;
        self.rimHighlightMask.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, rimW * 0.5, rimW * 0.5)
                                                               cornerRadius:MAX(0.0, radius - rimW * 0.5)].CGPath;
        CGFloat abInset = rimW + 0.6;
        self.chromaticRimMask.lineWidth = 0.85;
        self.chromaticRimMask.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, abInset, abInset)
                                                                cornerRadius:MAX(0.0, radius - abInset)].CGPath;

        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOffset = CGSizeMake(0, 4);
        self.layer.shadowRadius = 10.0;
        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:radius].CGPath;
        [CATransaction commit];
    }
    [self applyBackdropEffectsIfNeeded];
}

@end

#pragma mark - Built-in Settings Sheet (长按底栏 1.2 秒呼出)

@interface DYTabGlassSettingsVC : UITableViewController
@end

@implementation DYTabGlassSettingsVC

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"抖音底栏液态玻璃";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(dy_close)];
}

- (void)dy_close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 2; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (section == 0) ? 2 : 3;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return (section == 0) ? @"总开关" : @"光学参数";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.section == 0) {
        UISwitch *sw = [[UISwitch alloc] init];
        if (indexPath.row == 0) {
            cell.textLabel.text = @"启用底栏液态玻璃";
            sw.on = gDYPrefs.enabled;
            objc_setAssociatedObject(sw, &kDYSwitchKey, kDYGlassEnabledKey, OBJC_ASSOCIATION_COPY_NONATOMIC);
        } else {
            cell.textLabel.text = @"厚透镜网格折射";
            sw.on = gDYPrefs.meshEnabled;
            objc_setAssociatedObject(sw, &kDYSwitchKey, kDYGlassMeshEnabledKey, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        [sw addTarget:self action:@selector(dy_switchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 160, 30)];
    if (indexPath.row == 0) {
        cell.textLabel.text = @"底色透明度";
        sl.minimumValue = 0.05f; sl.maximumValue = 0.60f; sl.value = (float)gDYPrefs.alpha;
        objc_setAssociatedObject(sl, &kDYSwitchKey, kDYGlassAlphaKey, OBJC_ASSOCIATION_COPY_NONATOMIC);
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"模糊程度";
        sl.minimumValue = 0.0f; sl.maximumValue = 12.0f; sl.value = (float)gDYPrefs.blurRadius;
        objc_setAssociatedObject(sl, &kDYSwitchKey, kDYGlassBlurKey, OBJC_ASSOCIATION_COPY_NONATOMIC);
    } else {
        cell.textLabel.text = @"折射强度";
        sl.minimumValue = 0.0f; sl.maximumValue = 1.0f; sl.value = (float)gDYPrefs.refraction;
        objc_setAssociatedObject(sl, &kDYSwitchKey, kDYGlassRefractionKey, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    [sl addTarget:self action:@selector(dy_sliderChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sl;
    return cell;
}

- (void)dy_switchChanged:(UISwitch *)sw {
    NSString *key = objc_getAssociatedObject(sw, &kDYSwitchKey);
    if (key) {
        [[NSUserDefaults standardUserDefaults] setBool:sw.isOn forKey:key];
        dy_notifyChanged();
    }
}

- (void)dy_sliderChanged:(UISlider *)sl {
    NSString *key = objc_getAssociatedObject(sl, &kDYSwitchKey);
    if (key) {
        [[NSUserDefaults standardUserDefaults] setDouble:sl.value forKey:key];
        dy_notifyChanged();
    }
}

@end

#pragma mark - Douyin Tab Button Discovery & Floating Glass Bar

static NSArray<UIView *> *dy_collectTabButtons(UIView *tabBar) {
    NSMutableArray<UIView *> *btns = [NSMutableArray array];
    for (UIView *sub in tabBar.subviews) {
        if (sub.tag == kDYFloatingBarTag || sub.tag == kDYSelectionLensTag || sub.hidden || sub.alpha <= 0.02 || CGRectIsEmpty(sub.frame)) {
            continue;
        }
        NSString *cls = NSStringFromClass([sub class]);
        BOOL isTabBtn = ([cls containsString:@"TabBarButton"] ||
                         [cls containsString:@"TabBarGeneralButton"] ||
                         [cls containsString:@"TabBarPlusButton"] ||
                         [cls isEqualToString:@"UITabBarButton"] ||
                         ([sub isKindOfClass:[UIControl class]] && CGRectGetWidth(sub.frame) >= 34.0 && CGRectGetWidth(sub.frame) <= 120.0));
        if (isTabBtn) {
            [btns addObject:sub];
        }
    }
    [btns sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return [@(CGRectGetMinX(a.frame)) compare:@(CGRectGetMinX(b.frame))];
    }];
    return btns;
}

static NSInteger dy_detectSelectedIndex(UIView *tabBar, NSArray<UIView *> *buttons) {
    if (buttons.count == 0) return 0;
    for (NSInteger i = 0; i < (NSInteger)buttons.count; i++) {
        UIView *btn = buttons[i];
        if ([btn isKindOfClass:[UIControl class]] && ((UIControl *)btn).isSelected) {
            return i;
        }
        if ([btn respondsToSelector:@selector(isSelected)]) {
            @try {
                if (((BOOL (*
