// Build with test-metal-renderer.sh. The renderer, source snapshots, completion
// blocks and main queue are real. Replace the view and Metal objects so the
// timing of each GPU completion can be controlled without a VM or a window.
#import "CSRenderer.h"
#pragma clang diagnostic push
// The pinned renderer has incomplete initializer declarations and an unused BOOL return.
#pragma clang diagnostic ignored "-Wnullability-completeness"
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wreturn-type"
#import "CSMetalRenderer.m"
#pragma clang diagnostic pop
#import <assert.h>
#import <time.h>

@interface Source : NSObject <CSRenderSource>
@property (nonatomic) BOOL isVisible;
@property (nonatomic) CGPoint offset;
@property (nonatomic, weak) id<CSRenderSource> cursorSource;
@property (nonatomic) NSUInteger reads;
@property (nonatomic) BOOL missing;
@property (nonatomic) BOOL detached;
@end

@implementation Source
- (BOOL)isRendererAttached:(id<CSRenderer>)renderer { return !_detached; }
- (id<MTLTexture>)texture { _reads++; return _missing ? nil : (id)self; }
- (id<MTLBuffer>)vertices { return (id)self; }
- (NSUInteger)numVertices { return 6; }
- (BOOL)hasAlpha { return NO; }
- (BOOL)isInverted { return NO; }
@end

@interface TestView : NSObject
@property BOOL missing;
@property NSUInteger requests;
@end

@implementation TestView
- (id<CAMetalDrawable>)currentDrawable { return _missing ? nil : (id)self; }
- (MTLRenderPassDescriptor *)currentRenderPassDescriptor { _requests++; return (id)self; }
@end

@interface Command : NSObject
@property (copy) NSString *label;
@property (copy) MTLCommandBufferHandler handler;
@property BOOL presented;
@property BOOL committed;
@property (strong) dispatch_semaphore_t copied;
@end

@implementation Command
- (void)presentDrawable:(id<MTLDrawable>)drawable { assert(drawable); _presented = YES; }
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
    assert(!_committed && !_handler);
    self.handler = block;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
    self.copied = dispatch_semaphore_create(0);
    return nil; // No GPU resources are needed to exercise the completion path.
}
- (void)waitUntilCompleted {
    assert(!NSThread.isMainThread && _copied && _committed);
    assert(!dispatch_semaphore_wait(_copied, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)));
}
- (void)commit { assert(_presented || _handler || _copied); _committed = YES; }
- (void)finish {
    assert(_committed);
    if (_copied) dispatch_semaphore_signal(_copied);
    if (_handler) _handler((id)self);
    self.handler = nil;
}
@end

@interface Queue : NSObject
@property (strong) Command *last;
@property BOOL unavailable;
@end

@implementation Queue
- (id<MTLCommandBuffer>)commandBuffer {
    self.last = _unavailable ? nil : [Command new];
    return (id)self.last;
}
@end

@interface Renderer : CSMetalRenderer
@end

@implementation Renderer
// Avoid creating an actual device and shader pipeline.
- (BOOL)_renderCommand:(id<MTLCommandBuffer>)commandBuffer
            drawSource:(id<CSRenderSource>)source
        viewportOrigin:(CGPoint)viewportOrigin
         viewportScale:(CGFloat)viewportScale
          viewportSize:(vector_uint2)viewportSize
               sampler:(id<MTLSamplerState>)sampler
  renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor {
    assert(source.isVisible && renderPassDescriptor);
    return YES;
}
@end

static void drainMainQueue(void) {
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    for (int i = 0; !done && i < 100; i++) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    }
    assert(done && NSThread.isMainThread);
}

static void measure(Source *source, Source *cursor, BOOL visible, BOOL patched) {
    cursor.isVisible = visible;
    cursor.reads = 0;
    const int count = 100000;
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (int i = 0; i < count; i++) {
        _CSRendererSourceData *frame = [[_CSRendererSourceData alloc] initWithRenderSource:source];
        assert(frame && frame.cursorSource.isVisible == visible);
    }
    uint64_t elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
    printf("cursor=%s frames=%d texture_reads=%lu ns_per_snapshot=%.1f\n",
           visible ? "visible" : "hidden", count, (unsigned long)cursor.reads, (double)elapsed / count);
    assert(cursor.reads == (visible || !patched ? count : 0));
}

static void exercise(BOOL patched) {
    Source *source = [Source new], *cursor = [Source new];
    source.isVisible = YES;
    source.cursorSource = cursor;
    source.offset = CGPointMake(6, 7);
    cursor.offset = CGPointMake(10, -3);
    for (int trial = 0; trial < 7; trial++) {
        measure(source, cursor, NO, patched);
        measure(source, cursor, YES, patched);
    }
    _CSRendererSourceData *snapshot = [[_CSRendererSourceData alloc] initWithRenderSource:source];
    assert(CGPointEqualToPoint(snapshot.cursorSource.offset, CGPointMake(16, 4)));
    if (patched) {
        Source *unused = [Source new];
        unused.isVisible = YES;
        cursor.cursorSource = unused;
        snapshot = [[_CSRendererSourceData alloc] initWithRenderSource:source];
        assert(snapshot.cursorSource && !snapshot.cursorSource.cursorSource && unused.reads == 0);
        cursor.cursorSource = nil;
    }
    cursor.isVisible = NO;
    assert(snapshot.cursorSource.isVisible);
    cursor.isVisible = YES;
    cursor.missing = YES;
    snapshot = [[_CSRendererSourceData alloc] initWithRenderSource:source];
    assert(snapshot && !snapshot.cursorSource);
    source.cursorSource = nil;
    snapshot = [[_CSRendererSourceData alloc] initWithRenderSource:source];
    assert(snapshot && !snapshot.cursorSource);

    Renderer *renderer = [Renderer new];
    Queue *queue = [Queue new];
    [renderer setValue:queue forKey:@"commandQueue"];
    [renderer setValue:[NSMutableArray array] forKey:@"renderCompletions"];
    TestView *view = [TestView new];
    int handlers = 0;
    for (int frame = 0; frame < 120; frame++) {
        renderer.renderSourceData = snapshot;
        renderer.renderNeedsUpdate = YES;
        [renderer drawInMTKView:(id)view];
        assert(queue.last.committed);
        handlers += queue.last.handler != nil;
        [queue.last finish];
    }
    drainMainQueue();
    printf("empty_draws=120 handlers=%d\n", handlers);
    assert(handlers == (patched ? 0 : 120));

    __block int calls = 0;
    [renderer invalidateRenderSource:source withCompletion:nil];
    drainMainQueue();
    [renderer drawInMTKView:(id)view];
    Command *empty = queue.last;
    [renderer invalidateRenderSource:source withCompletion:^{ assert(calls++ == 0); }];
    drainMainQueue();
    [empty finish];
    drainMainQueue();
    printf("future_completion_fired_before_submission=%d\n", calls);
    assert(calls == (patched ? 0 : 1));
    if (!patched) return;

    view.missing = YES;
    [renderer drawInMTKView:(id)view];
    assert(calls == 0 && renderer.renderNeedsUpdate);
    view.missing = NO;
    queue.unavailable = YES;
    [renderer drawInMTKView:(id)view];
    assert(calls == 0 && renderer.renderNeedsUpdate);
    queue.unavailable = NO;
    [renderer invalidateRenderSource:source withCompletion:^{ assert(calls++ == 1); }];
    drainMainQueue();
    [renderer drawInMTKView:(id)view];
    Command *first = queue.last;
    assert(first.committed && first.handler);
    [renderer drawInMTKView:(id)view];
    assert(calls == 0);
    [renderer invalidateRenderSource:source withCompletion:^{ assert(calls++ == 2); }];
    drainMainQueue();
    [renderer drawInMTKView:(id)view];
    Command *second = queue.last;
    assert(second.committed && second.handler);
    [first finish];
    drainMainQueue();
    assert(calls == 2);
    [second finish];
    drainMainQueue();
    assert(calls == 3);
    // Removing the last renderer can stop all future MTKView draws. A pending
    // upload must still complete after earlier work on the same Metal queue.
    view.missing = YES;
    [renderer invalidateRenderSource:source withCompletion:^{ assert(calls++ == 3); }];
    [renderer disableRender];
    drainMainQueue();
    Command *barrier = queue.last;
    assert(barrier != second && barrier.committed && !barrier.presented && calls == 3);
    [barrier finish];
    drainMainQueue();
    assert(calls == 4);
    [renderer disableRender];
    drainMainQueue();
    assert(queue.last == barrier);
    // If a new command buffer cannot be allocated on detach, wait for the
    // actual canvas copy off the main thread. There is no next draw.
    __block int uploads = 0;
    __block int failed = 0;
    void (^upload)(void) = ^{
        [renderer renderSouce:source copyBuffer:(id)source region:MTLRegionMake2D(0, 0, 1, 1)
                 sourceOffset:0 sourceBytesPerRow:4 completion:^{
            assert(NSThread.isMainThread);
            uploads++;
        }];
    };
    for (int i = 0; i < 2; i++) {
        queue.unavailable = NO;
        source.detached = i == 1;
        if (source.detached) [renderer disableRender];
        upload();
        Command *copy = queue.last;
        assert(copy.copied && copy.committed);
        queue.unavailable = YES;
        if (!source.detached) {
            // A newer failed allocation must not erase the earlier in-flight copy.
            [renderer renderSouce:source copyBuffer:(id)source region:MTLRegionMake2D(0, 0, 1, 1)
                     sourceOffset:0 sourceBytesPerRow:4 completion:^{
                assert(uploads == 1);
                failed++;
            }];
            [renderer disableRender];
        }
        drainMainQueue();
        assert(!renderer.renderNeedsUpdate && !renderer.renderSourceData && uploads == i && failed == i);
        [copy finish];
        for (int retry = 0; uploads == i && retry < 100; retry++) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        }
        assert(uploads == i + 1 && failed == 1);
    }
    [renderer invalidateRenderSource:source withCompletion:^{ uploads++; }];
    drainMainQueue();
    assert(!renderer.renderNeedsUpdate && !renderer.renderSourceData && uploads == 3);
    source.detached = NO;
    queue.unavailable = NO;
    view.missing = NO;
    source.isVisible = NO;
    [renderer invalidateRenderSource:source withCompletion:^{ assert(calls++ == 4); }];
    assert(calls == 5);
    NSUInteger requests = view.requests;
    for (int frame = 0; frame < 120; frame++) [renderer drawInMTKView:(id)view];
    assert(requests == view.requests);
    puts("PASS retries, overlapping frames, ordered callbacks, disabled, invisible and idle");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        exercise(strcmp(argv[1], "patched") == 0);
    }
}
