// Feeds host.m key events and input method calls and checks what comes out. The window is never
// shown and the user's clipboard isn't touched. Run with mac/test.sh.
#import <AppKit/AppKit.h>
#undef NDEBUG
#include <assert.h>

@interface NSPasteboard (Test)
@end
@implementation NSPasteboard (Test)
+ (NSPasteboard *)testBoard { return [self pasteboardWithName:@"vein-test"]; }
@end
@interface NSResponder (Test)
@end
@implementation NSResponder (Test)
- (void)dontShow:(id)x {}
- (void)dontActivate:(BOOL)x {}
@end
#define generalPasteboard testBoard
#define makeKeyAndOrderFront dontShow
#define activateIgnoringOtherApps dontActivate
#define NSApplicationActivationPolicyRegular NSApplicationActivationPolicyProhibited
#include "host.m"

static NSEvent *key(NSString *plain, NSUInteger mods, unsigned short code) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:mods timestamp:0
        windowNumber:G.window.windowNumber context:nil characters:plain charactersIgnoringModifiers:plain isARepeat:NO keyCode:code];
}

// The only event queued, which must be of this kind.
static VeinEvent only(uint32_t kind) {
    assert(G.events.count == 1);
    VeinEvent e;
    [G.events[0] getValue:&e size:sizeof e];
    [G.events removeAllObjects];
    assert(e.kind == kind);
    return e;
}

static void expect_key(uint32_t code, uint32_t mods) {
    VeinEvent e = only(EV_KEY);
    assert(e.code == code && e.mods == mods);
}

static VeinEvent expect_text(uint32_t kind, const char *text, float from, float to) {
    VeinEvent e = only(kind);
    assert(e.pad == strlen(text) && !memcmp((char *)G.text.bytes + e.code, text, e.pad));
    assert(e.x == from && e.y == to);
    return e;
}

int main(void) {
    @autoreleasepool {
        assert(vein_open(300, 200, (const uint8_t *)"t", 1));
        VeinView *v = (VeinView *)G.window.contentView;
        [G.events removeAllObjects];
        unichar up = NSUpArrowFunctionKey;
        NSString *arrow = [NSString stringWithCharacters:&up length:1];
        NSRange none = NSMakeRange(NSNotFound, 0);

        [v keyDown:key(@"a", 0, 0)];
        expect_key('a', 0);
        [v keyDown:key(@"\x19", NSEventModifierFlagShift, 48)];
        expect_key('\t', 2);
        [v keyDown:key(arrow, NSEventModifierFlagFunction | NSEventModifierFlagNumericPad, 126)];
        expect_key(0xf700, 0);
        [v performKeyEquivalent:key(@"Z", NSEventModifierFlagCommand | NSEventModifierFlagShift, 6)];
        expect_key('z', 18);
        [v performKeyEquivalent:key(@"q", NSEventModifierFlagCommand, 12)];
        only(EV_CLOSE);

        vein_ime(1, 0, 10, 20, 16, 3, 3);
        [v setMarkedText:@"にほ👍" selectedRange:NSMakeRange(1, 3) replacementRange:none];
        assert(NSEqualRanges(v.markedRange, NSMakeRange(3, 4)));
        VeinEvent e = expect_text(EV_MARK, "にほ👍", -1, -1);
        assert(e.dx == 3 && e.dy == 10);
        [v insertText:@"日本" replacementRange:none];
        assert(!v.hasMarkedText);
        expect_text(EV_TEXT, "日本", -1, -1);
        [v insertText:@"é" replacementRange:NSMakeRange(2, 1)];
        expect_text(EV_TEXT, "é", 2, 3);
        [v setMarkedText:@"x" selectedRange:NSMakeRange(1, 0) replacementRange:none];
        only(EV_MARK);
        vein_ime(1, 0, 0, 0, 0, 0, 0);
        assert(!v.hasMarkedText);

        // What the system's key handling turns into commands comes back as the key itself.
        [v keyDown:key(@"\x7f", 0, 51)];
        expect_key(0x7f, 0);

        uint8_t b[16];
        vein_copy((const uint8_t *)"héllo", 6);
        assert(vein_paste(b, 2) == 6 && vein_paste(b, 16) == 6 && !memcmp(b, "héllo", 6));
        puts("host: ok");
    }
}
