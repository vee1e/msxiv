#!/usr/bin/env bash
set -euo pipefail

SET_DEFAULT=0
for arg in "$@"; do
    case "$arg" in
        --default) SET_DEFAULT=1 ;;
        -h|--help)
            echo "Usage: ./install.sh [--default]"
            echo "  --default   Set ~/Applications/msxiv.app as the default macOS image viewer"
            exit 0
            ;;
    esac
done

make clean && make install && make clean

LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREG" ]; then
    "$LSREG" -f "$HOME/Applications/msxiv.app"
fi

if [ "$SET_DEFAULT" -eq 1 ]; then
    TMP_SRC="$(mktemp /tmp/msxiv_default.XXXXXX.m)"
    TMP_BIN="$(mktemp /tmp/msxiv_default.XXXXXX)"
    trap 'rm -f "$TMP_SRC" "$TMP_BIN"' EXIT
    cat << 'EOF' > "$TMP_SRC"
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
int main(void) {
    @autoreleasepool {
        NSURL *appURL = [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications/msxiv.app"]];
        NSArray<NSString *> *utis = @[
            @"public.jpeg", @"public.png", @"com.compuserve.gif", @"org.webmproject.webp",
            @"public.heic", @"public.heif", @"public.avif", @"public.jpeg-xl",
            @"public.tiff", @"com.microsoft.bmp", @"com.microsoft.ico",
            @"public.svg-image", @"com.nikon.raw-image"
        ];
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        dispatch_group_t grp = dispatch_group_create();
        for (NSString *idStr in utis) {
            UTType *t = [UTType typeWithIdentifier:idStr];
            if (!t) continue;
            dispatch_group_enter(grp);
            [ws setDefaultApplicationAtURL:appURL toOpenContentType:t completionHandler:^(NSError *e) {
                (void)e;
                dispatch_group_leave(grp);
            }];
        }
        dispatch_group_wait(grp, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
        printf("Set %s as default viewer for %lu image types.\n", appURL.path.UTF8String, (unsigned long)utis.count);
    }
    return 0;
}
EOF
    clang -O2 -fobjc-arc "$TMP_SRC" -framework AppKit -framework UniformTypeIdentifiers -o "$TMP_BIN"
    "$TMP_BIN"
fi

echo "Installed ~/.local/bin/msxiv and ~/Applications/msxiv.app"
