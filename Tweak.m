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
                if (((BOOL (*)(id, SEL))objc_msgSend)(btn, @selector(isSelected))) return i;
            } @catch (NSException *e) {}
        }
    }
    NSInteger bestIdx = 0;
    CGFloat bestScore = -1.0;
    for (NSInteger i = 0; i < (NSInteger)buttons.count; i++) {
        UIView *btn = buttons[i];
        if ([NSStringFromClass([btn class]) containsString:@"PlusButton"]) continue;
        for (UIView *sub in btn.subviews) {
            if ([sub isKindOfClass:[UILabel class]]) {
                UILabel *lbl = (UILabel *)sub;
                CGFloat a = 1.0;
                [lbl.textColor getWhite:NULL alpha:&a];
                CGFloat score = a * lbl.alpha;
                if (score > bestScore) {
                    bestScore = score;
                    bestIdx = i;
                }
            }
        }
    }
    return bestIdx;
}

@interface DYFloatingTabBarView : UIView
@property (nonatomic, strong) DYLiquidCapsuleView *outerGlass;
@property (nonatomic, strong) DYLiquidCapsuleView *selectionLens;
@property (nonatomic, assign) NSInteger selectedIndex;
@property (nonatomic, assign) NSInteger itemCount;
@property (nonatomic, assign) CGRect lastBounds;
@property (nonatomic, assign) CGRect lastTargetRect;

@property (nonatomic, assign) BOOL isDragging;
@property (nonatomic, assign) BOOL isAnimating;
@property (nonatomic, assign) CFTimeInterval lastTick;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, weak) UIView *hostTabBar;

@property (nonatomic, assign) CGFloat lensCenterX;
@property (nonatomic, assign) CGFloat lensVelX;
@property (nonatomic, assign) CGFloat targetCenterX;
@property (nonatomic, assign) CGFloat stretchProgress;
@property (nonatomic, assign) CGFloat stretchVel;
@property (nonatomic, assign) CGFloat dragTargetX;
@property (nonatomic, assign) CGFloat dragHighlightShift;

- (void)updateAppearanceForDarkSurface:(BOOL)darkSurface;
- (void)moveLensToRect:(CGRect)rect index:(NSInteger)idx count:(NSInteger)count animated:(BOOL)animated;
- (void)beginDragAtX:(CGFloat)x inTabBar:(UIView *)tabBar;
- (void)updateDragToX:(CGFloat)x;
- (NSInteger)endDragInTabBar:(UIView *)tabBar;
@end

@implementation DYFloatingTabBarView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        _selectedIndex = -1;
        _itemCount = 5;

        _outerGlass = [[DYLiquidCapsuleView alloc] initWithFrame:CGRectZero];
        _outerGlass.maxCornerRadius = 28.0;
        _outerGlass.lensClearCenterMode = NO;
        [self addSubview:_outerGlass];

        _selectionLens = [[DYLiquidCapsuleView alloc] initWithFrame:CGRectZero];
        _selectionLens.tag = kDYSelectionLensTag;
        _selectionLens.maxCornerRadius = 24.0;
        _selectionLens.lensClearCenterMode = YES;
        [self addSubview:_selectionLens];

        [self updateAppearanceForDarkSurface:YES];
    }
    return self;
}

- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview && self.displayLink) {
        [self.displayLink invalidate];
        self.displayLink = nil;
    }
}

- (void)dy_startLink {
    if (!self.displayLink) {
        self.lastTick = CACurrentMediaTime();
        self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(dy_tick:)];
        [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
}

- (void)dy_stopLink {
    if (self.displayLink) {
        [self.displayLink invalidate];
        self.displayLink = nil;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (CGRectIsEmpty(self.bounds) || CGRectEqualToRect(self.bounds, self.lastBounds)) return;
    self.lastBounds = self.bounds;
    self.outerGlass.frame = self.bounds;
    self.outerGlass.maxCornerRadius = CGRectGetHeight(self.bounds) * 0.5;
    [self.outerGlass setNeedsLayout];

    if (!self.isDragging && !self.isAnimating && !CGRectIsEmpty(self.lastTargetRect)) {
        [self moveLensToRect:self.lastTargetRect index:MAX(0, self.selectedIndex) count:self.itemCount animated:NO];
    }
}

- (void)dy_applyLensGeometry {
    if (CGRectIsEmpty(self.bounds)) return;
    CGFloat pad = 4.0;
    CGFloat slotW = (CGRectGetWidth(self.bounds) - pad * 2.0) / MAX(1, self.itemCount);
    CGFloat baseW = MIN(66.0, slotW);
    CGFloat baseH = MAX(26.0, CGRectGetHeight(self.bounds) - pad * 2.0);

    CGFloat s = self.stretchProgress;
    CGFloat curW = (s >= 0.0) ? baseW * (1.0 + 0.55 * MIN(1.1, s)) : baseW * (1.0 + 0.24 * MAX(-0.35, s));
    CGFloat curH = (s >= 0.0) ? baseH * (1.0 - 0.20 * MIN(1.0, s)) : baseH * (1.0 - 0.16 * MAX(-0.35, s));

    CGFloat minX = pad;
    CGFloat maxX = CGRectGetWidth(self.bounds) - pad;
    curW = MIN(curW, maxX - minX);
    CGFloat x = MAX(minX, MIN(maxX - curW, self.lensCenterX - curW * 0.5));
    CGFloat y = (CGRectGetHeight(self.bounds) - curH) * 0.5;

    self.selectionLens.maxCornerRadius = curH * 0.5;
    self.selectionLens.frame = CGRectMake(x, y, curW, curH);
    self.selectionLens.highlightShift = self.dragHighlightShift;
    [self.selectionLens layoutIfNeeded];
}

- (void)dy_tick:(CADisplayLink *)link {
    CFTimeInterval now = CACurrentMediaTime();
    CGFloat dt = (CGFloat)(now - self.lastTick);
    self.lastTick = now;
    if (dt <= 0.0001 || dt > 0.05) dt = 1.0 / 60.0;

    if (self.isDragging) {
        CGFloat prevX = self.lensCenterX;
        self.lensCenterX += (self.dragTargetX - self.lensCenterX) * (1.0 - exp(-22.0 * dt));
        self.lensVelX = self.lensVelX * 0.5 + ((self.lensCenterX - prevX) / dt) * 0.5;
        CGFloat targetS = MIN(1.0, fabs(self.lensVelX) / 420.0);
        CGFloat acc = 220.0 * (targetS - self.stretchProgress) - 20.0 * self.stretchVel;
        self.stretchVel += acc * dt;
        self.stretchProgress += self.stretchVel * dt;
        CGFloat dir = (fabs(self.lensVelX) > 12.0) ? ((self.lensVelX > 0) ? 1.0 : -1.0) : 0.0;
        self.dragHighlightShift += (dir * MIN(1.0, fabs(self.lensVelX) / 360.0) - self.dragHighlightShift) * (1.0 - exp(-16.0 * dt));
        [self dy_applyLensGeometry];
        return;
    }

    if (self.isAnimating) {
        CGFloat dist = self.targetCenterX - self.lensCenterX;
        CGFloat acc = 240.0 * dist - 17.5 * self.lensVelX;
        self.lensVelX += acc * dt;
        self.lensCenterX += self.lensVelX * dt;

        CGFloat targetS = (fabs(dist) < 12.0) ? 0.0 : MIN(0.85, fabs(self.lensVelX) / 480.0);
        CGFloat sAcc = 200.0 * (targetS - self.stretchProgress) - 14.5 * self.stretchVel;
        self.stretchVel += sAcc * dt;
        self.stretchProgress += self.stretchVel * dt;
        self.dragHighlightShift *= exp(-14.0 * dt);
        [self dy_applyLensGeometry];

        if (fabs(dist) < 0.35 && fabs(self.lensVelX) < 4.0 && fabs(self.stretchProgress) < 0.01) {
            self.isAnimating = NO;
            self.lensCenterX = self.targetCenterX;
            self.lensVelX = 0.0;
            self.stretchProgress = 0.0;
            self.stretchVel = 0.0;
            self.dragHighlightShift = 0.0;
            [self dy_applyLensGeometry];
            [self dy_stopLink];
        }
        return;
    }

    [self dy_stopLink];
}

- (void)beginDragAtX:(CGFloat)x inTabBar:(UIView *)tabBar {
    self.hostTabBar = tabBar;
    self.isDragging = YES;
    self.isAnimating = NO;
    self.dragTargetX = x;
    if (self.lensCenterX <= 1.0) self.lensCenterX = x;
    [self dy_startLink];
}

- (void)updateDragToX:(CGFloat)x {
    if (!self.isDragging) return;
    self.dragTargetX = x;
}

- (NSInteger)endDragInTabBar:(UIView *)tabBar {
    self.isDragging = NO;
    NSArray<UIView *> *btns = dy_collectTabButtons(tabBar);
    NSInteger bestIdx = MAX(0, self.selectedIndex);
    CGRect bestRect = CGRectZero;
    CGFloat bestDist = CGFLOAT_MAX;
    for (NSInteger i = 0; i < (NSInteger)btns.count; i++) {
        CGRect r = [btns[i].superview convertRect:btns[i].frame toView:self];
        CGFloat d = fabs(CGRectGetMidX(r) - self.lensCenterX);
        if (d < bestDist) {
            bestDist = d;
            bestIdx = i;
            bestRect = r;
        }
    }
    if (!CGRectIsEmpty(bestRect)) {
        [self moveLensToRect:bestRect index:bestIdx count:(NSInteger)btns.count animated:YES];
    }
    return bestIdx;
}

- (void)moveLensToRect:(CGRect)rect index:(NSInteger)idx count:(NSInteger)count animated:(BOOL)animated {
    if (self.isDragging || count <= 0 || CGRectIsEmpty(self.bounds)) return;
    BOOL changed = (self.selectedIndex != -1 && self.selectedIndex != idx);
    self.selectedIndex = idx;
    self.itemCount = count;
    self.lastTargetRect = rect;

    CGFloat pad = 4.0;
    CGFloat slotW = (CGRectGetWidth(self.bounds) - pad * 2.0) / (CGFloat)count;
    CGFloat targetX = CGRectIsEmpty(rect) ? (pad + (idx + 0.5) * slotW) : CGRectGetMidX(rect);

    if (animated && changed) {
        self.targetCenterX = targetX;
        self.stretchVel = 4.6;
        self.isAnimating = YES;
        [self dy_startLink];
    } else {
        self.isAnimating = NO;
        [self dy_stopLink];
        self.lensCenterX = targetX;
        self.targetCenterX = targetX;
        self.stretchProgress = 0.0;
        self.dragHighlightShift = 0.0;
        [self dy_applyLensGeometry];
    }
}

- (void)updateAppearanceForDarkSurface:(BOOL)darkSurface {
    self.outerGlass.darkSurfaceMode = darkSurface;
    self.outerGlass.refractionNorm = gDYPrefs.refraction;
    self.outerGlass.blurRadius = gDYPrefs.blurRadius;
    self.outerGlass.meshEnabled = gDYPrefs.meshEnabled;
    self.outerGlass.glassTintColor = darkSurface
        ? [UIColor colorWithWhite:0.08 alpha:gDYPrefs.alpha]
        : [UIColor colorWithWhite:1.0 alpha:MAX(0.16, gDYPrefs.alpha)];
    [self.outerGlass refreshOpticalLayers];
    [self.outerGlass applyBackdropEffectsIfNeeded];

    self.selectionLens.darkSurfaceMode = darkSurface;
    self.selectionLens.refractionNorm = MAX(0.76, gDYPrefs.refraction);
    self.selectionLens.blurRadius = 0.0;
    self.selectionLens.meshEnabled = gDYPrefs.meshEnabled;
    self.selectionLens.glassTintColor = darkSurface
        ? [UIColor colorWithWhite:1.0 alpha:0.12]
        : [UIColor colorWithWhite:1.0 alpha:0.24];
    [self.selectionLens refreshOpticalLayers];
    [self.selectionLens applyBackdropEffectsIfNeeded];
}

@end

#pragma mark - Gesture & Elastic Action Helper

@interface DYTabActionHelper : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)handleLongPress:(UILongPressGestureRecognizer *)g;
- (void)handlePan:(UIPanGestureRecognizer *)g;
- (void)handleTouchDown:(UIControl *)sender;
- (void)handleTouchUp:(UIControl *)sender;
@end

@implementation DYTabActionHelper

+ (instancetype)shared {
    static DYTabActionHelper *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [DYTabActionHelper new]; });
    return inst;
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    UIViewController *top = dy_topViewController();
    if (!top) return;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[DYTabGlassSettingsVC new]];
    [top presentViewController:nav animated:YES completion:nil];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if ([g isKindOfClass:[UIPanGestureRecognizer class]]) {
        CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:g.view];
        return fabs(v.x) > fabs(v.y) * 0.85;
    }
    return YES;
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    UIView *tabBar = g.view;
    DYFloatingTabBarView *floating = (DYFloatingTabBarView *)[tabBar viewWithTag:kDYFloatingBarTag];
    if (!floating) return;
    CGPoint pt = [g locationInView:floating];
    if (g.state == UIGestureRecognizerStateBegan) {
        [floating beginDragAtX:pt.x inTabBar:tabBar];
    } else if (g.state == UIGestureRecognizerStateChanged) {
        [floating updateDragToX:pt.x];
    } else {
        NSInteger idx = [floating endDragInTabBar:tabBar];
        if (g.state == UIGestureRecognizerStateEnded) {
            NSArray<UIView *> *btns = dy_collectTabButtons(tabBar);
            if (idx >= 0 && idx < (NSInteger)btns.count && [btns[idx] isKindOfClass:[UIControl class]]) {
                [(UIControl *)btns[idx] sendActionsForControlEvents:UIControlEventTouchUpInside];
            }
        }
    }
}

- (void)handleTouchDown:(UIControl *)sender {
    [UIView animateWithDuration:0.14 delay:0 usingSpringWithDamping:0.65 initialSpringVelocity:0.6
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ sender.transform = CGAffineTransformMakeScale(1.10, 0.94); } completion:nil];
}

- (void)handleTouchUp:(UIControl *)sender {
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.48 initialSpringVelocity:0.85
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ sender.transform = CGAffineTransformIdentity; } completion:nil];
}

@end

#pragma mark - Douyin TabBar Hook Implementation

static void (*orig_normalTabBarLayout)(id, SEL) = NULL;
static void (*orig_aweTabBarLayout)(id, SEL) = NULL;
static void (*orig_baseTabBarLayout)(id, SEL) = NULL;
static void (*orig_normalTabBarSetBg)(id, SEL, id) = NULL;
static void (*orig_aweTabBarSetBg)(id, SEL, id) = NULL;

// 递归清理原生背景视图及挂在 layer 上的渐变遮罩 (CAGradientLayer)
static void dy_clearNativeBgRecursive(UIView *view, CGFloat barW, int depth) {
    if (!view || depth > 4) return;
    if (view.tag == kDYFloatingBarTag || view.tag == kDYSelectionLensTag) return;

    NSString *cls = NSStringFromClass([view class]);
    // 跳过 Tab 按钮及其内部图标/文字
    BOOL isTabBtn = ([cls containsString:@"TabBarButton"] ||
                     [cls containsString:@"TabBarGeneralButton"] ||
                     [cls containsString:@"TabBarPlusButton"] ||
                     [cls isEqualToString:@"UITabBarButton"]);
    if (isTabBtn) return;

    // 清理挂在 layer 上的背景色或渐变黑边（CAGradientLayer）
    if (view.layer.sublayers.count > 0) {
        for (CALayer *subL in view.layer.sublayers) {
            if ([subL isKindOfClass:[CAGradientLayer class]] ||
                (CGRectGetWidth(subL.bounds) >= barW * 0.7 && subL.backgroundColor != nil)) {
                subL.hidden = YES;
                subL.opacity = 0.0f;
            }
        }
    }

    BOOL isBgLike = ([cls containsString:@"TabBarSkinView"] ||
                     [cls containsString:@"Background"] ||
                     [cls containsString:@"BgView"] ||
                     [cls containsString:@"Backdrop"] ||
                     [cls containsString:@"Blur"] ||
                     [cls containsString:@"Gradient"] ||
                     [cls containsString:@"Mask"] ||
                     [cls containsString:@"Separator"] ||
                     [cls containsString:@"Line"] ||
                     [view isKindOfClass:[UIVisualEffectView class]] ||
                     ([view isKindOfClass:[UIImageView class]] && CGRectGetWidth(view.frame) >= barW * 0.70));

    // 如果是大面积背景层直接隐藏；否则清空底色并继续往下递归
    if (isBgLike) {
        dy_setViewHiddenByUs(view, YES);
        dy_setBgClearedByUs(view, YES);
        return;
    }

    if (CGRectGetWidth(view.frame) >= barW * 0.70) {
        dy_setBgClearedByUs(view, YES);
        view.layer.backgroundColor = [UIColor clearColor].CGColor;
        view.opaque = NO;
    }

    for (UIView *child in view.subviews) {
        dy_clearNativeBgRecursive(child, barW, depth + 1);
    }
}

static void dy_decorateDouyinTabBar(UIView *tabBar) {
    if (!tabBar || CGRectIsEmpty(tabBar.bounds)) return;

    if (!objc_getAssociatedObject(tabBar, &kDYTabInitKey)) {
        objc_setAssociatedObject(tabBar, &kDYTabInitKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:[DYTabActionHelper shared] action:@selector(handleLongPress:)];
        lp.minimumPressDuration = 1.2;
        [tabBar addGestureRecognizer:lp];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[DYTabActionHelper shared] action:@selector(handlePan:)];
        pan.delegate = [DYTabActionHelper shared];
        pan.maximumNumberOfTouches = 1;
        [tabBar addGestureRecognizer:pan];

        __weak UIView *weakBar = tabBar;
        [[NSNotificationCenter defaultCenter] addObserverForName:kDYGlassChangedNote object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            if (weakBar) {
                [weakBar setNeedsLayout];
                [weakBar layoutIfNeeded];
            }
        }];
    }

    DYFloatingTabBarView *floating = (DYFloatingTabBarView *)[tabBar viewWithTag:kDYFloatingBarTag];
    if (!gDYPrefs.enabled) {
        if (floating) floating.hidden = YES;
        dy_setBgClearedByUs(tabBar, NO);
        if (tabBar.superview && CGRectGetHeight(tabBar.superview.bounds) <= 120.0) {
            dy_setBgClearedByUs(tabBar.superview, NO);
        }
        for (UIView *sub in tabBar.subviews) {
            if (sub.tag != kDYFloatingBarTag) dy_setViewHiddenByUs(sub, NO);
        }
        return;
    }

    // 1. 清除抖音原生底栏及子视图/渐变层背景
    tabBar.clipsToBounds = NO;
    tabBar.opaque = NO;
    dy_setBgClearedByUs(tabBar, YES);
    tabBar.layer.backgroundColor = [UIColor clearColor].CGColor;
    if (tabBar.superview && CGRectGetHeight(tabBar.superview.bounds) <= 120.0) {
        dy_setBgClearedByUs(tabBar.superview, YES);
    }

    CGFloat barW = CGRectGetWidth(tabBar.bounds);
    for (CALayer *subL in tabBar.layer.sublayers) {
        if (subL == floating.layer) continue;
        if ([subL isKindOfClass:[CAGradientLayer class]]) {
            subL.hidden = YES;
            subL.opacity = 0.0f;
        }
    }

    for (UIView *sub in tabBar.subviews) {
        if (sub.tag == kDYFloatingBarTag) continue;
        NSString *cls = NSStringFromClass([sub class]);
        BOOL isTabBtn = ([cls containsString:@"TabBarButton"] ||
                         [cls containsString:@"TabBarGeneralButton"] ||
                         [cls containsString:@"TabBarPlusButton"] ||
                         [cls isEqualToString:@"UITabBarButton"]);
        if (isTabBtn) {
            if ([sub isKindOfClass:[UIControl class]] && !objc_getAssociatedObject(sub, &kDYElasticHookedKey)) {
                objc_setAssociatedObject(sub, &kDYElasticHookedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                UIControl *ctrl = (UIControl *)sub;
                [ctrl addTarget:[DYTabActionHelper shared] action:@selector(handleTouchDown:) forControlEvents:UIControlEventTouchDown];
                [ctrl addTarget:[DYTabActionHelper shared] action:@selector(handleTouchUp:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];
            }
            continue;
        }
        dy_clearNativeBgRecursive(sub, barW, 0);
    }

    // 2. 定位悬浮液态玻璃胶囊底栏
    NSArray<UIView *> *buttons = dy_collectTabButtons(tabBar);
    CGRect unionRect = CGRectNull;
    for (UIView *btn in buttons) {
        unionRect = CGRectIsNull(unionRect) ? btn.frame : CGRectUnion(unionRect, btn.frame);
    }

    if (!floating) {
        floating = [[DYFloatingTabBarView alloc] initWithFrame:CGRectZero];
        floating.tag = kDYFloatingBarTag;
        [tabBar insertSubview:floating atIndex:0];
    }
    floating.hidden = NO;

    CGFloat marginX = 12.0;
    CGFloat barH = 54.0;
    CGFloat y;
    if (!CGRectIsNull(unionRect) && CGRectGetHeight(unionRect) >= 32.0 && CGRectGetHeight(unionRect) <= 72.0) {
        barH = MAX(50.0, MIN(58.0, CGRectGetHeight(unionRect) + 8.0));
        y = CGRectGetMidY(unionRect) - barH * 0.5;
    } else {
        CGFloat contentH = MAX(49.0, CGRectGetHeight(tabBar.bounds) - tabBar.safeAreaInsets.bottom);
        y = (contentH - barH) * 0.5;
    }

    CGRect pillFrame = CGRectMake(marginX, y, MAX(0.0, barW - marginX * 2.0), barH);
    if (!CGRectEqualToRect(floating.frame, pillFrame)) {
        floating.frame = pillFrame;
    }

    // 确保悬浮胶囊在所有原生背景之上，但严格位于 Tab 按钮下方（不挡住文字和图标）
    UIView *firstBtn = buttons.firstObject;
    if (firstBtn && firstBtn.superview == tabBar) {
        [tabBar insertSubview:floating belowSubview:firstBtn];
    } else if (tabBar.subviews.firstObject != floating) {
        [tabBar sendSubviewToBack:floating];
    }

    // 3. 自动适配抖音深色视频流 / 浅色个人页模式
    BOOL darkSurface = (tabBar.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    if (!darkSurface && buttons.count > 0) {
        for (UIView *btn in buttons) {
            for (UIView *s in btn.subviews) {
                if ([s isKindOfClass:[UILabel class]] && ((UILabel *)s).textColor) {
                    CGFloat white = 0.0, alpha = 0.0;
                    if ([((UILabel *)s).textColor getWhite:&white alpha:&alpha] && white > 0.75) {
                        darkSurface = YES;
                        break;
                    }
                }
            }
            if (darkSurface) break;
        }
    }
    [floating updateAppearanceForDarkSurface:darkSurface];

    // 4. 更新选中清透镜片位置
    if (!floating.isDragging && !floating.isAnimating && buttons.count > 0) {
        NSInteger idx = dy_detectSelectedIndex(tabBar, buttons);
        CGRect targetInFloating = [buttons[idx].superview convertRect:buttons[idx].frame toView:floating];
        BOOL anim = (floating.selectedIndex != -1 && floating.selectedIndex != idx);
        [floating moveLensToRect:targetInFloating index:idx count:(NSInteger)buttons.count animated:anim];
    }
}

static void dy_normalTabBarLayout(UIView *self, SEL _cmd) {
    if (orig_normalTabBarLayout) orig_normalTabBarLayout(self, _cmd);
    dy_decorateDouyinTabBar(self);
}

static void dy_aweTabBarLayout(UIView *self, SEL _cmd) {
    if (orig_aweTabBarLayout) orig_aweTabBarLayout(self, _cmd);
    dy_decorateDouyinTabBar(self);
}

static void dy_baseTabBarLayout(UIView *self, SEL _cmd) {
    if (orig_baseTabBarLayout) orig_baseTabBarLayout(self, _cmd);
    dy_decorateDouyinTabBar(self);
}

static void dy_normalTabBarSetBg(UIView *self, SEL _cmd, UIColor *color) {
    UIColor *c = gDYPrefs.enabled ? [UIColor clearColor] : color;
    if (orig_normalTabBarSetBg) orig_normalTabBarSetBg(self, _cmd, c);
}

static void dy_aweTabBarSetBg(UIView *self, SEL _cmd, UIColor *color) {
    UIColor *c = gDYPrefs.enabled ? [UIColor clearColor] : color;
    if (orig_aweTabBarSetBg) orig_aweTabBarSetBg(self, _cmd, c);
}

#pragma mark - Hook Helper & Constructor

static BOOL dy_classDefinesOwnMethod(Class cls, SEL sel) {
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    Class sup = class_getSuperclass(cls);
    return !sup || (m != class_getInstanceMethod(sup, sel));
}

static void dy_hookMethod(const char *clsName, SEL sel, IMP newImp, IMP *origOut) {
    Class cls = NSClassFromString([NSString stringWithUTF8String:clsName]);
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP prev = method_getImplementation(m);
    if (prev == newImp) return;
    if (origOut) *origOut = prev;
    if (!class_addMethod(cls, sel, newImp, method_getTypeEncoding(m))) {
        method_setImplementation(m, newImp);
    }
}

__attribute__((constructor))
static void dy_initTabBarGlassHooks(void) {
    @autoreleasepool {
        dy_loadPrefs();

        Class normalCls = NSClassFromString(@"AWENormalModeTabBar");
        Class aweCls    = NSClassFromString(@"AWETabBar");
        Class baseCls   = NSClassFromString(@"AWEBaseTabBar");

        if (normalCls) {
            dy_hookMethod("AWENormalModeTabBar", @selector(layoutSubviews), (IMP)dy_normalTabBarLayout, (IMP *)&orig_normalTabBarLayout);
            if (dy_classDefinesOwnMethod(normalCls, @selector(setBackgroundColor:))) {
                dy_hookMethod("AWENormalModeTabBar", @selector(setBackgroundColor:), (IMP)dy_normalTabBarSetBg, (IMP *)&orig_normalTabBarSetBg);
            }
        }
        if (aweCls && (!normalCls || ![normalCls isSubclassOfClass:aweCls])) {
            dy_hookMethod("AWETabBar", @selector(layoutSubviews), (IMP)dy_aweTabBarLayout, (IMP *)&orig_aweTabBarLayout);
            if (dy_classDefinesOwnMethod(aweCls, @selector(setBackgroundColor:))) {
                dy_hookMethod("AWETabBar", @selector(setBackgroundColor:), (IMP)dy_aweTabBarSetBg, (IMP *)&orig_aweTabBarSetBg);
            }
        }
        if (baseCls && (!normalCls || ![normalCls isSubclassOfClass:baseCls]) && (!aweCls || ![aweCls isSubclassOfClass:baseCls])) {
            dy_hookMethod("AWEBaseTabBar", @selector(layoutSubviews), (IMP)dy_baseTabBarLayout, (IMP *)&orig_baseTabBarLayout);
        }
    }
}
