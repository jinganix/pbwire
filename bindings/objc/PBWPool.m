#import "PBWPool.h"

#import "PBWContext.h"

@implementation PBWPool {
    pbw_pool *_pool;
}

- (nullable instancetype)initWithMaxIdle:(NSUInteger)maxIdle
                               retainCap:(NSUInteger)retainCap
{
    self = [super init];
    if (self == nil) {
        return nil;
    }
    _pool = pbw_pool_new(maxIdle, retainCap);
    if (_pool == NULL) {
        return nil;
    }
    return self;
}

- (void)dealloc
{
    /* Outstanding contexts keep working until released; releasing into a
     * freed pool is undefined, so release first (same rule as the C API). */
    pbw_pool_free(_pool);
    _pool = NULL;
}

- (nullable PBWContext *)acquire
{
    pbw_ctx *ctx = pbw_pool_acquire(_pool);
    PBWContext *wrapper;

    if (ctx == NULL) {
        return nil;
    }
    wrapper = [[PBWContext alloc] initWithCtx:ctx owned:NO];
    [wrapper setPool:self];
    return wrapper;
}

- (void)releaseContext:(PBWContext *)context
{
    pbw_ctx *raw;

    /* Only contexts this pool handed out may come back: releasing a
     * standalone context (or another pool's) would put a workspace the
     * pool does not own into its freelist -- the standalone wrapper would
     * later free it under the pool's feet. Leave foreign wrappers
     * untouched (still live, still releasable to their real owner). */
    if (![context isFromPool:self]) {
        return;
    }
    /* The claim hands back the workspace: reading `ctx` after it would raise
     * (the pool may have given it to another owner), reading it before it
     * would defeat the double-release guard below. */
    raw = [context markReleased];

    if (raw == NULL) {
        return; /* second release of one wrapper: nothing to do */
    }
    pbw_pool_release(_pool, raw);
}

- (NSUInteger)idleCount
{
    return pbw_pool_idle(_pool);
}

@end
