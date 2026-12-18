#import "PBWMessage.h"

#import "PBWContext.h"
#import "PBWError.h"
#import "PBWSchema.h"

#include <string.h>

/* NSNumber's objCType distinguishes the unsigned encodings: converting an
 * unsigned 64-bit value through longLongValue wraps it (UINT64_MAX reads as
 * -1), so range checks against signed fields must look at the raw type. */
static BOOL
PBWNumberIsUnsigned(NSNumber *number)
{
    const char *type = number.objCType;

    return type != NULL && strchr("CSILQ", type[0]) != NULL;
}

/* A floating-point NSNumber must not truncate into an integer field:
 * @1.9 for an int32 stored 1 and @-0.9 for a uint32 stored 0, both
 * reporting success. Integral values are not exempted: the caller has
 * the integer NSNumber constructors for that. */
static BOOL
PBWNumberIsFloating(NSNumber *number)
{
    const char *type = number.objCType;

    return type != NULL && (type[0] == 'f' || type[0] == 'd');
}

@implementation PBWMessage {
    PBWSchema *_schema; /* strong: owns the descriptor below */
    const pbw_descriptor *_descriptor;
    pbw_message *_message; /* the C tree; freed here when _ownsMessage */
    BOOL _ownsMessage;
    PBWMessage *_parent;         /* strong: a view must not outlive its storage */
    uint32_t _parentFieldNumber; /* field of _parent holding this view (0: root) */
    BOOL _dead;                  /* permanently invalidated by the parent wrapper that made it */
    /* Child-view registry, kept on the root wrapper and keyed by parent
     * tree pointer then field number: two wrappers can view the same tree
     * node, and a mutation through either must retire the views made
     * through the other. */
    NSMutableDictionary<NSValue *, NSMutableDictionary<NSNumber *, NSHashTable<PBWMessage *> *> *> *_childViews;
    PBWContext *_context; /* strong when decoded with one: it owns the tree */
}

+ (nullable instancetype)messageWithDescriptor:(const pbw_descriptor *)descriptor
                                        schema:(PBWSchema *)schema
                                         error:(NSError **)error
{
    pbw_message *message = pbw_message_new(descriptor);

    if (message == NULL) {
        PBWSetError(error, PBW_ERR_NOMEM, nil);
        return nil;
    }
    return [[self alloc] initWithDescriptor:descriptor
                                     schema:schema
                                    message:message
                                      owned:YES
                                     parent:nil
                                    context:nil];
}

- (instancetype)initWithDescriptor:(const pbw_descriptor *)descriptor
                            schema:(PBWSchema *)schema
                           message:(pbw_message *)message
                             owned:(BOOL)owned
                            parent:(PBWMessage *)parent
                           context:(PBWContext *)context
{
    self = [super init];
    if (self == nil) {
        return nil;
    }
    _descriptor = descriptor;
    _schema = schema;
    _message = message;
    _ownsMessage = owned;
    _parent = parent;
    _context = context;
    return self;
}

- (void)dealloc
{
    /* Frees the whole decoded tree, nested messages included; a nested view
     * (owned == NO) frees nothing, its parent does. */
    if (_ownsMessage) {
        pbw_message_free(_message);
    }
    _message = NULL;
}

- (NSString *)messageName
{
    const char *name = pbw_descriptor_name(_descriptor);

    return name != NULL ? @(name) : @"";
}

/* A nested view is live only while its parent's slot (or list) still holds
 * this exact C tree. Clearing or replacing the field frees the subtree the
 * view points at, so a held view must stop touching it instead of reading
 * freed memory. Roots (no parent) are always live: their storage dies with
 * the wrapper itself, and context roots follow the documented reset rule. */
- (BOOL)viewIsLive
{
    const pbw_field *field;
    pbw_value *value;
    size_t count, i;

    if (_dead) {
        return NO;
    }
    if (_parent == nil) {
        return YES;
    }
    if (![_parent viewIsLive]) {
        return NO;
    }
    field = pbw_descriptor_find_field(_parent->_descriptor, _parentFieldNumber);
    if (field == NULL) {
        return NO;
    }
    value = pbw_message_get(_parent->_message, _parentFieldNumber);
    if (value == NULL) {
        return NO;
    }
    if (pbw_field_label(field) != PBW_LABEL_REPEATED) {
        return pbw_value_get_message(value) == _message;
    }
    count = pbw_value_count(value);
    for (i = 0; i < count; i++) {
        if (pbw_value_get_message(pbw_value_at(value, i)) == _message) {
            return YES;
        }
    }
    return NO;
}

/* The wrapper at the top of this view's parent chain: it owns the child
 * registry for the whole tree, so views made through any alias wrapper
 * of a tree node are found when another alias mutates that node. */
- (PBWMessage *)rootView
{
    PBWMessage *root = self;

    while (root->_parent != nil) {
        root = root->_parent;
    }
    return root;
}

/* Track views by (parent tree, field number) on the root wrapper, so a
 * later clear or replacement of that field can retire them for good.
 * Pointer equality alone is not enough: freeing a subtree and allocating
 * the next nested message of the same field usually reuses the same
 * address, which would resurrect the old view as an alias of the new
 * message. Keying by the parent tree (not the wrapper object) is what
 * makes a mutation through one alias wrapper retire views made through
 * another wrapper viewing the same tree. */
- (void)registerChildView:(PBWMessage *)view fieldNumber:(uint32_t)number
{
    PBWMessage *root;
    NSValue *parentKey;
    NSMutableDictionary *byField;
    NSNumber *key = @(number);
    NSHashTable<PBWMessage *> *views;

    if (_message == NULL) {
        return;
    }
    root = [self rootView];
    parentKey = [NSValue valueWithPointer:(void *)_message];
    byField = root->_childViews[parentKey];
    if (byField == nil) {
        if (root->_childViews == nil) {
            root->_childViews = [NSMutableDictionary dictionary];
        }
        byField = [NSMutableDictionary dictionary];
        root->_childViews[parentKey] = byField;
    }
    views = byField[key];
    if (views == nil) {
        views = [NSHashTable weakObjectsHashTable];
        byField[key] = views;
    }
    [views addObject:view];
}

- (void)invalidateChildViewsForFieldNumber:(uint32_t)number
{
    PBWMessage *root = [self rootView];
    NSValue *parentKey = [NSValue valueWithPointer:(void *)_message];
    NSMutableDictionary *byField = root->_childViews[parentKey];
    NSNumber *key = @(number);
    NSHashTable<PBWMessage *> *views = byField[key];

    for (PBWMessage *view in views) {
        view->_dead = YES;
    }
    [byField removeObjectForKey:key];
    if (byField.count == 0) {
        [root->_childViews removeObjectForKey:parentKey];
    }
}

/* Retire views of this field and of any oneof sibling: storing a member
 * clears the previously set sibling in the core, freeing its subtree. */
- (void)invalidateChildViewsForField:(const pbw_field *)field
                           excluding:(uint32_t)skip
{
    uint32_t index = pbw_field_oneof_index(field);
    size_t count, i;

    if (pbw_field_number(field) != skip) {
        [self invalidateChildViewsForFieldNumber:pbw_field_number(field)];
    }
    if (index == 0) {
        return;
    }
    count = pbw_descriptor_field_count(_descriptor);
    for (i = 0; i < count; i++) {
        const pbw_field *sibling = pbw_descriptor_field_at(_descriptor, i);

        if (sibling != NULL && pbw_field_oneof_index(sibling) == index &&
            pbw_field_number(sibling) != skip) {
            [self invalidateChildViewsForFieldNumber:pbw_field_number(sibling)];
        }
    }
}

/* YES (with *error set) when this view's tree has been freed under it: the
 * direct _message entry points fail here instead of following the pointer. */
- (BOOL)failIfDeadView:(NSError **)error
{
    if ([self viewIsLive]) {
        return NO;
    }
    PBWSetError(error, PBW_ERR_INVALID, @"stale message view");
    return YES;
}

- (const pbw_field *)fieldForName:(NSString *)name
{
    const char *utf8;

    /* A dead view reads as "no such field" everywhere through here, and a
     * name with an interior NUL must not truncate into a different field. */
    if (![self viewIsLive] || name == nil ||
        [name rangeOfString:@"\0"].location != NSNotFound) {
        return NULL;
    }
    utf8 = name.UTF8String;
    return utf8 != NULL ? pbw_descriptor_find_field_name(_descriptor, utf8) : NULL;
}

- (BOOL)hasField:(NSString *)name
{
    const pbw_field *field = [self fieldForName:name];

    return field != NULL && pbw_message_get(_message, pbw_field_number(field)) != NULL;
}

- (nullable id)valueForField:(NSString *)name
{
    const pbw_field *field = [self fieldForName:name];

    if (field == NULL || pbw_field_label(field) == PBW_LABEL_REPEATED) {
        return nil;
    }
    return [self objectForValue:pbw_message_get(_message, pbw_field_number(field)) field:field];
}

- (NSUInteger)countForField:(NSString *)name
{
    const pbw_field *field = [self fieldForName:name];
    pbw_value *value;

    if (field == NULL || pbw_field_label(field) != PBW_LABEL_REPEATED) {
        return 0;
    }
    value = pbw_message_get(_message, pbw_field_number(field));
    return value == NULL ? 0 : (NSUInteger)pbw_value_count(value);
}

- (nullable id)valueForField:(NSString *)name atIndex:(NSUInteger)index
{
    const pbw_field *field = [self fieldForName:name];
    pbw_value *value;

    if (field == NULL || pbw_field_label(field) != PBW_LABEL_REPEATED) {
        return nil;
    }
    value = pbw_message_get(_message, pbw_field_number(field));
    if (value == NULL || index >= pbw_value_count(value)) {
        return nil;
    }
    return [self objectForValue:pbw_value_at(value, index) field:field];
}

- (nullable NSArray *)valuesForField:(NSString *)name
{
    const pbw_field *field = [self fieldForName:name];
    pbw_value *value;
    size_t count, i;
    NSMutableArray *out;

    if (field == NULL || pbw_field_label(field) != PBW_LABEL_REPEATED) {
        return nil;
    }
    value = pbw_message_get(_message, pbw_field_number(field));
    count = value == NULL ? 0 : pbw_value_count(value);
    out = [NSMutableArray arrayWithCapacity:count];
    for (i = 0; i < count; i++) {
        id item = [self objectForValue:pbw_value_at(value, i) field:field];
        if (item != nil) {
            [out addObject:item];
        }
    }
    return out;
}

- (BOOL)setValues:(nullable NSArray *)values
         forField:(NSString *)name
            error:(NSError **)error
{
    const pbw_field *field = [self fieldForName:name];
    NSArray *items = values ?: @[];
    size_t count = items.count;
    pbw_value **built = NULL;
    size_t i;
    BOOL ok = YES;

    if (field == NULL) {
        return PBWSetError(error, PBW_ERR_NOT_FOUND, name);
    }
    if (pbw_field_label(field) != PBW_LABEL_REPEATED) {
        return PBWSetError(error, PBW_ERR_INVALID, @"singular field (use setValue:forField:error:)");
    }
    /* Clearing a context-decoded (read-only) field is a no-op in the core,
     * so an empty assignment must fail here instead of reporting success. */
    if (count == 0 && _context != nil) {
        return PBWSetError(error, PBW_ERR_INVALID, name);
    }
    /* Build every element before touching the field: a bad element used to
     * leave a half-written repeated field behind. */
    if (count > 0) {
        built = (pbw_value **)calloc(count, sizeof(*built));
        if (built == NULL) {
            return PBWSetError(error, PBW_ERR_NOMEM, name);
        }
    }
    for (i = 0; i < count; i++) {
        built[i] = [self newValueFor:items[i] field:field name:name error:error];
        if (built[i] == NULL) {
            ok = NO;
            break;
        }
    }
    if (ok) {
        pbw_message_clear(_message, pbw_field_number(field));
        [self invalidateChildViewsForField:field excluding:0];
        for (i = 0; i < count; i++) {
            pbw_status status =
                pbw_message_set(_message, pbw_field_number(field), built[i]);

            if (status != PBW_OK) {
                pbw_value_free(built[i]);
                built[i] = NULL;
                ok = PBWSetError(error, status, name);
                break;
            }
            built[i] = NULL; /* the message owns it now */
        }
        /* Store the rest that were not reached before a failure. */
        for (size_t k = i + 1; k < count; k++) {
            if (built[k] != NULL) {
                pbw_value_free(built[k]);
            }
        }
    } else {
        for (i = 0; i < count; i++) {
            if (built[i] != NULL) {
                pbw_value_free(built[i]);
            }
        }
    }
    free(built);
    return ok;
}

/* A map entry field (always "key" = 1, "value" = 2) as objects. */
- (nullable id)objectForMapKey:(pbw_value *)key keyField:(const pbw_field *)keyField
{
    if (key == NULL) {
        return nil;
    }
    switch (pbw_field_type(keyField)) {
    case PBW_TYPE_STRING: {
        const void *bytes;
        size_t len = 0;

        bytes = pbw_value_get_bytes(key, &len);
        return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    }
    case PBW_TYPE_BOOL:
        return @(pbw_value_get_bool(key) != 0);
    case PBW_TYPE_INT32:
    case PBW_TYPE_SINT32:
    case PBW_TYPE_SFIXED32:
    case PBW_TYPE_ENUM:
        return @(pbw_value_get_int32(key));
    case PBW_TYPE_UINT32:
    case PBW_TYPE_FIXED32:
        return @(pbw_value_get_uint32(key));
    case PBW_TYPE_UINT64:
    case PBW_TYPE_FIXED64:
        /* Unsigned 64-bit keys keep their full range: get_int would report a
         * key >= 2^63 as negative. */
        return @(pbw_value_get_uint(key));
    default: /* 64-bit signed integers, like objectForValue: */
        return @(pbw_value_get_int(key));
    }
}

- (nullable NSDictionary *)entriesForField:(NSString *)name
{
    const pbw_field *field = [self fieldForName:name];
    const pbw_descriptor *entry;
    const pbw_field *keyField;
    const pbw_field *valueField;
    pbw_value *value;
    size_t count, i;
    NSMutableDictionary *out;

    if (field == NULL || pbw_field_type(field) != PBW_TYPE_MESSAGE ||
        pbw_field_label(field) != PBW_LABEL_REPEATED) {
        return nil;
    }
    /* Only real map entries read as dictionaries; a repeated message with
     * coincidentally numbered fields is not a map. */
    entry = pbw_field_message_type(field);
    if (!pbw_descriptor_is_map_entry(entry)) {
        return nil;
    }
    keyField = pbw_descriptor_find_field(entry, 1);
    valueField = pbw_descriptor_find_field(entry, 2);
    if (entry == NULL || keyField == NULL || valueField == NULL) {
        return nil;
    }
    value = pbw_message_get(_message, pbw_field_number(field));
    count = value == NULL ? 0 : pbw_value_count(value);
    out = [NSMutableDictionary dictionaryWithCapacity:count];
    for (i = 0; i < count; i++) {
        pbw_message *item = pbw_value_get_message(pbw_value_at(value, i));
        id key;
        id itemValue;

        if (item == NULL) {
            continue;
        }
        key = [self objectForMapKey:pbw_message_get(item, 1) keyField:keyField];
        if (pbw_field_type(valueField) == PBW_TYPE_MESSAGE ||
            pbw_field_type(valueField) == PBW_TYPE_GROUP) {
            /* The value's parent is the entry message, not this one: only
             * then does the view's liveness chain match the tree. */
            PBWMessage *entryView = [self objectForValue:pbw_value_at(value, i)
                                                   field:field];

            itemValue = [entryView objectForValue:pbw_message_get(item, 2)
                                            field:valueField];
        } else {
            itemValue = [self objectForValue:pbw_message_get(item, 2) field:valueField];
        }
        if (key != nil && itemValue != nil) {
            out[key] = itemValue;
        }
    }
    return out;
}

- (BOOL)setEntries:(nullable NSDictionary *)entries
          forField:(NSString *)name
             error:(NSError **)error
{
    const pbw_field *field = [self fieldForName:name];
    const pbw_field *valueField;

    if (field == NULL) {
        return PBWSetError(error, PBW_ERR_NOT_FOUND, name);
    }
    if (pbw_field_type(field) != PBW_TYPE_MESSAGE ||
        pbw_field_label(field) != PBW_LABEL_REPEATED ||
        !pbw_descriptor_is_map_entry(pbw_field_message_type(field))) {
        return PBWSetError(error, PBW_ERR_TYPE, name);
    }
    /* A read-only context tree refuses every write here (the core clear
     * is a silent no-op and addMessageForField: would fail on the first
     * entry): fail up front, before the clear below could retire held
     * views of a tree that is in fact unchanged. */
    if (_context != nil) {
        return PBWSetError(error, PBW_ERR_INVALID, name);
    }
    valueField = pbw_descriptor_find_field(pbw_field_message_type(field), 2);
    /* Snapshot message values as wire bytes before clearing: the entries
     * may be this message's own entriesForField: result, and clearing
     * first would stale the very views being grafted (leaving a
     * placeholder entry behind on failure). */
    NSMutableDictionary<id, NSData *> *wireByKey = nil;

    if (valueField != NULL &&
        (pbw_field_type(valueField) == PBW_TYPE_MESSAGE ||
         pbw_field_type(valueField) == PBW_TYPE_GROUP)) {
        wireByKey = [NSMutableDictionary dictionaryWithCapacity:entries.count];
        for (id key in entries) {
            id itemValue = entries[key];
            NSData *wire;

            if (![itemValue isKindOfClass:[PBWMessage class]]) {
                PBWSetError(error, PBW_ERR_TYPE, @"value");
                return NO;
            }
            wire = [(PBWMessage *)itemValue encode:error];
            if (wire == nil) {
                return NO;
            }
            wireByKey[key] = wire;
        }
    }
    pbw_message_clear(_message, pbw_field_number(field));
    [self invalidateChildViewsForField:field excluding:0];
    for (id key in entries) {
        PBWMessage *item = [self addMessageForField:name error:error];
        id itemValue = entries[key];

        if (item == nil) {
            return NO;
        }
        if (![item setValue:key forField:@"key" error:error]) {
            return NO;
        }
        if (valueField != NULL &&
            (pbw_field_type(valueField) == PBW_TYPE_MESSAGE ||
             pbw_field_type(valueField) == PBW_TYPE_GROUP)) {
            /* entriesForField: hands back PBWMessage values for a
             * message-valued map, so setEntries: must take them too:
             * round-trip the value through the destination descriptor
             * (wire-compatible graft, unknown fields included) and store
             * the decoded tree in the entry's value slot. */
            PBWMessage *valueView = nil;
            PBWMessage *template = nil;
            PBWMessage *copyRoot = nil;
            NSData *wire = nil;
            pbw_message *tree = NULL;
            pbw_value *stored = NULL;
            pbw_status status;

            valueView = [item addMessageForField:@"value" error:error];
            if (valueView == nil) {
                return NO;
            }
            wire = wireByKey[key];
            if (wire == nil) {
                PBWSetError(error, PBW_ERR_TYPE, @"value");
                return NO;
            }
            template = [PBWMessage messageWithDescriptor:
                                       pbw_field_message_type(valueField)
                                                  schema:_schema
                                                   error:error];
            if (template == nil) {
                return NO;
            }
            copyRoot = [template decode:wire error:error];
            if (copyRoot == nil) {
                return NO;
            }
            /* Detach the tree from copyRoot (it would free it) and hand it
             * to the entry: pbw_message_set takes ownership on success and
             * replaces the placeholder value created above. */
            tree = copyRoot->_message;
            copyRoot->_ownsMessage = NO;
            stored = pbw_value_new_message(tree);
            if (stored == NULL) {
                pbw_message_free(tree);
                PBWSetError(error, PBW_ERR_NOMEM, name);
                return NO;
            }
            status = pbw_message_set(item->_message, 2, stored);
            if (status != PBW_OK) {
                pbw_value_free(stored);
                return PBWSetError(error, status, name);
            }
        } else if (![item setValue:itemValue forField:@"value" error:error]) {
            return NO;
        }
    }
    return YES;
}

/* One pbw_value as the Objective-C object valueForField: returns. The value
 * may belong to a repeated field's list; it is read only. */
- (nullable id)objectForValue:(pbw_value *)value field:(const pbw_field *)field
{
    const void *bytes;
    size_t len = 0;

    if (value == NULL) {
        return nil;
    }
    switch (pbw_field_type(field)) {
    case PBW_TYPE_STRING:
        bytes = pbw_value_get_bytes(value, &len);
        return [[NSString alloc] initWithBytes:bytes
                                        length:len
                                      encoding:NSUTF8StringEncoding];
    case PBW_TYPE_BYTES:
        bytes = pbw_value_get_bytes(value, &len);
        return [NSData dataWithBytes:bytes length:len];
    case PBW_TYPE_MESSAGE:
    case PBW_TYPE_GROUP: {
        PBWMessage *view =
            [[PBWMessage alloc] initWithDescriptor:pbw_field_message_type(field)
                                            schema:_schema
                                           message:pbw_value_get_message(value)
                                             owned:NO
                                            parent:self
                                           context:_context];

        view->_parentFieldNumber = pbw_field_number(field);
        [self registerChildView:view fieldNumber:pbw_field_number(field)];
        return view;
    }
    case PBW_TYPE_BOOL:
        return @(pbw_value_get_bool(value) != 0);
    case PBW_TYPE_FLOAT:
        return @(pbw_value_get_float(value));
    case PBW_TYPE_DOUBLE:
        return @(pbw_value_get_double(value));
    case PBW_TYPE_UINT32:
    case PBW_TYPE_FIXED32:
        return @(pbw_value_get_uint32(value));
    case PBW_TYPE_UINT64:
    case PBW_TYPE_FIXED64:
        return @(pbw_value_get_uint(value));
    case PBW_TYPE_INT64:
    case PBW_TYPE_SINT64:
    case PBW_TYPE_SFIXED64:
        return @(pbw_value_get_int(value));
    default: /* int32, sint32, sfixed32, enum */
        return @(pbw_value_get_int32(value));
    }
}

- (BOOL)setValue:(nullable id)value
        forField:(NSString *)name
           error:(NSError **)error
{
    return [self storeValue:value forField:name allowRepeated:NO error:error];
}

- (BOOL)addValue:(id)value forField:(NSString *)name error:(NSError **)error
{
    return [self storeValue:value forField:name allowRepeated:YES error:error];
}

/* Builds (but does not store) the C value for one object: NULL with *error set
 * when the object does not fit the field. Kept separate from storeValue: so a
 * repeated assignment can build every element before it clears the field, and
 * a bad element leaves the old contents alone. */
- (pbw_value *)newValueFor:(id)value
                     field:(const pbw_field *)field
                      name:(NSString *)name
                     error:(NSError **)error
{
    pbw_type type = pbw_field_type(field);
    pbw_value *stored = NULL;

    switch (type) {
    case PBW_TYPE_STRING: {
        NSData *utf8;

        if (![value isKindOfClass:[NSString class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        /* Bytes, not -UTF8String: an interior NUL would truncate the value. */
        utf8 = [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        stored = pbw_value_new_bytes(utf8.bytes, utf8.length);
        break;
    }
    case PBW_TYPE_BYTES: {
        NSData *data;

        if (![value isKindOfClass:[NSData class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        data = value;
        stored = pbw_value_new_bytes(data.bytes, data.length);
        break;
    }
    case PBW_TYPE_BOOL:
        if (![value isKindOfClass:[NSNumber class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        stored = pbw_value_new_bool([value boolValue]);
        break;
    case PBW_TYPE_FLOAT:
        if (![value isKindOfClass:[NSNumber class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        stored = pbw_value_new_float([value floatValue]);
        break;
    case PBW_TYPE_DOUBLE:
        if (![value isKindOfClass:[NSNumber class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        stored = pbw_value_new_double([value doubleValue]);
        break;
    case PBW_TYPE_INT32:
    case PBW_TYPE_SINT32:
    case PBW_TYPE_SFIXED32:
    case PBW_TYPE_ENUM: {
        long long number;

        if (![value isKindOfClass:[NSNumber class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        if (PBWNumberIsFloating(value)) {
            PBWSetError(error, PBW_ERR_TYPE, @"floating-point value for integer field");
            return NULL;
        }
        /* An unsigned NSNumber above INT64_MAX would wrap to a negative
         * long long and slip past the signed range check. */
        if (PBWNumberIsUnsigned(value)) {
            unsigned long long wide = [value unsignedLongLongValue];

            if (wide > (unsigned long long)INT32_MAX) {
                PBWSetError(error, PBW_ERR_TYPE, @"32-bit field out of range");
                return NULL;
            }
            number = (long long)wide;
        } else {
            number = [value longLongValue];
            if (number < INT32_MIN || number > INT32_MAX) {
                PBWSetError(error, PBW_ERR_TYPE, @"32-bit field out of range");
                return NULL;
            }
        }
        /* Signed types are stored sign extended, like the C ABI documents. */
        stored = pbw_value_new_uint((uint64_t)(int64_t)number);
        break;
    }
    case PBW_TYPE_UINT32:
    case PBW_TYPE_FIXED32: {
        unsigned long long number;

        if (![value isKindOfClass:[NSNumber class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        if (PBWNumberIsFloating(value)) {
            PBWSetError(error, PBW_ERR_TYPE, @"floating-point value for integer field");
            return NULL;
        }
        if (PBWNumberIsUnsigned(value)) {
            number = [value unsignedLongLongValue];
            if (number > UINT32_MAX) {
                PBWSetError(error, PBW_ERR_TYPE, @"32-bit field out of range");
                return NULL;
            }
        } else {
            long long wide = [value longLongValue];

            if (wide < 0 || wide > (long long)UINT32_MAX) {
                PBWSetError(error, PBW_ERR_TYPE, @"32-bit field out of range");
                return NULL;
            }
            number = (unsigned long long)wide;
        }
        stored = pbw_value_new_uint(number);
        break;
    }
    case PBW_TYPE_INT64:
    case PBW_TYPE_SINT64:
    case PBW_TYPE_SFIXED64:
        if (![value isKindOfClass:[NSNumber class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        if (PBWNumberIsFloating(value)) {
            PBWSetError(error, PBW_ERR_TYPE, @"floating-point value for integer field");
            return NULL;
        }
        if (PBWNumberIsUnsigned(value)) {
            unsigned long long wide = [value unsignedLongLongValue];

            if (wide > (unsigned long long)INT64_MAX) {
                PBWSetError(error, PBW_ERR_TYPE, @"64-bit field out of range");
                return NULL;
            }
            stored = pbw_value_new_int((int64_t)wide);
        } else {
            stored = pbw_value_new_int([value longLongValue]);
        }
        break;
    case PBW_TYPE_UINT64:
    case PBW_TYPE_FIXED64:
        if (![value isKindOfClass:[NSNumber class]]) {
            PBWSetError(error, PBW_ERR_TYPE, name);
            return NULL;
        }
        if (PBWNumberIsFloating(value)) {
            PBWSetError(error, PBW_ERR_TYPE, @"floating-point value for integer field");
            return NULL;
        }
        if (PBWNumberIsUnsigned(value)) {
            stored = pbw_value_new_uint([value unsignedLongLongValue]);
        } else {
            long long wide = [value longLongValue];

            /* A negative signed value would wrap to a huge unsigned one. */
            if (wide < 0) {
                PBWSetError(error, PBW_ERR_TYPE, @"64-bit field out of range");
                return NULL;
            }
            stored = pbw_value_new_uint((uint64_t)wide);
        }
        break;
    case PBW_TYPE_MESSAGE:
    case PBW_TYPE_GROUP:
        PBWSetError(error, PBW_ERR_TYPE, @"use addMessageForField:");
        return NULL;
    }
    if (stored == NULL) {
        PBWSetError(error, PBW_ERR_NOMEM, name);
        return NULL;
    }
    return stored;
}

- (BOOL)storeValue:(nullable id)value
          forField:(NSString *)name
     allowRepeated:(BOOL)allowRepeated
             error:(NSError **)error
{
    const pbw_field *field = [self fieldForName:name];
    pbw_value *stored;
    pbw_status status;

    if (field == NULL) {
        return PBWSetError(error, PBW_ERR_NOT_FOUND, name);
    }
    if (value == nil) {
        /* addValue:forField: appends one item: nil there is a caller bug,
         * not a clear (setValue:forField: is the clearing path). */
        if (allowRepeated) {
            return PBWSetError(error, PBW_ERR_INVALID, @"nil value");
        }
        /* Same read-only rule as setValues: core clear is a silent no-op on
         * a context tree, and YES would lie about the field being cleared. */
        if (_context != nil) {
            return PBWSetError(error, PBW_ERR_INVALID, name);
        }
        pbw_message_clear(_message, pbw_field_number(field));
        [self invalidateChildViewsForField:field excluding:0];
        return YES;
    }
    if (pbw_field_label(field) == PBW_LABEL_REPEATED && !allowRepeated) {
        return PBWSetError(error, PBW_ERR_INVALID, @"repeated field (use addValue:forField:error:)");
    }
    stored = [self newValueFor:value field:field name:name error:error];
    if (stored == NULL) {
        return NO;
    }
    status = pbw_message_set(_message, pbw_field_number(field), stored);
    if (status != PBW_OK) {
        /* Ownership only moves on success (pbw_message_set contract). */
        pbw_value_free(stored);
        return PBWSetError(error, status, name);
    }
    /* Replacing this member (or setting a oneof sibling) freed any nested
     * subtree it held: retire the views made from this wrapper. */
    [self invalidateChildViewsForField:field excluding:0];
    return YES;
}

- (nullable PBWMessage *)messageForField:(NSString *)name
{
    id value = [self valueForField:name];

    return [value isKindOfClass:[PBWMessage class]] ? value : nil;
}

- (nullable PBWMessage *)addMessageForField:(NSString *)name
                                      error:(NSError **)error
{
    const pbw_field *field = [self fieldForName:name];
    pbw_message *nested;

    if (field == NULL) {
        PBWSetError(error, PBW_ERR_NOT_FOUND, name);
        return nil;
    }
    if (pbw_field_type(field) != PBW_TYPE_MESSAGE &&
        pbw_field_type(field) != PBW_TYPE_GROUP) {
        PBWSetError(error, PBW_ERR_TYPE, name);
        return nil;
    }
    nested = pbw_message_set_message(_message, pbw_field_number(field));
    if (nested == NULL) {
        /* A message decoded into a context is read-only, so "cannot build" is
         * a type/state error there, not an allocation failure. */
        PBWSetError(error, _context != nil ? PBW_ERR_INVALID : PBW_ERR_NOMEM,
                    name);
        return nil;
    }
    PBWMessage *view =
        [[PBWMessage alloc] initWithDescriptor:pbw_field_message_type(field)
                                        schema:_schema
                                       message:nested
                                         owned:NO
                                        parent:self
                                       context:_context];

    /* Creating/reusing this member retires views of any oneof sibling
     * (the core clears it); this field's own view stays live. */
    [self invalidateChildViewsForField:field excluding:pbw_field_number(field)];
    view->_parentFieldNumber = pbw_field_number(field);
    [self registerChildView:view fieldNumber:pbw_field_number(field)];
    return view;
}

- (nullable NSData *)encode:(NSError **)error
{
    uint8_t *bytes = NULL;
    size_t len = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_encode(_message, &bytes, &len);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    if (len == 0) {
        /* -[NSData initWithBytesNoCopy:length:freeWhenDone:] returns the shared
         * empty object and leaks the buffer when the length is 0. */
        pbw_free(bytes);
        return [NSData data];
    }
    /* Hand the malloc'd buffer over instead of copying it: the encoder already
     * wrote the exact bytes, and -[NSData dataWithBytes:length:] copies 74 KB
     * in 7 us where the transfer costs nothing. pbw_encode transfers ownership,
     * so freeWhenDone:YES is exactly the C contract. */
    return [NSData dataWithBytesNoCopy:bytes length:len freeWhenDone:YES];
}

- (nullable NSData *)encodeDeterministic:(NSError **)error
{
    uint8_t *bytes = NULL;
    size_t len = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_encode_deterministic(_message, &bytes, &len);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    if (len == 0) {
        /* Same empty-data rule as -encode:: no zero-length transfer. */
        pbw_free(bytes);
        return [NSData data];
    }
    return [NSData dataWithBytesNoCopy:bytes length:len freeWhenDone:YES];
}

- (nullable NSData *)encodeDelimited:(NSError **)error
{
    uint8_t *bytes = NULL;
    size_t len = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_encode_delimited(_message, &bytes, &len);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    if (len == 0) {
        pbw_free(bytes);
        return [NSData data];
    }
    return [NSData dataWithBytesNoCopy:bytes length:len freeWhenDone:YES];
}

- (nullable PBWMessage *)decode:(NSData *)data error:(NSError **)error
{
    pbw_limits defaults = {0, 0};

    return [self decode:data limits:defaults error:error];
}

- (nullable PBWMessage *)decode:(NSData *)data
                         limits:(pbw_limits)limits
                          error:(NSError **)error
{
    pbw_message *decoded = NULL;
    pbw_status status =
        pbw_decode_limits(_descriptor, data.bytes, data.length, &limits, &decoded);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:decoded
                                            owned:YES
                                           parent:nil
                                          context:nil];
}

- (nullable PBWMessage *)decodeDelimited:(NSData *)data
                                consumed:(nullable NSUInteger *)consumed
                                   error:(NSError **)error
{
    pbw_limits defaults = {0, 0};

    return [self decodeDelimited:data
                        consumed:consumed
                          limits:defaults
                           error:error];
}

- (nullable PBWMessage *)decodeDelimited:(NSData *)data
                                consumed:(nullable NSUInteger *)consumed
                                  limits:(pbw_limits)limits
                                   error:(NSError **)error
{
    pbw_message *decoded = NULL;
    size_t read = 0;
    pbw_status status = pbw_decode_delimited_limits(
        _descriptor, data.bytes, data.length, &limits, &decoded, &read);

    if (status != PBW_OK) {
        if (consumed != NULL) {
            *consumed = 0;
        }
        PBWSetError(error, status, nil);
        return nil;
    }
    if (consumed != NULL) {
        *consumed = read;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:decoded
                                            owned:YES
                                           parent:nil
                                          context:nil];
}

- (nullable PBWMessage *)decode:(NSData *)data
                    withContext:(PBWContext *)context
                          error:(NSError **)error
{
    pbw_message *decoded = NULL;
    pbw_status status =
        pbw_decode_ctx(context.ctx, _descriptor, data.bytes, data.length, &decoded);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:decoded
                                            owned:NO
                                           parent:nil
                                          context:context];
}

- (nullable NSData *)encodeWithContext:(PBWContext *)context
                                 error:(NSError **)error
{
    const uint8_t *bytes = NULL;
    size_t len = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_encode_ctx(context.ctx, _message, &bytes, &len);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    /* The buffer is reused by the next context call: copy it out. */
    return [NSData dataWithBytes:bytes length:len];
}

/* malloc'd C text (JSON or text format) as an NSString, freed here. */
- (nullable NSString *)stringFromTextStatus:(pbw_status)status
                                       text:(char *)text
                                        len:(size_t)len
                                      error:(NSError **)error
{
    NSString *out;

    if (status != PBW_OK) {
        pbw_free(text); /* NULL on every core failure path today; free anyway */
        PBWSetError(error, status, nil);
        return nil;
    }
    out = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
    pbw_free(text);
    if (out == nil) {
        PBWSetError(error, PBW_ERR_INVALID, nil);
        return nil;
    }
    return out;
}

- (nullable NSString *)JSONString:(NSError **)error
{
    char *text = NULL;
    size_t len = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_json_print(_message, &text, &len);

    return [self stringFromTextStatus:status text:text len:len error:error];
}

- (nullable PBWMessage *)parseJSONString:(NSString *)text
                                   error:(NSError **)error
{
    pbw_limits defaults = {0, 0};

    return [self parseJSONString:text
             ignoreUnknownFields:NO
                          limits:defaults
                           error:error];
}

- (nullable PBWMessage *)parseJSONString:(NSString *)text
                     ignoreUnknownFields:(BOOL)ignoreUnknownFields
                                  limits:(pbw_limits)limits
                                   error:(NSError **)error
{
    /* Length-aware bytes, not UTF8String+strlen: an interior NUL must reach
     * the parser (and fail there), not silently truncate the input. */
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    pbw_message *parsed = NULL;
    pbw_json_parse_options options = {ignoreUnknownFields ? 1 : 0};
    pbw_status status;

    if (utf8 == nil) {
        PBWSetError(error, PBW_ERR_INVALID, nil);
        return nil;
    }
    status = pbw_json_parse_limits(_descriptor, utf8.bytes, utf8.length, &limits,
                                   &options, &parsed);
    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:parsed
                                            owned:YES
                                           parent:nil
                                          context:nil];
}

- (nullable NSString *)textFormat:(NSError **)error
{
    char *text = NULL;
    size_t len = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_text_print(_message, &text, &len);

    return [self stringFromTextStatus:status text:text len:len error:error];
}

- (nullable PBWMessage *)parseTextFormat:(NSString *)text
                                   error:(NSError **)error
{
    pbw_limits defaults = {0, 0};

    return [self parseTextFormat:text limits:defaults error:error];
}

- (nullable PBWMessage *)parseTextFormat:(NSString *)text
                                  limits:(pbw_limits)limits
                                   error:(NSError **)error
{
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    pbw_message *parsed = NULL;
    pbw_status status;

    if (utf8 == nil) {
        PBWSetError(error, PBW_ERR_INVALID, nil);
        return nil;
    }
    status = pbw_text_parse_limits(_descriptor, utf8.bytes, utf8.length,
                                   &limits, &parsed);
    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:parsed
                                            owned:YES
                                           parent:nil
                                          context:nil];
}

- (nullable NSString *)anyTypeURL
{
    const char *url = [self viewIsLive] ? pbw_any_type_url(_message) : NULL;

    return url != NULL ? @(url) : nil;
}

- (nullable NSData *)anyPayload
{
    size_t len = 0;
    const void *bytes = [self viewIsLive] ? pbw_any_payload(_message, &len) : NULL;

    return bytes != NULL ? [NSData dataWithBytes:bytes length:len] : nil;
}

- (nullable PBWMessage *)packAnyWithTypeURL:(NSString *)typeURL
                                    payload:(NSData *)payload
                                      error:(NSError **)error
{
    pbw_message *packed = NULL;
    const char *utf8 = typeURL.UTF8String;
    pbw_status status;

    /* The C packer takes a NUL-terminated URL: an interior NUL would
     * silently truncate the type URL instead of failing. */
    if (utf8 == NULL ||
        [typeURL rangeOfString:@"\0"].location != NSNotFound) {
        PBWSetError(error, PBW_ERR_INVALID, nil);
        return nil;
    }
    status = pbw_any_pack(_descriptor, utf8, payload.bytes, payload.length,
                          &packed);
    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:packed
                                            owned:YES
                                           parent:nil
                                          context:nil];
}

- (nullable NSNumber *)timestampMillis:(NSError **)error
{
    int64_t ms = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_timestamp_to_millis(_message, &ms);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return @(ms);
}

- (nullable PBWMessage *)messageWithTimestampMillis:(int64_t)ms
                                              error:(NSError **)error
{
    pbw_message *stamp = NULL;
    pbw_status status = pbw_timestamp_from_millis(_descriptor, ms, &stamp);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:stamp
                                            owned:YES
                                           parent:nil
                                          context:nil];
}

- (nullable NSNumber *)durationMillis:(NSError **)error
{
    int64_t ms = 0;
    pbw_status status;

    if ([self failIfDeadView:error]) {
        return nil;
    }
    status = pbw_duration_to_millis(_message, &ms);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return @(ms);
}

- (nullable PBWMessage *)messageWithDurationMillis:(int64_t)ms
                                             error:(NSError **)error
{
    pbw_message *span = NULL;
    pbw_status status = pbw_duration_from_millis(_descriptor, ms, &span);

    if (status != PBW_OK) {
        PBWSetError(error, status, nil);
        return nil;
    }
    return [[PBWMessage alloc] initWithDescriptor:_descriptor
                                           schema:_schema
                                          message:span
                                            owned:YES
                                           parent:nil
                                          context:nil];
}

- (nonnull NSArray<NSString *> *)fieldMaskPaths
{
    size_t count = [self viewIsLive] ? pbw_fieldmask_path_count(_message) : 0;
    NSMutableArray<NSString *> *out =
        [NSMutableArray arrayWithCapacity:count];
    size_t i;

    for (i = 0; i < count; i++) {
        const char *path = pbw_fieldmask_path_at(_message, i);

        if (path != NULL) {
            [out addObject:@(path)];
        }
    }
    return out;
}

@end
