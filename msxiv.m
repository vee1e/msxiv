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
static struct { int thumb, full, nobar, hidden, out_marked, bench, idx; } g_opt;
static FileList g_list;

static void list_free(FileList *l) {
    if (!l->arena && l->paths) for (size_t i = 0; i < l->count; i++) free(l->paths[i]);
    free(l->arena); free(l->paths); free(l->marked); memset(l, 0, sizeof(*l));
}
static int cmp_str(const void *a, const void *b) { return strcmp(*(const char *const *)a, *(const char *const *)b); }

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
            if (d->d_type != DT_REG) { struct stat st; if (fstatat(fd, d->d_name, &st, 0) != 0 || !S_ISREG(st.st_mode)) continue; }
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
    free(offs); qsort(l.paths, cnt, sizeof(char *), cmp_str);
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

@interface Img : NSObject { @public CGImageRef cg, bg; int w, h; uint64_t fsize; BOOL hasTrans; } @end
@implementation Img - (void)dealloc { CGImageRelease(cg); CGImageRelease(bg); } @end

static CGImageRef make_ambient_bg(CGImageRef src, BOOL *hasTrans) {
    if (hasTrans) *hasTrans = NO;
    if (!src) return NULL;
    enum { S = 32, R = 4 };
    uint8_t buf[S * S * 4], tmp[S * S * 4];
    memset(buf, 0, sizeof(buf));
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(buf, S, S, 8, S * 4, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (!ctx) { CGColorSpaceRelease(cs); return NULL; }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, S, S), src);
    BOOL trans = NO;
    for (int i = 0; i < S * S; i++) {
        uint8_t a = buf[i * 4 + 3];
        if (a < 250) { trans = YES; break; }
    }
    if (hasTrans) *hasTrans = trans;
    for (int pass = 0; pass < 3; pass++) {
        for (int y = 0; y < S; y++) {
            for (int x = 0; x < S; x++) {
                int r = 0, g = 0, b = 0, c = 0;
                for (int k = -R; k <= R; k++) {
                    int nx = x + k < 0 ? 0 : (x + k >= S ? S - 1 : x + k);
                    uint8_t *p = buf + (y * S + nx) * 4;
                    r += p[0]; g += p[1]; b += p[2]; c++;
                }
                uint8_t *o = tmp + (y * S + x) * 4;
                o[0] = (uint8_t)(r / c); o[1] = (uint8_t)(g / c); o[2] = (uint8_t)(b / c); o[3] = 255;
            }
        }
        for (int y = 0; y < S; y++) {
            for (int x = 0; x < S; x++) {
                int r = 0, g = 0, b = 0, c = 0;
                for (int k = -R; k <= R; k++) {
                    int ny = y + k < 0 ? 0 : (y + k >= S ? S - 1 : y + k);
                    uint8_t *p = tmp + (ny * S + x) * 4;
                    r += p[0]; g += p[1]; b += p[2]; c++;
                }
                uint8_t *o = buf + (y * S + x) * 4;
                o[0] = (uint8_t)(r / c); o[1] = (uint8_t)(g / c); o[2] = (uint8_t)(b / c); o[3] = 255;
            }
        }
    }
    float sat = trans ? 1.55f : 1.35f, gain = trans ? 0.72f : 0.52f;
    for (int i = 0; i < S * S; i++) {
        uint8_t *p = buf + i * 4;
        float r = p[0], g = p[1], b = p[2], lum = 0.299f * r + 0.587f * g + 0.114f * b;
        r = (lum + (r - lum) * sat) * gain;
        g = (lum + (g - lum) * sat) * gain;
        b = (lum + (b - lum) * sat) * gain;
        p[0] = (uint8_t)(r < 0 ? 0 : (r > 255 ? 255 : r));
        p[1] = (uint8_t)(g < 0 ? 0 : (g > 255 ? 255 : g));
        p[2] = (uint8_t)(b < 0 ? 0 : (b > 255 ? 255 : b));
        p[3] = 255;
    }
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx); CGColorSpaceRelease(cs);
    return out;
}

static Img *decode_img(const char *path, BOOL eager) {
    struct stat st;
    if (stat(path, &st) != 0 || !st.st_size) return nil;
    CFURLRef u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageSourceRef s = u ? CGImageSourceCreateWithURL(u, NULL) : NULL;
    if (u) CFRelease(u);
    if (!s) return nil;
    CGImageRef cg = CGImageSourceCreateImageAtIndex(s, 0, eager ? (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCacheImmediately: @YES} : NULL);
    CFRelease(s);
    if (!cg) return nil;
    Img *im = [Img new]; im->cg = cg; im->w = (int)CGImageGetWidth(cg); im->h = (int)CGImageGetHeight(cg); im->fsize = (uint64_t)st.st_size;
    return im;
}

enum { SC_DOWN = 0, SC_FIT, SC_FILL, SC_ZOOM };
static const float ZOOMS[] = { 0.125f, 0.25f, 0.5f, 0.75f, 1.f, 1.5f, 2.f, 4.f, 8.f, 16.f };
static const int BAR_H = 24, THUMB_SZ = 140, THUMB_PAD = 10;

@interface Viewer : NSView {
    CALayer *_bgLayer, *_imgLayer, *_gridLayer;
    CAGradientLayer *_haloLayer;
    NSCache *_cache, *_tcache;
    dispatch_queue_t _q;
    Img *_cur;
    size_t _idx;
    int _mode, _rot, _scrollRow;
    float _zoom, _panX, _panY;
    BOOL _flipH, _flipV, _inv, _aa, _thumb, _bar, _ambient, _drag;
    NSPoint _dragPt;
}
@property (nonatomic, strong) NSTextField *leftBar, *rightBar;
@property (nonatomic, strong) NSView *barBg;
- (void)showIndex:(size_t)i;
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
    _bgLayer.contentsGravity = kCAGravityResizeAspectFill;
    _bgLayer.magnificationFilter = kCAFilterLinear;
    _bgLayer.minificationFilter = kCAFilterLinear;
    _bgLayer.opacity = 0.78f;
    _bgLayer.masksToBounds = YES;
    [self.layer addSublayer:_bgLayer];
    _haloLayer = [CAGradientLayer layer];
    _haloLayer.type = kCAGradientLayerRadial;
    _haloLayer.startPoint = CGPointMake(0.5, 0.5);
    _haloLayer.endPoint = CGPointMake(1.0, 1.0);
    _haloLayer.colors = @[
        (__bridge id)[NSColor colorWithCalibratedWhite:0.04 alpha:0.88].CGColor,
        (__bridge id)[NSColor colorWithCalibratedWhite:0.04 alpha:0.78].CGColor,
        (__bridge id)[NSColor colorWithCalibratedWhite:0.04 alpha:0.24].CGColor,
        (__bridge id)[NSColor colorWithCalibratedWhite:0.04 alpha:0.00].CGColor
    ];
    _haloLayer.locations = @[@0.0, @0.58, @0.84, @1.0];
    _haloLayer.hidden = YES;
    [self.layer addSublayer:_haloLayer];
    [self.layer addSublayer:(_imgLayer = [CALayer layer])];
    [self.layer addSublayer:(_gridLayer = [CALayer layer])];
    _cache = [NSCache new]; _cache.countLimit = 16;
    _tcache = [NSCache new]; _tcache.countLimit = 512;
    _q = dispatch_queue_create("msxiv.dec", DISPATCH_QUEUE_CONCURRENT);
    _aa = YES; _ambient = YES; _zoom = 1.f; _bar = !g_opt.nobar; _thumb = g_opt.thumb != 0;
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; [self layoutContent]; }
- (int)thumbCols { int c = (int)(self.bounds.size.width / (THUMB_SZ + THUMB_PAD)); return c < 1 ? 1 : c; }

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
    uint64_t b = _cur ? _cur->fsize : 0;
    NSString *sz = b < 1024 ? [NSString stringWithFormat:@"%lluB", b] : b < 1048576 ? [NSString stringWithFormat:@"%.1fK", b/1024.0] : [NSString stringWithFormat:@"%.1fM", b/1048576.0];
    _leftBar.stringValue = _cur ? [NSString stringWithFormat:@"%@ • %dx%d • %s", sz, _cur->w, _cur->h, fn] : @(fn);
    NSMutableString *r = [NSMutableString new];
    if (g_list.marked[_idx]) [r appendString:@"[*]  "];
    if (_inv) [r appendString:@"[INV]  "];
    if (_thumb) [r appendFormat:@"THUMBS  %zu/%zu", _idx + 1, g_list.count];
    else [r appendFormat:@"%d%%  %zu/%zu", (int)lroundf([self fitZoom] * 100.f), _idx + 1, g_list.count];
    _rightBar.stringValue = r;
    self.window.title = [NSString stringWithFormat:@"msxiv — %s (%zu/%zu)", fn, _idx + 1, g_list.count];
}

- (void)layoutThumbs {
    _gridLayer.sublayers = nil;
    int cell = THUMB_SZ + THUMB_PAD, cols = [self thumbCols], rowsVis = (int)(self.bounds.size.height / cell) + 2, curRow = (int)_idx / cols;
    if (curRow < _scrollRow) _scrollRow = curRow;
    if (curRow >= _scrollRow + rowsVis - 1) _scrollRow = curRow - (rowsVis - 2);
    if (_scrollRow < 0) _scrollRow = 0;
    CGFloat x0 = (self.bounds.size.width - cols * cell) * 0.5, vh = self.bounds.size.height;
    size_t first = (size_t)(_scrollRow * cols), last = first + (size_t)(rowsVis * cols);
    if (last > g_list.count) last = g_list.count;
    CGColorRef sel = [NSColor colorWithRed:0xeb/255.0 green:0xdb/255.0 blue:0xb2/255.0 alpha:1].CGColor;
    CGColorRef mrk = [NSColor colorWithRed:0xfa/255.0 green:0xbd/255.0 blue:0x2f/255.0 alpha:1].CGColor;
    for (size_t i = first; i < last; i++) {
        int r = (int)(i / (size_t)cols) - _scrollRow, c = (int)(i % (size_t)cols);
        CALayer *tile = [CALayer layer];
        tile.frame = CGRectMake(x0 + c * cell + THUMB_PAD * 0.5, vh - (r + 1) * cell + THUMB_PAD * 0.5, THUMB_SZ, THUMB_SZ);
        tile.contentsGravity = kCAGravityResizeAspect;
        tile.backgroundColor = [NSColor colorWithCalibratedWhite:0.0 alpha:0.28].CGColor;
        tile.cornerRadius = 8; tile.cornerCurve = kCACornerCurveContinuous; tile.masksToBounds = YES;
        if (i == _idx) { tile.borderWidth = 2.5; tile.borderColor = sel; } else if (g_list.marked[i]) { tile.borderWidth = 2.0; tile.borderColor = mrk; }
        NSString *key = @(g_list.paths[i]);
        id hit = [_tcache objectForKey:key];
        if (hit) tile.contents = hit;
        else {
            __weak Viewer *ws = self;
            dispatch_async(_q, ^{
                CFURLRef u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)key.UTF8String, (CFIndex)strlen(key.UTF8String), false);
                CGImageSourceRef s = u ? CGImageSourceCreateWithURL(u, NULL) : NULL;
                if (u) CFRelease(u);
                if (!s) return;
                NSDictionary *o = @{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES, (id)kCGImageSourceThumbnailMaxPixelSize:@(THUMB_SZ*2), (id)kCGImageSourceCreateThumbnailWithTransform:@YES};
                CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(s, 0, (__bridge CFDictionaryRef)o);
                CFRelease(s);
                Viewer *st = ws; if (!cg || !st) { CGImageRelease(cg); return; }
                [st->_tcache setObject:(__bridge_transfer id)cg forKey:key];
                dispatch_async(dispatch_get_main_queue(), ^{ Viewer *s2 = ws; if (s2 && s2->_thumb) [s2 layoutContent]; });
            });
        }
        [_gridLayer addSublayer:tile];
    }
}

- (void)layoutContent {
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _bgLayer.frame = self.bounds;
    _bgLayer.hidden = (_thumb || !_ambient || !_cur);
    _haloLayer.hidden = YES;
    _imgLayer.hidden = _thumb; _gridLayer.hidden = !_thumb;
    if (_thumb) [self layoutThumbs];
    else if (_cur) {
        if (_ambient) {
            if (!_cur->bg) _cur->bg = make_ambient_bg(_cur->cg, &_cur->hasTrans);
            _bgLayer.contents = (__bridge id)_cur->bg;
        }
        float bs = (float)(self.window.backingScaleFactor ?: 2.0), z = [self fitZoom];
        float dw = ((_rot & 1) ? _cur->h : _cur->w) * z / bs;
        float dh = ((_rot & 1) ? _cur->w : _cur->h) * z / bs;
        float mx = fmaxf(0, (dw - (float)self.bounds.size.width) * 0.5f);
        float my = fmaxf(0, (dh - (float)self.bounds.size.height) * 0.5f);
        _panX = fmaxf(-mx, fminf(mx, _panX)); _panY = fmaxf(-my, fminf(my, _panY));
        CGPoint pos = CGPointMake(self.bounds.size.width * 0.5 + _panX, self.bounds.size.height * 0.5 + _panY);
        if (_ambient && _cur->hasTrans) {
            CGFloat hw = dw * 1.42, hh = dh * 1.42;
            _haloLayer.frame = CGRectMake(pos.x - hw * 0.5, pos.y - hh * 0.5, hw, hh);
            _haloLayer.hidden = NO;
        }
        _imgLayer.contents = (__bridge id)_cur->cg;
        _imgLayer.bounds = CGRectMake(0, 0, _cur->w / bs, _cur->h / bs);
        _imgLayer.position = pos;
        CATransform3D t = CATransform3DScale(CATransform3DIdentity, _flipH ? -z : z, _flipV ? -z : z, 1);
        _imgLayer.transform = _rot ? CATransform3DRotate(t, -_rot * M_PI_2, 0, 0, 1) : t;
        _imgLayer.minificationFilter = _imgLayer.magnificationFilter = _aa ? kCAFilterLinear : kCAFilterNearest;
        _imgLayer.filters = _inv ? @[[CIFilter filterWithName:@"CIColorInvert"]] : nil;
    }
    [CATransaction commit]; [self updateBar];
}

- (void)prefetch:(size_t)i {
    static const int off[] = { 1, 2, -1, 3, -2 };
    for (int k = 0; k < 5 && g_list.count > 1; k++) {
        size_t ni = (size_t)(((int64_t)i + off[k] + (int64_t)g_list.count) % (int64_t)g_list.count);
        NSString *key = @(g_list.paths[ni]);
        if (![_cache objectForKey:key]) dispatch_async(_q, ^{ Img *im = decode_img(key.UTF8String, YES); if (im) { im->bg = make_ambient_bg(im->cg, &im->hasTrans); [self->_cache setObject:im forKey:key]; } });
    }
}

- (void)showIndex:(size_t)i {
    if (!g_list.count) return;
    _idx = i % g_list.count; _panX = _panY = 0; _rot = 0; _flipH = _flipV = NO;
    if (_mode == SC_ZOOM) _mode = SC_DOWN;
    NSString *key = @(g_list.paths[_idx]);
    Img *hit = [_cache objectForKey:key];
    if (hit) { _cur = hit; [self layoutContent]; [self prefetch:_idx]; return; }
    if (!_cur) { _cur = decode_img(key.UTF8String, NO); if (_cur) [_cache setObject:_cur forKey:key]; [self layoutContent]; [self prefetch:_idx]; return; }
    size_t req = _idx; [self updateBar];
    dispatch_async(_q, ^{
        Img *im = decode_img(key.UTF8String, YES);
        if (im) { im->bg = make_ambient_bg(im->cg, &im->hasTrans); [self->_cache setObject:im forKey:key]; }
        dispatch_async(dispatch_get_main_queue(), ^{ if (self->_idx == req) { self->_cur = im; [self layoutContent]; [self prefetch:req]; } });
    });
}

- (void)mergeList:(FileList)nl target:(NSString *)tname {
    if (!nl.count) { list_free(&nl); return; }
    uint8_t mk = g_list.count ? g_list.marked[0] : 0;
    list_free(&g_list); g_list = nl; _idx = find_target(&g_list, tname.UTF8String);
    if (mk) g_list.marked[_idx] = 1;
    [self updateBar]; if (_thumb) [self layoutContent]; [self prefetch:_idx];
}

- (void)openPaths:(NSArray<NSString *> *)paths {
    if (!paths.count) return;
    _cur = nil; [_cache removeAllObjects]; [_tcache removeAllObjects];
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
    if (!g_list.count) return;
    [self showIndex:0];
    [self.window makeKeyAndOrderFront:nil]; [self.window makeFirstResponder:self]; [NSApp activateIgnoringOtherApps:YES];
    if (bgDir) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FileList nl = scan_dir(bgDir.UTF8String, g_opt.hidden);
        dispatch_async(dispatch_get_main_queue(), ^{ [self mergeList:nl target:bgTarget]; });
    });
}

- (void)step:(int)d {
    if (!g_list.count) return;
    size_t ni = (size_t)(((int64_t)_idx + d + (int64_t)g_list.count * 1000) % (int64_t)g_list.count);
    if (_thumb) { _idx = ni; [self layoutContent]; } else [self showIndex:ni];
}

- (void)stepZoom:(int)dir {
    float cur = [self fitZoom], tgt = cur;
    int n = (int)(sizeof(ZOOMS) / sizeof(ZOOMS[0]));
    if (dir > 0) { for (int i = 0; i < n; i++) if (ZOOMS[i] > cur + 0.01f) { tgt = ZOOMS[i]; break; } }
    else { for (int i = n - 1; i >= 0; i--) if (ZOOMS[i] < cur - 0.01f) { tgt = ZOOMS[i]; break; } }
    _mode = SC_ZOOM; _zoom = tgt; [self layoutContent];
}

- (void)quit {
    if (g_opt.out_marked) { for (size_t i = 0; i < g_list.count; i++) if (g_list.marked[i]) puts(g_list.paths[i]); fflush(stdout); }
    [NSApp terminate:nil];
}

- (void)keyDown:(NSEvent *)e {
    NSEventModifierFlags m = e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    unichar ch = e.charactersIgnoringModifiers.length ? [e.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if ((m & NSEventModifierFlagCommand) && (ch == 'q' || ch == 'w')) { [self quit]; return; }
    float px = (float)self.bounds.size.width * 0.2f, py = (float)self.bounds.size.height * 0.2f;
    switch (e.keyCode) {
        case 53: [self quit]; return;
        case 36: _thumb = !_thumb; _thumb ? [self layoutContent] : [self showIndex:_idx]; return;
        case 51: case 123: [self step:-1]; return;
        case 124: [self step:+1]; return;
        case 125: if (_thumb) [self step:[self thumbCols]]; else { _panY += py; [self layoutContent]; } return;
        case 126: if (_thumb) [self step:-[self thumbCols]]; else { _panY -= py; [self layoutContent]; } return;
    }
    switch (ch) {
        case 'q': [self quit]; break;
        case 'n': case ' ': [self step:(m & NSEventModifierFlagOption) ? -1 : +1]; break;
        case 'p': [self step:-1]; break; case ']': [self step:+10]; break; case '[': [self step:-10]; break;
        case 'g': _thumb ? (_idx = 0, [self layoutContent]) : [self showIndex:0]; break;
        case 'G': _thumb ? (_idx = g_list.count - 1, [self layoutContent]) : [self showIndex:g_list.count - 1]; break;
        case 'h': if (_thumb) [self step:-1]; else { _panX += px; [self layoutContent]; } break;
        case 'l': if (_thumb) [self step:+1]; else { _panX -= px; [self layoutContent]; } break;
        case 'j': if (_thumb) [self step:[self thumbCols]]; else { _panY += py; [self layoutContent]; } break;
        case 'k': if (_thumb) [self step:-[self thumbCols]]; else { _panY -= py; [self layoutContent]; } break;
        case '=': [self stepZoom:+1]; break; case '-': [self stepZoom:-1]; break;
        case '+': _mode = SC_ZOOM; _zoom = 1.f; [self layoutContent]; break;
        case 'w': _mode = SC_DOWN; _panX = _panY = 0; [self layoutContent]; break;
        case 'W': _mode = SC_FIT;  _panX = _panY = 0; [self layoutContent]; break;
        case 'F': _mode = SC_FILL; _panX = _panY = 0; [self layoutContent]; break;
        case '>': _rot = (_rot + 1) & 3; [self layoutContent]; break;
        case '<': _rot = (_rot + 3) & 3; [self layoutContent]; break;
        case '?': _rot = (_rot + 2) & 3; [self layoutContent]; break;
        case '|': _flipH = !_flipH; [self layoutContent]; break; case '_': _flipV = !_flipV; [self layoutContent]; break;
        case 'i': _inv = !_inv; if (_inv) self.layerUsesCoreImageFilters = YES; [self layoutContent]; break;
        case 'a': _aa = !_aa; [self layoutContent]; break; case 'm': g_list.marked[_idx] ^= 1; [self layoutContent]; break;
        case 'f': [self.window toggleFullScreen:nil]; break;
        case 'B': _ambient = !_ambient; [self layoutContent]; break;
        case 'b': { _bar = !_bar; _barBg.hidden = !_bar; NSRect b = self.superview.bounds; self.frame = _bar ? NSMakeRect(0, BAR_H, b.size.width, b.size.height - BAR_H) : b; break; }
    }
}

- (void)magnifyWithEvent:(NSEvent *)e { if (!_thumb) { _zoom = fmaxf(0.05f, fminf(32.f, [self fitZoom] * (1.f + (float)e.magnification))); _mode = SC_ZOOM; [self layoutContent]; } }
- (void)scrollWheel:(NSEvent *)e {
    if (_thumb) { if (e.scrollingDeltaY > 4 && _scrollRow > 0) _scrollRow--; else if (e.scrollingDeltaY < -4) _scrollRow++; }
    else { _panX += (float)e.scrollingDeltaX * 1.5f; _panY -= (float)e.scrollingDeltaY * 1.5f; }
    [self layoutContent];
}
- (void)mouseDown:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    if (_thumb) {
        int cell = THUMB_SZ + THUMB_PAD, cols = [self thumbCols], c = (int)((p.x - (self.bounds.size.width - cols * cell) * 0.5) / cell), r = (int)((self.bounds.size.height - p.y) / cell) + _scrollRow;
        size_t i = (size_t)(r * cols + c);
        if (c >= 0 && c < cols && r >= 0 && i < g_list.count) { if (e.clickCount >= 2) { _thumb = NO; [self showIndex:i]; } else { _idx = i; [self layoutContent]; } }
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
- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
    (void)app;
    NSMutableArray<NSString *> *ps = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) if (u.isFileURL) [ps addObject:u.path];
    if (ps.count) [self.viewer openPaths:ps];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)s { (void)s; return YES; }
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        double t0 = now_us();
        const char **in = malloc((size_t)(argc + 1) * sizeof(char *));
        size_t nin = 0;
        for (int i = 1; i < argc; i++) {
            const char *a = argv[i];
            if (!strncmp(a, "-psn_", 5)) continue;
            if (!strcmp(a, "-t")) g_opt.thumb = 1; else if (!strcmp(a, "-f")) g_opt.full = 1;
            else if (!strcmp(a, "-b")) g_opt.nobar = 1; else if (!strcmp(a, "-H")) g_opt.hidden = 1;
            else if (!strcmp(a, "-o")) g_opt.out_marked = 1; else if (!strcmp(a, "-bench") || !strcmp(a, "--bench")) g_opt.bench = 1;
            else if (!strcmp(a, "-n") && i + 1 < argc) g_opt.idx = atoi(argv[++i]);
            else in[nin++] = a;
        }
        BOOL launchedByFinder = (nin == 0 && !g_opt.bench && !isatty(STDIN_FILENO));
        NSString *bgDir = nil, *bgTarget = nil;
        if (!launchedByFinder) {
            if (nin <= 1) {
                const char *p = nin ? in[0] : ".";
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
        if (!launchedByFinder && !g_list.count) { fprintf(stderr, "msxiv: no images\n"); return 1; }

        if (g_opt.bench) {
            Img *im = decode_img(g_list.paths[0], NO);
            CALayer *l = [CALayer layer];
            if (im) l.contents = (__bridge id)im->cg;
            double t_ready = now_us() - t0, t_bg0 = now_us();
            size_t total = g_list.count, sidx = 0;
            if (bgDir) { FileList nl = scan_dir(bgDir.UTF8String, g_opt.hidden); total = nl.count; sidx = find_target(&nl, bgTarget.UTF8String); list_free(&nl); }
            printf("[msxiv --bench] first_frame_ready=%.2fms (%dx%d) bg_dir_scan=%.2fms (images=%zu start_idx=%zu)\n",
                   t_ready / 1000.0, im ? im->w : 0, im ? im->h : 0, (now_us() - t_bg0) / 1000.0, total, sidx + 1);
            list_free(&g_list); return 0;
        }

        [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSRect initRect = NSMakeRect(0, 0, 1100, 760);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:initRect
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
                                                      backing:NSBackingStoreBuffered defer:NO];
        win.opaque = NO;
        win.backgroundColor = [NSColor clearColor];
        win.titlebarAppearsTransparent = YES;
        win.movableByWindowBackground = YES;
        win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        [win center];

        NSView *inner = [[NSView alloc] initWithFrame:initRect];
        inner.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        inner.wantsLayer = YES; inner.layer.backgroundColor = [NSColor clearColor].CGColor;

        // macOS 26+ Liquid Glass (NSGlassEffectView) with NSVisualEffectView fallback
        Class glassCls = NSClassFromString(@"NSGlassEffectView");
        if (glassCls) {
            NSView *g = [[glassCls alloc] initWithFrame:initRect];
            g.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [g setValue:@0 forKey:@"style"];
            [g setValue:@14.0 forKey:@"cornerRadius"];
            [g setValue:[NSColor colorWithCalibratedWhite:0.0 alpha:0.20] forKey:@"tintColor"];
            if ([g respondsToSelector:NSSelectorFromString(@"setEffectIsInteractive:")]) [g setValue:@NO forKey:@"effectIsInteractive"];
            [g setValue:inner forKey:@"contentView"];
            win.contentView = g;
        } else {
            NSVisualEffectView *ve = [[NSVisualEffectView alloc] initWithFrame:initRect];
            ve.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            ve.material = NSVisualEffectMaterialHUDWindow;
            ve.blendingMode = NSVisualEffectBlendingModeBehindWindow;
            ve.state = NSVisualEffectStateActive;
            [ve addSubview:inner];
            win.contentView = ve;
        }

        CGFloat bh = g_opt.nobar ? 0 : BAR_H;
        Viewer *v = [[Viewer alloc] initWithFrame:NSMakeRect(0, bh, 1100, 760 - bh)];
        v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable; [inner addSubview:v];

        NSColor *fg = [NSColor colorWithCalibratedWhite:1.0 alpha:0.92];
        NSView *bar = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 1100, BAR_H)];
        bar.wantsLayer = YES;
        bar.layer.backgroundColor = [NSColor colorWithCalibratedWhite:0.0 alpha:0.26].CGColor;
        bar.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin; bar.hidden = g_opt.nobar;
        CALayer *sep = [CALayer layer]; sep.frame = CGRectMake(0, BAR_H - 1, 10000, 1);
        sep.backgroundColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.12].CGColor;
        [bar.layer addSublayer:sep];
        NSFont *font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        NSTextField *lb = [NSTextField labelWithString:@""], *rb = [NSTextField labelWithString:@""];
        lb.frame = NSMakeRect(10, 3, 700, 18); lb.textColor = fg; lb.font = font; lb.lineBreakMode = NSLineBreakByTruncatingMiddle; lb.autoresizingMask = NSViewWidthSizable;
        rb.frame = NSMakeRect(710, 3, 380, 18); rb.textColor = [NSColor colorWithCalibratedWhite:1.0 alpha:0.75]; rb.font = font; rb.alignment = NSTextAlignmentRight; rb.autoresizingMask = NSViewMinXMargin | NSViewWidthSizable;
        [bar addSubview:lb]; [bar addSubview:rb]; [inner addSubview:bar];
        v.barBg = bar; v.leftBar = lb; v.rightBar = rb;

        AppDel *del = [AppDel new]; del.viewer = v; [NSApp setDelegate:del];
        [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification object:win queue:nil usingBlock:^(NSNotification *n){ (void)n; [v quit]; }];
        if (g_list.count) {
            [v showIndex:(g_opt.idx > 0 && (size_t)(g_opt.idx - 1) < g_list.count) ? (size_t)(g_opt.idx - 1) : 0];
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
