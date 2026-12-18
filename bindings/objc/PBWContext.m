#import "PBWContext.h"

#import "PBWPool.h"

@implementation PBWContext {
    pbw_ctx *_ctx;
    BOOL _ownsCtx;
    BOOL _released;
    __weak PBWPool *_pool; /* the pool that acquired this wrapper, if any */
}

@synthesize retainCap = _retainCap;

- (instancetype)init
{
    return [self initWithCtx:pbw_ctx_new() owned:YES];
}

- (instancetype)initWithCtx:(pbw_ctx *)ctx owned:(BOOL)owned
{
    self = [super init];
    if (self == nil) {
        return nil;
    }
    if (ctx == NULL) {
        return nil;
    }
    _ctx = ctx;
    _ownsCtx = owned;
    return self;
}

- (void)dealloc
{
    /* A pooled workspace belongs to its pool: dropping the wrapper without
     * -[PBWPool releaseContext:] would leak it back nowhere (the pool's
     * freelist never held it), so hand it back here. No message decoded
     * with this context can be alive at this point: they retain the
     * wrapper, and dealloc runs only when the last reference goes. */
    if (!_ownsCtx && !_released && _pool != nil) {
        /* releaseContext: verifies the pool stamp, so leave it in place. */
        [_pool releaseContext:self];
    }
    if (_ownsCtx) {
        pbw_ctx_free(_ctx);
    }
    _ctx = NULL;
}

- (void)setPool:(PBWPool *)pool
{
    _pool = pool;
}

- (BOOL)isFromPool:(PBWPool *)pool
{
    return _pool != nil && _pool == pool;
}

/* A wrapper the pool took back must not touch the workspace: the pool may
 * have handed it to another owner. */
- (void)requireLive
{
    if (_released) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"pbwire: context was released to its pool"];
    }
}

- (pbw_ctx *)ctx
{
    [self requireLive];
    return _ctx;
}

- (NSUInteger)retainCap
{
    /* No getter in the C API; the wrapper tracks the last set value. */
    return _retainCap;
}

- (void)setRetainCap:(NSUInteger)retainCap
{
    [self requireLive];
    _retainCap = retainCap;
    pbw_ctx_set_retain_cap(_ctx, retainCap);
}

- (NSUInteger)usedBytes
{
    [self requireLive];
    return pbw_ctx_used(_ctx);
}

- (void)reset
{
    [self requireLive];
    pbw_ctx_reset(_ctx);
}

/* One-shot claim for -[PBWPool releaseContext:]: a second release of the same
 * wrapper must not push the same workspace into the freelist twice (that is a
 * double free the pool cannot see). */
- (pbw_ctx *)markReleased
{
    if (_released) {
        return NULL;
    }
    _released = YES;
    return _ctx;
}

@end
