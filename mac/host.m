// Windowing, input, CoreText and Metal for vein. Called from host.blood, on the main thread only.
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <math.h>

typedef struct { uint32_t kind; uint32_t mods; float x, y, dx, dy; uint32_t code; uint32_t pad; } VeinEvent;
typedef struct { uint32_t font, glyph; float x, y; uint32_t byte; float advance; } VeinShaped;
typedef struct { uint32_t w, h; int32_t left, top; uint32_t color; } VeinRaster;
typedef struct { float ascent, descent; } VeinMetrics;
enum { INST_SIZE = 64, ATLAS = 2048, FRAMES = 3 };
enum { EV_DOWN = 1, EV_UP, EV_MOVE, EV_WHEEL, EV_KEY, EV_RESIZE, EV_CLOSE, EV_TEXT, EV_MARK, EV_UNMARK, EV_ACTIVE };

static NSString *const kShader = @R"MSL(
#include <metal_stdlib>
using namespace metal;
struct Inst { float4 rect; float4 clip; ushort4 uv; uint color; uint border_color; uint kind; float radius; float border; float blur; };
struct V { float4 pos [[position]]; float2 at; float2 uv; uint id [[flat]]; };
vertex V vs(uint v [[vertex_id]], uint i [[instance_id]], const device Inst *insts [[buffer(0)]], constant float2 &view [[buffer(1)]]) {
    const device Inst &q = insts[i];
    float2 c = float2(v & 1, v >> 1);
    float2 p = clamp(q.rect.xy + c * q.rect.zw, q.clip.xy, q.clip.zw);
    V o;
    o.pos = float4(p / view * float2(2, -2) + float2(-1, 1), 0, 1);
    o.at = p - q.rect.xy;
    o.uv = float2(q.uv.xy) + o.at;
    o.id = i;
    return o;
}
static float4 rgba(uint c) { return float4((c >> 24) & 255, (c >> 16) & 255, (c >> 8) & 255, c & 255) / 255.0; }
static float sdf(float2 p, float2 half_size, float r) {
    float2 q = abs(p) - half_size + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}
static float2 erf2(float2 x) {
    float2 s = sign(x), a = abs(x);
    float2 t = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    t *= t;
    return s - s / (t * t);
}
// The blurred rounded rect: exact horizontally, sampled vertically.
static float shadow(float2 p, float2 half_size, float r, float sigma) {
    float lo = clamp(-3.0 * sigma, p.y - half_size.y, p.y + half_size.y);
    float hi = clamp(3.0 * sigma, p.y - half_size.y, p.y + half_size.y);
    float dy = (hi - lo) / 4.0, y = lo + dy * 0.5, a = 0.0;
    for (int i = 0; i < 4; i++, y += dy) {
        float d = min(half_size.y - r - abs(p.y - y), 0.0);
        float edge = half_size.x - r + sqrt(max(0.0, r * r - d * d));
        float2 e = 0.5 + 0.5 * erf2((p.x + float2(-edge, edge)) * (sqrt(0.5) / sigma));
        a += (e.y - e.x) * exp(-y * y / (2.0 * sigma * sigma)) / (sqrt(2.0 * M_PI_F) * sigma) * dy;
    }
    return a;
}
fragment float4 fs(V in [[stage_in]], const device Inst *insts [[buffer(0)]],
                   texture2d<float> mono [[texture(0)]], texture2d<float> color [[texture(1)]]) {
    const device Inst &q = insts[in.id];
    float4 c = rgba(q.color);
    if (q.kind == 2) return float4(c.rgb, 1) * (c.a * mono.read(uint2(in.uv)).r);
    if (q.kind == 3) return color.read(uint2(in.uv)) * c.a;
    float2 half_size = q.rect.zw * 0.5, p = in.at - half_size;
    if (q.kind == 1) {
        float sigma = max(q.blur * 0.5, 0.01);
        return float4(c.rgb, 1) * (c.a * shadow(p, half_size - q.blur, q.radius, sigma));
    }
    c.rgb *= c.a;
    if (q.radius == 0 && q.border == 0) return c;
    float d = sdf(p, half_size, q.radius);
    if (q.border > 0) {
        float4 b = rgba(q.border_color);
        b.rgb *= b.a;
        float inner = saturate(0.5 - (d + q.border));
        c = mix(b + c * (1.0 - b.a), c, inner);
    }
    return c * saturate(0.5 - d);
}
)MSL";

static struct {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipeline;
    id<MTLTexture> atlas[2];
    id<MTLBuffer> buffers[FRAMES];
    dispatch_semaphore_t slots;
    uint32_t frame;
    NSWindow *window;
    CAMetalLayer *layer;
    NSMutableArray<NSValue *> *events;
    // The strings of EV_TEXT and EV_MARK events, which point into it.
    NSMutableData *text;
    // The key being offered to the input method, until it's sent on as EV_KEY.
    NSEvent *key;
    // The focused input as of the last frame, for the input method. Offsets are UTF-16.
    BOOL typing;
    float caret_x, caret_y, caret_h;
    NSUInteger sel_from, sel_to, mark_at, mark_len;
} G;

static void push(VeinEvent e) { [G.events addObject:[NSValue valueWithBytes:&e objCType:@encode(VeinEvent)]]; }

// `at` is what to replace, and `sel` the selection within a marked string.
static void push_text(uint32_t kind, id string, NSRange at, NSRange sel) {
    NSString *s = [string isKindOfClass:NSAttributedString.class] ? [string string] : string;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    BOOL named = at.location != NSNotFound;
    NSUInteger from = MIN(sel.location, s.length), to = MIN(from + sel.length, s.length);
    push((VeinEvent){ .kind = kind, .x = named ? (float)at.location : -1, .y = named ? (float)NSMaxRange(at) : -1,
        .dx = [[s substringToIndex:from] lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
        .dy = [[s substringToIndex:to] lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
        .code = (uint32_t)G.text.length, .pad = (uint32_t)d.length });
    [G.text appendData:d];
}

@interface VeinView : NSView <NSWindowDelegate, NSTextInputClient>
@end
@implementation VeinView
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (CALayer *)makeBackingLayer { return G.layer; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *a in self.trackingAreas) [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds
        options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow owner:self userInfo:nil]];
}
- (void)send:(uint32_t)kind event:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    push((VeinEvent){ .kind = kind, .mods = (uint32_t)(e.modifierFlags >> 16) & 30, .x = p.x, .y = p.y,
        .code = kind == EV_DOWN ? (uint32_t)e.clickCount : 0 });
}
- (void)mouseDown:(NSEvent *)e { [self send:EV_DOWN event:e]; }
- (void)mouseUp:(NSEvent *)e { [self send:EV_UP event:e]; }
- (void)mouseMoved:(NSEvent *)e { [self send:EV_MOVE event:e]; }
- (void)mouseDragged:(NSEvent *)e { [self send:EV_MOVE event:e]; }
- (void)mouseExited:(NSEvent *)e { push((VeinEvent){ .kind = EV_MOVE, .x = -1, .y = -1 }); }
- (void)scrollWheel:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    float k = e.hasPreciseScrollingDeltas ? 1 : 16;
    push((VeinEvent){ .kind = EV_WHEEL, .x = p.x, .y = p.y, .dx = -e.scrollingDeltaX * k, .dy = -e.scrollingDeltaY * k });
}
- (void)sendKey:(NSEvent *)e {
    NSString *s = e.charactersIgnoringModifiers;
    if (!s.length) return;
    uint32_t c = [s characterAtIndex:0];
    // That still has Shift applied. Undo it, except for arrows and the like, which come out as raw codes.
    if (c > ' ' && c != NSDeleteCharacter && c < 0xf700) {
        NSString *plain = [e charactersByApplyingModifiers:0];
        c = [plain.length ? plain : s.lowercaseString characterAtIndex:0];
    }
    if (c == NSBackTabCharacter) c = '\t';
    if (c == NSEnterCharacter) c = '\r';
    push((VeinEvent){ .kind = EV_KEY, .mods = (uint32_t)(e.modifierFlags >> 16) & 30, .code = c });
}
// While an input has the focus the input method sees keys first. What it doesn't turn into text
// comes back through doCommandBySelector:.
- (void)keyDown:(NSEvent *)e {
    if (!G.typing) { [self sendKey:e]; return; }
    G.key = e;
    BOOL took = [self.inputContext handleEvent:e];
    if (!took && G.key) [self sendKey:e];
    G.key = nil;
}
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    if (!(e.modifierFlags & NSEventModifierFlagCommand) || G.mark_len) return NO;
    if (![NSApp.mainMenu performKeyEquivalent:e]) [self sendKey:e];
    return YES;
}
- (void)doCommandBySelector:(SEL)s {
    if (G.key) [self sendKey:G.key];
    G.key = nil;
}
- (void)insertText:(id)s replacementRange:(NSRange)at {
    G.key = nil;
    G.mark_len = 0;
    push_text(EV_TEXT, s, at, NSMakeRange(0, 0));
}
- (void)setMarkedText:(id)s selectedRange:(NSRange)sel replacementRange:(NSRange)at {
    G.key = nil;
    if (!G.mark_len) G.mark_at = at.location != NSNotFound ? at.location : G.sel_from;
    G.mark_len = [s length];
    push_text(EV_MARK, s, at, sel);
}
- (void)unmarkText {
    if (!G.mark_len) return;
    G.mark_len = 0;
    push((VeinEvent){ .kind = EV_UNMARK });
}
- (BOOL)hasMarkedText { return G.mark_len > 0; }
- (NSRange)markedRange { return G.mark_len ? NSMakeRange(G.mark_at, G.mark_len) : NSMakeRange(NSNotFound, 0); }
- (NSRange)selectedRange { return G.typing ? NSMakeRange(G.sel_from, G.sel_to - G.sel_from) : NSMakeRange(NSNotFound, 0); }
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)r actualRange:(NSRangePointer)out { return nil; }
- (NSUInteger)characterIndexForPoint:(NSPoint)p { return NSNotFound; }
- (NSRect)firstRectForCharacterRange:(NSRange)r actualRange:(NSRangePointer)out {
    NSRect caret = NSMakeRect(G.caret_x, G.caret_y, 1, G.caret_h);
    return [self.window convertRectToScreen:[self convertRect:caret toView:nil]];
}
- (void)windowDidBecomeKey:(NSNotification *)n { push((VeinEvent){ .kind = EV_ACTIVE, .code = 1 }); }
- (void)windowDidResignKey:(NSNotification *)n { push((VeinEvent){ .kind = EV_ACTIVE }); }
- (void)quit:(id)sender { push((VeinEvent){ .kind = EV_CLOSE }); }
- (void)resized {
    CGFloat scale = self.window.backingScaleFactor;
    G.layer.contentsScale = scale;
    G.layer.drawableSize = CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale);
    push((VeinEvent){ .kind = EV_RESIZE });
}
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; [self resized]; }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self resized]; }
- (BOOL)windowShouldClose:(NSWindow *)w { push((VeinEvent){ .kind = EV_CLOSE }); return NO; }
@end

static BOOL gpu_init(void) {
    if (G.device) return YES;
    G.events = [NSMutableArray new];
    G.text = [NSMutableData data];
    G.device = MTLCreateSystemDefaultDevice();
    if (!G.device) return NO;
    G.queue = [G.device newCommandQueue];
    G.slots = dispatch_semaphore_create(FRAMES);
    NSError *err = nil;
    id<MTLLibrary> lib = [G.device newLibraryWithSource:kShader options:nil error:&err];
    if (!lib) { NSLog(@"vein: shader: %@", err); return NO; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"fs"];
    MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
    c.pixelFormat = MTLPixelFormatBGRA8Unorm;
    c.blendingEnabled = YES;
    c.sourceRGBBlendFactor = c.sourceAlphaBlendFactor = MTLBlendFactorOne;
    c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    G.pipeline = [G.device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!G.pipeline) { NSLog(@"vein: pipeline: %@", err); return NO; }
    for (int i = 0; i < 2; i++) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatR8Unorm
            width:ATLAS height:ATLAS mipmapped:NO];
        t.storageMode = MTLStorageModeShared;
        G.atlas[i] = [G.device newTextureWithDescriptor:t];
    }
    return YES;
}

static NSMenuItem *item(NSMenu *m, NSString *title, SEL action, NSString *key) {
    return [m addItemWithTitle:title action:action keyEquivalent:key];
}

static void add_menus(NSString *name, VeinView *view) {
    NSMenu *bar = [NSMenu new], *app = [NSMenu new], *window = [[NSMenu alloc] initWithTitle:@"Window"];
    item(app, [@"Hide " stringByAppendingString:name], @selector(hide:), @"h");
    [app addItem:NSMenuItem.separatorItem];
    item(app, [@"Quit " stringByAppendingString:name], @selector(quit:), @"q").target = view;
    item(window, @"Close", @selector(performClose:), @"w");
    item(window, @"Minimize", @selector(performMiniaturize:), @"m");
    item(bar, name, nil, @"").submenu = app;
    item(bar, @"Window", nil, @"").submenu = window;
    NSApp.mainMenu = bar;
}

uint32_t vein_open(float w, float h, const uint8_t *title, size_t len) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        if (!gpu_init()) return 0;
        G.layer = [CAMetalLayer layer];
        G.layer.device = G.device;
        G.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        G.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
            backing:NSBackingStoreBuffered defer:NO];
        G.window.releasedWhenClosed = NO;
        G.window.title = [[NSString alloc] initWithBytes:title length:len encoding:NSUTF8StringEncoding] ?: @"";
        VeinView *view = [[VeinView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
        view.wantsLayer = YES;
        G.window.contentView = view;
        G.window.delegate = view;
        add_menus(G.window.title, view);
        [G.window makeFirstResponder:view];
        [G.window center];
        [G.window makeKeyAndOrderFront:nil];
        [NSApp finishLaunching];
        [NSApp activateIgnoringOtherApps:YES];
        [view resized];
        return 1;
    }
}

uint32_t vein_open_headless(void) { @autoreleasepool { return gpu_init(); } }

// out: width and height in points, then the backing scale.
void vein_size(float *out) {
    NSSize s = G.window.contentView.bounds.size;
    out[0] = s.width; out[1] = s.height; out[2] = G.window.backingScaleFactor;
}

uint32_t vein_poll(VeinEvent *out, size_t cap, uint32_t wait_ms) {
    @autoreleasepool {
        if (!G.events.count) G.text.length = 0;
        NSDate *until = wait_ms && !G.events.count ? [NSDate dateWithTimeIntervalSinceNow:wait_ms / 1000.0] : NSDate.distantPast;
        for (NSEvent *e; (e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES]);) {
            [NSApp sendEvent:e];
            // The input method asks about the text as it handles a key, so each key waits for a frame
            // that shows the one before.
            if (e.type == NSEventTypeKeyDown) break;
            until = NSDate.distantPast;
        }
        uint32_t n = (uint32_t)MIN(cap, G.events.count);
        for (uint32_t i = 0; i < n; i++) [G.events[i] getValue:&out[i] size:sizeof(VeinEvent)];
        [G.events removeObjectsInRange:NSMakeRange(0, n)];
        return n;
    }
}

// Copies the text that EV_TEXT and EV_MARK events point into, if it fits; returns its length.
size_t vein_text(uint8_t *out, size_t cap) {
    if (G.text.length <= cap) memcpy(out, G.text.bytes, G.text.length);
    return G.text.length;
}

// Tells the input method about the focused input as last drawn.
void vein_ime(uint32_t typing, uint32_t marked, float x, float y, float h, uint32_t from, uint32_t to) {
    @autoreleasepool {
        G.typing = typing;
        G.caret_x = x; G.caret_y = y; G.caret_h = h;
        G.sel_from = from; G.sel_to = to;
        if (!marked && G.mark_len) {
            G.mark_len = 0;
            [G.window.contentView.inputContext discardMarkedText];
        }
        if (typing) [G.window.contentView.inputContext invalidateCharacterCoordinates];
    }
}

void vein_cursor(uint32_t text) { @autoreleasepool { [(text ? NSCursor.IBeamCursor : NSCursor.arrowCursor) set]; } }

void vein_copy(const uint8_t *text, size_t len) {
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!s) return;
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:s forType:NSPasteboardTypeString];
    }
}

size_t vein_paste(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *d = [[NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString] dataUsingEncoding:NSUTF8StringEncoding];
        if (d.length <= cap) memcpy(out, d.bytes, d.length);
        return d.length;
    }
}

// Uploads atlas rows y0..y1 from a whole-atlas pixel buffer.
void vein_atlas(uint32_t which, const uint8_t *px, size_t len, uint32_t y0, uint32_t y1) {
    size_t stride = ATLAS * (which ? 4 : 1);
    if (y1 > ATLAS || y1 <= y0 || len < stride * y1) return;
    [G.atlas[which] replaceRegion:MTLRegionMake2D(0, y0, ATLAS, y1 - y0) mipmapLevel:0 withBytes:px + stride * y0 bytesPerRow:stride];
}

static void encode(id<MTLCommandBuffer> cmd, id<MTLTexture> target, const void *insts, size_t count) {
    uint32_t slot = G.frame++ % FRAMES;
    size_t need = MAX(count * INST_SIZE, (size_t)INST_SIZE);
    if (G.buffers[slot].length < need)
        G.buffers[slot] = [G.device newBufferWithLength:need * 3 / 2 options:MTLResourceStorageModeShared];
    memcpy(G.buffers[slot].contents, insts, count * INST_SIZE);
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = target;
    p.colorAttachments[0].loadAction = MTLLoadActionClear;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
    p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    id<MTLRenderCommandEncoder> e = [cmd renderCommandEncoderWithDescriptor:p];
    if (count) {
        float view[2] = { target.width, target.height };
        [e setRenderPipelineState:G.pipeline];
        [e setVertexBuffer:G.buffers[slot] offset:0 atIndex:0];
        [e setVertexBytes:view length:sizeof view atIndex:1];
        [e setFragmentBuffer:G.buffers[slot] offset:0 atIndex:0];
        [e setFragmentTexture:G.atlas[0] atIndex:0];
        [e setFragmentTexture:G.atlas[1] atIndex:1];
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:count];
    }
    [e endEncoding];
}

uint32_t vein_present(const void *insts, size_t count) {
    @autoreleasepool {
        dispatch_semaphore_wait(G.slots, DISPATCH_TIME_FOREVER);
        id<CAMetalDrawable> d = [G.layer nextDrawable];
        if (!d) { dispatch_semaphore_signal(G.slots); return 0; }
        id<MTLCommandBuffer> cmd = [G.queue commandBuffer];
        encode(cmd, d.texture, insts, count);
        dispatch_semaphore_t slots = G.slots;
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> b) { dispatch_semaphore_signal(slots); }];
        [cmd presentDrawable:d];
        [cmd commit];
        return 1;
    }
}

// Renders offscreen at w by h pixels. Writes a PNG when path isn't empty. Returns GPU nanoseconds, or 0 on failure.
uint64_t vein_render(const void *insts, size_t count, uint32_t w, uint32_t h, const uint8_t *path, size_t len) {
    @autoreleasepool {
        static id<MTLTexture> target;
        if (!target || target.width != w || target.height != h) {
            MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
            t.usage = MTLTextureUsageRenderTarget;
            t.storageMode = MTLStorageModeShared;
            target = [G.device newTextureWithDescriptor:t];
        }
        id<MTLCommandBuffer> cmd = [G.queue commandBuffer];
        encode(cmd, target, insts, count);
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.status != MTLCommandBufferStatusCompleted) return 0;
        if (len) {
            NSMutableData *px = [NSMutableData dataWithLength:(size_t)w * h * 4];
            [target getBytes:px.mutableBytes bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            CGContextRef ctx = CGBitmapContextCreate(px.mutableBytes, w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
            CGImageRef img = CGBitmapContextCreateImage(ctx);
            NSURL *url = [NSURL fileURLWithPath:[[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding]];
            CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
            BOOL ok = NO;
            if (dst) { CGImageDestinationAddImage(dst, img, NULL); ok = CGImageDestinationFinalize(dst); CFRelease(dst); }
            CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
            if (!ok) return 0;
        }
        return MAX((uint64_t)((cmd.GPUEndTime - cmd.GPUStartTime) * 1e9), 1);
    }
}

// Fonts live for the whole process; a handle is an index into this table.
static CTFontRef *fonts;
static uint32_t font_count, font_cap;

static uint32_t font_handle(CTFontRef f) {
    for (uint32_t i = 0; i < font_count; i++) if (fonts[i] == f || CFEqual(fonts[i], f)) return i;
    if (font_count == font_cap) fonts = realloc(fonts, (font_cap = font_cap ? font_cap * 2 : 16) * sizeof *fonts);
    fonts[font_count] = CFRetain(f);
    return font_count++;
}

static CTFontRef ui_font(float size, uint32_t weight) {
    static struct { float size; uint32_t weight, font; } cache[64];
    static uint32_t n;
    for (uint32_t i = 0; i < MIN(n, 64u); i++) if (cache[i].size == size && cache[i].weight == weight) return fonts[cache[i].font];
    CGFloat w = weight >= 700 ? NSFontWeightBold : weight >= 600 ? NSFontWeightSemibold : weight >= 500 ? NSFontWeightMedium
        : weight >= 400 ? NSFontWeightRegular : NSFontWeightLight;
    uint32_t h = font_handle((__bridge CTFontRef)[NSFont systemFontOfSize:size weight:w]);
    uint32_t k = n++ % 64;
    cache[k].size = size; cache[k].weight = weight; cache[k].font = h;
    return fonts[h];
}

uint32_t vein_shape(float size, uint32_t weight, const uint8_t *text, size_t len, VeinShaped *out, size_t cap) {
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!s.length) return 0;
        NSAttributedString *a = [[NSAttributedString alloc] initWithString:s
            attributes:@{ (id)kCTFontAttributeName : (__bridge id)ui_font(size, weight) }];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)a);
        CFIndex total = CTLineGetGlyphCount(line);
        if ((size_t)total > cap) { CFRelease(line); return (uint32_t)total; }
        // UTF-16 index to UTF-8 byte offset.
        uint32_t *byte = malloc((s.length + 1) * sizeof *byte);
        for (size_t b = 0, u = 0; b < len && u < s.length;) {
            size_t step = text[b] < 0x80 ? 1 : text[b] < 0xe0 ? 2 : text[b] < 0xf0 ? 3 : 4;
            byte[u++] = (uint32_t)b;
            if (step == 4 && u < s.length) byte[u++] = (uint32_t)b;
            b += step;
        }
        uint32_t n = 0;
        for (id r in (__bridge NSArray *)CTLineGetGlyphRuns(line)) {
            CTRunRef run = (__bridge CTRunRef)r;
            CFIndex count = CTRunGetGlyphCount(run);
            uint32_t font = font_handle(CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName));
            CGGlyph g[count]; CGPoint p[count]; CGSize adv[count]; CFIndex ix[count];
            CTRunGetGlyphs(run, CFRangeMake(0, 0), g);
            CTRunGetPositions(run, CFRangeMake(0, 0), p);
            CTRunGetAdvances(run, CFRangeMake(0, 0), adv);
            CTRunGetStringIndices(run, CFRangeMake(0, 0), ix);
            for (CFIndex i = 0; i < count; i++)
                out[n++] = (VeinShaped){ font, g[i], p[i].x, -p[i].y, byte[ix[i]], adv[i].width };
        }
        free(byte);
        CFRelease(line);
        return n;
    }
}

VeinMetrics vein_metrics(float size, uint32_t weight) {
    CTFontRef f = ui_font(size, weight);
    return (VeinMetrics){ CTFontGetAscent(f), CTFontGetDescent(f) };
}

VeinRaster vein_raster(uint32_t font, uint32_t glyph, uint32_t sub, uint8_t *px, size_t cap) {
    @autoreleasepool {
        if (font >= font_count) return (VeinRaster){0};
        CTFontRef f = fonts[font];
        CGGlyph g = glyph;
        CGRect b = CTFontGetBoundingRectsForGlyphs(f, kCTFontOrientationDefault, &g, NULL, 1);
        if (CGRectIsEmpty(b)) return (VeinRaster){0};
        BOOL color = (CTFontGetSymbolicTraits(f) & kCTFontTraitColorGlyphs) != 0;
        CGFloat dx = sub * 0.25;
        int x0 = floor(b.origin.x + dx) - 1, y0 = floor(b.origin.y) - 1;
        int x1 = ceil(CGRectGetMaxX(b) + dx) + 1, y1 = ceil(CGRectGetMaxY(b)) + 1;
        uint32_t w = x1 - x0, h = y1 - y0, ch = color ? 4 : 1;
        if ((size_t)w * h * ch > cap || w >= ATLAS || h >= ATLAS) return (VeinRaster){0};
        memset(px, 0, (size_t)w * h * ch);
        CGColorSpaceRef cs = color ? CGColorSpaceCreateWithName(kCGColorSpaceSRGB) : NULL;
        CGContextRef c = CGBitmapContextCreate(px, w, h, 8, w * ch, cs, color ? (uint32_t)kCGImageAlphaPremultipliedLast : (uint32_t)kCGImageAlphaOnly);
        if (cs) CGColorSpaceRelease(cs);
        if (!c) return (VeinRaster){0};
        CGContextSetAllowsFontSubpixelPositioning(c, true);
        CGContextSetShouldSubpixelPositionFonts(c, true);
        CGContextSetAllowsFontSubpixelQuantization(c, false);
        CGContextSetShouldSubpixelQuantizeFonts(c, false);
        CGContextSetGrayFillColor(c, 0, 1);
        CTFontDrawGlyphs(f, &g, &(CGPoint){ dx - x0, -y0 }, 1, c);
        CGContextRelease(c);
        return (VeinRaster){ w, h, x0, y1, color };
    }
}
