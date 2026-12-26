#!/usr/bin/env bash
#
# Personal fork only (not upstream): make a copy of the AltServer installed on this Mac that can sign
# in to Apple again, as a stopgap until the AltStore project ships its own fix.
#
# The fault: since 25 Dec 2026 Apple's sign-in server answers -20970 ("Your account information was
# entered incorrectly") to a password exchange that does not name the app it comes from, before it
# looks at the account at all (altstoreio/AltStore issue 1922). SideInstaller found this and fixed
# it by naming itself (FrizzleM/SideInstaller issue 260). Any name is accepted, so this uses AltStore's.
#
# What this does, and all it does:
#   1. Checks that the installed AltServer still carries its developer's own valid signature.
#   2. Compiles the small library below. Inside AltServer it adds two headers that name AltStore, to
#      the two password-exchange requests to gsa.apple.com and to nothing else. It reads no password,
#      stores nothing and contacts nobody.
#   3. Tests that library offline: right headers on the right requests, none on any other.
#   4. Copies AltServer to a folder of your choice and makes the copy load the library. The
#      installed app is never modified.
#   5. Re-signs the copy ad hoc, because changing a program invalidates the developer's signature.
#
# It works on Intel and Apple silicon, for any AltServer version, and needs only Apple's Command Line
# Tools (run `xcode-select --install` once), not Xcode.
#
# Usage:
#   Tools/custom-altserver-signinfix.sh [destination-folder]     (default: ~/Applications/AltServer-signinfix)

set -euo pipefail

SRC="${ALTSERVER_APP:-/Applications/AltServer.app}"
DEST_DIR="${1:-$HOME/Applications/AltServer-signinfix}"
DEST="$DEST_DIR/AltServer.app"
LIB_NAME="SignInFix.dylib"
# Kept short and beside the program: there is limited room in the program for this entry.
LIB_PATH="@loader_path/$LIB_NAME"

[ "$(uname -s)" = "Darwin" ] || { echo "FAIL: this runs on a Mac only"; exit 1; }
[ -d "$SRC" ] || { echo "FAIL: $SRC not found. Install AltServer from altstore.io first"; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "FAIL: Apple's Command Line Tools are missing. Run: xcode-select --install"; exit 1; }
[ ! -e "$DEST" ] || { echo "FAIL: $DEST already exists; move it to the Trash first"; exit 1; }

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$SRC/Contents/Info.plist"; }
[ "$(plist CFBundleIdentifier)" = "com.rileytestut.AltServer" ] || { echo "FAIL: $SRC is not AltServer"; exit 1; }
codesign --verify --deep --strict "$SRC" 2>/dev/null || { echo "FAIL: the installed AltServer's own signature does not verify"; exit 1; }
SIGNER=$(codesign -dvv "$SRC" 2>&1)
case "$SIGNER" in *"Authority=Developer ID Application"*) ;; *) false ;; esac \
  || { echo "FAIL: the installed AltServer is not signed by its developer; reinstall it from altstore.io"; exit 1; }
echo "ok:   found AltServer $(plist CFBundleShortVersionString) ($(plist CFBundleVersion)), developer signature intact"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/fix.m" <<'OBJC'
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// The request with AltStore named in it, if it is one of the two password-exchange requests;
// otherwise the same request, untouched.
static NSURLRequest *Named(NSURLRequest *request) {
    if (![request.URL.host isEqualToString:@"gsa.apple.com"]) return request;
    if (![request.URL.path isEqualToString:@"/grandslam/GsService2"]) return request;
    if (request.HTTPBody == nil) return request;
    id body = [NSPropertyListSerialization propertyListWithData:request.HTTPBody options:0 format:NULL error:NULL];
    if (![body isKindOfClass:NSDictionary.class]) return request;
    id inner = body[@"Request"];
    if (![inner isKindOfClass:NSDictionary.class]) return request;
    id operation = inner[@"o"];
    if (![operation isEqual:@"init"] && ![operation isEqual:@"complete"]) return request;

    NSMutableURLRequest *named = [request mutableCopy];
    [named setValue:@"AltStore" forHTTPHeaderField:@"X-Apple-Client-App-Name"];
    [named setValue:@"com.rileytestut.AltStore" forHTTPHeaderField:@"X-Apple-I-Client-Bundle-Id"];
    NSLog(@"SignInFix: named AltStore in the sign-in request '%@'", operation);
    return named;
}

typedef id (*WithHandler)(id, SEL, NSURLRequest *, id);
typedef id (*WithoutHandler)(id, SEL, NSURLRequest *);
static WithHandler originalWithHandler;
static WithoutHandler originalWithoutHandler;

static id NewWithHandler(id self, SEL _cmd, NSURLRequest *request, id handler) {
    return originalWithHandler(self, _cmd, Named(request), handler);
}
static id NewWithoutHandler(id self, SEL _cmd, NSURLRequest *request) {
    return originalWithoutHandler(self, _cmd, Named(request));
}

__attribute__((constructor)) static void Install(void) {
    @autoreleasepool {
        // Ask a session of the kind AltServer signs in with for its class: that is where the methods are.
        NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
        Class cls = object_getClass(session);
        Method withHandler = class_getInstanceMethod(cls, @selector(dataTaskWithRequest:completionHandler:));
        Method withoutHandler = class_getInstanceMethod(cls, @selector(dataTaskWithRequest:));
        if (withHandler) originalWithHandler = (WithHandler)method_setImplementation(withHandler, (IMP)NewWithHandler);
        if (withoutHandler) originalWithoutHandler = (WithoutHandler)method_setImplementation(withoutHandler, (IMP)NewWithoutHandler);
        [session invalidateAndCancel];
    }
}
OBJC

# Offline test: every request is caught inside this process, so nothing reaches Apple.
cat > "$WORK/test.m" <<'OBJC'
#import <Foundation/Foundation.h>
#import <dlfcn.h>

static NSDictionary *seen;

@interface Catcher : NSURLProtocol @end
@implementation Catcher
+ (BOOL)canInitWithRequest:(NSURLRequest *)r { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)r { return r; }
- (void)startLoading {
    seen = self.request.allHTTPHeaderFields ?: @{};
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:@{}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {}
@end

static BOOL Check(NSString *url, NSString *operation, BOOL shouldName) {
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.protocolClasses = @[Catcher.class];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    request.HTTPMethod = @"POST";
    [request setValue:@"kept" forHTTPHeaderField:@"X-Test"];
    request.HTTPBody = [NSPropertyListSerialization dataWithPropertyList:@{@"Header": @{@"Version": @"1.0.1"}, @"Request": @{@"o": operation}}
                                                                  format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL];
    seen = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[session dataTaskWithRequest:request completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) { dispatch_semaphore_signal(done); }] resume];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0 || seen == nil) {
        printf("FAIL: no answer for %s\n", operation.UTF8String); return NO;
    }
    BOOL named = [seen[@"X-Apple-Client-App-Name"] isEqual:@"AltStore"] && [seen[@"X-Apple-I-Client-Bundle-Id"] isEqual:@"com.rileytestut.AltStore"];
    BOOL unnamed = seen[@"X-Apple-Client-App-Name"] == nil && seen[@"X-Apple-I-Client-Bundle-Id"] == nil;
    BOOL ok = (shouldName ? named : unnamed) && [seen[@"X-Test"] isEqual:@"kept"];
    printf("%s %s to %s\n", ok ? "ok:  " : "FAIL:", operation.UTF8String, url.UTF8String);
    return ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *signIn = @"https://gsa.apple.com/grandslam/GsService2";
        if (!Check(signIn, @"init", NO)) return 1;                 // before the fix is loaded
        if (!dlopen(argv[1], RTLD_NOW)) { printf("FAIL: %s\n", dlerror()); return 1; }
        BOOL ok = Check(signIn, @"init", YES);
        ok = Check(signIn, @"complete", YES) && ok;
        ok = Check(signIn, @"apptokens", NO) && ok;                // the token request stays as it was
        ok = Check(@"https://gsa.apple.com/grandslam/GsService2/validate", @"init", NO) && ok;
        ok = Check(@"https://example.com/grandslam/GsService2", @"init", NO) && ok;
        return ok ? 0 : 1;
    }
}
OBJC

xcrun clang -dynamiclib -fobjc-arc -O2 -Wall -arch x86_64 -arch arm64 -mmacosx-version-min=11.0 \
  -framework Foundation -install_name "$LIB_PATH" -o "$WORK/$LIB_NAME" "$WORK/fix.m"
codesign --force --sign - "$WORK/$LIB_NAME" 2>/dev/null
xcrun clang -fobjc-arc -framework Foundation -o "$WORK/test" "$WORK/test.m"
echo "testing the fix (offline):"
"$WORK/test" "$WORK/$LIB_NAME" 2>/dev/null || { echo "FAIL: the fix does not work on this version of macOS; nothing was installed"; exit 1; }

# Adds one "load this library" entry to a program, in the spare room after its existing entries.
cat > "$WORK/addlib.py" <<'PY'
import struct, sys

MH_MAGIC_64, FAT_MAGIC, FAT_MAGIC_64 = 0xFEEDFACF, 0xCAFEBABE, 0xCAFEBABF
LC_SEGMENT_64, LC_LOAD_DYLIB = 0x19, 0xC

def add(data, base, name):
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<8I", data, base)
    if magic != MH_MAGIC_64:
        sys.exit("FAIL: unexpected program format")
    at, first = base + 32, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", data, at)
        if cmd == LC_LOAD_DYLIB and data[at + 24:at + size].rstrip(b"\0") == name:
            sys.exit("FAIL: the program already loads the fix")
        if cmd == LC_SEGMENT_64:
            for i in range(struct.unpack_from("<I", data, at + 64)[0]):
                section = at + 72 + i * 80
                length, offset = struct.unpack_from("<QI", data, section + 40)
                if offset and length:
                    first = offset if first is None else min(first, offset)
        at += size
    if at != base + 32 + sizeofcmds or first is None:
        sys.exit("FAIL: unexpected program layout")
    text = name + b"\0"
    size = (24 + len(text) + 7) // 8 * 8
    if at + size > base + first or any(data[at:at + size]):
        sys.exit("FAIL: no spare room in the program for the fix")
    data[at:at + size] = struct.pack("<6I", LC_LOAD_DYLIB, size, 24, 0, 0x10000, 0x10000) + text.ljust(size - 24, b"\0")
    struct.pack_into("<2I", data, base + 16, ncmds + 1, sizeofcmds + size)

path, name = sys.argv[1], sys.argv[2].encode()
data = bytearray(open(path, "rb").read())
length = len(data)
magic, count = struct.unpack_from(">2I", data, 0)
if magic in (FAT_MAGIC, FAT_MAGIC_64):
    for i in range(count):
        if magic == FAT_MAGIC:
            base = struct.unpack_from(">5I", data, 8 + i * 20)[2]
        else:
            base = struct.unpack_from(">2I2Q2I", data, 8 + i * 32)[2]
        add(data, base, name)
else:
    count = 1
    add(data, 0, name)
if len(data) != length:
    sys.exit("FAIL: the program changed size")
open(path, "wb").write(data)
print(f"ok:   the copy now loads the fix ({count} processor type{'s' if count > 1 else ''})")
PY

mkdir -p "$DEST_DIR"
ditto "$SRC" "$DEST"
cp "$WORK/$LIB_NAME" "$DEST/Contents/MacOS/$LIB_NAME"
BIN="$DEST/Contents/MacOS/$(plist CFBundleExecutable)"
xcrun python3 -I "$WORK/addlib.py" "$BIN" "$LIB_PATH" || { rm -rf "$DEST"; exit 1; }

# The developer's signature no longer matches a changed program, so replace it with an ad-hoc one.
# No hardened runtime: without the developer's identity the app could not load its own frameworks.
codesign --force --deep --sign - "$DEST" 2>/dev/null
codesign --verify --deep --strict "$DEST" || { echo "FAIL: the copy's new signature does not verify"; exit 1; }
LOADS=$(xcrun otool -L "$BIN")
case "$LOADS" in *"$LIB_PATH"*) ;; *) echo "FAIL: the copy does not load the fix"; exit 1 ;; esac
echo "ok:   copy re-signed for this Mac and its seal verifies"

echo
echo "PASS: the fixed copy is at $DEST"
echo "Quit the AltServer that is running (menu bar icon, Quit AltServer), then open the copy:"
echo "  open \"$DEST\""
