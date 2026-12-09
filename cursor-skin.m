// cursor-skin: own cursor on top of the screen.
//
// Why an overlay: macOS 27 silently ignores CGSRegisterCursorWithImages for the
// system cursor names (com.apple.coregraphics.Arrow etc.), so Mousecape-style
// replacement is dead. A background process may still hide the system cursor
// (SetsCursorInBackground) and read which cursor apps want (currentSystemCursor),
// so we hide it and draw a restyled copy in a click-through window.
//
// Escape hatch: kill the process. WindowServer drops our hide with the
// connection, and the system cursor comes back.
//
// Config: ~/.hammerspoon/cursor/skin.json. SIGHUP reloads, SIGUSR1 pulses
// a "find me" ring and grows the cursor, SIGUSR2 writes state.txt,
// SIGTERM restores the cursor and exits. Preview: --render out.png (arrow,
// I-beam, hand), --sheet out.png (all shapes and effects).
//
// Build: clang -fobjc-arc -O2 -framework AppKit -framework QuartzCore \
//          -o ~/.hammerspoon/bin/cursor-skin ~/.hammerspoon/cursor/cursor-skin.m

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/runtime.h>
#import <signal.h>
#import <sys/file.h>

typedef int CGSConnectionID;
static CGSConnectionID (*pMainConn)(void);
static CGError (*pSetConnProp)(CGSConnectionID, CGSConnectionID, CFStringRef, CFTypeRef);
static int (*pCursorSeed)(void);
typedef CGError (*CopyImagesFn)(CGSConnectionID, const char *, CGSize *, CGPoint *, NSUInteger *, CGFloat *, CFArrayRef *);

static NSString *Dir(void) { return [NSHomeDirectory() stringByAppendingPathComponent:@".hammerspoon/cursor"]; }

// ---------------------------------------------------------------- config

typedef struct { CGFloat r, g, b, a; } RGBA;

static NSColor *HexColor(id v, NSColor *def) {
  if (![v isKindOfClass:NSString.class]) return def;
  NSString *h = [v stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"# "]];
  unsigned x = 0;
  if ((h.length != 6 && h.length != 8) || ![[NSScanner scannerWithString:h] scanHexInt:&x]) return def;
  CGFloat a = 1;
  if (h.length == 8) { a = (x & 0xFF) / 255.0; x >>= 8; }
  return [NSColor colorWithSRGBRed:((x >> 16) & 0xFF) / 255.0 green:((x >> 8) & 0xFF) / 255.0 blue:(x & 0xFF) / 255.0 alpha:a];
}

static RGBA RGBAOf(NSColor *c) {
  NSColor *s = [c colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
  return (RGBA){ s.redComponent, s.greenComponent, s.blueComponent, s.alphaComponent };
}

@interface Conf : NSObject
@property (nonatomic) BOOL skin, shadow, ring, ripples, screenFlash, showInCaptures, glow, rainbow, shakeFind, press, jelly, bounce, blur, follower, clickDouble, holdRing;
@property (nonatomic, copy) NSString *shape, *image, *trail, *clickFx, *motionFx, *turn, *trailColor, *partColor, *clickSound;
@property (nonatomic) NSPoint imageHotspot;
@property (nonatomic) CGFloat imageWidth, outlineWidth, scale, ringRadius, ringWidth, trailSec, trailWidth, partSec, partAmount, partSize, clickSize;
@property (nonatomic, strong) NSColor *fill, *outline, *ringColor, *leftColor, *rightColor, *glowColor;
@property (nonatomic, copy) NSArray<NSString *> *exclude, *captureApps;
@end

@implementation Conf
+ (instancetype)read {
  Conf *c = [Conf new];
  const char *env = getenv("CURSOR_SKIN_CONF");
  NSData *d = [NSData dataWithContentsOfFile:env ? @(env) : [Dir() stringByAppendingPathComponent:@"skin.json"]];
  NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
  if (![j isKindOfClass:NSDictionary.class]) j = @{};
  BOOL (^b)(NSString *, BOOL) = ^BOOL(NSString *k, BOOL def) { id v = j[k]; return [v isKindOfClass:NSNumber.class] ? [v boolValue] : def; };
  CGFloat (^f)(NSString *, CGFloat, CGFloat, CGFloat) = ^CGFloat(NSString *k, CGFloat def, CGFloat lo, CGFloat hi) {
    id v = j[k]; CGFloat x = [v isKindOfClass:NSNumber.class] ? [v doubleValue] : def; return fmin(hi, fmax(lo, x)); };
  NSString *(^s)(NSString *, NSString *) = ^NSString *(NSString *k, NSString *def) { id v = j[k]; return [v isKindOfClass:NSString.class] ? v : def; };
  c.skin = b(@"skin", YES);
  c.shadow = b(@"shadow", YES);
  c.ring = b(@"ring", NO);
  c.ripples = b(@"ripples", YES);
  c.screenFlash = b(@"screenFlash", YES);
  c.showInCaptures = b(@"showInCaptures", NO);
  c.glow = b(@"glow", NO);
  c.rainbow = b(@"rainbow", NO);
  c.press = b(@"press", NO);
  c.turn = s(@"turn", b(@"tilt", NO) ? @"tilt" : @"off");  // "tilt" used to be a switch
  c.jelly = b(@"jelly", NO);
  c.bounce = b(@"bounce", NO);
  c.blur = b(@"blur", NO);
  c.follower = b(@"follower", NO);
  c.motionFx = s(@"motionFx", @"off");
  c.trailSec = f(@"trailSec", 0.35, 0.1, 5);
  c.trailWidth = f(@"trailWidth", 1, 0.3, 4);
  c.trailColor = s(@"trailColor", @"fill");
  c.partSec = f(@"partSec", 0, 0, 5);  // 0: each kind's own lifetime
  c.partAmount = f(@"partAmount", 1, 0.2, 4);
  c.partSize = f(@"partSize", 1, 0.4, 3);
  c.partColor = s(@"partColor", @"auto");
  // macOS grows the cursor on a shake, but not a hidden one: we do it, following the system setting.
  c.shakeFind = b(@"shakeFind", ![NSUserDefaults.standardUserDefaults boolForKey:@"CGDisableCursorLocationMagnification"]);
  c.trail = s(@"trail", @"off");
  c.clickFx = s(@"clickFx", @"ripple");
  c.clickSize = f(@"clickSize", 1, 0.4, 3);
  c.clickDouble = b(@"clickDouble", YES);
  c.holdRing = b(@"holdRing", NO);
  c.clickSound = s(@"clickSound", @"off");
  c.shape = s(@"shape", @"system");
  c.image = [s(@"image", @"") stringByExpandingTildeInPath];
  c.imageWidth = f(@"imageWidth", 24, 8, 128);
  NSArray *hs = j[@"imageHotspot"];
  c.imageHotspot = ([hs isKindOfClass:NSArray.class] && hs.count == 2) ? NSMakePoint([hs[0] doubleValue], [hs[1] doubleValue]) : NSZeroPoint;
  c.outlineWidth = f(@"outlineWidth", 0, 0, 12);
  c.scale = f(@"scale", 1, 0.5, 4);
  c.ringRadius = f(@"ringRadius", 22, 8, 80);
  c.ringWidth = f(@"ringWidth", 3, 1, 12);
  c.fill = HexColor(j[@"fill"], NSColor.blackColor);
  c.outline = HexColor(j[@"outline"], NSColor.whiteColor);
  c.glowColor = HexColor(j[@"glowColor"], c.fill);
  c.ringColor = HexColor(j[@"ringColor"], [NSColor colorWithSRGBRed:1 green:0.84 blue:0.1 alpha:0.9]);
  c.leftColor = HexColor(j[@"leftColor"], [NSColor colorWithSRGBRed:1 green:0.84 blue:0.1 alpha:0.95]);
  c.rightColor = HexColor(j[@"rightColor"], [NSColor colorWithSRGBRed:0.3 green:0.7 blue:1 alpha:0.95]);
  NSArray *ex = j[@"exclude"];
  c.exclude = [ex isKindOfClass:NSArray.class] ? ex : @[ @"com.codeweavers.CrossOver", @"wine", @"cs2", @"steam" ];
  NSArray *ca = j[@"captureWhenRunning"];
  c.captureApps = [ca isKindOfClass:NSArray.class] ? ca : @[ @"com.obsproject.obs-studio" ];
  return c;
}
@end

// ---------------------------------------------------------------- rendering

static float clampf(float x, float lo, float hi) { return x < lo ? lo : (x > hi ? hi : x); }
static float smooth(float e0, float e1, float x) { float t = clampf((x - e0) / (e1 - e0), 0, 1); return t * t * (3 - 2 * t); }

// Felzenszwalb squared distance transform, one line.
static void Edt1(const double *f, double *d, int *v, double *z, int n) {
  int k = 0; v[0] = 0; z[0] = -1e30; z[1] = 1e30;
  for (int q = 1; q < n; q++) {
    double s = ((f[q] + (double)q * q) - (f[v[k]] + (double)v[k] * v[k])) / (2.0 * q - 2.0 * v[k]);
    while (s <= z[k]) { k--; s = ((f[q] + (double)q * q) - (f[v[k]] + (double)v[k] * v[k])) / (2.0 * q - 2.0 * v[k]); }
    k++; v[k] = q; z[k] = s; z[k + 1] = 1e30;
  }
  k = 0;
  for (int q = 0; q < n; q++) { while (z[k + 1] < q) k++; d[q] = (double)(q - v[k]) * (q - v[k]) + f[v[k]]; }
}

// Distance (px) from every pixel to the nearest pixel where mask != 0.
static void Edt(const uint8_t *mask, float *out, int W, int H) {
  int n = W > H ? W : H;
  double *f = malloc(sizeof(double) * n), *d = malloc(sizeof(double) * n), *z = malloc(sizeof(double) * (n + 1));
  int *v = malloc(sizeof(int) * n);
  double *g = malloc(sizeof(double) * W * H);
  for (int x = 0; x < W; x++) {
    for (int y = 0; y < H; y++) f[y] = mask[y * W + x] ? 0 : 1e20;
    Edt1(f, d, v, z, H);
    for (int y = 0; y < H; y++) g[y * W + x] = d[y];
  }
  for (int y = 0; y < H; y++) {
    for (int x = 0; x < W; x++) f[x] = g[y * W + x];
    Edt1(f, d, v, z, W);
    for (int x = 0; x < W; x++) out[y * W + x] = (float)sqrt(d[x]);
  }
  free(f); free(d); free(z); free(v); free(g);
}

static void BoxBlur(float *a, int W, int H, int r) {
  if (r < 1) return;
  float *t = malloc(sizeof(float) * W * H);
  for (int pass = 0; pass < 3; pass++) {
    for (int y = 0; y < H; y++) {
      float acc = 0;
      for (int x = -r; x <= r; x++) if (x >= 0 && x < W) acc += a[y * W + x];
      for (int x = 0; x < W; x++) {
        t[y * W + x] = acc / (2 * r + 1);
        int xo = x - r, xi = x + r + 1;
        if (xo >= 0) acc -= a[y * W + xo];
        if (xi < W) acc += a[y * W + xi];
      }
    }
    for (int x = 0; x < W; x++) {
      float acc = 0;
      for (int y = -r; y <= r; y++) if (y >= 0 && y < H) acc += t[y * W + x];
      for (int y = 0; y < H; y++) {
        a[y * W + x] = acc / (2 * r + 1);
        int yo = y - r, yi = y + r + 1;
        if (yo >= 0) acc -= t[yo * W + x];
        if (yi < H) acc += t[yi * W + x];
      }
    }
  }
  free(t);
}

typedef enum { ModeRecolor, ModeShape, ModeKeep } Mode;

@interface Sprite : NSObject
@property (nonatomic, strong) id image;   // CGImageRef
@property (nonatomic, strong) id fillMask;  // CGImageRef, alpha = where the fill color is (rainbow)
@property (nonatomic) CGSize size;        // display points
@property (nonatomic) CGPoint hot;        // display points from top-left
@property (nonatomic) BOOL empty;
@end
@implementation Sprite
@end

// Own vector arrows, points in top-left coordinates. nil: not a vector shape.
static NSBezierPath *ShapePath(NSString *shape, CGSize *size, NSPoint *hot) {
  NSBezierPath *p = [NSBezierPath bezierPath];
  p.lineJoinStyle = NSLineJoinStyleRound;
  NSPoint (^P)(CGFloat, CGFloat) = ^NSPoint(CGFloat x, CGFloat y) { return NSMakePoint(x, y); };
  if ([shape isEqualToString:@"modern"]) {  // arrow without a tail
    *size = CGSizeMake(12, 18); *hot = P(1, 1);
    [p moveToPoint:P(1, 1)]; [p lineToPoint:P(1, 16.6)]; [p lineToPoint:P(4.9, 12.9)]; [p lineToPoint:P(10.6, 12.4)];
    p.lineWidth = 1.6;
  } else if ([shape isEqualToString:@"sail"]) {  // concave back
    *size = CGSizeMake(14, 19); *hot = P(1.5, 1.5);
    [p moveToPoint:P(1.5, 1.5)]; [p lineToPoint:P(2, 17.6)];
    [p curveToPoint:P(13.2, 12) controlPoint1:P(5, 13.2) controlPoint2:P(8.6, 11.6)];
    p.lineWidth = 1.4;
  } else if ([shape isEqualToString:@"sharp"]) {  // slender, long point
    *size = CGSizeMake(11, 21); *hot = P(1, 1);
    [p moveToPoint:P(1, 1)]; [p lineToPoint:P(1.3, 19.8)]; [p lineToPoint:P(4.6, 15.4)]; [p lineToPoint:P(9.8, 15.4)];
    p.lineWidth = 1.1;
  } else if ([shape isEqualToString:@"round"]) {  // soft corners; the round join pushes the tip out to the hotspot
    *size = CGSizeMake(15, 19); *hot = P(1.6, 1.6);
    [p moveToPoint:P(2.2, 3)]; [p lineToPoint:P(2.2, 16.2)]; [p lineToPoint:P(6, 12.6)]; [p lineToPoint:P(12.4, 12.4)];
    p.lineWidth = 3;
  } else if ([shape isEqualToString:@"wide"]) {  // broad arrowhead
    *size = CGSizeMake(16, 17); *hot = P(1, 1);
    [p moveToPoint:P(1, 1)]; [p lineToPoint:P(1.4, 15.4)]; [p lineToPoint:P(5.8, 10.8)]; [p lineToPoint:P(14.8, 10.4)];
    p.lineWidth = 1.6;
  } else if ([shape isEqualToString:@"navigator"]) {  // map-style arrowhead with a notched back
    *size = CGSizeMake(18, 18); *hot = P(1.2, 1.2);
    [p moveToPoint:P(1.2, 1.2)]; [p lineToPoint:P(16.6, 7.6)]; [p lineToPoint:P(8.6, 8.6)]; [p lineToPoint:P(7.6, 16.6)];
    p.lineWidth = 1.6;
  } else if ([shape isEqualToString:@"pixel"]) {  // 90s arrow, square pixels
    static const char *rows[] = { "X", "XX", "XXX", "XXXX", "XXXXX", "XXXXXX", "XXXXXXX", "XXXXXXXX", "XXXXXXXXX", "XXXXXXXXXX",
                                  "XXXXXXXXXXX", "XXXXXXX", "XXX XXXX", "XX  XXXX", "X    XXXX", "     XXXX", "      XX" };
    CGFloat u = 1.3;
    int nr = sizeof(rows) / sizeof(rows[0]);
    for (int r = 0; r < nr; r++)
      for (int c = 0; rows[r][c]; c++)
        if (rows[r][c] == 'X') [p appendBezierPathWithRect:NSMakeRect(c * u, r * u, u, u)];
    *size = CGSizeMake(11 * u, nr * u); *hot = P(0.3, 0.3);
    p.lineJoinStyle = NSLineJoinStyleMiter;
    p.lineWidth = 0;
    return p;
  } else {
    return nil;
  }
  [p closePath];
  return p;
}

static id Shrink(CGContextRef src, int W, int H, CGFloat ss, CGColorSpaceRef cs) {
  CGImageRef big = CGBitmapContextCreateImage(src);
  int W2 = (int)ceil(W / ss), H2 = (int)ceil(H / ss);
  CGContextRef c2 = CGBitmapContextCreate(NULL, W2, H2, 8, W2 * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGContextSetInterpolationQuality(c2, kCGInterpolationHigh);
  CGContextDrawImage(c2, CGRectMake(0, 0, W / ss, H / ss), big);
  id out = (__bridge_transfer id)CGBitmapContextCreateImage(c2);
  CGContextRelease(c2);
  CGImageRelease(big);
  return out;
}

// src: system cursor image (or user image); path: own vector shape.
static Sprite *Render(NSImage *src, NSBezierPath *path, CGSize sizePt, NSPoint hotPt, Mode mode, Conf *c, CGFloat backing) {
  CGFloat base = mode == ModeShape ? 1.5 : 0;
  CGFloat halo = base + c.outlineWidth;
  CGFloat shadowPt = c.shadow ? 2.5 : 0, glowPt = c.glow ? 7 : 0;
  CGFloat pad = ceil(halo + fmax(shadowPt, glowPt) + 1);
  CGFloat ss = 2, k = backing * c.scale * ss;
  int W = (int)ceil((sizePt.width + 2 * pad) * k), H = (int)ceil((sizePt.height + 2 * pad) * k);
  if (W < 2 || H < 2 || W > 4096 || H > 4096) return nil;

  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, W * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
  [NSGraphicsContext saveGraphicsState];
  [NSGraphicsContext setCurrentContext:g];
  if (path) {
    NSAffineTransform *t = [NSAffineTransform transform];
    [t translateXBy:pad * k yBy:H - pad * k];
    [t scaleXBy:k yBy:-k];
    NSBezierPath *pp = [path copy];
    [pp transformUsingAffineTransform:t];
    pp.lineWidth = path.lineWidth * k;
    [NSColor.whiteColor set];
    [pp fill];
    if (path.lineWidth > 0) [pp stroke];
  } else {
    [src drawInRect:NSMakeRect(pad * k, pad * k, sizePt.width * k, sizePt.height * k) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
  }
  [NSGraphicsContext restoreGraphicsState];

  uint8_t *px = CGBitmapContextGetData(ctx);
  int N = W * H;
  float *bc = malloc(sizeof(float) * N * 3), *ba = malloc(sizeof(float) * N), *dist = malloc(sizeof(float) * N), *sh = malloc(sizeof(float) * N);
  uint8_t *mask = calloc(N, 1);
  RGBA fl = RGBAOf(c.fill), ol = RGBAOf(c.outline);
  BOOL any = NO;
  float *lum = malloc(sizeof(float) * N);
  for (int i = 0; i < N; i++) {
    float a = px[4 * i + 3] / 255.f;
    lum[i] = 0;
    if (a <= 0.001f) continue;
    float r = px[4 * i] / 255.f / a, gg = px[4 * i + 1] / 255.f / a, b = px[4 * i + 2] / 255.f / a;
    lum[i] = 0.2126f * r + 0.7152f * gg + 0.0722f * b;
    float cover = mode == ModeRecolor ? smooth(0.45f, 0.85f, a) : a;  // recolor drops the baked-in shadow
    if (cover > 0.5f) { mask[i] = 1; any = YES; }
  }
  // Fill = the cursor's body. The arrow and I-beam have a dark body with a light
  // border, the hand is the other way round. The deepest inside pixel tells which.
  RGBA dark = fl, light = ol;
  BOOL swapped = NO;
  if (mode == ModeRecolor && any) {
    uint8_t *outside = malloc(N);
    for (int i = 0; i < N; i++) outside[i] = !mask[i];
    Edt(outside, dist, W, H);
    int best = 0;
    for (int i = 1; i < N; i++) if (dist[i] > dist[best]) best = i;
    if (lum[best] > 0.5f) { dark = ol; light = fl; swapped = YES; }
    free(outside);
  }
  float *fm = (c.rainbow && mode != ModeKeep) ? calloc(N, sizeof(float)) : NULL;
  for (int i = 0; i < N; i++) {
    float a = px[4 * i + 3] / 255.f;
    if (a <= 0.001f) { ba[i] = 0; bc[3 * i] = bc[3 * i + 1] = bc[3 * i + 2] = 0; continue; }
    if (mode == ModeRecolor) {
      float cover = smooth(0.45f, 0.85f, a);
      float L = clampf((lum[i] - 0.5f) * 1.6f + 0.5f, 0, 1);
      bc[3 * i] = dark.r * (1 - L) + light.r * L;
      bc[3 * i + 1] = dark.g * (1 - L) + light.g * L;
      bc[3 * i + 2] = dark.b * (1 - L) + light.b * L;
      ba[i] = cover * (dark.a * (1 - L) + light.a * L);
      if (fm) fm[i] = cover * (swapped ? L : 1 - L);
    } else if (mode == ModeShape) {
      bc[3 * i] = fl.r; bc[3 * i + 1] = fl.g; bc[3 * i + 2] = fl.b;
      ba[i] = a * fl.a;
      if (fm) fm[i] = a;
    } else {
      bc[3 * i] = px[4 * i] / 255.f / a; bc[3 * i + 1] = px[4 * i + 1] / 255.f / a; bc[3 * i + 2] = px[4 * i + 2] / 255.f / a;
      ba[i] = a;
    }
  }
  free(lum);

  Sprite *sp = [Sprite new];
  if (!any) {
    sp.empty = YES;
  } else {
    float R = halo * k;
    if (R > 0) Edt(mask, dist, W, H);
    // body over halo, straight alpha
    for (int i = 0; i < N; i++) {
      float hA = R > 0 ? clampf(R - dist[i] + 0.5f, 0, 1) * ol.a : 0;
      float a1 = ba[i], a = a1 + hA * (1 - a1);
      if (a > 0) {
        for (int ch = 0; ch < 3; ch++) {
          float hc = ch == 0 ? ol.r : (ch == 1 ? ol.g : ol.b);
          bc[3 * i + ch] = (bc[3 * i + ch] * a1 + hc * hA * (1 - a1)) / a;
        }
      }
      ba[i] = a;
      sh[i] = a;
    }
    RGBA gc = RGBAOf(c.glowColor);
    float *gl = NULL;
    if (c.glow) {
      gl = malloc(sizeof(float) * N);
      memcpy(gl, sh, sizeof(float) * N);
      BoxBlur(gl, W, H, (int)round(2.2 * k));
      for (int i = 0; i < N; i++) gl[i] = clampf(gl[i] * 2.2f, 0, 1) * gc.a;
    }
    if (c.shadow) {
      BoxBlur(sh, W, H, (int)round(1.2 * k));
      int dy = (int)round(1.0 * k);
      for (int y = H - 1; y >= 0; y--)
        for (int x = 0; x < W; x++) dist[y * W + x] = y - dy >= 0 ? sh[(y - dy) * W + x] * 0.35f : 0;
    }
    // body over (glow over shadow), premultiplied out; the shadow is black
    for (int i = 0; i < N; i++) {
      float a1 = ba[i], sd = c.shadow ? dist[i] : 0, g = gl ? gl[i] : 0;
      float ua = g + sd * (1 - g), a = a1 + ua * (1 - a1);
      px[4 * i] = (uint8_t)lrintf(clampf(bc[3 * i] * a1 + gc.r * g * (1 - a1), 0, 1) * 255);
      px[4 * i + 1] = (uint8_t)lrintf(clampf(bc[3 * i + 1] * a1 + gc.g * g * (1 - a1), 0, 1) * 255);
      px[4 * i + 2] = (uint8_t)lrintf(clampf(bc[3 * i + 2] * a1 + gc.b * g * (1 - a1), 0, 1) * 255);
      px[4 * i + 3] = (uint8_t)lrintf(clampf(a, 0, 1) * 255);
    }
    free(gl);
    sp.image = Shrink(ctx, W, H, ss, cs);
    if (fm) {
      CGContextRef mc = CGBitmapContextCreate(NULL, W, H, 8, W * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
      uint8_t *mp = CGBitmapContextGetData(mc);
      for (int i = 0; i < N; i++) memset(mp + 4 * i, (int)lrintf(clampf(fm[i], 0, 1) * 255), 4);
      sp.fillMask = Shrink(mc, W, H, ss, cs);
      CGContextRelease(mc);
    }
    int W2 = (int)ceil(W / ss), H2 = (int)ceil(H / ss);
    sp.size = CGSizeMake(W2 / backing, H2 / backing);
    sp.hot = CGPointMake((hotPt.x + pad) * c.scale, (hotPt.y + pad) * c.scale);
  }
  free(bc); free(ba); free(dist); free(sh); free(mask); free(fm);
  CGContextRelease(ctx);
  CGColorSpaceRelease(cs);
  return sp;
}

static uint64_t CursorHash(NSCursor *cur) {
  NSBitmapImageRep *rep = nil;
  for (NSImageRep *r in cur.image.representations) if ([r isKindOfClass:NSBitmapImageRep.class]) { rep = (NSBitmapImageRep *)r; break; }
  uint64_t h = 1469598103934665603ULL;
  if (!rep || !rep.bitmapData) return h;
  const uint8_t *p = rep.bitmapData;
  NSInteger n = MIN(rep.bytesPerRow * rep.pixelsHigh, 16384);
  for (NSInteger i = 0; i < n; i += 3) { h ^= p[i]; h *= 1099511628211ULL; }
  return h;
}

static BOOL IsArrow(NSCursor *cur) {
  NSCursor *a = NSCursor.arrowCursor;
  return NSEqualSizes(cur.image.size, a.image.size) && NSEqualPoints(cur.hotSpot, a.hotSpot) && CursorHash(cur) == CursorHash(a);
}

static Sprite *SpriteFor(NSCursor *cur, BOOL isArrow, Conf *c, CGFloat backing) {
  NSString *shape = isArrow ? c.shape : @"system";
  Sprite *sp = nil;
  CGSize psz; NSPoint phot;
  NSBezierPath *p = ShapePath(shape, &psz, &phot);
  if (p) {
    sp = Render(nil, p, psz, phot, ModeShape, c, backing);
  } else if ([shape isEqualToString:@"image"] && c.image.length) {
    NSImage *img = [[NSImage alloc] initWithContentsOfFile:c.image];
    if (img && img.size.width > 0) {
      CGFloat w = c.imageWidth, h = w * img.size.height / img.size.width;
      sp = Render(img, nil, CGSizeMake(w, h), c.imageHotspot, ModeKeep, c, backing);
    }
  }
  if (!sp) sp = Render(cur.image, nil, cur.image.size, cur.hotSpot, ModeRecolor, c, backing);
  return sp;
}

// Preview: arrow, I-beam, hand on light and dark backgrounds.
static int RenderPreview(NSString *out) {
  Conf *c = [Conf read];
  CGFloat backing = 2, cell = 96 * fmax(1, c.scale * 0.8);
  NSArray *curs = @[ NSCursor.arrowCursor, NSCursor.IBeamCursor, NSCursor.pointingHandCursor ];
  int W = (int)(cell * curs.count * backing), H = (int)(cell * 2 * backing);
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, W * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGContextSetRGBFillColor(ctx, 0.95, 0.95, 0.95, 1); CGContextFillRect(ctx, CGRectMake(0, H / 2, W, H / 2));
  CGContextSetRGBFillColor(ctx, 0.12, 0.12, 0.13, 1); CGContextFillRect(ctx, CGRectMake(0, 0, W, H / 2));
  for (int row = 0; row < 2; row++) {
    for (NSUInteger i = 0; i < curs.count; i++) {
      NSCursor *cur = curs[i];
      Sprite *sp = SpriteFor(cur, i == 0, c, backing);
      if (!sp || sp.empty) continue;
      CGFloat cx = (i + 0.5) * cell * backing, cy = (row + 0.5) * cell * backing;
      CGFloat w = sp.size.width * backing, h = sp.size.height * backing;
      CGRect r = CGRectMake(round(cx - sp.hot.x * backing), round(cy - (h - sp.hot.y * backing)), w, h);
      CGContextDrawImage(ctx, r, (__bridge CGImageRef)sp.image);
    }
  }
  CGImageRef im = CGBitmapContextCreateImage(ctx);
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:im];
  BOOL ok = [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:out atomically:YES];
  CGImageRelease(im); CGContextRelease(ctx); CGColorSpaceRelease(cs);
  printf("%s\n", ok ? out.UTF8String : "write failed");
  return ok ? 0 : 1;
}

// Sheet: every shape on light and dark, plus still frames of the effects.
static void SheetLabel(CGContextRef ctx, NSString *t, CGFloat cx, CGFloat y, CGFloat B, BOOL dark) {
  NSGraphicsContext *g = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
  [NSGraphicsContext saveGraphicsState];
  [NSGraphicsContext setCurrentContext:g];
  NSDictionary *at = @{ NSFontAttributeName: [NSFont systemFontOfSize:12 * B weight:NSFontWeightMedium],
                        NSForegroundColorAttributeName: [NSColor colorWithWhite:dark ? 0.82 : 0.28 alpha:1] };
  NSSize sz = [t sizeWithAttributes:at];
  [t drawAtPoint:NSMakePoint(round(cx - sz.width / 2), y) withAttributes:at];
  [NSGraphicsContext restoreGraphicsState];
}

static CGRect HotRect(Sprite *sp, CGFloat hx, CGFloat hy, CGFloat B, CGFloat k) {
  CGFloat w = sp.size.width * B * k, h = sp.size.height * B * k;
  return CGRectMake(round(hx - sp.hot.x * B * k), round(hy - (sp.size.height - sp.hot.y) * B * k), w, h);
}

static void SheetDraw(CGContextRef ctx, Sprite *sp, CGFloat hx, CGFloat hy, CGFloat B, CGFloat k, CGFloat alpha, NSColor *tint) {
  if (!sp || sp.empty) return;
  CGRect r = HotRect(sp, hx, hy, B, k);
  CGContextSetAlpha(ctx, alpha);
  CGContextDrawImage(ctx, r, (__bridge CGImageRef)sp.image);
  CGContextSetAlpha(ctx, 1);
  if (!tint || !sp.fillMask) return;
  CGImageRef m = (__bridge CGImageRef)sp.fillMask;
  size_t w = CGImageGetWidth(m), h = CGImageGetHeight(m);
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef t = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGContextDrawImage(t, CGRectMake(0, 0, w, h), m);
  CGContextSetBlendMode(t, kCGBlendModeSourceIn);
  CGContextSetFillColorWithColor(t, tint.CGColor);
  CGContextFillRect(t, CGRectMake(0, 0, w, h));
  CGImageRef ti = CGBitmapContextCreateImage(t);
  CGContextDrawImage(ctx, r, ti);
  CGImageRelease(ti); CGContextRelease(t); CGColorSpaceRelease(cs);
}

// Center a sprite's box in a cell: returns the hotspot position.
static CGPoint SheetHot(Sprite *sp, CGFloat cx, CGFloat cy, CGFloat B) {
  return CGPointMake(cx - (sp.size.width / 2 - sp.hot.x) * B, cy + (sp.size.height / 2 - sp.hot.y) * B);
}

static int RenderSheet(NSString *out) {
  [NSApplication sharedApplication];
  CGFloat B = 2, cell = 132, rowS = 116, rowF = 270;
  NSArray *shapes = @[ @[ @"system", @"Системна" ], @[ @"modern", @"Сучасна" ], @[ @"sail", @"Обтічна" ], @[ @"sharp", @"Гостра" ],
                       @[ @"round", @"Округла" ], @[ @"wide", @"Широка" ], @[ @"navigator", @"Навігатор" ], @[ @"pixel", @"Піксельна" ] ];
  int cols = (int)shapes.count;
  int W = (int)(cols * cell * B), H = (int)((2 * rowS + rowF) * B);
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, W * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  CGContextSetRGBFillColor(ctx, 0.95, 0.95, 0.95, 1); CGContextFillRect(ctx, CGRectMake(0, (rowF + rowS) * B, W, rowS * B));
  CGContextSetRGBFillColor(ctx, 0.12, 0.12, 0.13, 1); CGContextFillRect(ctx, CGRectMake(0, 0, W, (rowF + rowS) * B));
  CGContextSetRGBFillColor(ctx, 0.17, 0.17, 0.19, 1); CGContextFillRect(ctx, CGRectMake(0, 0, W, rowF * B));
  NSCursor *arrow = NSCursor.arrowCursor;
  for (int row = 0; row < 2; row++) {
    CGFloat y0 = (rowF + (row == 0 ? rowS : 0)) * B;
    for (int i = 0; i < cols; i++) {
      Conf *c = [Conf read];
      c.shape = shapes[i][0];
      Sprite *sp = SpriteFor(arrow, YES, c, B);
      CGFloat cx = (i + 0.5) * cell * B;
      CGPoint h = SheetHot(sp, cx, y0 + (rowS / 2 + 9) * B, B);
      SheetDraw(ctx, sp, h.x, h.y, B, 1, 1, nil);
      SheetLabel(ctx, shapes[i][1], cx, y0 + 8 * B, B, row == 1);
    }
  }
  // effects row
  Conf *c = [Conf read];
  Sprite *base = SpriteFor(arrow, YES, c, B);
  CGFloat yc = (rowF / 2 + 12) * B, ly = 10 * B;
  NSArray *names = @[ @"Сяйво", @"Райдуга", @"Слід: копії", @"Слід: комета", @"Іскри на кліку", @"Хвиля на кліку", @"Струснути, щоб знайти" ];
  // glow
  { Conf *g = [Conf read]; g.glow = YES; Sprite *sp = SpriteFor(arrow, YES, g, B);
    CGPoint h = SheetHot(sp, 0.5 * cell * B, yc, B); SheetDraw(ctx, sp, h.x, h.y, B, 1, 1, nil); }
  // rainbow: the same cursor at four moments
  { Conf *r = [Conf read]; r.rainbow = YES; Sprite *sp = SpriteFor(arrow, YES, r, B);
    CGFloat h0 = [[r.fill colorUsingColorSpace:NSColorSpace.sRGBColorSpace] hueComponent];
    for (int k = 0; k < 4; k++) {
      NSColor *t = [NSColor colorWithHue:fmod(h0 + 0.25 * k + 0.12, 1) saturation:0.85 brightness:1 alpha:1];
      CGPoint h = SheetHot(sp, (1.5 * cell - 33 + k * 22) * B, yc + (36 - k * 24) * B, B);
      SheetDraw(ctx, sp, h.x, h.y, B, 0.62, 1, t);
    } }
  // trails: the cursor moved up and to the right
  for (int kind = 0; kind < 2; kind++) {
    CGFloat cx = (2.5 + kind) * cell * B;
    CGPoint h = SheetHot(base, cx + 18 * B, yc + 30 * B, B);
    for (int i = 8; i >= 1; i--) {
      CGFloat f = 1 - i / 10.0, px = h.x - i * 7.5 * B, py = h.y - i * 9 * B + sin(i * 0.5) * 6 * B;
      if (kind == 0) SheetDraw(ctx, base, px, py, B, 0.6 + 0.4 * f, 0.45 * f, nil);
      else {
        CGFloat r = (1.5 + 4.5 * f) * fmax(1, c.scale * 0.8) * B;
        CGContextSetFillColorWithColor(ctx, [c.fill colorWithAlphaComponent:0.85 * f].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(px - r, py - r, 2 * r, 2 * r));
      }
    }
    SheetDraw(ctx, base, h.x, h.y, B, 1, 1, nil);
  }
  // sparks and wave around the click point
  for (int kind = 0; kind < 2; kind++) {
    CGFloat cx = (4.5 + kind) * cell * B, cy = yc;
    CGContextSetFillColorWithColor(ctx, [c.leftColor colorWithAlphaComponent:1].CGColor);
    if (kind == 0) {
      for (int k = 0; k < 8; k++) {
        double a = 2 * M_PI * k / 8 + 0.2 * sin(k * 2.3), d = (15 + 4 * cos(k * 1.7)) * B, r = (1.6 + 0.5 * (k % 3)) * B;
        CGContextFillEllipseInRect(ctx, CGRectMake(cx + d * cos(a) - r, cy + d * sin(a) - r, 2 * r, 2 * r));
      }
    } else {
      CGFloat r = 20 * B;
      CGContextSetFillColorWithColor(ctx, [c.leftColor colorWithAlphaComponent:0.18].CGColor);
      CGContextFillEllipseInRect(ctx, CGRectMake(cx - r, cy - r, 2 * r, 2 * r));
      CGContextSetStrokeColorWithColor(ctx, c.leftColor.CGColor);
      CGContextSetLineWidth(ctx, 3 * B);
      CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - r, cy - r, 2 * r, 2 * r));
    }
    SheetDraw(ctx, base, cx, cy, B, 1, 1, nil);
  }
  // shake to find: the real 3x sprite
  { Conf *b = [Conf read]; b.scale = c.scale * 3; Sprite *sp = SpriteFor(arrow, YES, b, B);
    CGPoint h = SheetHot(sp, 7 * cell * B, yc + 8 * B, B); SheetDraw(ctx, sp, h.x, h.y, B, 1, 1, nil); }
  for (NSUInteger i = 0; i < names.count; i++) SheetLabel(ctx, names[i], (i < 6 ? i + 0.5 : 7) * cell * B, ly, B, YES);

  CGImageRef im = CGBitmapContextCreateImage(ctx);
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:im];
  BOOL ok = [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:out atomically:YES];
  CGImageRelease(im); CGContextRelease(ctx); CGColorSpaceRelease(cs);
  printf("%s\n", ok ? out.UTF8String : "write failed");
  return ok ? 0 : 1;
}

// ---------------------------------------------------------------- overlay

static NSWindow *OverlayWindow(NSRect frame, BOOL showInCaptures) {
  NSWindow *w = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
  w.opaque = NO;
  w.backgroundColor = NSColor.clearColor;
  w.hasShadow = NO;
  w.ignoresMouseEvents = YES;
  w.level = CGWindowLevelForKey(kCGCursorWindowLevelKey);
  w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                         NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
  w.sharingType = showInCaptures ? NSWindowSharingReadOnly : NSWindowSharingNone;
  w.releasedWhenClosed = NO;
  w.animationBehavior = NSWindowAnimationBehaviorNone;
  w.contentView.wantsLayer = YES;
  [w disableCursorRects];
  return w;
}

static NSDictionary *NoActions(void) {
  NSNull *n = NSNull.null;
  return @{ @"position": n, @"bounds": n, @"contents": n, @"frame": n, @"hidden": n, @"path": n, @"transform": n,
            @"anchorPoint": n, @"opacity": n, @"backgroundColor": n, @"cornerRadius": n, @"fillColor": n,
            @"strokeColor": n, @"lineWidth": n };
}

static CGPathRef CirclePath(CGPoint c, CGFloat r) {
  return CGPathCreateWithEllipseInRect(CGRectMake(c.x - r, c.y - r, 2 * r, 2 * r), NULL);
}

// Motion effects. Trails and particles are kept in screen coordinates and drawn in a
// full-screen window under the cursor, so nothing clips them; tilt, jelly, bounce,
// blur and the follower are drawn in the small window that moves with the cursor.
enum { kMaxParts = 320, kHist = 1024 };
enum { kSparkle, kConfetti, kBubble, kSnow, kFire, kSmoke, kGlitter, kWave, kPixel, kRing, kSplat, kStreak };  // the last three: clicks only
typedef struct { CGPoint p, v; double age, life, rot, spin, g, drag, sway, swayF, phase, lw; int kind; BOOL live, palette; } Part;

static int PartKind(NSString *s) {
  NSUInteger i = [@[ @"sparkles", @"confetti", @"bubbles", @"snow", @"fire", @"smoke", @"glitter", @"waves", @"pixels" ] indexOfObject:s ?: @""];
  return i == NSNotFound ? -1 : (int)i;
}

// Spacing along the path (pt) and lifetime (s) of each particle kind.
static void KindBase(int kind, double *gap, double *life) {
  static const double t[][2] = { { 9, 0.55 }, { 12, 0.85 }, { 16, 1.0 }, { 14, 1.8 }, { 6, 0.5 }, { 12, 1.3 }, { 7, 0.9 }, { 24, 0.75 }, { 8, 0.7 } };
  *gap = t[kind][0]; *life = t[kind][1];
}

static double Wrap(double a) { return remainder(a, 2 * M_PI); }

static CGColorRef HueColor(double h) {
  static CGColorRef c[64];
  int i = ((int)floor(h * 64) % 64 + 64) % 64;
  if (!c[i]) c[i] = CGColorRetain([NSColor colorWithHue:i / 64.0 saturation:0.8 brightness:1 alpha:1].CGColor);
  return c[i];
}

static CGColorRef FireColor(double f) {
  static CGColorRef c[10];
  int i = (int)fmin(9, fmax(0, f * 10));
  if (!c[i]) {
    static const double k[][4] = { { 0, 1, 0.95, 0.55 }, { 0.3, 1, 0.7, 0.15 }, { 0.65, 1, 0.35, 0.08 }, { 1, 0.55, 0.08, 0.06 } };
    double x = (i + 0.5) / 10;
    int j = x < k[1][0] ? 0 : x < k[2][0] ? 1 : 2;
    double u = (x - k[j][0]) / (k[j + 1][0] - k[j][0]);
    c[i] = CGColorRetain([NSColor colorWithSRGBRed:k[j][1] + (k[j + 1][1] - k[j][1]) * u green:k[j][2] + (k[j + 1][2] - k[j][2]) * u
                                             blue:k[j][3] + (k[j + 1][3] - k[j][3]) * u alpha:1].CGColor);
  }
  return c[i];
}

static CGPathRef SparklePath(CGFloat ro) {
  CGMutablePathRef p = CGPathCreateMutable();
  CGFloat ri = ro * 0.32;
  for (int i = 0; i < 8; i++) {
    double a = M_PI / 2 + i * M_PI / 4;
    CGFloat r = (i % 2) ? ri : ro;
    if (i == 0) CGPathMoveToPoint(p, NULL, r * cos(a), r * sin(a)); else CGPathAddLineToPoint(p, NULL, r * cos(a), r * sin(a));
  }
  CGPathCloseSubpath(p);
  return p;
}

@interface Skin : NSObject
- (instancetype)initHeadless:(Conf *)c;
- (void)simAt:(NSPoint)m time:(CFTimeInterval)t;
- (void)simClickRight:(BOOL)right count:(NSInteger)count;
- (void)simRelease;
@property (nonatomic, readonly) CALayer *simRoot, *simWorld;
@property (nonatomic, readonly) CGFloat half;
@end

@implementation Skin {
  Conf *_c;
  NSWindow *_win;
  CALayer *_cur;
  CAShapeLayer *_ring, *_pulse;
  Sprite *_sprite;
  NSString *_spriteKey;
  NSCursor *_shown;
  BOOL _hidden, _excluded, _busy, _renderFailed;
  NSUInteger _locks;  // bit 0 screen locked, 1 displays asleep, 2 session inactive, 3 screensaver
  NSPoint _last;
  CGFloat _half, _backing;
  NSScreen *_screen;
  int _seed;
  CFTimeInterval _lastPoll;
  NSMutableArray<NSWindow *> *_pool;
  CGSize _waitSize; CGPoint _waitHot;
  CADisplayLink *_link;
  id _monMove, _monClick;
  CFTimeInterval _lastMove;
  BOOL _ucFront, _away, _slow;  // _away: Universal Control took the pointer to another Mac
  int _hideCalls, _rehideStreak;
  CALayer *_tint, *_tintMask;        // rainbow: animated color masked to the fill
  BOOL _trailShown;
  int _shakeDir, _revHead; CFTimeInterval _rev[6], _lastShake;
  BOOL _big;                         // shake-to-find: drawn 3x
  Sprite *_bigSprite; NSString *_bigKey;
  CFTimeInterval _lastHide, _lastVisCheck;
  // motion effects
  NSWindow *_worldWin;
  CALayer *_worldRoot, *_simRoot, *_simWorld, *_motion, *_follower, *_trailBox, *_segBox, *_dotBox, *_ghostBox, *_partBox;
  CAShapeLayer *_folOut, *_folIn, *_ribbon, *_ribbonCore, *_dash;
  NSMutableArray<CALayer *> *_blurL, *_ghosts, *_dots, *_segs, *_partL;
  int _dotsShown, _segsShown, _ghostsShown;
  Part _pp[kMaxParts];
  int _partNext;
  NSPoint _hp[kHist]; CFTimeInterval _ht[kHist]; int _hHead, _hN;
  CFTimeInterval _now, _tPrev, _worldBusyAt;
  NSPoint _mPrev, _worldOrigin;
  CGPoint _vel, _fol, _folV;
  double _ang, _angV, _cang, _cangV, _str, _strV, _bs, _bsV, _dir, _axis, _spawnAcc, _odo;
  BOOL _motionLive, _partsLive, _isArrow, _headless, _armed, _holdShown;
  CAShapeLayer *_hold;
  double _holdT;
  NSSound *_snd;
  NSString *_lastWhy;
  uint32_t _rng;
}

- (void)setupState {
  _pool = [NSMutableArray array];
  _seed = -1;
  _last = _mPrev = NSMakePoint(NAN, NAN);
  _fol = CGPointMake(NAN, NAN);
  _rng = 0x9E3779B9u;
  _holdT = NAN;
  _blurL = [NSMutableArray array];
  _ghosts = [NSMutableArray array];
  _dots = [NSMutableArray array];
  _segs = [NSMutableArray array];
  _partL = [NSMutableArray array];
}

static CALayer *Child(CALayer *parent, Class cls) {
  CALayer *l = [cls layer];
  l.actions = NoActions();
  [parent addSublayer:l];
  return l;
}

// Cursor window, bottom to top: follower, motion blur copies, highlight ring, the cursor.
- (void)buildCursorLayers:(CALayer *)root {
  _follower = Child(root, CALayer.class);
  _follower.hidden = YES;
  _folOut = (CAShapeLayer *)Child(_follower, CAShapeLayer.class);
  _folIn = (CAShapeLayer *)Child(_follower, CAShapeLayer.class);
  for (int i = 0; i < 4; i++) { CALayer *l = Child(root, CALayer.class); l.hidden = YES; [_blurL addObject:l]; }
  _ring = (CAShapeLayer *)Child(root, CAShapeLayer.class);
  _pulse = (CAShapeLayer *)Child(root, CAShapeLayer.class);
  _pulse.opacity = 0;
  _pulse.fillColor = NSColor.clearColor.CGColor;
  _motion = Child(root, CALayer.class);
  _cur = Child(_motion, CALayer.class);
  _cur.magnificationFilter = kCAFilterLinear;
  _tint = Child(_cur, CALayer.class);
  _tintMask = [CALayer layer];
  _tintMask.actions = NoActions();
  _tint.mask = _tintMask;
  _tint.hidden = YES;
}

// World (full screen): trail parts inside one box (it carries the neon glow), particles on top.
- (void)buildWorldLayers:(CALayer *)root {
  _worldRoot = root;
  _trailBox = Child(root, CALayer.class);
  _segBox = Child(_trailBox, CALayer.class);
  _ribbon = (CAShapeLayer *)Child(_trailBox, CAShapeLayer.class);
  _dash = (CAShapeLayer *)Child(_trailBox, CAShapeLayer.class);
  _dash.fillColor = NULL;
  _dash.lineCap = kCALineCapRound;
  _dash.lineJoin = kCALineJoinRound;
  _dotBox = Child(_trailBox, CALayer.class);
  _ghostBox = Child(_trailBox, CALayer.class);
  _ribbonCore = (CAShapeLayer *)Child(_trailBox, CAShapeLayer.class);
  for (CALayer *l in @[ _ribbon, _dash, _ribbonCore ]) l.hidden = YES;
  for (int i = 0; i < 14; i++) { CALayer *l = Child(_ghostBox, CALayer.class); l.hidden = YES; [_ghosts addObject:l]; }
  _partBox = Child(root, CALayer.class);
  _hold = (CAShapeLayer *)Child(root, CAShapeLayer.class);
  _hold.fillColor = NULL;
  _hold.lineCap = kCALineCapRound;
  _hold.hidden = YES;
}

- (instancetype)init {
  self = [super init];
  [self setupState];
  _c = [Conf read];
  [self readWaitCursor];
  _win = OverlayWindow(NSMakeRect(0, 0, 200, 200), _c.showInCaptures);
  [self buildCursorLayers:_win.contentView.layer];
  NSRect sf = NSScreen.mainScreen.frame;
  _worldWin = OverlayWindow(sf, _c.showInCaptures);
  _worldWin.level = CGWindowLevelForKey(kCGCursorWindowLevelKey) - 1;
  _worldOrigin = sf.origin;
  [self buildWorldLayers:_worldWin.contentView.layer];
  [_win orderFrontRegardless];

  __weak Skin *ws = self;
  _monMove = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged
                                                    handler:^(NSEvent *e) { [ws follow]; }];
  _monClick = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskLeftMouseUp
                                                     handler:^(NSEvent *e) { [ws clicked:e]; }];

  NSNotificationCenter *wc = NSWorkspace.sharedWorkspace.notificationCenter;
  [wc addObserver:self selector:@selector(appChanged:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
  [wc addObserver:self selector:@selector(applySharing) name:NSWorkspaceDidLaunchApplicationNotification object:nil];
  [wc addObserver:self selector:@selector(applySharing) name:NSWorkspaceDidTerminateApplicationNotification object:nil];
  [wc addObserver:self selector:@selector(lockEvent:) name:NSWorkspaceScreensDidSleepNotification object:nil];
  [wc addObserver:self selector:@selector(lockEvent:) name:NSWorkspaceScreensDidWakeNotification object:nil];
  [wc addObserver:self selector:@selector(lockEvent:) name:NSWorkspaceSessionDidResignActiveNotification object:nil];
  [wc addObserver:self selector:@selector(lockEvent:) name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
  NSDistributedNotificationCenter *dc = NSDistributedNotificationCenter.defaultCenter;
  for (NSString *n in @[ @"com.apple.screenIsLocked", @"com.apple.screenIsUnlocked", @"com.apple.screensaver.didstart", @"com.apple.screensaver.didstop" ])
    [dc addObserver:self selector:@selector(lockEvent:) name:n object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(screensChanged:) name:NSApplicationDidChangeScreenParametersNotification object:nil];

  [self appChanged:nil];
  [self reload];
  _link = [_win.contentView displayLinkWithTarget:self selector:@selector(tick:)];
  [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  return self;
}

// Offscreen copy for previews: no windows, no event monitors, never touches the system cursor.
- (instancetype)initHeadless:(Conf *)c {
  self = [super init];
  [self setupState];
  _headless = YES;
  _c = c;
  _backing = 2;
  _simRoot = [CALayer layer];
  _simWorld = [CALayer layer];
  [self buildCursorLayers:_simRoot];
  [self buildWorldLayers:_simWorld];
  _sprite = SpriteFor(NSCursor.arrowCursor, YES, c, _backing);
  _isArrow = YES;
  _spriteKey = @"sim";
  [self layout];
  _simRoot.bounds = CGRectMake(0, 0, 2 * _half, 2 * _half);
  return self;
}

- (void)simAt:(NSPoint)m time:(CFTimeInterval)t {
  _now = t;
  if (!isnan(_last.x) && (m.x != _last.x || m.y != _last.y)) _lastMove = t;
  _last = m;
  [self updateMotion];
  [self updateTrail];
}

- (void)readWaitCursor {
  CopyImagesFn cp = (CopyImagesFn)dlsym(RTLD_DEFAULT, "CGSCopyRegisteredCursorImages");
  if (!cp || !pMainConn) return;
  NSUInteger fc = 0; CGFloat fd = 0; CFArrayRef arr = NULL;
  if (cp(pMainConn(), "com.apple.coregraphics.Wait", &_waitSize, &_waitHot, &fc, &fd, &arr) == kCGErrorSuccess && arr) CFRelease(arr);
}

// Visible in screenshots and recordings: on request, or while a recorder (OBS) runs,
// because the hidden system cursor would leave the stream without any cursor.
- (BOOL)captureVisible {
  if (_c.showInCaptures) return YES;
  for (NSRunningApplication *a in NSWorkspace.sharedWorkspace.runningApplications)
    if (a.bundleIdentifier && [_c.captureApps containsObject:a.bundleIdentifier]) return YES;
  return NO;
}

- (void)applySharing {
  NSWindowSharingType t = [self captureVisible] ? NSWindowSharingReadOnly : NSWindowSharingNone;
  _win.sharingType = t;
  _worldWin.sharingType = t;
  for (NSWindow *w in _pool) w.sharingType = t;
}

- (void)reload {
  _c = [Conf read];
  [self applySharing];
  _spriteKey = nil;
  [self restyleRing];
  [self refreshCursor:YES];
  [self applyVisibility];
}

- (void)restyleRing {
  _ring.strokeColor = _c.ringColor.CGColor;
  _ring.fillColor = [_c.ringColor colorWithAlphaComponent:0.14].CGColor;
  _ring.lineWidth = _c.ringWidth;
  _pulse.strokeColor = _c.ringColor.CGColor;
  _pulse.lineWidth = fmax(3, _c.ringWidth);
}

- (BOOL)isExcludedApp:(NSRunningApplication *)app {
  if (!app) return NO;
  NSString *hay = [[NSString stringWithFormat:@"%@ %@ %@", app.bundleIdentifier ?: @"", app.localizedName ?: @"", app.executableURL.lastPathComponent ?: @""] lowercaseString];
  for (NSString *t in _c.exclude) if (t.length && [hay containsString:t.lowercaseString]) return YES;
  return NO;
}

- (void)appChanged:(NSNotification *)n {
  NSRunningApplication *app = n ? n.userInfo[NSWorkspaceApplicationKey] : NSWorkspace.sharedWorkspace.frontmostApplication;
  _excluded = [self isExcludedApp:app];
  _ucFront = [app.bundleIdentifier isEqualToString:@"com.apple.universalcontrol"];
  [self updateAway];
  [self applyVisibility];
}

- (void)lockEvent:(NSNotification *)n {
  NSDictionary *m = @{
    @"com.apple.screenIsLocked": @[ @0, @YES ], @"com.apple.screenIsUnlocked": @[ @0, @NO ],
    NSWorkspaceScreensDidSleepNotification: @[ @1, @YES ], NSWorkspaceScreensDidWakeNotification: @[ @1, @NO ],
    NSWorkspaceSessionDidResignActiveNotification: @[ @2, @YES ], NSWorkspaceSessionDidBecomeActiveNotification: @[ @2, @NO ],
    @"com.apple.screensaver.didstart": @[ @3, @YES ], @"com.apple.screensaver.didstop": @[ @3, @NO ],
  };
  NSArray *v = m[n.name];
  if (!v) return;
  NSUInteger bit = 1u << [v[0] unsignedIntegerValue];
  if ([v[1] boolValue]) _locks |= bit; else _locks &= ~bit;
  [self applyVisibility];
}
- (void)screensChanged:(NSNotification *)n { _spriteKey = nil; _screen = nil; [self refreshCursor:YES]; }

- (BOOL)ownCursor { return _c.skin && _locks == 0 && !_excluded && !_busy && !_renderFailed && _sprite != nil && !_sprite.empty; }

// Hide calls are counted because the watchdog may hide again after someone else
// (Universal Control) showed the cursor; showing must undo every one of them.
- (void)hideSystem {
  CGDisplayHideCursor(kCGNullDirectDisplay);
  _hideCalls++;
  _hidden = YES;
  _lastHide = CACurrentMediaTime();
}

- (void)showSystem {
  for (; _hideCalls > 0; _hideCalls--) CGDisplayShowCursor(kCGNullDirectDisplay);
  _hidden = NO;
}

- (void)applyVisibility {
  if (_headless) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _cur.hidden = _sprite.empty;
    _ring.hidden = YES;
    [CATransaction commit];
    return;
  }
  BOOL own = [self ownCursor];
  if (own && !_hidden) [self hideSystem];
  if (!own && _hidden) [self showSystem];
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  _cur.hidden = !own || _sprite.empty || _away;
  [self journalVisibility:own];
  _ring.hidden = !_c.ring || (_locks != 0) || _excluded || _away;
  [CATransaction commit];
  BOOL needWin = !(_locks != 0) && !_excluded && (own || _c.ring || _c.screenFlash || _c.ripples);
  if (needWin && !_win.isVisible) [_win orderFrontRegardless];
  if (!needWin && _win.isVisible) [_win orderOut:nil];
  if (!needWin && _worldWin.isVisible) [_worldWin orderOut:nil];
}

// Appends a line to cursor/visibility.log whenever the cursor we draw appears or disappears,
// with the reason and the topmost window under the pointer, to find cases where none shows.
- (void)journalVisibility:(BOOL)own {
  if (!_c.skin) return;
  NSString *why = own && !_away ? @"shown" : [NSString stringWithFormat:@"hidden(%@%@%@%@%@%@)", _away ? @"away " : @"", _excluded ? @"excluded " : @"",
                  _busy ? @"busy " : @"", _renderFailed ? @"renderFailed " : @"", _sprite.empty ? @"emptySprite " : @"", _locks ? @"locked" : @""];
  if ([why isEqualToString:_lastWhy]) return;
  _lastWhy = why;
  NSString *top = @"?";
  NSArray *wins = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
  CGFloat H = NSScreen.screens.firstObject.frame.size.height;
  NSPoint m = NSEvent.mouseLocation;
  CGPoint q = CGPointMake(m.x, H - m.y);
  for (NSDictionary *w in wins) {
    CGRect r;
    if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r) || !CGRectContainsPoint(r, q)) continue;
    if ([w[(id)kCGWindowOwnerPID] intValue] == getpid()) continue;
    top = [NSString stringWithFormat:@"%@ layer=%@", w[(id)kCGWindowOwnerName], w[(id)kCGWindowLayer]];
    break;
  }
  NSString *line = [NSString stringWithFormat:@"%@ %@ front=%@ top=%@ systemHidden=%d\n", [NSDate date], why,
                    NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier, top, _hidden];
  NSString *path = [Dir() stringByAppendingPathComponent:@"visibility.log"];
  NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
  if (!fh) { [line writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]; return; }
  if (fh.seekToEndOfFile > 512 * 1024) { [fh truncateFileAtOffset:0]; }
  [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
  [fh closeFile];
}

- (void)restoreSystemCursor {
  if (_hidden) [self showSystem];
}

- (void)refreshCursor:(BOOL)force {
  int seed = pCursorSeed ? pCursorSeed() : 0;
  CFTimeInterval now = CACurrentMediaTime();
  if (!force) {
    if (pCursorSeed && seed == _seed) return;
    if (!pCursorSeed && now - _lastPoll < 0.06) return;
  }
  _seed = seed; _lastPoll = now;

  NSCursor *cur = NSCursor.currentSystemCursor;
  if (!cur) return;
  NSScreen *scr = _screen ?: NSScreen.mainScreen;
  CGFloat backing = scr.backingScaleFactor ?: 2;
  CGSize sz = cur.image.size;
  NSPoint hot = cur.hotSpot;

  BOOL busy = _waitSize.width > 0 && fabs(sz.width - _waitSize.width) < 0.5 && fabs(sz.height - _waitSize.height) < 0.5 &&
              fabs(hot.x - _waitHot.x) < 0.5 && fabs(hot.y - _waitHot.y) < 0.5;
  if (busy != _busy) { _busy = busy; [self applyVisibility]; }
  if (busy) return;

  BOOL isArrow = IsArrow(cur);
  _isArrow = isArrow;
  NSString *shape = isArrow ? _c.shape : @"system";
  NSString *key = [NSString stringWithFormat:@"%@|%.0fx%.0f|%.1f,%.1f|%llu|%.1f", shape, sz.width, sz.height, hot.x, hot.y, CursorHash(cur), backing];
  if ([key isEqualToString:_spriteKey]) return;
  _spriteKey = key;
  _backing = backing;

  Sprite *sp = SpriteFor(cur, isArrow, _c, backing);
  _renderFailed = (sp == nil);
  _sprite = sp;
  _big = NO;
  [self layout];
}

- (BOOL)trailOn { return [@[ @"ghost", @"comet", @"ribbon", @"neon", @"dashes" ] containsObject:_c.trail]; }
- (BOOL)partsOn { return PartKind(_c.motionFx) >= 0; }
- (BOOL)motionOn { return ![_c.turn isEqualToString:@"off"] || _c.jelly || _c.bounce || _c.blur || _c.follower || [self partsOn]; }

- (void)showSprite:(Sprite *)sp {
  _cur.contents = sp.image;
  _cur.contentsScale = _backing;
  _cur.bounds = CGRectMake(0, 0, sp.size.width, sp.size.height);
  _cur.anchorPoint = CGPointMake(sp.hot.x / sp.size.width, (sp.size.height - sp.hot.y) / sp.size.height);
  _cur.position = CGPointZero;
  _tint.frame = _cur.bounds;
  _tintMask.frame = _tint.bounds;
  _tintMask.contents = sp.fillMask;
  _tintMask.contentsScale = _backing;
  // Which way the arrow points: from the middle of the sprite to the hotspot (compass).
  _axis = atan2(sp.size.height / 2 - sp.hot.y, sp.hot.x - sp.size.width / 2);
}

- (void)layout {
  Sprite *sp = _big ? _bigSprite : _sprite;
  CGFloat ext = 0;
  if (sp && !sp.empty) ext = fmax(fmax(sp.hot.x, sp.size.width - sp.hot.x), fmax(sp.hot.y, sp.size.height - sp.hot.y));
  // The window follows the cursor: room for the sprite swinging around its hotspot and for what trails it closely.
  CGFloat k = fmax(1, _c.scale * 0.8);
  CGFloat grow = _big ? 1 : _c.jelly ? 1.9 : (![_c.turn isEqualToString:@"off"] || _c.bounce) ? 1.45 : 1;
  CGFloat need = fmax(_c.ringRadius + _c.ringWidth, 64);
  if (_c.follower) need = fmax(need, 16 * k + 80);
  if (_c.blur && !_big) need = fmax(need, ext + 46);
  CGFloat half = ceil(fmax(ext * grow, need) + 4);
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  if (half != _half) {
    _half = half;
    NSPoint m = NSEvent.mouseLocation;
    [_win setFrame:NSMakeRect(m.x - half, m.y - half, 2 * half, 2 * half) display:NO];
  }
  CGPoint center = CGPointMake(_half, _half);
  CGPathRef rp = CirclePath(center, _c.ringRadius);
  _ring.path = rp; CGPathRelease(rp);
  _ring.frame = CGRectMake(0, 0, 2 * _half, 2 * _half);
  _pulse.frame = _ring.frame;
  _motion.position = center;
  if (sp && !sp.empty) {
    if (!_big) { [_cur removeAnimationForKey:@"big"]; _cur.transform = CATransform3DIdentity; }
    [self showSprite:sp];
  }
  [self restyleMotion];
  [CATransaction commit];
  [self applyRainbow];
  [self applyVisibility];
}

- (void)applyRainbow {
  Sprite *sp = _big ? _bigSprite : _sprite;
  BOOL on = _c.rainbow && sp.fillMask != nil;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  _tint.hidden = !on;
  [CATransaction commit];
  if (!on) { [_tint removeAnimationForKey:@"hue"]; return; }
  if ([_tint animationForKey:@"hue"]) return;
  CGFloat h0 = [[_c.fill colorUsingColorSpace:NSColorSpace.sRGBColorSpace] hueComponent];
  NSMutableArray *v = [NSMutableArray array];
  for (int i = 0; i <= 12; i++)
    [v addObject:(__bridge id)[NSColor colorWithHue:fmod(h0 + i / 12.0, 1) saturation:0.85 brightness:1 alpha:1].CGColor];
  CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"backgroundColor"];
  a.values = v;
  a.duration = 4;
  a.repeatCount = HUGE_VALF;
  [_tint addAnimation:a forKey:@"hue"];
}

// Shake to find: draw a crisp 3x sprite and grow into it.
- (void)setBig:(BOOL)big {
  if (big == _big || !_sprite || _sprite.empty) return;
  if (big) {
    if (![_bigKey isEqualToString:_spriteKey]) {
      NSCursor *cur = NSCursor.currentSystemCursor;
      Conf *c3 = [Conf read];
      c3.scale = _c.scale * 3;
      _bigSprite = cur ? SpriteFor(cur, IsArrow(cur), c3, _backing) : nil;
      _bigKey = _spriteKey;
    }
    if (!_bigSprite || _bigSprite.empty) return;
    _big = YES;
    [self layout];
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    a.fromValue = @(1.0 / 3); a.toValue = @1;
    a.duration = 0.18;
    a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [_cur addAnimation:a forKey:@"big"];
    return;
  }
  _big = NO;
  [CATransaction begin];
  [CATransaction setCompletionBlock:^{ if (!self->_big) [self layout]; }];
  CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
  a.fromValue = @1; a.toValue = @(1.0 / 3);
  a.duration = 0.2;
  a.fillMode = kCAFillModeForwards;
  a.removedOnCompletion = NO;
  a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
  [_cur addAnimation:a forKey:@"big"];
  [CATransaction commit];
}

// "Find the cursor" hotkey: the same growth as a shake.
- (void)findBig {
  if (![self ownCursor] || _cur.hidden) return;
  _lastShake = CACurrentMediaTime();
  [self setBig:YES];
}

- (void)detectShake:(NSPoint)m {
  if (!_c.shakeFind || isnan(_last.x)) return;
  CGFloat dx = m.x - _last.x;
  if (fabs(dx) < 4) return;
  CFTimeInterval now = CACurrentMediaTime();
  int dir = dx > 0 ? 1 : -1;
  if (dir != _shakeDir) { _shakeDir = dir; _revHead = (_revHead + 1) % 6; _rev[_revHead] = now; }
  int n = 0;
  for (int i = 0; i < 6; i++) if (now - _rev[i] < 0.75) n++;
  if (n >= 4) { _lastShake = now; [self setBig:YES]; }
}

// ---- history of the pointer, for trails

- (void)pushHistory {
  _hHead = (_hHead + 1) % kHist;
  _hp[_hHead] = _last;
  _ht[_hHead] = _now;
  if (_hN < kHist) _hN++;
}

- (NSPoint)historyAt:(CFTimeInterval)t {
  NSPoint p = _hp[_hHead];
  for (int k = 0; k < _hN - 1; k++) {
    int i = (_hHead - k + kHist) % kHist, j = (i + kHist - 1) % kHist;
    if (_ht[j] <= t) {
      CFTimeInterval span = _ht[i] - _ht[j];
      CGFloat f = span > 0 ? fmin(1, fmax(0, (t - _ht[j]) / span)) : 1;
      return NSMakePoint(_hp[j].x + (_hp[i].x - _hp[j].x) * f, _hp[j].y + (_hp[i].y - _hp[j].y) * f);
    }
    p = _hp[j];
  }
  return p;
}

// Points along the last trailSec seconds of the path, newest first, at least `step`
// apart (wider when the path is too long for `maxN`); ages in seconds.
- (int)trailPts:(CGPoint *)pts ages:(double *)ages max:(int)maxN step:(CGFloat)step {
  if (_hN == 0 || maxN < 3) return 0;
  double sec = _c.trailSec, len = 0;
  for (int k = 1; k < _hN; k++) {
    int j = (_hHead - k + kHist) % kHist, i = (j + 1) % kHist;
    if (_now - _ht[i] > sec) break;
    len += hypot(_hp[i].x - _hp[j].x, _hp[i].y - _hp[j].y);
  }
  step = fmax(step, len / (maxN - 2));
  int n = 0;
  CGPoint last = _hp[_hHead];
  pts[n] = last; ages[n] = 0; n++;
  for (int k = 1; k < _hN && n < maxN; k++) {
    int j = (_hHead - k + kHist) % kHist, i = (j + 1) % kHist;
    double age = _now - _ht[j];
    if (age > sec) {  // cut exactly at trailSec
      double ai = _now - _ht[i], f = (sec - ai) / fmax(1e-6, age - ai);
      CGPoint c = CGPointMake(_hp[i].x + (_hp[j].x - _hp[i].x) * f, _hp[i].y + (_hp[j].y - _hp[i].y) * f);
      if (hypot(c.x - last.x, c.y - last.y) > 0.5) { pts[n] = c; ages[n] = sec; n++; }
      break;
    }
    if (hypot(_hp[j].x - last.x, _hp[j].y - last.y) >= step) { last = _hp[j]; pts[n] = last; ages[n] = age; n++; }
  }
  return n;
}

- (CGPoint)toWorld:(CGPoint)p { return CGPointMake(p.x - _worldOrigin.x, p.y - _worldOrigin.y); }

- (CALayer *)pooled:(NSMutableArray<CALayer *> *)pool at:(int)i parent:(CALayer *)parent shape:(BOOL)shape {
  while ((int)pool.count <= i) {
    CALayer *l = Child(parent, shape ? CAShapeLayer.class : CALayer.class);
    l.hidden = YES;
    [pool addObject:l];
  }
  return pool[i];
}

- (NSColor *)bodyColor { return _c.fill.alphaComponent < 0.2 ? _c.outline : _c.fill; }
- (BOOL)trailRainbow { return [_c.trailColor isEqualToString:@"rainbow"]; }
- (NSColor *)trailColor {
  if ([_c.trailColor isEqualToString:@"fill"] || [self trailRainbow]) return [self bodyColor];
  return HexColor(_c.trailColor, [self bodyColor]);
}
- (CGColorRef)trailHue:(double)age { return HueColor(_now * 0.3 + age / _c.trailSec * 0.85); }

- (void)hideTrail {
  _ribbon.hidden = _ribbonCore.hidden = _dash.hidden = YES;
  for (int i = 0; i < _segsShown; i++) _segs[i].hidden = YES;
  for (int i = 0; i < _dotsShown; i++) _dots[i].hidden = YES;
  for (int i = 0; i < _ghostsShown; i++) _ghosts[i].hidden = YES;
  _segsShown = _dotsShown = _ghostsShown = 0;
  _trailShown = NO;
}

- (BOOL)drawGhosts {
  double sec = _c.trailSec;
  int n = (int)fmin(_ghosts.count, fmax(4, round(sec / 0.045)));
  int m = 0;
  for (int i = 0; i < n; i++) {
    double a = sec * (i + 1) / (n + 1), f = 1 - a / sec;
    NSPoint p = [self historyAt:_now - a];
    if (hypot(p.x - _last.x, p.y - _last.y) < 3) continue;
    CALayer *l = _ghosts[m++];
    l.position = [self toWorld:p];
    l.opacity = 0.5 * f;
    l.transform = CATransform3DMakeScale(0.6 + 0.4 * f, 0.6 + 0.4 * f, 1);
    l.hidden = NO;
  }
  for (int i = m; i < _ghostsShown; i++) _ghosts[i].hidden = YES;
  _ghostsShown = m;
  return m > 0;
}

- (BOOL)drawComet:(CGPoint *)pts ages:(double *)ages n:(int)n {
  CGFloat k = fmax(1, _c.scale * 0.8) * _c.trailWidth;
  BOOL rb = [self trailRainbow];
  CGColorRef col = [self trailColor].CGColor;
  int m = 0;
  for (int i = 1; i < n; i++) {  // the head sits under the cursor
    double f = 1 - ages[i] / _c.trailSec;
    if (f <= 0.02) continue;
    CGFloat r = (1.3 + 3.7 * f) * k;
    CALayer *d = [self pooled:_dots at:m++ parent:_dotBox shape:NO];
    d.bounds = CGRectMake(0, 0, 2 * r, 2 * r);
    d.cornerRadius = r;
    d.position = [self toWorld:pts[i]];
    d.backgroundColor = rb ? [self trailHue:ages[i]] : col;
    d.opacity = 0.85 * f;
    d.hidden = NO;
  }
  for (int i = m; i < _dotsShown; i++) _dots[i].hidden = YES;
  _dotsShown = m;
  return m > 0;
}

- (BOOL)drawDashes:(CGPoint *)pts n:(int)n {
  CGMutablePathRef path = CGPathCreateMutable();
  for (int i = 0; i < n; i++) {
    CGPoint w = [self toWorld:pts[i]];
    if (i == 0) CGPathMoveToPoint(path, NULL, w.x, w.y); else CGPathAddLineToPoint(path, NULL, w.x, w.y);
  }
  _dash.path = path;
  CGPathRelease(path);
  // Keep the dashes fixed on the screen while the path grows from the head.
  CGFloat period = 13 * fmax(1, _c.scale * 0.8) * _c.trailWidth;
  _dash.lineDashPhase = period - fmod(_odo, period);
  if ([self trailRainbow]) _dash.strokeColor = [self trailHue:0];
  _dash.hidden = NO;
  return YES;
}

static void AddPolygon(CGMutablePathRef path, CGPoint *L, CGPoint *R, int n) {
  CGPathAddLines(path, NULL, L, n);
  for (int i = n - 1; i >= 0; i--) CGPathAddLineToPoint(path, NULL, R[i].x, R[i].y);
  CGPathCloseSubpath(path);
}

// A band along the path that thins out with age; neon is a thin band with a glow and a white-hot core.
- (BOOL)drawRibbon:(CGPoint *)pts ages:(double *)ages n:(int)n neon:(BOOL)neon {
  if (n < 3) return NO;
  enum { M = 200 };
  CGPoint P[M], L[M], R[M], Lc[M], Rc[M];
  n = MIN(n, M);
  CGFloat k = fmax(1, _c.scale * 0.8) * _c.trailWidth, W = (neon ? 1.7 : 3.2) * k;
  for (int i = 0; i < n; i++) P[i] = [self toWorld:pts[i]];
  for (int i = 0; i < n; i++) {
    CGPoint a = P[i > 0 ? i - 1 : 0], b = P[i < n - 1 ? i + 1 : n - 1];
    CGFloat tx = b.x - a.x, ty = b.y - a.y, len = fmax(1e-3, hypot(tx, ty));
    CGFloat nx = -ty / len, ny = tx / len, w = W * pow(fmax(0, 1 - ages[i] / _c.trailSec), 0.7);
    L[i] = CGPointMake(P[i].x + nx * w, P[i].y + ny * w);
    R[i] = CGPointMake(P[i].x - nx * w, P[i].y - ny * w);
    Lc[i] = CGPointMake(P[i].x + nx * w * 0.4, P[i].y + ny * w * 0.4);
    Rc[i] = CGPointMake(P[i].x - nx * w * 0.4, P[i].y - ny * w * 0.4);
  }
  if (![self trailRainbow]) {
    CGMutablePathRef path = CGPathCreateMutable();
    AddPolygon(path, L, R, n);
    _ribbon.path = path;
    CGPathRelease(path);
    _ribbon.hidden = NO;
    for (int i = 0; i < _segsShown; i++) _segs[i].hidden = YES;
    _segsShown = 0;
  } else {  // one opaque quad per step, each its own hue; quads overlap a little so no seams show
    _ribbon.hidden = YES;
    int m = 0;
    for (int i = 0; i < n - 1; i++) {
      CGFloat dx = P[i + 1].x - P[i].x, dy = P[i + 1].y - P[i].y, d = fmax(1e-3, hypot(dx, dy));
      CGFloat ex = dx / d * 0.7, ey = dy / d * 0.7;
      CGPoint q[4] = { L[i], CGPointMake(L[i + 1].x + ex, L[i + 1].y + ey), CGPointMake(R[i + 1].x + ex, R[i + 1].y + ey), R[i] };
      CGMutablePathRef path = CGPathCreateMutable();
      CGPathAddLines(path, NULL, q, 4);
      CGPathCloseSubpath(path);
      CAShapeLayer *l = (CAShapeLayer *)[self pooled:_segs at:m++ parent:_segBox shape:YES];
      l.path = path;
      CGPathRelease(path);
      l.fillColor = [self trailHue:ages[i]];
      l.hidden = NO;
    }
    for (int i = m; i < _segsShown; i++) _segs[i].hidden = YES;
    _segsShown = m;
  }
  if (neon) {
    CGMutablePathRef core = CGPathCreateMutable();
    AddPolygon(core, Lc, Rc, n);
    _ribbonCore.path = core;
    CGPathRelease(core);
    _ribbonCore.hidden = NO;
  } else {
    _ribbonCore.hidden = YES;
  }
  return YES;
}

- (BOOL)drawTrail {
  NSString *t = _c.trail;
  if ([t isEqualToString:@"ghost"]) return [self drawGhosts];
  enum { M = 200 };
  CGPoint pts[M]; double ages[M];
  BOOL comet = [t isEqualToString:@"comet"];
  CGFloat k = fmax(1, _c.scale * 0.8) * _c.trailWidth;
  int n = [self trailPts:pts ages:ages max:(comet ? 140 : M) step:(comet ? 5 * k : 2)];
  if (n < 2) return NO;
  if (comet) return [self drawComet:pts ages:ages n:n];
  if ([t isEqualToString:@"dashes"]) return [self drawDashes:pts n:n];
  return [self drawRibbon:pts ages:ages n:n neon:[t isEqualToString:@"neon"]];
}

- (void)updateTrail {
  BOOL on = [self trailOn] && !_cur.hidden && !isnan(_last.x);
  if (on) [self pushHistory]; else _hN = 0;
  if (!on && !_trailShown) return;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  BOOL any = on && [self drawTrail];
  if (!any) [self hideTrail];
  [CATransaction commit];
  _trailShown = any;
}

// ---- the cursor itself: tilt, compass, jelly, bounce, blur, follower

- (void)restyleMotion {
  CGFloat k = fmax(1, _c.scale * 0.8);
  CGPathRef fp = CirclePath(CGPointZero, 13 * k);
  _folOut.path = fp; _folIn.path = fp;
  CGPathRelease(fp);
  _folOut.fillColor = _folIn.fillColor = NULL;
  _folOut.strokeColor = [_c.outline colorWithAlphaComponent:0.6].CGColor;
  _folOut.lineWidth = 4.6;
  _folIn.strokeColor = [[self bodyColor] colorWithAlphaComponent:0.95].CGColor;
  _folIn.lineWidth = 2.2;
  // copies of the cursor: ghosts in the world, motion blur next to the cursor
  Sprite *sp = _sprite;
  if (sp && !sp.empty) {
    for (CALayer *l in [_blurL arrayByAddingObjectsFromArray:_ghosts]) {
      l.contents = sp.image;
      l.contentsScale = _backing;
      l.bounds = CGRectMake(0, 0, sp.size.width, sp.size.height);
      l.anchorPoint = CGPointMake(sp.hot.x / sp.size.width, (sp.size.height - sp.hot.y) / sp.size.height);
    }
  }
  NSColor *tc = [self trailColor];
  CGFloat tw = k * _c.trailWidth;
  _ribbon.fillColor = [tc colorWithAlphaComponent:0.85 * tc.alphaComponent].CGColor;
  _ribbonCore.fillColor = ([tc blendedColorWithFraction:0.75 ofColor:NSColor.whiteColor] ?: NSColor.whiteColor).CGColor;
  _dash.strokeColor = tc.CGColor;
  _dash.lineWidth = 2.2 * tw;
  _dash.lineDashPattern = @[ @(7 * tw), @(6 * tw) ];
  BOOL neon = [_c.trail isEqualToString:@"neon"];
  _trailBox.shadowOpacity = neon ? 1 : 0;
  _trailBox.shadowRadius = 4 * tw;
  _trailBox.shadowOffset = CGSizeZero;
  _trailBox.shadowColor = ([self trailRainbow] ? NSColor.whiteColor : tc).CGColor;
  [self hideTrail];
  if (!_c.follower) { _follower.hidden = YES; _fol = CGPointMake(NAN, NAN); }
  if (![_c.turn isEqualToString:@"tilt"]) _ang = _angV = 0;
  if (![_c.turn isEqualToString:@"compass"]) _cang = _cangV = 0;
  if (!_c.jelly) _str = _strV = 0;
  if (!_c.bounce) _bs = _bsV = 0;
  if (!_c.blur) for (CALayer *l in _blurL) l.hidden = YES;
  if (![self partsOn]) [self killParts];
  [self applyMotionTransform];
}

- (void)applyMotionTransform {
  CATransform3D t = CATransform3DIdentity;
  if (!_big) {
    if (_bs != 0) t = CATransform3DMakeScale(1 + _bs, 1 + _bs, 1);
    double rot = _ang + _cang;
    if (rot != 0) t = CATransform3DConcat(t, CATransform3DMakeRotation(rot, 0, 0, 1));
    if (_str != 0) {
      // Stretch along the direction of travel, squeeze across it.
      CATransform3D j = CATransform3DConcat(CATransform3DMakeRotation(-_dir, 0, 0, 1), CATransform3DMakeScale(1 + _str, 1 - 0.5 * _str, 1));
      t = CATransform3DConcat(t, CATransform3DConcat(j, CATransform3DMakeRotation(_dir, 0, 0, 1)));
    }
  }
  _motion.transform = t;
}

- (void)killParts {
  for (NSUInteger i = 0; i < _partL.count; i++) { _pp[i].live = NO; _partL[i].hidden = YES; }
  _holdT = NAN; _holdShown = NO; _hold.hidden = YES;
  _spawnAcc = 0;
  _partsLive = NO;
}

- (void)stopMotion {
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  _ang = _angV = _cang = _cangV = _str = _strV = _bs = _bsV = 0;
  _vel = CGPointZero;
  _armed = NO;
  _fol = CGPointMake(NAN, NAN);
  _follower.hidden = YES;
  for (CALayer *l in _blurL) l.hidden = YES;
  [self killParts];
  [self applyMotionTransform];
  [CATransaction commit];
  _motionLive = NO;
}

- (double)rnd {
  _rng = _rng * 1664525u + 1013904223u;
  return (_rng >> 8) / 16777216.0;
}

- (NSColor *)partColor:(int)kind {
  NSString *pc = _c.partColor;
  NSColor *body = [self bodyColor];
  NSColor *hue = [NSColor colorWithHue:[self rnd] saturation:0.75 brightness:1 alpha:1];
  if ([pc isEqualToString:@"fill"]) return body;
  if ([pc isEqualToString:@"rainbow"]) return hue;
  if (![pc isEqualToString:@"auto"]) return HexColor(pc, body);
  switch (kind) {
    case kConfetti: return hue;
    case kSnow: return [NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:0.95];
    case kSmoke: return [NSColor colorWithSRGBRed:0.72 green:0.72 blue:0.74 alpha:1];
    case kFire: return nil;  // palette over the lifetime
    case kSparkle: case kGlitter: case kPixel:
      if (_c.rainbow) return hue;
      return [body blendedColorWithFraction:0.15 + 0.6 * [self rnd] ofColor:NSColor.whiteColor] ?: body;
    default: return body;
  }
}

- (CAShapeLayer *)newPart:(Part **)out {
  int i = _partNext;
  _partNext = (_partNext + 1) % kMaxParts;
  CAShapeLayer *l = (CAShapeLayer *)[self pooled:_partL at:i parent:_partBox shape:YES];
  l.lineWidth = 0;
  l.strokeColor = NULL;
  l.hidden = YES;
  *out = &_pp[i];
  return l;
}

- (void)spawn:(int)kind at:(NSPoint)p {
  Part *q;
  CAShapeLayer *l = [self newPart:&q];
  CGFloat k = fmax(1, _c.scale * 0.8) * _c.partSize;
  double gap, base;
  KindBase(kind, &gap, &base);
  double life = (_c.partSec > 0 ? _c.partSec : base) * (0.85 + 0.3 * [self rnd]);
  double r = fmin(1, base / life);  // longer life: slower, so they linger near the path instead of flying off
  *q = (Part){ .p = p, .kind = kind, .live = YES, .life = life, .rot = [self rnd] * 2 * M_PI, .phase = [self rnd] * 2 * M_PI };
  NSColor *col = [self partColor:kind];
  q->palette = col == nil;
  double R1 = [self rnd] - 0.5, R2 = [self rnd] - 0.5;
  CGPathRef path;
  l.lineWidth = 0;
  l.strokeColor = NULL;
  l.fillColor = col.CGColor;
  switch (kind) {
    case kSparkle:
      path = SparklePath((4 + 3 * [self rnd]) * k);
      q->v = CGPointMake(R1 * 80 - 0.12 * _vel.x, R2 * 80 - 0.12 * _vel.y); q->g = -260; q->drag = 2.5; q->spin = ([self rnd] - 0.5) * 12;
      break;
    case kConfetti: {
      CGFloat w = (2.6 + 1.2 * [self rnd]) * k, h = w * (1.8 + 0.6 * [self rnd]);
      path = CGPathCreateWithRect(CGRectMake(-w / 2, -h / 2, w, h), NULL);
      q->v = CGPointMake(R1 * 180 - 0.15 * _vel.x, 60 + 100 * [self rnd]); q->g = -700; q->drag = 1.2; q->spin = R2 * 24;
      break;
    }
    case kBubble:
      path = CirclePath(CGPointZero, (3 + 3.5 * [self rnd]) * k);
      l.fillColor = [col colorWithAlphaComponent:0.14].CGColor;
      l.strokeColor = ([col blendedColorWithFraction:0.35 ofColor:NSColor.whiteColor] ?: col).CGColor;
      l.lineWidth = 1.3;
      q->v = CGPointMake(R1 * 40 - 0.08 * _vel.x, 40 + 40 * [self rnd]); q->g = 30; q->drag = 2.5; q->sway = 22; q->swayF = 9;
      break;
    case kSnow:
      path = CirclePath(CGPointZero, (1.4 + 1.6 * [self rnd]) * k);
      q->v = CGPointMake(R1 * 30, -15 - 20 * [self rnd]); q->g = -15; q->drag = 1; q->sway = 14; q->swayF = 4;
      break;
    case kFire:
      path = CirclePath(CGPointZero, (3 + 2.5 * [self rnd]) * k);
      q->v = CGPointMake(R1 * 50 - 0.1 * _vel.x, 30 + 40 * [self rnd]); q->g = 220; q->drag = 2; q->sway = 10; q->swayF = 14;
      break;
    case kSmoke:
      path = CirclePath(CGPointZero, (3 + 2 * [self rnd]) * k);
      q->v = CGPointMake(R1 * 24 - 0.05 * _vel.x, 15 + 20 * [self rnd]); q->g = 25; q->drag = 2; q->sway = 8; q->swayF = 3;
      break;
    case kGlitter: {
      CGFloat s = (1.2 + 1.2 * [self rnd]) * k;
      path = CGPathCreateWithRect(CGRectMake(-s, -s, 2 * s, 2 * s), NULL);
      q->rot = M_PI / 4;
      q->v = CGPointMake(R1 * 20, R2 * 20); q->g = -20; q->drag = 3;
      break;
    }
    case kWave:
      path = CirclePath(CGPointZero, 4 * k);
      l.fillColor = NULL;
      l.strokeColor = col.CGColor;
      l.lineWidth = 1.4;
      break;
    default: {  // pixels
      CGFloat s = (2.8 + 1.4 * [self rnd]) * k;
      path = CGPathCreateWithRect(CGRectMake(-s / 2, -s / 2, s, s), NULL);
      q->rot = 0;
      q->v = CGPointMake(R1 * 60 - 0.1 * _vel.x, R2 * 60); q->g = -150; q->drag = 2.5;
      break;
    }
  }
  q->v.x *= r; q->v.y *= r; q->g *= r * r; q->drag *= r; q->spin *= r; q->swayF *= r;
  l.path = path;
  CGPathRelease(path);
  l.hidden = YES;
}

- (BOOL)updateParts:(double)h dx:(CGFloat)dx dy:(CGFloat)dy speed:(double)speed {
  int kind = _cur.hidden ? -1 : PartKind(_c.motionFx);
  double dist = hypot(dx, dy);
  if (kind >= 0 && speed > 120 && dist > 0) {
    double gap, life;
    KindBase(kind, &gap, &life);
    gap *= fmax(1, _c.scale * 0.8) / _c.partAmount;
    _spawnAcc += dist;
    for (int made = 0; _spawnAcc >= gap && made < 10; made++) {
      _spawnAcc -= gap;
      double back = fmin(1, _spawnAcc / dist);  // spread along this tick's segment
      [self spawn:kind at:NSMakePoint(_last.x - dx * back, _last.y - dy * back)];
    }
    _spawnAcc = fmod(_spawnAcc, gap);
  }
  BOOL live = NO;
  for (NSUInteger i = 0; i < _partL.count; i++) {
    Part *q = &_pp[i];
    if (!q->live) continue;
    CAShapeLayer *l = (CAShapeLayer *)_partL[i];
    q->age += h;
    live = YES;
    if (q->age < 0) { l.hidden = YES; continue; }  // delayed start
    if (q->age >= q->life) { q->live = NO; l.hidden = YES; continue; }
    q->v.y += q->g * h;
    double dr = exp(-h * q->drag);
    q->v.x *= dr; q->v.y *= dr;
    double sw = q->sway != 0 && q->kind != kRing ? q->sway * cos(q->age * q->swayF + q->phase) : 0;
    q->p.x += (q->v.x + sw) * h; q->p.y += q->v.y * h;
    q->rot += q->spin * h;
    double f = q->age / q->life, op = 1, sc = 1;
    switch (q->kind) {
      case kSparkle: op = 1 - f * f; sc = 1 - 0.6 * f; break;
      case kConfetti: op = 1 - smooth(0.6, 1, f); break;
      case kBubble: op = fmin(1, q->age / 0.08) * (1 - f); sc = 0.7 + 0.5 * f; break;
      case kSnow: op = fmin(1, q->age / 0.12) * (1 - smooth(0.7, 1, f)); break;
      case kFire: op = 1 - f; sc = 1 - 0.7 * f; if (q->palette) l.fillColor = FireColor(f); break;
      case kSmoke: op = 0.35 * fmin(1, q->age / 0.1) * (1 - f); sc = 1 + 2.2 * f; break;
      case kGlitter: op = (0.55 + 0.45 * sin(q->age * 26 + q->phase)) * (1 - f * f); break;
      case kWave: op = 0.9 * (1 - f); sc = 1 + 3.5 * f; l.lineWidth = 1.4 / sc; break;
      case kRing: { double e = 1 - pow(1 - f, 3); sc = q->sway + (q->swayF - q->sway) * e; op = 1 - f * f; l.lineWidth = q->lw / sc; break; }
      case kSplat: sc = fmin(1, q->age / 0.07); op = 1 - smooth(0.5, 1, f); break;
      case kStreak: q->rot = atan2(q->v.y, q->v.x); op = 1 - pow(f, 1.6); sc = 1 - 0.5 * f; break;
      default: op = ceil((1 - f) * 4) / 4; break;  // pixels fade in steps
    }
    CGPoint w = [self toWorld:q->p];
    if (q->kind == kPixel) w = CGPointMake(round(w.x), round(w.y));
    l.position = w;
    l.transform = CATransform3DScale(CATransform3DMakeRotation(q->rot, 0, 0, 1), sc, sc, 1);
    l.opacity = op;
    l.hidden = op < 0.01;
  }
  return live;
}

// Copies of the cursor a few milliseconds back along the velocity.
- (BOOL)updateBlur:(double)speed {
  double a = (_c.blur && !_big && _sprite && !_sprite.empty) ? smooth(150, 600, speed) : 0;
  double len = fmin(40, speed * 0.036), sx = speed > 1 ? _vel.x / speed : 0, sy = speed > 1 ? _vel.y / speed : 0;
  for (int i = 0; i < 4; i++) {
    CALayer *l = _blurL[i];
    if (a <= 0.01) { l.hidden = YES; continue; }
    CGFloat d = len * (i + 1) / 4;
    l.position = CGPointMake(_half - sx * d, _half - sy * d);
    l.transform = _motion.transform;
    l.opacity = 0.34 * a * (1 - i / 4.5);
    l.hidden = NO;
  }
  return a > 0.01;
}

- (void)updateMotion {
  CFTimeInterval dt = _now - _tPrev;
  _tPrev = _now;
  BOOL valid = !isnan(_last.x) && !isnan(_mPrev.x) && dt > 0 && dt < 0.25;
  CGFloat dx = valid ? _last.x - _mPrev.x : 0, dy = valid ? _last.y - _mPrev.y : 0;
  _mPrev = _last;
  _odo += hypot(dx, dy);
  if (![self motionOn] && !_motionLive) return;
  if (isnan(_last.x) || (_cur.hidden && !_partsLive && isnan(_holdT))) { if (_motionLive) [self stopMotion]; return; }
  double h = valid ? fmin(dt, 0.05) : 1 / 60.0;
  double a = 1 - exp(-h / 0.045);
  _vel.x += ((valid ? dx / dt : 0) - _vel.x) * a;
  _vel.y += ((valid ? dy / dt : 0) - _vel.y) * a;
  if (dx == 0 && dy == 0 && hypot(_vel.x, _vel.y) < 5) _vel = CGPointZero;  // the decay never reaches zero by itself
  double speed = hypot(_vel.x, _vel.y);
  if (speed > 60) _dir = atan2(_vel.y, _vel.x);
  // Targets: tilt swings like a pendulum hanging from the hotspot, the compass turns the
  // arrow toward where it goes, jelly stretches with speed. All settle back at rest.
  BOOL tilt = [_c.turn isEqualToString:@"tilt"], compass = [_c.turn isEqualToString:@"compass"] && _isArrow;
  double tgt = tilt ? -0.3 * tanh(_vel.x / 900) : 0;
  double ctgt = compass ? Wrap(_dir - _axis) * smooth(80, 320, speed) : 0;
  double stgt = _c.jelly ? fmin(0.35, speed / 3000) : 0;
  if (_c.bounce) {  // a fast move that stops: squash, then spring back
    if (speed > 350) _armed = YES;
    else if (_armed && speed < 60) { _armed = NO; _bsV -= 2.6; }
  }
  BOOL fol = _c.follower;
  if (fol && isnan(_fol.x)) { _fol = _last; _folV = CGPointZero; }
  double kf = 1000, cf = 1.4 * sqrt(kf);  // follower lags ~0.045 s, settles in ~0.15 s
  int n = (int)ceil(h * 240);
  double st = h / n;
  for (int i = 0; i < n; i++) {
    _angV += (180 * (tgt - _ang) - 14 * _angV) * st; _ang += _angV * st;
    _cangV += (140 * Wrap(ctgt - _cang) - 17.7 * _cangV) * st; _cang = Wrap(_cang + _cangV * st);
    _strV += (260 * (stgt - _str) - 12 * _strV) * st; _str += _strV * st;
    _bsV += (-420 * _bs - 11 * _bsV) * st; _bs = fmax(-0.3, fmin(0.3, _bs + _bsV * st));
    if (fol) {
      _folV.x += (kf * (_last.x - _fol.x) - cf * _folV.x) * st; _fol.x += _folV.x * st;
      _folV.y += (kf * (_last.y - _fol.y) - cf * _folV.y) * st; _fol.y += _folV.y * st;
    }
  }
  BOOL live = NO;
  if (fabs(tgt) < 1e-3 && fabs(_ang) < 2e-3 && fabs(_angV) < 2e-2) _ang = _angV = 0; else live = YES;
  if (fabs(ctgt) < 1e-3 && fabs(_cang) < 2e-3 && fabs(_cangV) < 2e-2) _cang = _cangV = 0; else live = YES;
  if (fabs(stgt) < 1e-3 && fabs(_str) < 2e-3 && fabs(_strV) < 2e-2) _str = _strV = 0; else live = YES;
  if (fabs(_bs) < 2e-3 && fabs(_bsV) < 2e-2) _bs = _bsV = 0; else live = YES;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  [self applyMotionTransform];
  if (fol) {
    CGFloat lim = _half - 13 * fmax(1, _c.scale * 0.8) - 6;
    CGFloat ox = _fol.x - _last.x, oy = _fol.y - _last.y, od = hypot(ox, oy);
    if (od > lim) { ox *= lim / od; oy *= lim / od; _fol = CGPointMake(_last.x + ox, _last.y + oy); }
    _follower.position = CGPointMake(_half + ox, _half + oy);
    _follower.hidden = NO;
    if (od > 0.3 || hypot(_folV.x, _folV.y) > 2) live = YES;
  }
  if ([self updateBlur:speed]) live = YES;
  _partsLive = [self updateParts:h dx:dx dy:dy speed:speed];
  if (_partsLive) live = YES;
  if ([self updateHold]) live = YES;
  [CATransaction commit];
  _motionLive = live;
}

// The world window covers the screen the pointer is on; it is ordered in only while
// something is drawn there, so at rest nothing sits over the screen.
- (void)placeWorldOn:(NSScreen *)scr {
  if (_headless || !scr) return;
  NSRect f = scr.frame;
  if (NSEqualRects(_worldWin.frame, f)) return;
  [_worldWin setFrame:f display:NO];
  _worldOrigin = f.origin;
  _hN = 0;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  [self hideTrail];
  [self killParts];
  [CATransaction commit];
}

- (void)updateWorldWindow {
  if (_headless) return;
  if (_trailShown || _partsLive || _holdShown) {
    _worldBusyAt = _now;
    if (!_worldWin.isVisible) [_worldWin orderFrontRegardless];
  } else if (_worldWin.isVisible && _now - _worldBusyAt > 1.0) {
    [_worldWin orderOut:nil];
  }
}

- (void)follow {
  NSPoint m = NSEvent.mouseLocation;
  if (m.x == _last.x && m.y == _last.y) return;
  [self detectShake:m];
  _last = m;
  _lastMove = CACurrentMediaTime();
  if (_slow) { _slow = NO; _link.preferredFrameRateRange = CAFrameRateRangeDefault; }
  [_win setFrameOrigin:NSMakePoint(m.x - _half, m.y - _half)];
  NSScreen *now = nil;
  for (NSScreen *s in NSScreen.screens) if (NSPointInRect(m, NSInsetRect(s.frame, -0.5, -0.5))) { now = s; break; }
  if (now && now != _screen) {
    BOOL had = _screen != nil;
    _screen = now;
    [self placeWorldOn:now];
    if (now.backingScaleFactor != _backing) { _spriteKey = nil; [self refreshCursor:YES]; }
    if (had && _c.screenFlash) [self pulse];
  }
}

- (BOOL)atEdge:(NSPoint)m {
  for (NSScreen *s in NSScreen.screens) {
    NSRect f = s.frame;
    if (!NSPointInRect(m, NSInsetRect(f, -1, -1))) continue;
    return m.x <= NSMinX(f) + 1.5 || m.x >= NSMaxX(f) - 1.5 || m.y <= NSMinY(f) + 1.5 || m.y >= NSMaxY(f) - 1.5;
  }
  return YES;
}

// When the pointer goes to another Mac, Universal Control becomes the frontmost app
// here and parks the local pointer at the screen edge: our arrow would hang there.
- (void)updateAway {
  BOOL away = _ucFront && [self atEdge:_last];
  if (away != _away) { _away = away; [self applyVisibility]; }
}

// Universal Control shows the system cursor again when the pointer comes back,
// which cancels our hide and leaves two arrows moving together. Hide it again.
- (void)guardHidden {
  CFTimeInterval now = CACurrentMediaTime();
  // WindowServer reports visibility 2-20 ms late after a hide, so give it time.
  if (!_hidden || now - _lastHide < 0.15 || now - _lastVisCheck < 0.1) return;
  _lastVisCheck = now;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  BOOL visible = CGCursorIsVisible();
#pragma clang diagnostic pop
  if (!visible) { _rehideStreak = 0; return; }
  // Give up while something keeps the cursor shown; retry once it is hidden again.
  if (_rehideStreak < 10) { _rehideStreak++; [self hideSystem]; }
}

- (void)dumpState {
  NSString *st = [NSString stringWithFormat:@"motion=%d live=%d world=%d skin=%d hiddenSystem=%d hideCalls=%d ucFront=%d away=%d excluded=%d busy=%d locks=%lu renderFailed=%d sprite=%@ empty=%d mouse=%.0f,%.0f frontmost=%@\n",
    [self motionOn], _motionLive, _worldWin.isVisible, _c.skin, _hidden, _hideCalls, _ucFront, _away, _excluded, _busy, (unsigned long)_locks, _renderFailed, _sprite ? NSStringFromSize(_sprite.size) : @"nil", _sprite.empty, _last.x, _last.y,
    NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier];
  [st writeToFile:[Dir() stringByAppendingPathComponent:@"state.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

- (void)tick:(CADisplayLink *)l {
  _now = CACurrentMediaTime();
  [self refreshCursor:NO];
  [self follow];
  [self updateAway];
  [self guardHidden];
  [self updateMotion];
  [self updateTrail];
  [self updateWorldWindow];
  if (_big && _now - _lastShake > 0.8) [self setBig:NO];
  // Mouse at rest and nothing left to animate: 10 fps is enough to notice cursor shape changes.
  if (!_slow && _now - _lastMove > 1.0 && !_motionLive && !_trailShown) { _slow = YES; _link.preferredFrameRateRange = CAFrameRateRangeMake(8, 12, 10); }
}

- (void)pulse {
  if ((_locks != 0) || _excluded) return;
  CGPathRef from = CirclePath(CGPointMake(_half, _half), 10), to = CirclePath(CGPointMake(_half, _half), fmin(_half - 4, 60));
  CABasicAnimation *pa = [CABasicAnimation animationWithKeyPath:@"path"];
  pa.fromValue = (__bridge id)from; pa.toValue = (__bridge id)to;
  CABasicAnimation *oa = [CABasicAnimation animationWithKeyPath:@"opacity"];
  oa.fromValue = @1; oa.toValue = @0;
  CAAnimationGroup *g = [CAAnimationGroup animation];
  g.animations = @[ pa, oa ];
  g.duration = 0.3;
  g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
  _pulse.path = to;
  _pulse.opacity = 0;
  [_pulse addAnimation:g forKey:@"pulse"];
  CGPathRelease(from); CGPathRelease(to);
}


// ---- click effects: bursts in the full-screen particle layer, so they are never clipped

- (BOOL)clickIsBurst {
  return [@[ @"dot", @"thin", @"halo", @"focus", @"ticks", @"echo" ] containsObject:_c.clickFx ?: @""];
}

- (void)wakeWorld {
  _partsLive = YES;
  _motionLive = YES;
  if (_slow && !_headless) { _slow = NO; _link.preferredFrameRateRange = CAFrameRateRangeDefault; }
}

- (Part *)burstPart:(int)kind at:(NSPoint)p path:(CGPathRef)path color:(NSColor *)col life:(double)life
              speed:(double)v angle:(double)a layer:(CAShapeLayer **)lo {
  Part *q;
  CAShapeLayer *l = [self newPart:&q];
  *q = (Part){ .p = p, .kind = kind, .live = YES, .life = life * (0.85 + 0.3 * [self rnd]), .rot = [self rnd] * 2 * M_PI,
               .phase = [self rnd] * 2 * M_PI, .v = CGPointMake(v * cos(a), v * sin(a)) };
  l.path = path;
  CGPathRelease(path);
  l.fillColor = col.CGColor;
  if (lo) *lo = l;
  return q;
}

- (void)ringAt:(NSPoint)p r:(CGFloat)r color:(NSColor *)col width:(CGFloat)w delay:(double)d life:(double)life from:(double)s0 to:(double)s1 {
  CAShapeLayer *l;
  Part *q = [self burstPart:kRing at:p path:CirclePath(CGPointZero, r) color:nil life:life speed:0 angle:0 layer:&l];
  q->life = life; q->rot = 0; q->age = -d; q->sway = s0; q->swayF = s1; q->lw = w;
  l.fillColor = NULL;
  l.strokeColor = col.CGColor;
  l.lineWidth = w;
}

- (void)clickBurstAt:(NSPoint)p right:(BOOL)right count:(NSInteger)count {
  NSString *fx = _c.clickFx;
  BOOL dbl = count >= 2 && _c.clickDouble;
  NSColor *col = [(right ? _c.rightColor : _c.leftColor) colorWithAlphaComponent:1];
  CGFloat k = _c.clickSize * fmax(1, _c.scale * 0.8);
  if ([fx isEqualToString:@"dot"]) {  // a small dot that fades where you clicked
    Part *q = [self burstPart:kSplat at:p path:CirclePath(CGPointZero, 3.2 * k) color:[col colorWithAlphaComponent:0.9] life:0.32 speed:0 angle:0 layer:NULL];
    q->life = 0.32;
  } else if ([fx isEqualToString:@"thin"]) {
    [self ringAt:p r:16 * k color:[col colorWithAlphaComponent:0.9] width:1.2 delay:0 life:0.35 from:0.35 to:1.1];
  } else if ([fx isEqualToString:@"halo"]) {  // a soft filled circle
    CAShapeLayer *l;
    Part *q = [self burstPart:kRing at:p path:CirclePath(CGPointZero, 14 * k) color:[col colorWithAlphaComponent:0.22] life:0.3 speed:0 angle:0 layer:&l];
    q->life = 0.3; q->rot = 0; q->sway = 0.5; q->swayF = 1.15; q->lw = 0;
  } else if ([fx isEqualToString:@"focus"]) {  // a ring closing in on the point
    [self ringAt:p r:16 * k color:[col colorWithAlphaComponent:0.9] width:1.2 delay:0 life:0.28 from:1.3 to:0.35];
  } else if ([fx isEqualToString:@"ticks"]) {  // four short strokes moving apart
    for (int i = 0; i < 4; i++) {
      CGFloat len = 4.5 * k, w = 1.3;
      Part *q = [self burstPart:kStreak at:p path:CGPathCreateWithRoundedRect(CGRectMake(-len, -w / 2, len, w), w / 2, w / 2, NULL)
                          color:[col colorWithAlphaComponent:0.95] life:0.3 speed:150 * k angle:M_PI / 4 + i * M_PI / 2 layer:NULL];
      q->life = 0.3; q->drag = 9;
      q->p = NSMakePoint(p.x + 6 * k * cos(M_PI / 4 + i * M_PI / 2), p.y + 6 * k * sin(M_PI / 4 + i * M_PI / 2));
    }
  } else {  // echo: two thin rings, one after the other
    for (int i = 0; i < 2; i++) [self ringAt:p r:16 * k color:[col colorWithAlphaComponent:0.85 - 0.3 * i] width:1.1 delay:0.08 * i life:0.38 from:0.3 to:1.1];
  }
  if (dbl) [self ringAt:p r:24 * k color:[col colorWithAlphaComponent:0.6] width:1 delay:0.04 life:0.35 from:0.5 to:1.1];
  [self wakeWorld];
}

// Hold the left button: after a short wait a ring fills around the pointer.
- (void)holdStart { if (_c.holdRing) { _holdT = _now; [self wakeWorld]; } }

- (void)holdEnd {
  if (isnan(_holdT)) return;
  BOOL full = _holdShown && _now - _holdT >= 1.0;
  _holdT = NAN;
  _holdShown = NO;
  _hold.hidden = YES;
  if (full && !isnan(_last.x)) {
    CGFloat k = _c.clickSize * fmax(1, _c.scale * 0.8);
    [self ringAt:_last r:22 * k color:[_c.leftColor colorWithAlphaComponent:0.8] width:1.2 delay:0 life:0.3 from:1 to:1.35];
    [self wakeWorld];
  }
}

- (BOOL)updateHold {
  if (isnan(_holdT)) return NO;
  double el = _now - _holdT;
  if (el > 8) { _holdT = NAN; _holdShown = NO; _hold.hidden = YES; return NO; }
  if (el > 0.25 && !isnan(_last.x)) {
    if (!_holdShown) {
      CGFloat k = _c.clickSize * fmax(1, _c.scale * 0.8), r = 22 * k;
      CGMutablePathRef p = CGPathCreateMutable();
      CGPathAddArc(p, NULL, 0, 0, r, M_PI / 2, M_PI / 2 - 2 * M_PI, YES);
      _hold.path = p;
      CGPathRelease(p);
      _hold.lineWidth = 1.6;
      _hold.strokeColor = [_c.leftColor colorWithAlphaComponent:1].CGColor;
      _hold.shadowColor = NSColor.blackColor.CGColor;
      _hold.shadowOpacity = 0.35;
      _hold.shadowRadius = 2;
      _hold.shadowOffset = CGSizeZero;
      _holdShown = YES;
    }
    _hold.position = [self toWorld:_last];
    _hold.strokeEnd = fmin(1, (el - 0.25) / 0.75);
    _hold.hidden = NO;
  }
  return YES;
}

- (void)playClickSound {
  NSString *n = _c.clickSound;
  if (_headless || !n.length || [n isEqualToString:@"off"]) return;
  if (!_snd || ![_snd.name isEqualToString:n]) { _snd = [NSSound soundNamed:n]; _snd.volume = 0.35; }
  [_snd stop];
  [_snd play];
}

- (void)simClickRight:(BOOL)right count:(NSInteger)count {
  if (!right) [self holdStart];
  if ([self clickIsBurst]) [self clickBurstAt:_last right:right count:count];
}

- (void)simRelease { [self holdEnd]; }

- (void)clicked:(NSEvent *)e {
  if ((_locks != 0) || _excluded) return;
  if (e.type == NSEventTypeLeftMouseUp) { [self holdEnd]; return; }
  BOOL right = e.type == NSEventTypeRightMouseDown;
  if (!right) [self holdStart];
  [self playClickSound];
  if (_c.press && !_big && !_cur.hidden) {
    CAKeyframeAnimation *pa = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
    pa.values = @[ @1, @0.8, @1 ];
    pa.keyTimes = @[ @0, @0.35, @1 ];
    pa.duration = 0.2;
    [_cur addAnimation:pa forKey:@"press"];
  }
  if (!_c.ripples) return;
  if ([self clickIsBurst]) { [self clickBurstAt:NSEvent.mouseLocation right:right count:e.clickCount]; return; }
  BOOL wave = ![_c.clickFx isEqualToString:@"sparks"];
  BOOL sparks = [_c.clickFx isEqualToString:@"sparks"] || [_c.clickFx isEqualToString:@"both"];
  NSColor *col = right ? _c.rightColor : _c.leftColor;
  NSPoint p = NSEvent.mouseLocation;
  CGFloat R = 24 * _c.clickSize * (e.clickCount >= 2 && _c.clickDouble ? 1.4 : 1), S = R + 4;
  NSWindow *w = _pool.lastObject;
  if (w) [_pool removeLastObject];
  else {
    w = OverlayWindow(NSMakeRect(0, 0, 2 * S, 2 * S), NO);
    CAShapeLayer *l = [CAShapeLayer layer];
    l.frame = CGRectMake(0, 0, 2 * S, 2 * S);
    CGPathRef cp = CirclePath(CGPointMake(S, S), R);
    l.path = cp; CGPathRelease(cp);
    l.lineWidth = 3;
    l.opacity = 0;
    l.actions = NoActions();
    [w.contentView.layer addSublayer:l];
    for (int k = 0; k < 8; k++) {
      CALayer *d = [CALayer layer];
      d.bounds = CGRectMake(0, 0, 4.4, 4.4);
      d.cornerRadius = 2.2;
      d.position = CGPointMake(S, S);
      d.opacity = 0;
      d.actions = NoActions();
      [w.contentView.layer addSublayer:d];
    }
  }
  w.sharingType = [self captureVisible] ? NSWindowSharingReadOnly : NSWindowSharingNone;
  [w setFrame:NSMakeRect(p.x - S, p.y - S, 2 * S, 2 * S) display:NO];
  NSArray<CALayer *> *subs = w.contentView.layer.sublayers;
  CAShapeLayer *l0 = (CAShapeLayer *)subs.firstObject;
  l0.frame = CGRectMake(0, 0, 2 * S, 2 * S);
  CGPathRef cp0 = CirclePath(CGPointMake(S, S), R);
  l0.path = cp0;
  CGPathRelease(cp0);
  for (NSUInteger k = 1; k < subs.count; k++) {
    CALayer *d = subs[k];
    d.position = CGPointMake(S, S);
    d.hidden = !sparks;
    if (!sparks) continue;
    d.backgroundColor = [col colorWithAlphaComponent:1].CGColor;
    double ang = 2 * M_PI * (k - 1) / 8.0 + (arc4random_uniform(1000) / 1000.0 - 0.5) * 0.5;
    CGFloat dist = (13 + arc4random_uniform(9)) * R / 24;
    CABasicAnimation *mv = [CABasicAnimation animationWithKeyPath:@"position"];
    mv.fromValue = [NSValue valueWithPoint:NSMakePoint(S, S)];
    mv.toValue = [NSValue valueWithPoint:NSMakePoint(S + dist * cos(ang), S + dist * sin(ang))];
    CABasicAnimation *fo = [CABasicAnimation animationWithKeyPath:@"opacity"];
    fo.fromValue = @1; fo.toValue = @0;
    CABasicAnimation *sc = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    sc.fromValue = @1.2; sc.toValue = @0.4;
    CAAnimationGroup *sg = [CAAnimationGroup animation];
    sg.animations = @[ mv, fo, sc ];
    sg.duration = 0.4;
    sg.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [d addAnimation:sg forKey:@"spark"];
  }
  CAShapeLayer *l = (CAShapeLayer *)subs.firstObject;
  l.hidden = !wave;
  l.strokeColor = col.CGColor;
  l.fillColor = [col colorWithAlphaComponent:0.18].CGColor;
  CABasicAnimation *sa = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
  sa.fromValue = @0.3; sa.toValue = @1;
  CABasicAnimation *oa = [CABasicAnimation animationWithKeyPath:@"opacity"];
  oa.fromValue = @0.95; oa.toValue = @0;
  CAAnimationGroup *g = [CAAnimationGroup animation];
  g.animations = @[ sa, oa ];
  g.duration = 0.28;
  g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
  l.anchorPoint = CGPointMake(0.5, 0.5);
  l.position = CGPointMake(S, S);
  [l addAnimation:g forKey:@"ripple"];
  [w orderFrontRegardless];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [w orderOut:nil];
    if (self->_pool.count < 6) [self->_pool addObject:w];
  });
}

@end

// Motion preview: an offscreen copy of both windows; the pointer flicks right, rests,
// flicks back and rests, one cell per effect. Raw frames are piped into ffmpeg.
static double SimSpeed(double t) {
  const double V = 1100;
  if (t < 0.08) return V * t / 0.08;
  if (t < 0.52) return V;
  if (t < 0.58) return V * (0.58 - t) / 0.06;
  return 0;
}

static NSArray *MotionRows(void) {
  return @[
    @[ @"Нахил (маятник)", @{ @"turn": @"tilt" } ],
    @[ @"Компас: стрілка дивиться, куди їде", @{ @"turn": @"compass", @"shape": @"navigator" } ],
    @[ @"Желе і відскок на зупинці", @{ @"jelly": @YES, @"bounce": @YES } ],
    @[ @"Розмиття в русі", @{ @"blur": @YES } ],
    @[ @"Супутник", @{ @"follower": @YES } ],
    @[ @"Слід: копії, 0.6 с", @{ @"trail": @"ghost", @"trailSec": @0.6 } ],
    @[ @"Слід: комета, 0.8 с", @{ @"trail": @"comet", @"trailSec": @0.8 } ],
    @[ @"Слід: стрічка, райдуга, 1 с", @{ @"trail": @"ribbon", @"trailSec": @1.0, @"trailColor": @"rainbow" } ],
    @[ @"Слід: неон, 0.6 с", @{ @"trail": @"neon", @"trailSec": @0.6, @"trailColor": @"#3DB8FF" } ],
    @[ @"Слід: пунктир, 1.5 с", @{ @"trail": @"dashes", @"trailSec": @1.5 } ],
    @[ @"Зірочки, живуть 2 с", @{ @"motionFx": @"sparkles", @"partSec": @2 } ],
    @[ @"Конфеті", @{ @"motionFx": @"confetti" } ],
    @[ @"Бульбашки", @{ @"motionFx": @"bubbles" } ],
    @[ @"Сніжинки", @{ @"motionFx": @"snow" } ],
    @[ @"Вогонь", @{ @"motionFx": @"fire" } ],
    @[ @"Дим", @{ @"motionFx": @"smoke" } ],
    @[ @"Блискітки", @{ @"motionFx": @"glitter" } ],
    @[ @"Хвилі", @{ @"motionFx": @"waves" } ],
    @[ @"Пікселі (піксельна стрілка)", @{ @"motionFx": @"pixels", @"shape": @"pixel" } ],
  ];
}

static Skin *MotionSkin(NSDictionary *patch) {
  Conf *c = [Conf read];
  c.skin = YES; c.rainbow = NO; c.trail = @"off"; c.motionFx = @"off"; c.turn = @"off";
  c.jelly = c.bounce = c.blur = c.follower = NO;
  c.trailSec = 0.35; c.trailWidth = 1; c.trailColor = @"fill";
  c.partSec = 0; c.partAmount = 1; c.partSize = 1; c.partColor = @"auto";
  [patch enumerateKeysAndObjectsUsingBlock:^(NSString *k, id v, BOOL *stop) { [c setValue:v forKey:k]; }];
  return [[Skin alloc] initHeadless:c];
}

static int RenderMotionVideo(NSString *out) {
  [NSApplication sharedApplication];
  enum { NC = 3, NT = 300 };
  const double ds = 0.002, period = 2.6;
  CGFloat cw = 600, ch = 240, lab = 28;
  NSArray *rows = MotionRows();
  int nr = (int)(rows.count + NC - 1) / NC;
  int W = (int)(NC * cw), H = (int)(nr * (ch + lab));
  W += W % 2; H += H % 2;
  static NSPoint fwd[NT + 1];
  NSPoint p = NSZeroPoint;
  CGFloat x0 = 0, x1 = 0, y0 = 0, y1 = 0;
  fwd[0] = p;
  for (int i = 1; i <= NT; i++) {
    for (int k = 0; k < 4; k++) {
      double tm = (i - 1) * ds + (k + 0.5) * ds / 4, th = 0.6 - 2.4 * tm, v = SimSpeed(tm) * ds / 4;
      p.x += v * cos(th); p.y += v * sin(th);
    }
    fwd[i] = p;
    x0 = fmin(x0, p.x); x1 = fmax(x1, p.x); y0 = fmin(y0, p.y); y1 = fmax(y1, p.y);
  }
  NSPoint (^pos)(double) = ^NSPoint(double t) {
    double u = fmod(t, period);
    double a = u < 0.6 ? u : u < 1.3 ? 0.6 : u < 1.9 ? 0.6 - (u - 1.3) : 0;
    double fi = fmin(NT, a / ds);
    int i = (int)fi; double f = fi - i;
    NSPoint q = fwd[i], r = fwd[MIN(i + 1, NT)];
    return NSMakePoint(q.x + (r.x - q.x) * f, q.y + (r.y - q.y) * f);
  };
  CGFloat offX = cw / 2 - (x0 + x1) / 2 - 24, offY = ch / 2 - (y0 + y1) / 2 + 14;

  NSString *cmd = [NSString stringWithFormat:@"/opt/homebrew/bin/ffmpeg -loglevel error -y -f rawvideo -pix_fmt rgba -s %dx%d -r 60 -i - "
                   "-c:v libx264 -pix_fmt yuv420p -crf 18 -movflags +faststart '%@'", W, H, out];
  FILE *ff = popen(cmd.UTF8String, "w");
  if (!ff) { fprintf(stderr, "ffmpeg failed to start\n"); return 1; }
  NSMutableArray<Skin *> *skins = [NSMutableArray array];
  for (NSArray *r in rows) [skins addObject:MotionSkin(r[1])];
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, W * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  int frames = (int)(2 * period * 60);
  double spent = 0;
  for (int fr = 0; fr < frames; fr++) {
    double t = fr / 60.0;
    NSPoint q = pos(t), m = NSMakePoint(5000 + q.x, 5000 + q.y);
    CGContextSetRGBFillColor(ctx, 0.12, 0.12, 0.13, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, W, H));
    for (NSUInteger i = 0; i < skins.count; i++) {
      Skin *sk = skins[i];
      CFTimeInterval c0 = CACurrentMediaTime();
      [sk simAt:m time:100 + t];
      spent += CACurrentMediaTime() - c0;
      int col = (int)(i % NC), row = (int)(i / NC);
      CGRect cr = CGRectMake(col * cw, H - (row + 1) * (ch + lab), cw, ch);
      CGContextSaveGState(ctx);
      CGContextClipToRect(ctx, CGRectInset(cr, 3, 3));
      CGContextSetRGBFillColor(ctx, 0.18, 0.18, 0.2, 1);
      CGContextFillRect(ctx, cr);
      CGContextTranslateCTM(ctx, cr.origin.x + offX - 5000, cr.origin.y + offY - 5000);  // world coordinates
      [sk.simWorld renderInContext:ctx];
      CGContextTranslateCTM(ctx, m.x - sk.half, m.y - sk.half);  // the cursor window around the pointer
      [sk.simRoot renderInContext:ctx];
      CGContextRestoreGState(ctx);
      SheetLabel(ctx, rows[i][0], cr.origin.x + cw / 2, CGRectGetMaxY(cr) + 6, 1, YES);
    }
    fwrite(CGBitmapContextGetData(ctx), (size_t)W * H * 4, 1, ff);
  }
  CGContextRelease(ctx); CGColorSpaceRelease(cs);
  int rc = pclose(ff);
  printf("%s %s (%dx%d, %d frames), update %.1f us per effect per frame\n", rc == 0 ? "wrote" : "ffmpeg failed:", out.UTF8String, W, H, frames,
         spent / frames / rows.count * 1e6);
  return rc == 0 ? 0 : 1;
}


// Click preview: in every cell a left click, a right click, a double click and a long press.
static int RenderClickVideo(NSString *out) {
  [NSApplication sharedApplication];
  NSArray *rows = @[
    @[ @"Крапка", @{ @"clickFx": @"dot" } ],
    @[ @"Тонке коло", @{ @"clickFx": @"thin" } ],
    @[ @"М'яке світіння", @{ @"clickFx": @"halo" } ],
    @[ @"Фокус: коло стискається", @{ @"clickFx": @"focus" } ],
    @[ @"Риски", @{ @"clickFx": @"ticks" } ],
    @[ @"Луна: два тонкі кола", @{ @"clickFx": @"echo" } ],
    @[ @"Тонке коло + кільце утримання", @{ @"clickFx": @"thin", @"holdRing": @YES } ],
    @[ @"Крапка, білий, розмір 1.5", @{ @"clickFx": @"dot", @"clickSize": @1.5, @"leftColor": NSColor.whiteColor, @"rightColor": NSColor.whiteColor } ],
  ];
  enum { NC = 3 };
  CGFloat cw = 600, ch = 300, lab = 28;
  int nr = (int)(rows.count + NC - 1) / NC;
  int W = (int)(NC * cw), H = (int)(nr * (ch + lab));
  W += W % 2; H += H % 2;
  const double period = 3.6;
  // pointer keyframes (time, x, y) and events (time, kind: 0 left, 1 right, 2 second click of a double, 3 release, 4 long press)
  static const double kf[][3] = { { 0, -150, 10 }, { 0.3, -150, 10 }, { 0.65, -10, -40 }, { 1.0, -10, -40 }, { 1.35, 140, 20 },
                                  { 1.95, 140, 20 }, { 2.25, 0, 40 }, { 3.6, 0, 40 } };
  static const double ev[][2] = { { 0.3, 0 }, { 1.0, 1 }, { 1.6, 0 }, { 1.75, 2 }, { 2.3, 4 }, { 3.45, 3 } };
  NSPoint (^pos)(double) = ^NSPoint(double u) {
    for (int i = 0; i < 7; i++)
      if (u <= kf[i + 1][0]) {
        double f = (u - kf[i][0]) / (kf[i + 1][0] - kf[i][0]);
        f = f * f * (3 - 2 * f);
        return NSMakePoint(kf[i][1] + (kf[i + 1][1] - kf[i][1]) * f, kf[i][2] + (kf[i + 1][2] - kf[i][2]) * f);
      }
    return NSMakePoint(kf[7][1], kf[7][2]);
  };
  NSString *cmd = [NSString stringWithFormat:@"/opt/homebrew/bin/ffmpeg -loglevel error -y -f rawvideo -pix_fmt rgba -s %dx%d -r 60 -i - "
                   "-c:v libx264 -pix_fmt yuv420p -crf 18 -movflags +faststart '%@'", W, H, out];
  FILE *ff = popen(cmd.UTF8String, "w");
  if (!ff) { fprintf(stderr, "ffmpeg failed to start\n"); return 1; }
  NSMutableArray<Skin *> *skins = [NSMutableArray array];
  for (NSArray *r in rows) {
    NSMutableDictionary *d = [r[1] mutableCopy];
    if (!d[@"holdRing"]) d[@"holdRing"] = @NO;
    if (!d[@"clickSize"]) d[@"clickSize"] = @1;
    d[@"ripples"] = @YES; d[@"clickDouble"] = @YES;
    [skins addObject:MotionSkin(d)];
  }
  CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef ctx = CGBitmapContextCreate(NULL, W, H, 8, W * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
  int frames = (int)(2 * period * 60);
  double prevU = -1, spent = 0;
  for (int fr = 0; fr < frames; fr++) {
    double t = fr / 60.0, u = fmod(t, period);
    if (u < prevU) prevU = -1;
    NSPoint q = pos(u), m = NSMakePoint(5000 + q.x, 5000 + q.y);
    CGContextSetRGBFillColor(ctx, 0.12, 0.12, 0.13, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, W, H));
    for (NSUInteger i = 0; i < skins.count; i++) {
      Skin *sk = skins[i];
      CFTimeInterval c0 = CACurrentMediaTime();
      [sk simAt:m time:100 + t];
      for (int e = 0; e < 6; e++) {
        if (!(ev[e][0] > prevU && ev[e][0] <= u)) continue;
        int kind = (int)ev[e][1];
        if (kind == 3) [sk simRelease];
        else [sk simClickRight:kind == 1 count:kind == 2 ? 2 : 1];
        if (kind == 0 || kind == 2) [sk simRelease];  // quick clicks release at once, except the long press
      }
      spent += CACurrentMediaTime() - c0;
      int col = (int)(i % NC), row = (int)(i / NC);
      CGRect cr = CGRectMake(col * cw, H - (row + 1) * (ch + lab), cw, ch);
      CGContextSaveGState(ctx);
      CGContextClipToRect(ctx, CGRectInset(cr, 3, 3));
      CGContextSetRGBFillColor(ctx, 0.18, 0.18, 0.2, 1);
      CGContextFillRect(ctx, cr);
      CGContextTranslateCTM(ctx, cr.origin.x + cw / 2 - 5000, cr.origin.y + ch / 2 - 5000);
      [sk.simWorld renderInContext:ctx];
      CGContextTranslateCTM(ctx, m.x - sk.half, m.y - sk.half);
      [sk.simRoot renderInContext:ctx];
      CGContextRestoreGState(ctx);
      SheetLabel(ctx, rows[i][0], cr.origin.x + cw / 2, CGRectGetMaxY(cr) + 6, 1, YES);
    }
    prevU = u;
    fwrite(CGBitmapContextGetData(ctx), (size_t)W * H * 4, 1, ff);
  }
  CGContextRelease(ctx); CGColorSpaceRelease(cs);
  int rc = pclose(ff);
  printf("%s %s (%dx%d, %d frames), %.1f us per cell per frame\n", rc == 0 ? "wrote" : "ffmpeg failed:", out.UTF8String, W, H, frames,
         spent / frames / rows.count * 1e6);
  return rc == 0 ? 0 : 1;
}

// ---------------------------------------------------------------- main

// SetsCursorInBackground lets this process change the global cursor even from
// the background, so any AppKit cursor update here (launch, window under the
// mouse) would stomp the cursor the real app asked for. Nothing here ever needs
// to set a cursor: turn those calls into no-ops.
static void BlockCursorChanges(BOOL debug) {
  SEL sels[] = { @selector(set), @selector(push), @selector(pop), @selector(setOnMouseEntered:), @selector(setOnMouseExited:) };
  for (size_t i = 0; i < sizeof(sels) / sizeof(sels[0]); i++) {
    Method m = class_getInstanceMethod(NSCursor.class, sels[i]);
    if (!m) continue;
    NSString *name = NSStringFromSelector(sels[i]);
    IMP imp = imp_implementationWithBlock(^(id me) {
      if (debug) fprintf(stderr, "blocked -[NSCursor %s]\n%s\n", name.UTF8String, [[NSThread.callStackSymbols subarrayWithRange:NSMakeRange(1, MIN(8u, NSThread.callStackSymbols.count - 1))] componentsJoinedByString:@"\n"].UTF8String);
    });
    method_setImplementation(m, imp);
  }
  Method pc = class_getClassMethod(NSCursor.class, @selector(pop));
  if (pc) method_setImplementation(pc, imp_implementationWithBlock(^(id me) {}));
}

static Skin *gSkin;
static NSMutableArray *gSources;

static void OnSignal(int sig, void (^block)(void)) {
  signal(sig, SIG_IGN);
  dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, sig, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(s, block);
  dispatch_resume(s);
  [gSources addObject:s];
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc == 3 && strcmp(argv[1], "--render") == 0) { [NSApplication sharedApplication]; return RenderPreview(@(argv[2])); }
    if (argc == 3 && strcmp(argv[1], "--sheet") == 0) return RenderSheet(@(argv[2]));
    if (argc == 3 && strcmp(argv[1], "--motion-video") == 0) return RenderMotionVideo(@(argv[2]));
    if (argc == 3 && strcmp(argv[1], "--click-video") == 0) return RenderClickVideo(@(argv[2]));
    void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    (void)sl;
    pMainConn = dlsym(RTLD_DEFAULT, "CGSMainConnectionID");
    pSetConnProp = dlsym(RTLD_DEFAULT, "CGSSetConnectionProperty");
    pCursorSeed = dlsym(RTLD_DEFAULT, "CGSCurrentCursorSeed");
    if (!pMainConn || !pSetConnProp) { fprintf(stderr, "cursor-skin: SkyLight symbols missing\n"); return 1; }

    [[NSFileManager defaultManager] createDirectoryAtPath:Dir() withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *pidPath = [Dir() stringByAppendingPathComponent:@"cursor-skin.pid"];
    int fd = open(pidPath.fileSystemRepresentation, O_RDWR | O_CREAT, 0644);
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) != 0) { fprintf(stderr, "cursor-skin: already running\n"); return 0; }
    ftruncate(fd, 0);
    dprintf(fd, "%d\n", getpid());

    BlockCursorChanges(getenv("CURSOR_SKIN_DEBUG") != NULL);
    NSApplication *app = NSApplication.sharedApplication;
    // Prohibited, not Accessory: an accessory app that orders a window front
    // becomes the frontmost application, so the app under the pointer turns
    // inactive and loses its tooltips and key-window hover (SHIPIT, 2026-12-09).
    app.activationPolicy = NSApplicationActivationPolicyProhibited;
    CGSConnectionID cid = pMainConn();
    pSetConnProp(cid, cid, CFSTR("SetsCursorInBackground"), kCFBooleanTrue);

    gSources = [NSMutableArray array];
    gSkin = [Skin new];
    OnSignal(SIGHUP, ^{ [gSkin reload]; });
    OnSignal(SIGUSR1, ^{ [gSkin pulse]; [gSkin findBig]; });
    OnSignal(SIGUSR2, ^{ [gSkin dumpState]; });
    void (^quit)(void) = ^{ [gSkin restoreSystemCursor]; exit(0); };
    OnSignal(SIGTERM, quit);
    OnSignal(SIGINT, quit);
    [app run];
  }
  return 0;
}
