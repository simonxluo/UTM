// The real AppKit conversion and cursor state transitions run against a
// manually drained SPICE queue. No cursor is installed on the system.
#import <AppKit/AppKit.h>
#import <assert.h>

typedef struct {
    unsigned width, height, hot_spot_x, hot_spot_y;
    unsigned char *data;
} SpiceCursorShape;
static unsigned int fetches, releases;
#define G_OBJECT(channel) (channel)
#define SPICE_TYPE_CURSOR_SHAPE 0
static void g_object_get(SpiceCursorShape *channel, const char *name,
                         SpiceCursorShape **shape, void *end) {
    assert(!strcmp(name, "cursor") && !end);
    *shape = channel;
    fetches++;
}
static void g_boxed_free(int type, SpiceCursorShape *shape) {
    assert(shape);
    releases++;
}

@interface CSMain : NSObject
@property (class, readonly) CSMain *sharedInstance;
- (void)asyncWith:(dispatch_block_t)block;
@end

static NSMutableArray<dispatch_block_t> *pending;
@implementation CSMain
+ (CSMain *)sharedInstance { return [CSMain new]; }
- (void)asyncWith:(dispatch_block_t)block { [pending addObject:[block copy]]; }
@end

static void flushSpice(void) {
    for (dispatch_block_t block in pending) block();
    [pending removeAllObjects];
}

static void flushMain(void) {
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    for (int i = 0; !done && i < 100; i++) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    }
    assert(done);
}

@interface CSCursor : NSObject
@property (nonatomic, weak) NSObject *display;
@property (nonatomic) SpiceCursorShape *channel;
@property (nonatomic) BOOL cursorHidden;
@property (nonatomic) BOOL isInverted;
#include "host-properties.inc"
@end

@implementation CSCursor
#include "host-methods.inc"
@end

int main(void) {
    @autoreleasepool {
        pending = [NSMutableArray array];
        unsigned char pixels[16 * 16 * 4] = { 1, 2, 3, 255 };
        SpiceCursorShape shape = { 16, 16, 3, 5, pixels };
        CSCursor *cursor = [CSCursor new];
        cursor.display = cursor;
        cursor.channel = &shape;
        cursor.clientMode = YES;
        assert(!cursor.hostCursorEnabled);
        for (int i = 0; i < 10000; i++) {
            pixels[1] = i;
            [cursor setHostShape:&shape];
            assert(!cursor.hostPixels);
        }
        flushMain();
        assert(!cursor.cachedHostCursor && !cursor.hostCursor && !fetches);

        cursor.hostCursorEnabled = YES;
        cursor.hostCursorEnabled = YES;
        assert(!fetches && pending.count == 1);
        flushSpice();
        flushMain();
        NSCursor *initial = cursor.hostCursor;
        assert(initial && fetches == 1 && releases == 1);
        assert(CGPointEqualToPoint(initial.hotSpot, CGPointMake(3, 5)));
        NSBitmapImageRep *rep = (id)initial.image.representations.firstObject;
        assert(rep.bitmapData[0] == 3 && rep.bitmapData[2] == 1);
        [cursor setHostShape:&shape];
        cursor.cursorHidden = YES;
        [cursor updateHostCursor:NO];
        flushMain();
        assert(!cursor.hostCursor && initial == cursor.cachedHostCursor);
        cursor.cursorHidden = NO;
        [cursor updateHostCursor:NO];
        flushMain();
        assert(initial == cursor.hostCursor);

        // Queue a shape and stop before it can be published to AppKit.
        pixels[0] = 4;
        [cursor setHostShape:&shape];
        cursor.hostCursorEnabled = NO;
        assert(!cursor.hostCursor && !cursor.cachedHostCursor);
        flushSpice();
        assert(!cursor.hostPixels);
        cursor.hostCursorEnabled = YES;
        flushMain();
        assert(!cursor.hostCursor && !cursor.cachedHostCursor);
        pixels[0] = 5;
        cursor.isInverted = YES;
        flushSpice();
        flushMain();
        assert(cursor.hostCursor && cursor.hostCursor != initial);
        rep = (id)cursor.hostCursor.image.representations.firstObject;
        assert(rep.bitmapData[0] == 5 && rep.bitmapData[2] == 3);
        cursor.clientMode = NO;
        [cursor updateHostCursor:NO];
        flushMain();
        assert(!cursor.hostCursor);

        cursor.hostCursorEnabled = NO;
        cursor.hostCursorEnabled = YES;
        cursor.hostCursorEnabled = NO;
        flushSpice();
        flushMain();
        assert(fetches == 2 && releases == 2);
        assert(!cursor.hostCursor && !cursor.cachedHostCursor && !cursor.hostPixels);
        puts("PASS opt-out, initial fetch, visibility, reuse, stale updates, BGRA, modes, shutdown");
    }
}
