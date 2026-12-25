#import <Cocoa/Cocoa.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <time.h>

extern ssize_t __getdirentries64(int fd, void *buf, size_t bufsize, off_t *position);

static double now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return ts.tv_sec * 1e6 + ts.tv_nsec * 1e-3;
}

static inline int is_img_ext(const char *s, size_t n) {
    if (__builtin_expect(n > 4 && s[n - 4] == '.', 1)) {
        uint32_t w; memcpy(&w, s + n - 4, 4); w |= 0x20202000u;
        switch (w) {
            case 0x67706a2eu: case 0x676e702eu: case 0x6669672eu: case 0x706d622eu: case 0x6776732eu:
            case 0x6f63692eu: case 0x6d70702eu: case 0x66656e2eu: case 0x6c786a2eu: case 0x6669742eu: return 1;
            default: return 0;
        }
    }
    if (n > 5 && s[n - 5] == '.') {
        uint32_t w; memcpy(&w, s + n - 4, 4); w |= 0x20202020u;
        switch (w) {
            case 0x70626577u: case 0x6765706au: case 0x66697661u:
            case 0x66696568u: case 0x63696568u: case 0x66666974u: return 1;
            default: return 0;
        }
    }
    if (n > 3 && s[n - 3] == '.') { uint16_t w; memcpy(&w, s + n - 2, 2); return (w | 0x2020u) == 0x6666u; }
    return 0;
}

typedef struct { char **paths; uint8_t *marked; size_t count; char *arena; } FileList;
typedef struct {
    char *arena;
    uint32_t *offs;
    uint16_t *lens;
    size_t count;
    size_t *matches;
    uint8_t *is_match;
    size_t match_count;
    char prev_q[256];
    size_t prev_qlen;
} SearchIdx;
static struct { int thumb, full, nobar, hidden, out_marked, bench, idx; } g_opt;
static FileList g_list;
static SearchIdx g_search;

static void search_free(SearchIdx *s) {
    free(s->arena); free(s->offs); free(s->lens); free(s->matches); free(s->is_match);
    memset(s, 0, sizeof(*s));
}

static void search_build(SearchIdx *s, const FileList *l) {
    search_free(s);
    if (!l->count) return;
    size_t n = l->count, total = 0;
    s->offs = malloc(n * sizeof(uint32_t));
    s->lens = malloc(n * sizeof(uint16_t));
    s->matches = malloc(n * sizeof(size_t));
    s->is_match = calloc(n, 1);
    for (size_t i = 0; i < n; i++) {
        const char *p = l->paths[i], *sl = strrchr(p, '/'), *fn = sl ? sl + 1 : p;
        size_t len = strlen(fn);
        if (len > 65534) len = 65534;
        s->offs[i] = (uint32_t)total;
        s->lens[i] = (uint16_t)len;
        total += len + 1;
    }
    s->arena = malloc(total ? total : 1);
    for (size_t i = 0; i < n; i++) {
        const char *p = l->paths[i], *sl = strrchr(p, '/'), *fn = sl ? sl + 1 : p;
        char *dst = s->arena + s->offs[i];
        size_t len = s->lens[i];
        for (size_t k = 0; k < len; k++) {
            unsigned char c = (unsigned char)fn[k];
            dst[k] = (c >= 'A' && c <= 'Z') ? (char)(c | 0x20) : (char)c;
        }
        dst[len] = '\0';
    }
    s->count = n;
}

static inline int name_matches_tokens(const char *hay, size_t hlen, char tok[8][64], size_t tlen[8], int ntok) {
    for (int t = 0; t < ntok; t++) {
        const char *needle = tok[t];
        size_t nl = tlen[t];
        if (nl > hlen) return 0;
        const char *p = hay, *end = hay + hlen - nl + 1;
        int found = 0;
        while ((p = memchr(p, needle[0], (size_t)(end - p))) != NULL) {
            if (nl == 1 || memcmp(p + 1, needle + 1, nl - 1) == 0) { found = 1; break; }
            p++;
        }
        if (!found) return 0;
    }
    return 1;
}

static void search_run(SearchIdx *s, const char *q, size_t qlen) {
    if (!s->count) return;
    if (qlen >= sizeof(s->prev_q)) qlen = sizeof(s->prev_q) - 1;
    char lq[256];
    for (size_t i = 0; i < qlen; i++) {
        unsigned char c = (unsigned char)q[i];
        lq[i] = (c >= 'A' && c <= 'Z') ? (char)(c | 0x20) : (char)c;
    }
    lq[qlen] = '\0';
    char tok[8][64]; size_t tlen[8]; int ntok = 0;
    for (size_t i = 0; i < qlen && ntok < 8; ) {
        while (i < qlen && lq[i] == ' ') i++;
        size_t start = i;
        while (i < qlen && lq[i] != ' ') i++;
        size_t tl = i - start;
        if (tl > 0) {
            if (tl >= 64) tl = 63;
            memcpy(tok[ntok], lq + start, tl);
            tok[ntok][tl] = '\0';
            tlen[ntok++] = tl;
        }
    }
    if (!ntok) {
        memset(s->is_match, 1, s->count);
        for (size_t i = 0; i < s->count; i++) s->matches[i] = i;
        s->match_count = s->count;
        s->prev_qlen = 0; s->prev_q[0] = '\0';
        return;
    }
    int narrow = (s->prev_qlen > 0 && qlen > s->prev_qlen && memcmp(lq, s->prev_q, s->prev_qlen) == 0);
    size_t out = 0;
    if (narrow) {
        for (size_t k = 0; k < s->match_count; k++) {
            size_t i = s->matches[k];
            if (name_matches_tokens(s->arena + s->offs[i], s->lens[i], tok, tlen, ntok)) {
                s->matches[out++] = i;
            } else {
                s->is_match[i] = 0;
            }
        }
    } else {
        memset(s->is_match, 0, s->count);
        for (size_t i = 0; i < s->count; i++) {
            if (name_matches_tokens(s->arena + s->offs[i], s->lens[i], tok, tlen, ntok)) {
                s->matches[out++] = i;
                s->is_match[i] = 1;
            }
        }
    }
    s->match_count = out;
    memcpy(s->prev_q, lq, qlen + 1);
    s->prev_qlen = qlen;
}

static void list_free(FileList *l) {
    if (!l->arena && l->paths) for (size_t i = 0; i < l->count; i++) free(l->paths[i]);
    free(l->arena); free(l->paths); free(l->marked); memset(l, 0, sizeof(*l));
}

static FileList scan_dir(const char *dir, int hidden) {
    FileList l = {0};
    int fd = open(dir, O_RDONLY | O_DIRECTORY);
    if (fd < 0) return l;
    size_t dlen = strlen(dir);
    while (dlen > 1 && dir[dlen - 1] == '/') dlen--;
    int root = (dlen == 1 && dir[0] == '/');
    size_t plen = dlen + !root, acap = 65536, apos = 0, pcap = 256, cnt = 0;
    char *arena = malloc(acap), *dbuf = malloc(262144);
    size_t *offs = malloc(pcap * sizeof(size_t));
    off_t basep = 0;
    for (ssize_t nr; (nr = __getdirentries64(fd, dbuf, 262144, &basep)) > 0; ) {
        for (char *p = dbuf, *e = dbuf + nr; p < e; ) {
            struct dirent *d = (struct dirent *)p; p += d->d_reclen;
            if (!d->d_ino || (!hidden && d->d_name[0] == '.') || !is_img_ext(d->d_name, d->d_namlen)) continue;
            if (d->d_type != DT_REG) {
                if (d->d_type != DT_LNK && d->d_type != DT_UNKNOWN) continue;
                struct stat st; if (fstatat(fd, d->d_name, &st, 0) != 0 || !S_ISREG(st.st_mode)) continue;
            }
            size_t need = plen + d->d_namlen + 1;
            if (apos + need > acap) { while (apos + need > acap) acap <<= 1; arena = realloc(arena, acap); }
            if (cnt == pcap) { pcap <<= 1; offs = realloc(offs, pcap * sizeof(size_t)); }
            offs[cnt++] = apos;
            memcpy(arena + apos, dir, dlen);
            if (!root) arena[apos + dlen] = '/';
            memcpy(arena + apos + plen, d->d_name, d->d_namlen + 1);
            apos += need;
        }
    }
    free(dbuf); close(fd);
    l.arena = arena; l.count = cnt;
    l.paths = malloc((cnt + 1) * sizeof(char *)); l.marked = calloc(cnt + 1, 1);
    for (size_t i = 0; i < cnt; i++) l.paths[i] = arena + offs[i];
    free(offs);
    qsort_b(l.paths, cnt, sizeof(char *), ^(const void *a, const void *b) {
        return strcmp(*(const char *const *)a + plen, *(const char *const *)b + plen);
    });
    return l;
}

static size_t find_target(const FileList *l, const char *name) {
    for (size_t lo = 0, hi = l->count; lo < hi; ) {
        size_t mid = lo + ((hi - lo) >> 1);
        const char *sl = strrchr(l->paths[mid], '/');
        int c = strcmp(sl ? sl + 1 : l->paths[mid], name);
        if (c < 0) lo = mid + 1; else if (c > 0) hi = mid; else return mid;
    }
    return 0;
}

@interface Img : NSObject { @public CGImageRef cg, bg, aura; int w, h; uint64_t fsize; BOOL isFull, upgrading; } @end
@implementation Img - (void)dealloc { CGImageRelease(cg); CGImageRelease(bg); CGImageRelease(aura); } @end

typedef float Pixel __attribute__((ext_vector_type(4)));
enum { SAMPLE = 128, PAD = 88, MASK = SAMPLE + 2 * PAD };

// Three sliding boxes approximate a Gaussian. Transpose on each pass for locality.
static void blur(Pixel *p, int n, int radius) {
    Pixel *tmp = malloc(n * n * sizeof(Pixel));
    for (int pass = 0; pass < 6; ++pass) {
        for (int y = 0; y < n; ++y) {
            Pixel *row = p + y * n, sum = row[0] * (radius + 1.f);
            for (int k = 1; k <= radius; ++k) sum += row[k];
            for (int x = 0; x < n; ++x) {
                tmp[x * n + y] = sum * (1.f / (2 * radius + 1));
                sum += row[MIN(n - 1, x + radius + 1)] - row[MAX(0, x - radius)];
            }
        }
        Pixel *swap = tmp; tmp = p; p = swap;
    }
    free(tmp);
}

static CGImageRef texture(Pixel *p, int n, CGColorSpaceRef cs) {
    typedef _Float16 HalfPixel __attribute__((ext_vector_type(4)));
    CGContextRef ctx = CGBitmapContextCreate(NULL, n, n, 16, 0, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents | kCGBitmapByteOrder16Host);
    if (!ctx) return NULL;
    for (int y = 0; y < n; ++y) {
        HalfPixel *row = (HalfPixel *)((char *)CGBitmapContextGetData(ctx) + y * CGBitmapContextGetBytesPerRow(ctx));
        for (int x = 0; x < n; ++x) row[x] = __builtin_convertvector(p[y * n + x], HalfPixel);
    }
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static void blur1(float *p, int n, int radius) {
    float *tmp = malloc((size_t)n * (size_t)n * sizeof(float));
    float inv = 1.f / (2 * radius + 1);
    for (int pass = 0; pass < 6; ++pass) {
        for (int y = 0; y < n; ++y) {
            float *row = p + y * n, sum = row[0] * (radius + 1.f);
            for (int k = 1; k <= radius; ++k) sum += row[k];
            for (int x = 0; x < n; ++x) {
                tmp[x * n + y] = sum * inv;
                sum += row[MIN(n - 1, x + radius + 1)] - row[MAX(0, x - radius)];
            }
        }
        float *swap = tmp; tmp = p; p = swap;
    }
    free(tmp);
}

static CGImageRef alpha_texture(const float *a, int n, CGColorSpaceRef cs) {
    typedef _Float16 HalfPixel __attribute__((ext_vector_type(4)));
    CGContextRef ctx = CGBitmapContextCreate(NULL, n, n, 16, 0, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents | kCGBitmapByteOrder16Host);
    if (!ctx) return NULL;
    for (int y = 0; y < n; ++y) {
        HalfPixel *row = (HalfPixel *)((char *)CGBitmapContextGetData(ctx) + y * CGBitmapContextGetBytesPerRow(ctx));
        const float *src = a + y * n;
        for (int x = 0; x < n; ++x) row[x] = (HalfPixel){0, 0, 0, (_Float16)src[x]};
    }
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static CGColorSpaceRef srgb_space(void) {
    static CGColorSpaceRef cs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    return cs;
}

static void make_ambient(CGImageRef src, CGImageRef *bg, CGImageRef *aura) {
    const int n = SAMPLE;
    CGColorSpaceRef cs = srgb_space();
    CGContextRef ctx = CGBitmapContextCreate(NULL, n, n, 8, n * 4, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!ctx) return;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, n, n), src);
    uint8_t *bytes = CGBitmapContextGetData(ctx);
    Pixel *p = malloc(n * n * sizeof(Pixel));
    BOOL trans = NO;
    for (int i = 0; i < n * n; ++i) {
        uint8_t *c = bytes + 4 * i;
        p[i] = (Pixel){c[0], c[1], c[2], c[3]} / 255.f;
        if (c[3] < 250) trans = YES;
    }
    CGContextRelease(ctx);
    if (trans) {
        float *mask = calloc(MASK * MASK, sizeof(float));
        for (int y = 0; y < n; ++y) for (int x = 0; x < n; ++x)
            mask[(y + PAD) * MASK + x + PAD] = p[y * n + x].a;
        blur1(mask, MASK, 5);
        float *near = malloc(MASK * MASK * sizeof(float));
        memcpy(near, mask, MASK * MASK * sizeof(float));
        blur1(mask, MASK, 23);
        for (int i = 0; i < MASK * MASK; ++i) {
            float a = fminf(1, fmaxf(0, mask[i]));
            mask[i] = 1 - (1 - .58f * near[i]) * (1 - .78f * a * (2 - a));
        }
        *aura = alpha_texture(mask, MASK, cs);
        free(near); free(mask);
    }
    blur(p, n, 21);
    for (int i = 0; i < n * n; ++i) {
        // Recover color in translucent margins without amplifying nearly invisible pixels.
        Pixel c = p[i] / (.36f + .64f * p[i].a);
        float luma = .213f * c.r + .715f * c.g + .072f * c.b;
        c = (luma + (c - luma) * 1.48f) * (trans ? .69f : .53f) + .035f;
        p[i] = (Pixel){fmaxf(0, c.r), fmaxf(0, c.g), fmaxf(0, c.b), 1};
    }
    *bg = texture(p, n, cs);
    free(p);
}

static NSUInteger cg_cost(CGImageRef cg) {
    return cg ? (NSUInteger)(CGImageGetBytesPerRow(cg) * CGImageGetHeight(cg)) : 0;
}
static NSUInteger img_cost(Img *im) {
    return im ? cg_cost(im->cg) + cg_cost(im->bg) + cg_cost(im->aura) + 4096 : 0;
}

static Img *decode_img(const char *path, BOOL eager, BOOL ambient, int maxW, int maxH) {
    static CFDictionaryRef eagerOpts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        eagerOpts = (__bridge_retained CFDictionaryRef)@{
            (id)kCGImageSourceShouldCache: @YES,
            (id)kCGImageSourceShouldCacheImmediately: @YES
        };
    });
    struct stat st;
    if (stat(path, &st) != 0 || !st.st_size) return nil;
    CFURLRef u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageSourceRef s = u ? CGImageSourceCreateWithURL(u, NULL) : NULL;
    if (u) CFRelease(u);
    if (!s) return nil;
    CGImageRef cg = NULL;
    int fw = 0, fh = 0;
    BOOL isFull = YES;
    if (maxW > 0 && maxH > 0) {
        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(s, 0, NULL);
        if (props) {
            CFNumberRef nw = CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
            CFNumberRef nh = CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
            if (nw) CFNumberGetValue(nw, kCFNumberIntType, &fw);
            if (nh) CFNumberGetValue(nh, kCFNumberIntType, &fh);
            CFRelease(props);
        }
        if (fw > 0 && fh > 0 && (int64_t)fw * fh > 12000000LL) {
            float sc = fminf(1.f, fminf((float)maxW / (float)fw, (float)maxH / (float)fh));
            int fitMax = (int)ceilf(fmaxf((float)fw, (float)fh) * sc);
            if (fitMax < 1024) fitMax = 1024;
            if (fitMax < MAX(fw, fh)) {
                NSDictionary *opt = @{
                    (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (id)kCGImageSourceThumbnailMaxPixelSize: @(fitMax),
                    (id)kCGImageSourceShouldCache: @YES,
                    (id)kCGImageSourceShouldCacheImmediately: @YES
                };
                cg = CGImageSourceCreateThumbnailAtIndex(s, 0, (__bridge CFDictionaryRef)opt);
                if (cg) isFull = NO;
            }
        }
    }
    if (!cg) {
        cg = CGImageSourceCreateImageAtIndex(s, 0, eager ? eagerOpts : NULL);
        isFull = YES;
    }
    CFRelease(s);
    if (!cg) return nil;
    Img *im = [Img new];
    im->cg = cg;
    im->w = isFull ? (int)CGImageGetWidth(cg) : fw;
    im->h = isFull ? (int)CGImageGetHeight(cg) : fh;
    im->fsize = (uint64_t)st.st_size;
    im->isFull = isFull;
    if (eager && ambient) make_ambient(cg, &im->bg, &im->aura);
    return im;
}

enum { SC_DOWN = 0, SC_FIT, SC_FILL, SC_ZOOM };
static const float ZOOMS[] = { 0.125f, 0.25f, 0.5f, 0.75f, 1.f, 1.5f, 2.f, 4.f, 8.f, 16.f };
static const int BAR_H = 24, THUMB_SZ = 140, THUMB_PAD = 10, CELL = THUMB_SZ + THUMB_PAD;

@interface Viewer : NSView {
    CALayer *_bgLayer, *_imgLayer, *_gridLayer;
    CALayer *_auraLayer, *_markBadge;
    NSOperationQueue *_thumbQueue, *_decQueue;
    NSMutableDictionary<NSNumber *, CALayer *> *_tiles;
    NSMutableDictionary<NSNumber *, NSOperation *> *_tileOps;
    NSMutableArray<CALayer *> *_tilePool;
    NSMutableSet<NSString *> *_inflight, *_thumbInflight;
    NSString *_lastLeft, *_lastRight, *_lastTitle;
    CGFloat _lastBarW;
    CIFilter *_invFilter;
    uint64_t _gen, _openGen;
    NSView *_emptyView;
    CALayer *_dropRing;
    CALayer *_selLayer;
    CADisplayLink *_link;
    CFTimeInterval _start;
    CGPoint _origin, _dest;
    CGFloat _scroll, _from, _goal, _limit;
    size_t _first, _last;
    BOOL _reveal;
    NSCache *_cache, *_tcache;
    Img *_cur;
    size_t _idx;
    int _mode, _rot;
    float _zoom, _panX, _panY;
    BOOL _flipH, _flipV, _inv, _aa, _thumb, _bar, _ambient, _drag, _searching;
    char _qbuf[256];
    size_t _qlen, _matchPos, _preSearchIdx, _markedCount;
    NSPoint _dragPt;
}
@property (nonatomic, strong) NSTextField *leftBar, *rightBar;
@property (nonatomic, strong) NSView *barBg;
- (void)seedImage:(Img *)im forKey:(NSString *)key;
- (void)showIndex:(size_t)i;
- (void)showEmpty;
- (void)mergeList:(FileList)nl target:(NSString *)tname;
- (void)openPaths:(NSArray<NSString *> *)paths;
- (void)quit;
@end

@implementation Viewer
- (instancetype)initWithFrame:(NSRect)f {
    if (!(self = [super initWithFrame:f])) return nil;
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor clearColor].CGColor;
    _bgLayer = [CALayer layer];
    _bgLayer.opacity = .79f;
    [self.layer addSublayer:_bgLayer];
    [self.layer addSublayer:(_auraLayer = [CALayer layer])];
    [self.layer addSublayer:(_imgLayer = [CALayer layer])];
    [self.layer addSublayer:(_gridLayer = [CALayer layer])];
    _markBadge = [CALayer layer];
    _markBadge.bounds = CGRectMake(0, 0, 28, 28);
    _markBadge.cornerRadius = 14;
    _markBadge.backgroundColor = [NSColor colorWithCalibratedWhite:0.06 alpha:0.72].CGColor;
    _markBadge.borderColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.20].CGColor;
    _markBadge.borderWidth = 1.0;
    _markBadge.zPosition = 5;
    _markBadge.hidden = YES;
    CALayer *mdot = [CALayer layer];
    mdot.frame = CGRectMake(9, 9, 10, 10);
    mdot.cornerRadius = 5;
    mdot.backgroundColor = [NSColor colorWithRed:0xfa/255.0 green:0xbd/255.0 blue:0x2f/255.0 alpha:1].CGColor;
    [_markBadge addSublayer:mdot];
    [self.layer addSublayer:_markBadge];
    _gridLayer.masksToBounds = YES; _gridLayer.hidden = YES;
    [_gridLayer addSublayer:(_selLayer = [CALayer layer])];
    _selLayer.bounds = CGRectMake(0, 0, THUMB_SZ, THUMB_SZ);
    _selLayer.cornerRadius = 9; _selLayer.cornerCurve = kCACornerCurveContinuous;
    _selLayer.borderColor = NSColor.whiteColor.CGColor; _selLayer.borderWidth = 2.5;
    _selLayer.zPosition = 1; _selLayer.hidden = YES;
    _tiles = [NSMutableDictionary new];
    _tileOps = [NSMutableDictionary new];
    _tilePool = [NSMutableArray new];
    _inflight = [NSMutableSet new];
    _thumbInflight = [NSMutableSet new];
    _thumbQueue = [NSOperationQueue new]; _thumbQueue.maxConcurrentOperationCount = 4;
    _decQueue = [NSOperationQueue new]; _decQueue.maxConcurrentOperationCount = 2;
    _cache = [NSCache new]; _cache.countLimit = 12; _cache.totalCostLimit = 256 * 1024 * 1024;
    _tcache = [NSCache new]; _tcache.countLimit = 384; _tcache.totalCostLimit = 64 * 1024 * 1024;
    _aa = YES; _ambient = YES; _zoom = 1.f; _bar = !g_opt.nobar; _thumb = g_opt.thumb != 0;
    [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (void)setFrameSize:(NSSize)s {
    if (_thumb && _tiles[@(_idx)]) _reveal = YES;
    [super setFrameSize:s]; [self layoutContent];
}
- (int)thumbCols { int c = (int)(self.bounds.size.width / CELL); return c < 1 ? 1 : c; }
- (CGSize)displayMaxPx {
    CGFloat bs = self.window.backingScaleFactor ?: 2.0;
    CGFloat w = ceil(self.bounds.size.width * bs), h = ceil(self.bounds.size.height * bs);
    return CGSizeMake(w > 1100 ? w : 2200, h > 700 ? h : 1520);
}
- (void)seedImage:(Img *)im forKey:(NSString *)key {
    if (im && key) [_cache setObject:im forKey:key cost:img_cost(im)];
}

- (float)fitZoom {
    if (!_cur || !_cur->w || !_cur->h) return 1.f;
    float bs = (float)(self.window.backingScaleFactor ?: 2.0);
    float sx = (float)self.bounds.size.width * bs / ((_rot & 1) ? _cur->h : _cur->w);
    float sy = (float)self.bounds.size.height * bs / ((_rot & 1) ? _cur->w : _cur->h);
    return _mode == SC_FIT ? fminf(sx, sy) : _mode == SC_FILL ? fmaxf(sx, sy) : _mode == SC_ZOOM ? _zoom : fminf(1.f, fminf(sx, sy));
}

- (void)updateBar {
    if (!_leftBar || !g_list.count) return;
    const char *p = g_list.paths[_idx], *sl = strrchr(p, '/'), *fn = sl ? sl + 1 : p;
    NSString *leftStr, *rightStr;
    if (_searching) {
        leftStr = [NSString stringWithFormat:@"/%.*s_", (int)_qlen, _qbuf];
        rightStr = _qlen == 0
            ? [NSString stringWithFormat:@"%zu files  (Tab/Enter/Esc)", g_list.count]
            : g_search.match_count
                ? [NSString stringWithFormat:@"%zu/%zu  •  %s", _matchPos + 1, g_search.match_count, fn]
                : @"0 matches";
    } else {
        uint64_t b = _cur ? _cur->fsize : 0;
        NSString *sz = b < 1024 ? [NSString stringWithFormat:@"%lluB", b] : b < 1048576 ? [NSString stringWithFormat:@"%.1fK", b/1024.0] : [NSString stringWithFormat:@"%.1fM", b/1048576.0];
        leftStr = !_thumb && b ? [NSString stringWithFormat:@"%@ • %dx%d • %s", sz, _cur->w, _cur->h, fn] : @(fn);
        NSMutableString *r = [NSMutableString new];
        if (g_list.marked[_idx]) [r appendFormat:@"● MARKED (%zu)  ", _markedCount];
        else if (_markedCount) [r appendFormat:@"%zu marked  ", _markedCount];
        if (_inv) [r appendString:@"[INV]  "];
        if (_thumb) [r appendFormat:@"THUMBS  %zu/%zu", _idx + 1, g_list.count];
        else [r appendFormat:@"%d%%  %zu/%zu", (int)lroundf([self fitZoom] * 100.f), _idx + 1, g_list.count];
        rightStr = r;
    }
    CGFloat w = self.bounds.size.width;
    BOOL leftChanged = ![leftStr isEqualToString:_lastLeft];
    BOOL rightChanged = ![rightStr isEqualToString:_lastRight];
    if (leftChanged) { _leftBar.stringValue = _lastLeft = leftStr; }
    if (rightChanged) { _rightBar.stringValue = _lastRight = rightStr; }
    if (rightChanged || w != _lastBarW) {
        _lastBarW = w;
        CGFloat right = ceil(_rightBar.intrinsicContentSize.width), x = MAX(10, w - right - 12);
        _rightBar.frame = NSMakeRect(x, 3, right, 18);
        _leftBar.frame = NSMakeRect(12, 3, MAX(0, x - 24), 18);
    }
    NSString *title = [NSString stringWithFormat:@"msxiv — %s (%zu/%zu)", fn, _idx + 1, g_list.count];
    if (![title isEqualToString:_lastTitle]) { _lastTitle = title; self.window.title = title; }
}

- (void)updateSearchDim {
    if (!_thumb) return;
    BOOL dim = (_searching && _qlen > 0 && g_search.count == g_list.count);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (NSNumber *key in _tiles) {
        size_t i = key.unsignedLongValue;
        _tiles[key].opacity = (dim && i < g_search.count && !g_search.is_match[i]) ? 0.22f : 1.0f;
    }
    [CATransaction commit];
}

- (void)applySearchJump:(BOOL)preferCurrent {
    search_run(&g_search, _qbuf, _qlen);
    [self updateSearchDim];
    if (!g_search.match_count) { [self updateBar]; return; }
    size_t pos = 0;
    if (preferCurrent) {
        for (size_t k = 0; k < g_search.match_count; k++) {
            if (g_search.matches[k] >= _preSearchIdx) { pos = k; break; }
        }
    }
    _matchPos = pos;
    [self showIndex:g_search.matches[_matchPos]];
}

- (void)endSearch:(BOOL)cancel {
    _searching = NO;
    if (!_bar) {
        _barBg.hidden = YES;
        self.frame = self.superview.bounds;
    }
    [self updateSearchDim];
    if (cancel && _preSearchIdx < g_list.count) [self showIndex:_preSearchIdx];
    else [self updateBar];
}

- (CALayer *)newTile:(size_t)i {
    static CFDictionaryRef fastOpt, fullOpt;
    static CGColorRef bgCol, borderCol, dotBgCol, dotBorderCol;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fastOpt = (__bridge_retained CFDictionaryRef)@{
            (id)kCGImageSourceCreateThumbnailFromImageIfAbsent: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(THUMB_SZ * 2),
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceShouldCache: @YES,
            (id)kCGImageSourceShouldCacheImmediately: @YES
        };
        fullOpt = (__bridge_retained CFDictionaryRef)@{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(THUMB_SZ * 2),
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceShouldCache: @YES,
            (id)kCGImageSourceShouldCacheImmediately: @YES
        };
        bgCol = CGColorRetain([NSColor colorWithWhite:0 alpha:.24].CGColor);
        borderCol = CGColorRetain(NSColor.systemOrangeColor.CGColor);
        dotBgCol = CGColorRetain([NSColor colorWithRed:0xfa/255.0 green:0xbd/255.0 blue:0x2f/255.0 alpha:1].CGColor);
        dotBorderCol = CGColorRetain([NSColor colorWithCalibratedWhite:0 alpha:0.65].CGColor);
    });
    CALayer *tile = _tilePool.lastObject;
    if (tile) {
        [_tilePool removeLastObject];
        tile.contents = nil;
    } else {
        tile = [CALayer layer];
        tile.bounds = _selLayer.bounds; tile.borderColor = borderCol;
        tile.contentsGravity = kCAGravityResizeAspect;
        tile.backgroundColor = bgCol;
        tile.cornerRadius = 9; tile.cornerCurve = kCACornerCurveContinuous; tile.masksToBounds = YES;
        CALayer *dot = [CALayer layer];
        dot.frame = CGRectMake(THUMB_SZ - 20, THUMB_SZ - 20, 12, 12);
        dot.cornerRadius = 6;
        dot.backgroundColor = dotBgCol;
        dot.borderColor = dotBorderCol;
        dot.borderWidth = 1.5;
        dot.zPosition = 2;
        [tile addSublayer:dot];
    }
    tile.name = @(i).stringValue;
    tile.sublayers.firstObject.hidden = !g_list.marked[i];
    NSString *key = @(g_list.paths[i]);
    id cached = [_tcache objectForKey:key];
    if (cached && cached != NSNull.null) {
        tile.contents = cached;
    } else if (!cached && ![_thumbInflight containsObject:key]) {
        [_thumbInflight addObject:key];
        __weak Viewer *ws = self;
        NSCache *cache = _tcache;
        NSBlockOperation *op = [NSBlockOperation new];
        __weak NSBlockOperation *wop = op;
        [op addExecutionBlock:^{
            if (wop.isCancelled) {
                dispatch_async(dispatch_get_main_queue(), ^{ Viewer *st = ws; if (st) [st->_thumbInflight removeObject:key]; });
                return;
            }
            CGImageSourceRef s = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:key], NULL);
            id image = nil;
            if (s) {
                CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(s, 0, fastOpt);
                if (!cg || (CGImageGetWidth(cg) < THUMB_SZ && CGImageGetHeight(cg) < THUMB_SZ)) {
                    CGImageRelease(cg);
                    cg = CGImageSourceCreateThumbnailAtIndex(s, 0, fullOpt);
                }
                CFRelease(s);
                if (cg) {
                    NSUInteger cost = cg_cost(cg) + 1024;
                    image = CFBridgingRelease(cg);
                    [cache setObject:image forKey:key cost:cost];
                }
            }
            if (!image) [cache setObject:NSNull.null forKey:key cost:64];
            dispatch_async(dispatch_get_main_queue(), ^{
                Viewer *st = ws;
                if (!st) return;
                [st->_thumbInflight removeObject:key];
                [st->_tileOps removeObjectForKey:@(i)];
                CALayer *layer = st->_tiles[@(i)];
                if (!image || !layer) return;
                [CATransaction begin]; [CATransaction setDisableActions:YES];
                layer.contents = image;
                [CATransaction commit];
            });
        }];
        _tileOps[@(i)] = op;
        [_thumbQueue addOperation:op];
    }
    [_gridLayer addSublayer:tile];
    return tile;
}

// Tiles live in content coordinates, with row zero just below y = 0.
// Scrolling only moves the viewport until another row enters or leaves.
- (void)drawGrid:(BOOL)reflow {
    CGSize size = _gridLayer.bounds.size;
    CGFloat scale = self.window.backingScaleFactor ?: 1;
    CGFloat offset = round(_scroll * scale) / scale;
    _gridLayer.bounds = CGRectMake(0, -size.height - offset, size.width, size.height);
    int cols = [self thumbCols];
    size_t first = (size_t)floor(offset / CELL) * cols;
    size_t last = MIN(g_list.count, (size_t)ceil((offset + size.height) / CELL) * cols);
    if (!reflow && first == _first && last == _last) return;
    _first = first; _last = last;
    for (NSNumber *key in _tiles.allKeys) {
        size_t i = key.unsignedLongValue;
        if (i < first || i >= last) {
            [_tileOps[key] cancel]; [_tileOps removeObjectForKey:key];
            CALayer *old = _tiles[key];
            [old removeFromSuperlayer];
            old.contents = nil;
            if (_tilePool.count < 128) [_tilePool addObject:old];
            [_tiles removeObjectForKey:key];
        }
    }
    CGFloat x0 = floor((size.width - cols * CELL) * .5) + CELL * .5;
    for (size_t i = first; i < last; ++i) {
        CALayer *tile = _tiles[@(i)];
        if (tile && !reflow) continue;
        if (!tile) _tiles[@(i)] = tile = [self newTile:i];
        tile.position = CGPointMake(x0 + (i % cols) * CELL, -((i / cols) + .5) * CELL);
        tile.borderWidth = g_list.marked[i] ? 2 : 0;
        tile.sublayers.firstObject.hidden = !g_list.marked[i];
        tile.opacity = (_searching && _qlen > 0 && i < g_search.count && !g_search.is_match[i]) ? 0.22f : 1.0f;
    }
}

- (void)stopMotion {
    [_link invalidate]; _link = nil;
    _goal = _scroll;
}

- (void)tick:(CADisplayLink *)link {
    CGFloat t = MIN(1, MAX(0, (link.targetTimestamp - _start) / .15));
    CGFloat u = (1 - t) * (1 - t) * (1 - t);
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _scroll = _goal + (_from - _goal) * u;
    _selLayer.position = CGPointMake(_dest.x + (_origin.x - _dest.x) * u,
                                     _dest.y + (_origin.y - _dest.y) * u);
    [self drawGrid:NO];
    [CATransaction commit];
    if (t >= 1) [self stopMotion];
}

- (void)glide {
    _from = _scroll; _origin = _selLayer.position;
    _start = CACurrentMediaTime();
    if (!_link) {
        _link = [self displayLinkWithTarget:self selector:@selector(tick:)];
        _link.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}

- (void)layoutThumbs {
    int cols = [self thumbCols];
    CGFloat width = self.bounds.size.width, height = self.bounds.size.height;
    CGFloat usable = self.window.contentLayoutRect.size.height;
    if (usable > 0) height = MAX(0, MIN(height, usable - self.frame.origin.y));
    BOOL resize = !CGSizeEqualToSize(_gridLayer.bounds.size, CGSizeMake(width, height));
    BOOL reset = resize || !_tiles.count;
    if (resize) _gridLayer.frame = CGRectMake(0, 0, width, height);
    _limit = MAX(0, ceil((double)g_list.count / cols) * CELL - height);
    if (reset || _reveal) {
        CGFloat top = (_idx / cols) * CELL;
        _dest = CGPointMake(floor((width - cols * CELL) * .5) + (_idx % cols + .5) * CELL, -top - CELL * .5);
        if (_reveal) _goal = MIN(top, MAX(_goal, top + CELL - height));
        _goal = MAX(0, MIN(_goal, _limit));
        if (reset || _selLayer.hidden) {
            _scroll = _goal; [self stopMotion];
            _selLayer.position = _dest; _selLayer.hidden = NO;
        } else [self glide];
        _reveal = NO;
    }
    [self drawGrid:reset];
}

- (void)showEmpty {
    if (!_emptyView) {
        NSView *ev = [[NSView alloc] initWithFrame:self.bounds];
        ev.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        ev.wantsLayer = YES;
        CALayer *ring = [CALayer layer];
        ring.cornerRadius = 14; ring.cornerCurve = kCACornerCurveContinuous;
        ring.borderWidth = 2.0;
        ring.borderColor = [NSColor colorWithRed:0xfa/255.0 green:0xbd/255.0 blue:0x2f/255.0 alpha:0.85].CGColor;
        ring.backgroundColor = [NSColor colorWithRed:0xfa/255.0 green:0xbd/255.0 blue:0x2f/255.0 alpha:0.06].CGColor;
        ring.hidden = YES;
        [ev.layer addSublayer:ring];
        _dropRing = ring;

        NSStackView *stack = [NSStackView new];
        stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        stack.alignment = NSLayoutAttributeCenterX;
        stack.spacing = 12;
        stack.translatesAutoresizingMaskIntoConstraints = NO;

        NSImage *ic = nil;
        NSString *icPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/msxiv.app/Contents/Resources/AppIcon.icns"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:icPath]) ic = [[NSImage alloc] initWithContentsOfFile:icPath];
        if (!ic) ic = NSApp.applicationIconImage;
        if (ic) {
            NSImageView *iv = [NSImageView imageViewWithImage:ic];
            iv.imageScaling = NSImageScaleProportionallyUpOrDown;
            iv.translatesAutoresizingMaskIntoConstraints = NO;
            [iv.widthAnchor constraintEqualToConstant:104].active = YES;
            [iv.heightAnchor constraintEqualToConstant:104].active = YES;
            [stack addArrangedSubview:iv];
        }

        NSTextField *title = [NSTextField labelWithString:@"msxiv"];
        title.font = [NSFont systemFontOfSize:26 weight:NSFontWeightSemibold];
        title.textColor = [NSColor colorWithCalibratedWhite:1 alpha:0.94];
        [stack addArrangedSubview:title];

        NSTextField *sub = [NSTextField labelWithString:@"Drop images or a folder here"];
        sub.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightRegular];
        sub.textColor = [NSColor colorWithCalibratedWhite:1 alpha:0.58];
        [stack addArrangedSubview:sub];

        NSStackView *btns = [NSStackView new];
        btns.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        btns.spacing = 10;
        NSButton *openBtn = [NSButton buttonWithTitle:@"Open Files or Folder…" target:self action:@selector(openPanel:)];
        openBtn.bezelStyle = NSBezelStyleRounded;
        openBtn.controlSize = NSControlSizeLarge;
        openBtn.focusRingType = NSFocusRingTypeNone;
        [btns addArrangedSubview:openBtn];
        NSString *pics = [NSHomeDirectory() stringByAppendingPathComponent:@"Pictures"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:pics]) {
            NSButton *picBtn = [NSButton buttonWithTitle:@"Pictures" target:self action:@selector(openPictures:)];
            picBtn.bezelStyle = NSBezelStyleRounded;
            picBtn.controlSize = NSControlSizeLarge;
            picBtn.focusRingType = NSFocusRingTypeNone;
            [btns addArrangedSubview:picBtn];
        }
        [stack setCustomSpacing:22 afterView:sub];
        [stack addArrangedSubview:btns];

        NSTextField *hints = [NSTextField labelWithString:@"o open   •   n / p browse   •   Return grid   •   / search   •   m mark   •   q quit"];
        hints.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular];
        hints.textColor = [NSColor colorWithCalibratedWhite:1 alpha:0.42];
        [stack setCustomSpacing:26 afterView:btns];
        [stack addArrangedSubview:hints];

        [ev addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.centerXAnchor constraintEqualToAnchor:ev.centerXAnchor],
            [stack.centerYAnchor constraintEqualToAnchor:ev.centerYAnchor constant:8]
        ]];
        [self addSubview:ev];
        _emptyView = ev;
    }
    _emptyView.hidden = NO;
    _bgLayer.hidden = _auraLayer.hidden = _imgLayer.hidden = _gridLayer.hidden = _markBadge.hidden = YES;
    _barBg.hidden = YES;
    NSRect b = self.superview ? self.superview.bounds : self.bounds;
    if (self.superview) self.frame = b;
    _dropRing.frame = CGRectInset(self.bounds, 28, 28);
    self.window.title = @"msxiv";
}

- (void)openPanel:(id)sender {
    (void)sender;
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseFiles = YES; p.canChooseDirectories = YES; p.allowsMultipleSelection = YES;
    [p beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) {
        if (r != NSModalResponseOK || !p.URLs.count) return;
        NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:p.URLs.count];
        for (NSURL *u in p.URLs) if (u.isFileURL) [paths addObject:u.path];
        if (paths.count) [self openPaths:paths];
    }];
}

- (void)openPictures:(id)sender {
    (void)sender;
    [self openPaths:@[[NSHomeDirectory() stringByAppendingPathComponent:@"Pictures"]]];
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    (void)sender;
    if (_dropRing) {
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        _dropRing.frame = CGRectInset(self.bounds, 16, 16);
        _dropRing.hidden = NO;
        [CATransaction commit];
    }
    return NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    if (_dropRing) {
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        _dropRing.hidden = YES;
        [CATransaction commit];
    }
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    [self draggingExited:sender];
    NSArray<NSURL *> *urls = [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
                                                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) if (u.isFileURL) [paths addObject:u.path];
    if (!paths.count) return NO;
    [self openPaths:paths];
    return YES;
}

- (void)layoutContent {
    if (!g_list.count) {
        if (_dropRing) {
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            _dropRing.frame = CGRectInset(self.bounds, 28, 28);
            [CATransaction commit];
        }
        return;
    }
    if (_emptyView && !_emptyView.hidden) {
        _emptyView.hidden = YES;
        _barBg.hidden = !_bar;
        if (self.superview) {
            NSRect b = self.superview.bounds;
            self.frame = _bar ? NSMakeRect(0, BAR_H, b.size.width, b.size.height - BAR_H) : b;
        }
    }
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _bgLayer.frame = self.bounds;
    _bgLayer.hidden = _thumb || !_ambient || !_cur || !_cur->bg;
    _auraLayer.hidden = !_cur || _bgLayer.hidden || !_cur->aura;
    _imgLayer.hidden = _thumb || !_cur; _gridLayer.hidden = !_thumb;
    _markBadge.hidden = _thumb || !g_list.count || !g_list.marked[_idx];
    if (!_markBadge.hidden) {
        CGFloat top = self.window.contentLayoutRect.size.height;
        CGFloat y = (top > 0 ? MIN(self.bounds.size.height, top - self.frame.origin.y) : self.bounds.size.height) - 24;
        _markBadge.position = CGPointMake(self.bounds.size.width - 26, MAX(24, y));
    }
    if (!_thumb && !_selLayer.hidden) { [self stopMotion]; _selLayer.hidden = YES; }
    if (_thumb) [self layoutThumbs];
    else if (_cur) {
        if (!_bgLayer.hidden) _bgLayer.contents = (__bridge id)_cur->bg;
        float bs = (float)(self.window.backingScaleFactor ?: 2.0), z = [self fitZoom];
        float dw = ((_rot & 1) ? _cur->h : _cur->w) * z / bs;
        float dh = ((_rot & 1) ? _cur->w : _cur->h) * z / bs;
        float mx = fmaxf(0, (dw - (float)self.bounds.size.width) * 0.5f);
        float my = fmaxf(0, (dh - (float)self.bounds.size.height) * 0.5f);
        _panX = fmaxf(-mx, fminf(mx, _panX)); _panY = fmaxf(-my, fminf(my, _panY));
        CGPoint pos = CGPointMake(self.bounds.size.width * 0.5 + _panX, self.bounds.size.height * 0.5 + _panY);
        _imgLayer.contents = (__bridge id)_cur->cg;
        _imgLayer.bounds = CGRectMake(0, 0, _cur->w / bs, _cur->h / bs);
        _imgLayer.position = pos;
        CATransform3D t = CATransform3DScale(CATransform3DIdentity, _flipH ? -z : z, _flipV ? -z : z, 1);
        _imgLayer.transform = _rot ? CATransform3DRotate(t, -_rot * M_PI_2, 0, 0, 1) : t;
        if (!_auraLayer.hidden) {
            _auraLayer.contents = (__bridge id)_cur->aura;
            CGFloat scale = (CGFloat)MASK / SAMPLE / bs;
            _auraLayer.bounds = CGRectMake(0, 0, _cur->w * scale, _cur->h * scale);
            _auraLayer.position = pos; _auraLayer.transform = _imgLayer.transform;
        }
        _imgLayer.minificationFilter = _imgLayer.magnificationFilter = _aa ? kCAFilterLinear : kCAFilterNearest;
        if (!_cur->isFull && !_cur->upgrading && _cur->cg && _idx < g_list.count) {
            float cw = (float)CGImageGetWidth(_cur->cg), ch = (float)CGImageGetHeight(_cur->cg);
            if ((float)_cur->w * z > cw * 1.05f || (float)_cur->h * z > ch * 1.05f)
                [self upgradeFullRes:_cur forKey:@(g_list.paths[_idx])];
        }
    }
    [CATransaction commit]; [self updateBar];
}

- (void)upgradeFullRes:(Img *)im forKey:(NSString *)key {
    if (!im || im->isFull || im->upgrading) return;
    im->upgrading = YES;
    __weak Viewer *ws = self;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        Img *full = decode_img(key.UTF8String, YES, NO, 0, 0);
        dispatch_async(dispatch_get_main_queue(), ^{
            im->upgrading = NO;
            if (!full || !full->cg) return;
            CGImageRelease(im->cg);
            im->cg = CGImageRetain(full->cg);
            im->w = full->w; im->h = full->h; im->isFull = YES;
            Viewer *st = ws;
            if (!st) return;
            [st->_cache setObject:im forKey:key cost:img_cost(im)];
            if (st->_cur == im && !st->_thumb) [st layoutContent];
        });
    }];
    op.queuePriority = NSOperationQueuePriorityVeryHigh;
    [_decQueue addOperation:op];
}

- (void)ensureAmbient:(Img *)im {
    if (!im || !_ambient || im->bg || !im->cg) return;
    CGImageRef cg = CGImageRetain(im->cg);
    __weak Viewer *ws = self;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        CGImageRef bg = NULL, aura = NULL;
        make_ambient(cg, &bg, &aura);
        CGImageRelease(cg);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (im->bg) { CGImageRelease(bg); CGImageRelease(aura); return; }
            im->bg = bg; im->aura = aura;
            Viewer *st = ws;
            if (st && st->_cur == im && !st->_thumb) [st layoutContent];
        });
    }];
    op.queuePriority = NSOperationQueuePriorityNormal;
    [_decQueue addOperation:op];
}

- (void)prefetch:(size_t)i {
    static const int off[] = { 1, -1 };
    uint64_t gen = _gen;
    BOOL amb = _ambient;
    CGSize dp = [self displayMaxPx];
    int maxW = (int)dp.width, maxH = (int)dp.height;
    for (int k = 0; k < 2 && g_list.count > 1; k++) {
        size_t ni = (size_t)(((int64_t)i + off[k] + (int64_t)g_list.count) % (int64_t)g_list.count);
        NSString *key = @(g_list.paths[ni]);
        if ([_cache objectForKey:key] || [_inflight containsObject:key]) continue;
        [_inflight addObject:key];
        __weak Viewer *ws = self;
        NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
            Viewer *st = ws;
            if (!st || st->_gen != gen) {
                dispatch_async(dispatch_get_main_queue(), ^{ Viewer *s2 = ws; if (s2) [s2->_inflight removeObject:key]; });
                return;
            }
            Img *im = decode_img(key.UTF8String, YES, amb, maxW, maxH);
            if (im) [st->_cache setObject:im forKey:key cost:img_cost(im)];
            dispatch_async(dispatch_get_main_queue(), ^{ Viewer *s2 = ws; if (s2) [s2->_inflight removeObject:key]; });
        }];
        op.queuePriority = NSOperationQueuePriorityLow;
        [_decQueue addOperation:op];
    }
}

- (void)showIndex:(size_t)i {
    if (!g_list.count) return;
    _idx = i % g_list.count;
    _gen++;
    if (_thumb) { _reveal = YES; [self layoutContent]; return; }
    _panX = _panY = 0; _rot = 0; _flipH = _flipV = NO;
    if (_mode == SC_ZOOM) _mode = SC_DOWN;
    NSString *key = @(g_list.paths[_idx]);
    Img *hit = [_cache objectForKey:key];
    if (hit) { _cur = hit; [self layoutContent]; [self ensureAmbient:hit]; [self prefetch:_idx]; return; }
    CGSize dp = [self displayMaxPx];
    int maxW = (int)dp.width, maxH = (int)dp.height;
    if (!_cur && _gridLayer.hidden) {
        Img *im = _cur = decode_img(key.UTF8String, NO, NO, maxW, maxH);
        [self layoutContent];
        if (im) {
            [_cache setObject:im forKey:key cost:img_cost(im)];
            [self ensureAmbient:im];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self prefetch:self->_idx]; });
        return;
    }
    if (!_gridLayer.hidden) {
        id pObj = [_tcache objectForKey:key];
        CGImageRef preview = (pObj && pObj != NSNull.null) ? (__bridge CGImageRef)pObj : NULL;
        _cur = nil;
        if (preview) {
            _cur = [Img new]; _cur->cg = CGImageRetain(preview);
            _cur->w = (int)CGImageGetWidth(preview); _cur->h = (int)CGImageGetHeight(preview);
            _cur->isFull = YES;
        }
        [self layoutContent];
    } else [self updateBar];
    uint64_t gen = _gen;
    __weak Viewer *ws = self;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        Viewer *st0 = ws;
        if (!st0 || st0->_gen != gen) return;
        Img *im = decode_img(key.UTF8String, YES, NO, maxW, maxH);
        dispatch_async(dispatch_get_main_queue(), ^{
            Viewer *st = ws;
            if (!st) return;
            if (im) [st->_cache setObject:im forKey:key cost:img_cost(im)];
            if (st->_gen == gen && !st->_thumb && st->_idx < g_list.count && [key isEqualToString:@(g_list.paths[st->_idx])]) {
                st->_cur = im; [st layoutContent]; [st ensureAmbient:im]; [st prefetch:st->_idx];
            }
        });
    }];
    op.queuePriority = NSOperationQueuePriorityVeryHigh;
    [_decQueue addOperation:op];
}

- (void)resetGrid {
    [_thumbQueue cancelAllOperations];
    [_tileOps removeAllObjects];
    [_thumbInflight removeAllObjects];
    _scroll = 0; [self stopMotion];
    for (CALayer *tile in _tiles.allValues) {
        [tile removeFromSuperlayer];
        tile.contents = nil;
        if (_tilePool.count < 128) [_tilePool addObject:tile];
    }
    [_tiles removeAllObjects];
}

- (void)mergeList:(FileList)nl target:(NSString *)tname {
    if (!nl.count) { list_free(&nl); return; }
    uint8_t mk = g_list.count ? g_list.marked[0] : 0;
    list_free(&g_list); g_list = nl; _idx = find_target(&g_list, tname.UTF8String);
    if (mk) { g_list.marked[_idx] = 1; _markedCount = 1; } else _markedCount = 0;
    search_free(&g_search);
    if (_searching) { search_build(&g_search, &g_list); [self applySearchJump:YES]; }
    [self resetGrid];
    if (_thumb) [self showIndex:_idx]; else { [self updateBar]; [self prefetch:_idx]; }
}

- (void)openPaths:(NSArray<NSString *> *)paths {
    if (!paths.count) return;
    _openGen++;
    [_decQueue cancelAllOperations];
    [_inflight removeAllObjects];
    [self resetGrid];
    _cur = nil; [_cache removeAllObjects]; [_tcache removeAllObjects];
    search_free(&g_search); _searching = NO; _markedCount = 0;
    list_free(&g_list);
    NSString *bgDir = nil, *bgTarget = nil;
    if (paths.count == 1) {
        const char *p = paths[0].UTF8String;
        struct stat st;
        if (stat(p, &st) != 0) return;
        if (S_ISDIR(st.st_mode)) g_list = scan_dir(p, g_opt.hidden);
        else {
            g_list.count = 1; g_list.paths = malloc(sizeof(char *)); g_list.paths[0] = strdup(p); g_list.marked = calloc(1, 1);
            const char *sl = strrchr(p, '/'); bgTarget = @(sl ? sl + 1 : p);
            bgDir = sl ? (sl == p ? @"/" : [[NSString alloc] initWithBytes:p length:(NSUInteger)(sl - p) encoding:NSUTF8StringEncoding]) : @".";
        }
    } else {
        g_list.paths = malloc(paths.count * sizeof(char *)); g_list.marked = calloc(paths.count, 1);
        for (NSString *s in paths) { struct stat st; if (stat(s.UTF8String, &st) == 0 && S_ISREG(st.st_mode)) g_list.paths[g_list.count++] = strdup(s.UTF8String); }
    }
    if (!g_list.count) { list_free(&g_list); [self showEmpty]; return; }
    [self showIndex:0];
    [self.window makeKeyAndOrderFront:nil]; [self.window makeFirstResponder:self]; [NSApp activateIgnoringOtherApps:YES];
    uint64_t og = _openGen;
    if (bgDir) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FileList nl = scan_dir(bgDir.UTF8String, g_opt.hidden);
        dispatch_async(dispatch_get_main_queue(), ^{
            FileList tmp = nl;
            if (self->_openGen == og) [self mergeList:tmp target:bgTarget];
            else list_free(&tmp);
        });
    });
}

- (void)step:(int)d {
    if (!g_list.count) return;
    size_t ni = (size_t)(((int64_t)_idx + d + (int64_t)g_list.count * 1000) % (int64_t)g_list.count);
    [self showIndex:ni];
}

- (void)moveRow:(int)dir {
    size_t cols = [self thumbCols];
    if (dir < 0) { if (_idx >= cols) [self showIndex:_idx - cols]; }
    else if (g_list.count && _idx / cols < (g_list.count - 1) / cols)
        [self showIndex:MIN(_idx + cols, g_list.count - 1)];
}

- (void)stepZoom:(int)dir {
    float cur = [self fitZoom], tgt = cur;
    int n = (int)(sizeof(ZOOMS) / sizeof(ZOOMS[0]));
    if (dir > 0) { for (int i = 0; i < n; i++) if (ZOOMS[i] > cur + 0.01f) { tgt = ZOOMS[i]; break; } }
    else { for (int i = n - 1; i >= 0; i--) if (ZOOMS[i] < cur - 0.01f) { tgt = ZOOMS[i]; break; } }
    _mode = SC_ZOOM; _zoom = tgt; [self layoutContent];
}

- (void)quit {
    static BOOL printed = NO;
    if (g_opt.out_marked && !printed) {
        printed = YES;
        for (size_t i = 0; i < g_list.count; i++) if (g_list.marked[i]) puts(g_list.paths[i]);
        fflush(stdout);
    }
    [NSApp terminate:nil];
}

- (void)keyDown:(NSEvent *)e {
    NSEventModifierFlags m = e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    unichar ch = e.charactersIgnoringModifiers.length ? [e.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if ((m & NSEventModifierFlagCommand) && (ch == 'q' || ch == 'w')) { [self quit]; return; }
    if ((m & NSEventModifierFlagCommand) && ch == 'o') { [self openPanel:nil]; return; }
    if (!g_list.count) {
        if (ch == 'q' || e.keyCode == 53) [self quit];
        else if (ch == 'o' || e.keyCode == 36 || e.keyCode == 76) [self openPanel:nil];
        return;
    }
    if (_searching) {
        if (e.keyCode == 53) { [self endSearch:YES]; return; }
        if (e.keyCode == 36 || e.keyCode == 76) { [self endSearch:NO]; return; }
        if (e.keyCode == 48 || e.keyCode == 125 || e.keyCode == 126 ||
            ((m & NSEventModifierFlagControl) && (ch == 'n' || ch == 'p'))) {
            if (g_search.match_count) {
                BOOL prev = (e.keyCode == 126) || (e.keyCode == 48 && (m & NSEventModifierFlagShift)) || ((m & NSEventModifierFlagControl) && ch == 'p');
                _matchPos = prev ? (_matchPos + g_search.match_count - 1) % g_search.match_count : (_matchPos + 1) % g_search.match_count;
                [self showIndex:g_search.matches[_matchPos]];
            }
            return;
        }
        if (e.keyCode == 51) {
            if (m & NSEventModifierFlagCommand) _qlen = 0;
            else if (_qlen > 0) {
                _qlen--;
                while (_qlen > 0 && ((unsigned char)_qbuf[_qlen] & 0xC0) == 0x80) _qlen--;
            }
            _qbuf[_qlen] = '\0';
            [self applySearchJump:YES];
            return;
        }
        if ((m & NSEventModifierFlagControl) && ch == 'u') { _qlen = 0; _qbuf[0] = '\0'; [self applySearchJump:YES]; return; }
        if ((m & NSEventModifierFlagControl) && ch == 'w') {
            while (_qlen > 0 && _qbuf[_qlen - 1] == ' ') _qlen--;
            while (_qlen > 0 && _qbuf[_qlen - 1] != ' ') _qlen--;
            _qbuf[_qlen] = '\0';
            [self applySearchJump:YES];
            return;
        }
        if (!(m & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) {
            NSString *chars = e.characters;
            if (chars.length) {
                const char *u = chars.UTF8String;
                size_t ul = strlen(u);
                if (ul > 0 && (unsigned char)u[0] >= 0x20 && (unsigned char)u[0] != 0x7F && _qlen + ul < sizeof(_qbuf) - 1) {
                    memcpy(_qbuf + _qlen, u, ul);
                    _qlen += ul;
                    _qbuf[_qlen] = '\0';
                    [self applySearchJump:YES];
                }
            }
        }
        return;
    }
    float px = (float)self.bounds.size.width * 0.2f, py = (float)self.bounds.size.height * 0.2f;
    switch (e.keyCode) {
        case 53: [self quit]; return;
        case 36: case 76: _thumb = !_thumb; [self showIndex:_idx]; return;
        case 51: case 123: [self step:-1]; return;
        case 124: [self step:+1]; return;
        case 125: if (_thumb) [self moveRow:1]; else { _panY += py; [self layoutContent]; } return;
        case 126: if (_thumb) [self moveRow:-1]; else { _panY -= py; [self layoutContent]; } return;
    }
    switch (ch) {
        case 'o': [self openPanel:nil]; break;
        case 'q': [self quit]; break;
        case 'n': case ' ': [self step:(m & NSEventModifierFlagOption) ? -1 : +1]; break;
        case 'p': [self step:-1]; break; case ']': [self step:+10]; break; case '[': [self step:-10]; break;
        case 'g': [self showIndex:0]; break;
        case 'G': [self showIndex:g_list.count - 1]; break;
        case 'h': if (_thumb) [self step:-1]; else { _panX += px; [self layoutContent]; } break;
        case 'l': if (_thumb) [self step:+1]; else { _panX -= px; [self layoutContent]; } break;
        case 'j': if (_thumb) [self moveRow:1]; else { _panY += py; [self layoutContent]; } break;
        case 'k': if (_thumb) [self moveRow:-1]; else { _panY -= py; [self layoutContent]; } break;
        case '=': [self stepZoom:+1]; break; case '-': [self stepZoom:-1]; break;
        case '+': _mode = SC_ZOOM; _zoom = 1.f; [self layoutContent]; break;
        case 'w': _mode = SC_DOWN; _panX = _panY = 0; [self layoutContent]; break;
        case 'W': _mode = SC_FIT;  _panX = _panY = 0; [self layoutContent]; break;
        case 'F': _mode = SC_FILL; _panX = _panY = 0; [self layoutContent]; break;
        case '>': _rot = (_rot + 1) & 3; [self layoutContent]; break;
        case '<': _rot = (_rot + 3) & 3; [self layoutContent]; break;
        case '?': _rot = (_rot + 2) & 3; [self layoutContent]; break;
        case '|': _flipH = !_flipH; [self layoutContent]; break; case '_': _flipV = !_flipV; [self layoutContent]; break;
        case 'i':
            _inv = !_inv;
            self.layerUsesCoreImageFilters = _inv;
            if (_inv && !_invFilter) _invFilter = [CIFilter filterWithName:@"CIColorInvert"];
            _imgLayer.filters = _inv ? @[_invFilter] : nil;
            [self updateBar];
            break;
        case 'a': _aa = !_aa; [self layoutContent]; break;
        case 'm': {
            if (!g_list.count) break;
            g_list.marked[_idx] ^= 1;
            BOOL on = g_list.marked[_idx] != 0;
            _markedCount = on ? _markedCount + 1 : (_markedCount ? _markedCount - 1 : 0);
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            CALayer *tile = _tiles[@(_idx)];
            if (tile) {
                tile.borderWidth = on ? 2 : 0;
                tile.sublayers.firstObject.hidden = !on;
            }
            _markBadge.hidden = _thumb || !on;
            if (!_markBadge.hidden) {
                CGFloat top = self.window.contentLayoutRect.size.height;
                CGFloat y = (top > 0 ? MIN(self.bounds.size.height, top - self.frame.origin.y) : self.bounds.size.height) - 24;
                _markBadge.position = CGPointMake(self.bounds.size.width - 26, MAX(24, y));
            }
            [CATransaction commit];
            if (g_list.count > 1) { [self step:+1]; break; }
            if (!_thumb && on) {
                CABasicAnimation *pop = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
                pop.fromValue = @0.65; pop.toValue = @1.0; pop.duration = 0.14;
                pop.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                [_markBadge addAnimation:pop forKey:@"pop"];
            }
            [self updateBar];
            break;
        }
        case 'f': [self.window toggleFullScreen:nil]; break;
        case '/':
            if (!g_list.count) break;
            _searching = YES; _qlen = 0; _qbuf[0] = '\0'; _preSearchIdx = _idx; _matchPos = 0;
            if (g_search.count != g_list.count) search_build(&g_search, &g_list);
            g_search.prev_qlen = 0; g_search.prev_q[0] = '\0';
            if (_barBg.hidden) {
                _barBg.hidden = NO;
                NSRect b = self.superview.bounds;
                self.frame = NSMakeRect(0, BAR_H, b.size.width, b.size.height - BAR_H);
            }
            [self updateBar];
            break;
        case 'B': _ambient = !_ambient; if (_ambient && _cur) [self ensureAmbient:_cur]; [self layoutContent]; break;
        case 'b': { _bar = !_bar; _barBg.hidden = !_bar; NSRect b = self.superview.bounds; self.frame = _bar ? NSMakeRect(0, BAR_H, b.size.width, b.size.height - BAR_H) : b; break; }
    }
}

- (void)magnifyWithEvent:(NSEvent *)e { if (!_thumb) { _zoom = fmaxf(0.05f, fminf(32.f, [self fitZoom] * (1.f + (float)e.magnification))); _mode = SC_ZOOM; [self layoutContent]; } }
- (void)scrollWheel:(NSEvent *)e {
    if (_thumb) {
        CGFloat delta = e.scrollingDeltaY;
        if (!delta) return;
        if (e.hasPreciseScrollingDeltas) {
            [self stopMotion];
            _from = _goal = _scroll = MAX(0, MIN(_limit, _scroll - delta));
            [CATransaction begin]; [CATransaction setDisableActions:YES];
            [self drawGrid:NO]; [CATransaction commit];
        } else {
            _goal = MAX(0, MIN(_limit, _goal - delta * CELL / 3.));
            [self glide];
        }
        return;
    }
    _panX += (float)e.scrollingDeltaX * 1.5f; _panY -= (float)e.scrollingDeltaY * 1.5f;
    [self layoutContent];
}
- (void)mouseDown:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    if (_thumb) {
        // A display-link tick may have queued the next row before this click.
        CALayer *grid = _gridLayer.presentationLayer ?: _gridLayer;
        CGPoint point = [grid convertPoint:p fromLayer:grid.superlayer];
        if (!CGRectContainsPoint(grid.bounds, point)) return;
        for (CALayer *tile in grid.sublayers) {
            if (!tile.name || !CGRectContainsPoint(tile.frame, point)) continue;
            size_t i = tile.name.integerValue;
            if (i < g_list.count) { _thumb = NO; [self showIndex:i]; }
            break;
        }
        return;
    }
    _drag = YES; _dragPt = p;
}
- (void)mouseDragged:(NSEvent *)e { if (_drag && !_thumb) { NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; _panX += (float)(p.x - _dragPt.x); _panY += (float)(p.y - _dragPt.y); _dragPt = p; [self layoutContent]; } }
- (void)mouseUp:(NSEvent *)e { (void)e; _drag = NO; }
@end

@interface AppDel : NSObject <NSApplicationDelegate>
@property (nonatomic, weak) Viewer *viewer;
@end
@implementation AppDel
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n;
    if (!g_list.count) {
        [self.viewer showEmpty];
        [self.viewer.window makeKeyAndOrderFront:nil];
        [self.viewer.window makeFirstResponder:self.viewer];
        [NSApp activateIgnoringOtherApps:YES];
    }
}
- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
    (void)app;
    NSMutableArray<NSString *> *ps = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) if (u.isFileURL) [ps addObject:u.path];
    if (ps.count) [self.viewer openPaths:ps];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)s { (void)s; return YES; }
@end

static void usage(FILE *f) {
    fprintf(f,
        "Usage: msxiv [options] [file|dir ...]\n"
        "\n"
        "Options:\n"
        "  -t             Start in thumbnail grid mode\n"
        "  -f             Start in fullscreen\n"
        "  -b             Hide bottom status bar\n"
        "  -H             Include hidden dotfiles\n"
        "  -o             Print marked image paths to stdout on quit\n"
        "  -n NUM         Start at 1-based image index NUM\n"
        "  --bench        Benchmark first-frame readiness and exit\n"
        "  -v, --version  Show version\n"
        "  -h, --help     Show this help\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        double t0 = now_us();
        const char **in = malloc((size_t)(argc + 1) * sizeof(char *));
        size_t nin = 0;
        BOOL endOpts = NO;
        for (int i = 1; i < argc; i++) {
            const char *a = argv[i];
            if (!endOpts && !strncmp(a, "-psn_", 5)) continue;
            if (!endOpts && !strcmp(a, "--")) { endOpts = YES; continue; }
            if (!endOpts && (!strcmp(a, "-h") || !strcmp(a, "--help"))) { usage(stdout); free(in); return 0; }
            if (!endOpts && (!strcmp(a, "-v") || !strcmp(a, "--version"))) { puts("msxiv 1.0"); free(in); return 0; }
            if (!endOpts && !strcmp(a, "-t")) g_opt.thumb = 1;
            else if (!endOpts && !strcmp(a, "-f")) g_opt.full = 1;
            else if (!endOpts && !strcmp(a, "-b")) g_opt.nobar = 1;
            else if (!endOpts && !strcmp(a, "-H")) g_opt.hidden = 1;
            else if (!endOpts && !strcmp(a, "-o")) g_opt.out_marked = 1;
            else if (!endOpts && (!strcmp(a, "-bench") || !strcmp(a, "--bench"))) g_opt.bench = 1;
            else if (!endOpts && !strcmp(a, "-n")) {
                if (i + 1 >= argc) { fprintf(stderr, "msxiv: option '-n' requires an argument\n"); free(in); return 2; }
                g_opt.idx = atoi(argv[++i]);
            }
            else if (!endOpts && a[0] == '-' && a[1] != '\0') {
                fprintf(stderr, "msxiv: unknown option '%s'\nTry 'msxiv --help' for more information.\n", a);
                free(in); return 2;
            }
            else in[nin++] = a;
        }
        NSString *bgDir = nil, *bgTarget = nil;
        if (nin > 0) {
            if (nin == 1) {
                const char *p = in[0];
                struct stat st;
                if (stat(p, &st) != 0) { fprintf(stderr, "msxiv: cannot open '%s'\n", p); return 1; }
                if (S_ISDIR(st.st_mode)) g_list = scan_dir(p, g_opt.hidden);
                else {
                    g_list.count = 1; g_list.paths = malloc(sizeof(char *)); g_list.paths[0] = strdup(p); g_list.marked = calloc(1, 1);
                    const char *sl = strrchr(p, '/'); bgTarget = @(sl ? sl + 1 : p);
                    bgDir = sl ? (sl == p ? @"/" : [[NSString alloc] initWithBytes:p length:(NSUInteger)(sl - p) encoding:NSUTF8StringEncoding]) : @".";
                }
            } else {
                g_list.paths = malloc(nin * sizeof(char *)); g_list.marked = calloc(nin, 1);
                for (size_t i = 0; i < nin; i++) { struct stat st; if (stat(in[i], &st) == 0 && S_ISREG(st.st_mode)) g_list.paths[g_list.count++] = strdup(in[i]); }
            }
        }
        free(in);
        if (nin > 0 && !g_list.count) { fprintf(stderr, "msxiv: no images\n"); return 1; }
        if (g_opt.bench && !g_list.count) { fprintf(stderr, "msxiv: --bench requires a path\n"); return 1; }

        if (g_opt.bench) {
            Img *im = decode_img(g_list.paths[0], NO, NO, 0, 0);
            CALayer *l = [CALayer layer];
            if (im) l.contents = (__bridge id)im->cg;
            double t_ready = now_us() - t0, t_bg0 = now_us();
            size_t total = g_list.count, sidx = 0;
            if (bgDir) { FileList nl = scan_dir(bgDir.UTF8String, g_opt.hidden); total = nl.count; sidx = find_target(&nl, bgTarget.UTF8String); list_free(&nl); }
            printf("[msxiv --bench] first_frame_ready=%.2fms (%dx%d) bg_dir_scan=%.2fms (images=%zu start_idx=%zu)\n",
                   t_ready / 1000.0, im ? im->w : 0, im ? im->h : 0, (now_us() - t_bg0) / 1000.0, total, sidx + 1);
            list_free(&g_list); return 0;
        }

        // Overlap first-frame decode with AppKit/NSWindow initialization (~80-95ms).
        size_t startIdx = (g_opt.idx > 0 && (size_t)(g_opt.idx - 1) < g_list.count) ? (size_t)(g_opt.idx - 1) : 0;
        __block Img *earlyImg = nil;
        dispatch_group_t earlyGroup = nil;
        if (g_list.count && !g_opt.thumb) {
            const char *firstPath = g_list.paths[startIdx];
            earlyGroup = dispatch_group_create();
            dispatch_group_async(earlyGroup, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                earlyImg = decode_img(firstPath, YES, NO, 2200, 1520);
            });
        }

        [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSRect initRect = NSMakeRect(0, 0, 1100, 760);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:initRect
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
                                                      backing:NSBackingStoreBuffered defer:NO];
        win.opaque = NO;
        win.backgroundColor = [NSColor clearColor];
        win.titlebarAppearsTransparent = YES;
        win.movableByWindowBackground = NO;
        win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        [win center];

        NSView *inner = [[NSView alloc] initWithFrame:initRect];
        inner.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        inner.wantsLayer = YES; inner.layer.backgroundColor = [NSColor clearColor].CGColor;

        NSVisualEffectView *ve = [[NSVisualEffectView alloc] initWithFrame:initRect];
        ve.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        ve.material = NSVisualEffectMaterialHUDWindow;
        ve.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        ve.state = NSVisualEffectStateActive;
        [ve addSubview:inner];
        win.contentView = ve;

        CGFloat bh = g_opt.nobar ? 0 : BAR_H;
        Viewer *v = [[Viewer alloc] initWithFrame:NSMakeRect(0, bh, 1100, 760 - bh)];
        v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; [inner addSubview:v];

        NSColor *fg = [NSColor colorWithCalibratedWhite:1.0 alpha:0.92];
        NSView *bar = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 1100, BAR_H)];
        bar.wantsLayer = YES;
        bar.layer.backgroundColor = [NSColor colorWithCalibratedWhite:0.0 alpha:0.32].CGColor;
        bar.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin; bar.hidden = g_opt.nobar;
        CALayer *sep = [CALayer layer]; CGFloat hairline = 1 / win.backingScaleFactor;
        sep.frame = CGRectMake(0, BAR_H - hairline, bar.bounds.size.width, hairline);
        sep.autoresizingMask = kCALayerWidthSizable;
        sep.backgroundColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.12].CGColor;
        [bar.layer addSublayer:sep];
        NSFont *font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        NSTextField *lb = [NSTextField labelWithString:@""], *rb = [NSTextField labelWithString:@""];
        lb.textColor = fg; lb.font = font; lb.lineBreakMode = NSLineBreakByTruncatingMiddle;
        rb.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.75]; rb.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium]; rb.alignment = NSTextAlignmentRight;
        [bar addSubview:lb]; [bar addSubview:rb]; [inner addSubview:bar];
        v.barBg = bar; v.leftBar = lb; v.rightBar = rb;

        AppDel *del = [AppDel new]; del.viewer = v; [NSApp setDelegate:del];
        [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification object:win queue:nil usingBlock:^(NSNotification *n){ (void)n; [v quit]; }];
        if (g_list.count) {
            if (earlyGroup) {
                dispatch_group_wait(earlyGroup, DISPATCH_TIME_FOREVER);
                if (earlyImg) [v seedImage:earlyImg forKey:@(g_list.paths[startIdx])];
            }
            [v showIndex:startIdx];
            [win makeKeyAndOrderFront:nil]; [win makeFirstResponder:v]; [NSApp activateIgnoringOtherApps:YES];
            if (g_opt.full) [win toggleFullScreen:nil];
        }

        if (bgDir) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            FileList nl = scan_dir(bgDir.UTF8String, g_opt.hidden);
            dispatch_async(dispatch_get_main_queue(), ^{ [v mergeList:nl target:bgTarget]; });
        });
        [NSApp run]; list_free(&g_list); return 0;
    }
}
