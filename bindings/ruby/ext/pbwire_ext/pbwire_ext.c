/* Ruby C extension: the Ruby binding.
 *
 * The schema is a FileDescriptorSet (protoc --descriptor_set_out) loaded at run
 * time, so field numbers, types and presence rules are the descriptor's, never a
 * hand-written copy. Two message representations exist, both Ruby objects of the
 * same class:
 *
 *   builder   schema.message(name), mutable: set() stores into a pbw_message
 *             tree, encode() walks it with the C core (pbw_encode_to writes
 *             straight into the returned String), get() reads it back.
 *
 *   wire view decode(bytes), read-only: one validating tag scan records, per
 *             wire field, where its value lives. get() materializes only the
 *             field asked for (a scalar, a String, a sub-message view, or an
 *             Array for a repeated field), and encode() hands back the exact
 *             bytes it was parsed from, so unknown fields, field order and
 *             non-canonical encodings survive a decode/encode round trip.
 *
 * The wire view is what keeps this binding near the C core instead of behind a
 * per-field bridge: decoding 3000 repeated items costs one scan, not 3000
 * message trees, and encoding a builder costs one pass into the caller's
 * string.
 *
 * Field facts (number, kind, wire type, packed/required/oneof, sub type, name
 * lookup) are resolved once per message type and cached per schema, so the hot
 * loops never touch the descriptor again.
 *
 * Memory: a Schema and its messages share a refcounted holder, so whichever
 * side is released last frees the C schema. Nothing relies on finalizer order.
 */
#include <ruby.h>
#include <ruby/encoding.h>

#include <pbwire.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Same cap as the core's PBW_MAX_DEPTH (src/internal.h, not public). */
#define RB_PBW_MAX_DEPTH 100
#define SLICE_INLINE 32
#define SLICE_DEAD 0xffffffffu

static VALUE mPbwire;
static VALUE eError;
static VALUE cSchema;
static VALUE cMessage;
static VALUE cType;

/* --------------------------------------------------------------- schema */

/* The C schema plus the number of Ruby objects pointing at it. The holder
 * outlives whichever side goes first, because pbw_message_free() reads the
 * descriptor and Ruby gives no order for GC. */
typedef struct {
    pbw_schema *schema; /* NULL once freed */
    long refs;
} pbw_holder;

typedef struct {
    pbw_holder *holder;
    VALUE types; /* Hash: message name -> Type, built lazily */
    int closed;
} schema_t;

/* One field of one message type, resolved once. */
typedef struct {
    uint32_t number;
    uint32_t index; /* position in the descriptor's field array */
    uint8_t type;   /* pbw_type */
    uint8_t wire;   /* expected wire type */
    uint8_t repeated;
    uint8_t packed;
    uint8_t required;
    uint8_t oneof; /* 1-based oneof group, 0 = none */
    uint8_t utf8_check; /* proto3/editions string: values must be valid UTF-8 */
    ID ivar;      /* @<ruby_name>: the generated model's value slot */
    ID has_ivar;  /* @has_<ruby_name>, or 0 when the model has no has_ flag */
    const pbw_field *df; /* descriptor slot, cached: field_at per op -> once */
    VALUE name; /* frozen UTF-8 String */
    VALUE sub;  /* Type of a MESSAGE field, else Qnil */
} field_t;

typedef struct {
    pbw_holder *holder; /* not owned: the Schema or a message keeps it */
    const pbw_descriptor *desc;
    size_t count;
    field_t *fields;          /* sorted by field number */
    uint32_t *by_number;      /* dense field number -> index, or NULL */
    uint32_t by_number_size;  /* entries in by_number */
    VALUE by_name;            /* Hash: field name -> Integer index */
    VALUE name_str;           /* frozen UTF-8 full name, for class lookup */
    pbw_ctx *ctx;             /* encode/decode arena, reset per object call */
    int encoding;             /* encode_object in progress (reentry guard) */
    uint32_t oneofs;
    int has_required;
} type_t;

/* One wire field of a decoded message. */
typedef struct {
    size_t off; /* payload offset (delimited) or value offset */
    size_t len; /* payload length (delimited), 0 otherwise */
    uint32_t fidx;
    uint32_t n; /* elements: 1 for an unpacked occurrence */
    uint8_t delimited;
} slice_t;

enum {
    MSG_CLOSED = 0,
    MSG_BUILDER = 1, /* mutable pbw_message tree */
    MSG_WIRE = 2,    /* read-only view over decoded bytes */
    MSG_CTX = 3      /* read-only borrow of a context's arena */
};

typedef struct {
    int kind;
    VALUE type; /* Type object, also for a builder */
    /* builder */
    pbw_message *tree;
    pbw_holder *holder;
    VALUE parent; /* borrowed sub-message: the builder that owns tree */
    int owned;
    size_t enc_cap;
    /* context borrow */
    VALUE ctx_obj; /* Context object anchoring the arena */
    unsigned ctx_gen; /* generation seen at decode */
    /* Borrowed-view identity: the root of a builder tree keeps a
     * pointer -> serial map (borrow_serials); a borrow stores the serial
     * its tree pointer had when it was taken. Replacing a field frees the
     * old subtree and bumps the serial, so a later allocation reusing the
     * address cannot resurrect the stale view. */
    VALUE borrow_serials;
    unsigned long borrow_serial;
    /* wire view */
    VALUE buffer; /* frozen String holding the bytes */
    const uint8_t *data;
    size_t off;
    size_t len;
    uint32_t depth;
    slice_t *slices;
    uint32_t nslices;
    uint32_t cap;
    slice_t inline_slices[SLICE_INLINE];
} message_t;

static void schema_mark(void *ptr);
static void schema_free(void *ptr);
static void type_mark(void *ptr);
static void type_free(void *ptr);
static void message_mark(void *ptr);
static void message_free(void *ptr);

static const rb_data_type_t schema_data_type = {
    "pbwire/schema",
    {schema_mark, schema_free, NULL},
    0,
    0,
    RUBY_TYPED_FREE_IMMEDIATELY,
};

static const rb_data_type_t type_data_type = {
    "pbwire/type",
    {type_mark, type_free, NULL},
    0,
    0,
    RUBY_TYPED_FREE_IMMEDIATELY,
};

static const rb_data_type_t message_data_type = {
    "pbwire/message",
    {message_mark, message_free, NULL},
    0,
    0,
    RUBY_TYPED_FREE_IMMEDIATELY,
};

/* Allocate through the class allocator, so every field starts at its documented
 * empty value (Qnil, not zero). TypedData_Make_Struct zero-fills instead. */
static VALUE
typed_object_alloc(VALUE klass, const rb_data_type_t *data_type, void **out)
{
    VALUE obj = rb_obj_alloc(klass);

    TypedData_Get_Struct(obj, void, data_type, *out);
    return obj;
}

static pbw_holder *
holder_new(pbw_schema *schema)
{
    pbw_holder *holder = ALLOC(pbw_holder);

    holder->schema = schema;
    holder->refs = 1;
    return holder;
}

static void
holder_ref(pbw_holder *holder)
{
    if (holder != NULL) {
        holder->refs++;
    }
}

static void
holder_release(pbw_holder *holder)
{
    if (holder == NULL) {
        return;
    }
    if (--holder->refs == 0) {
        if (holder->schema != NULL) {
            pbw_schema_free(holder->schema);
        }
        xfree(holder);
    }
}

/* Schema#close: free the C schema now when nobody else points at it, else let
 * the last message release it. */
static void
holder_close(pbw_holder *holder)
{
    if (holder->schema != NULL && holder->refs == 1) {
        pbw_schema_free(holder->schema);
        holder->schema = NULL;
    }
}

static void
schema_mark(void *ptr)
{
    schema_t *schema = (schema_t *)ptr;

    if (schema != NULL) {
        rb_gc_mark(schema->types);
    }
}

static void
schema_free(void *ptr)
{
    schema_t *schema = (schema_t *)ptr;

    if (schema == NULL) {
        return;
    }
    holder_release(schema->holder);
    xfree(schema);
}

static void
type_mark(void *ptr)
{
    type_t *type = (type_t *)ptr;
    size_t i;

    if (type == NULL) {
        return;
    }
    rb_gc_mark(type->by_name);
    rb_gc_mark(type->name_str);
    if (type->fields == NULL) {
        return;
    }
    for (i = 0; i < type->count; i++) {
        rb_gc_mark(type->fields[i].name);
        rb_gc_mark(type->fields[i].sub);
    }
}

static void
type_free(void *ptr)
{
    type_t *type = (type_t *)ptr;

    if (type == NULL) {
        return;
    }
    holder_release(type->holder);
    type->holder = NULL;
    if (type->ctx != NULL) {
        pbw_ctx_free(type->ctx);
        type->ctx = NULL;
    }
    xfree(type->fields);
    xfree(type->by_number);
    xfree(type);
}

static void
message_mark(void *ptr)
{
    message_t *message = (message_t *)ptr;

    if (message == NULL) {
        return;
    }
    rb_gc_mark(message->type);
    rb_gc_mark(message->parent);
    rb_gc_mark(message->buffer);
    rb_gc_mark(message->ctx_obj);
    rb_gc_mark(message->borrow_serials);
}

static void
message_free(void *ptr)
{
    message_t *message = (message_t *)ptr;

    if (message == NULL) {
        return;
    }
    if (message->kind == MSG_BUILDER && message->owned &&
        message->tree != NULL) {
        pbw_message_free(message->tree);
    }
    holder_release(message->holder);
    if (message->slices != message->inline_slices) {
        free(message->slices);
    }
    xfree(message);
}

static VALUE
schema_alloc(VALUE klass)
{
    schema_t *schema;
    VALUE obj = TypedData_Make_Struct(klass, schema_t, &schema_data_type, schema);

    schema->holder = NULL;
    schema->types = Qnil;
    schema->closed = 0;
    return obj;
}

static VALUE
type_alloc(VALUE klass)
{
    type_t *type;
    VALUE obj = TypedData_Make_Struct(klass, type_t, &type_data_type, type);

    type->holder = NULL;
    type->desc = NULL;
    type->count = 0;
    type->fields = NULL;
    type->by_number = NULL;
    type->by_number_size = 0;
    type->by_name = Qnil;
    type->name_str = Qnil;
    type->ctx = NULL;
    type->oneofs = 0;
    type->has_required = 0;
    type->encoding = 0;
    return obj;
}

static VALUE
message_alloc(VALUE klass)
{
    message_t *message;
    VALUE obj = TypedData_Make_Struct(klass, message_t, &message_data_type,
                                      message);

    message->kind = MSG_CLOSED;
    message->type = Qnil;
    message->tree = NULL;
    message->holder = NULL;
    message->parent = Qnil;
    message->owned = 0;
    message->enc_cap = 0;
    message->ctx_obj = Qnil;
    message->ctx_gen = 0;
    message->borrow_serials = Qnil;
    message->borrow_serial = 0;
    message->buffer = Qnil;
    message->data = NULL;
    message->off = 0;
    message->len = 0;
    message->depth = 0;
    message->slices = message->inline_slices;
    message->nslices = 0;
    message->cap = SLICE_INLINE;
    return obj;
}

static const char *
type_name(type_t *type)
{
    const char *name = pbw_descriptor_name(type->desc);

    return name != NULL ? name : "message";
}

static pbw_schema *
schema_ptr(VALUE obj)
{
    schema_t *schema;

    TypedData_Get_Struct(obj, schema_t, &schema_data_type, schema);
    if (schema->closed || schema->holder == NULL ||
        schema->holder->schema == NULL) {
        rb_raise(eError, "schema is closed");
    }
    return schema->holder->schema;
}

/* -------------------------------------------------------------- field facts */

static unsigned
wire_type_of(pbw_type type)
{
    switch (type) {
    case PBW_TYPE_DOUBLE:
    case PBW_TYPE_FIXED64:
    case PBW_TYPE_SFIXED64:
        return 1;
    case PBW_TYPE_FLOAT:
    case PBW_TYPE_FIXED32:
    case PBW_TYPE_SFIXED32:
        return 5;
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES:
    case PBW_TYPE_MESSAGE:
        return 2;
    case PBW_TYPE_GROUP:
        return 3;
    default:
        return 0;
    }
}

static int
packable(pbw_type type)
{
    switch (type) {
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES:
    case PBW_TYPE_MESSAGE:
    case PBW_TYPE_GROUP:
        return 0;
    default:
        return 1;
    }
}

static VALUE type_for(VALUE schema_obj, const pbw_descriptor *desc);

/* The generated model names a field @<name>, or @_<name> when the proto name
 * starts uppercase (Ruby would parse it as a constant), and carries a
 * separate @has_<name> for presence-carrying scalars. */
static ID
model_ivar_id(const char *name, const char *prefix)
{
    VALUE str = rb_str_new_cstr(prefix);
    ID id;

    if (name != NULL && name[0] >= 'A' && name[0] <= 'Z') {
        rb_str_cat_cstr(str, "_");
    }
    if (name != NULL) {
        rb_str_cat_cstr(str, name);
    }
    id = rb_intern_str(str);
    RB_GC_GUARD(str);
    return id;
}

/* Fill one Type's field table. Runs under rb_protect, so every rb_* call
 * here may raise and type_for() can drop the half-built Type afterwards. */
typedef struct {
    VALUE schema_obj;
    VALUE types;
    VALUE key;
    const pbw_descriptor *desc;
    size_t count;
    type_t *type;
} type_fill_args;

static VALUE
type_fill(VALUE argp)
{
    type_fill_args *a = (type_fill_args *)(void *)argp;
    const pbw_descriptor *desc = a->desc;
    type_t *type = a->type;
    size_t count = a->count;
    size_t i;

    for (i = 0; i < count; i++) {
        const pbw_field *field = pbw_descriptor_field_at(desc, i);
        field_t *f = &type->fields[i];

        f->number = pbw_field_number(field);
        f->index = (uint32_t)i;
        f->df = field;
        f->type = (uint8_t)pbw_field_type(field);
        f->wire = (uint8_t)wire_type_of((pbw_type)f->type);
        f->repeated = pbw_field_label(field) == PBW_LABEL_REPEATED;
        f->packed = pbw_field_is_packed(field) != 0;
        f->required = pbw_field_label(field) == PBW_LABEL_REQUIRED;
        f->oneof = (uint8_t)pbw_field_oneof_index(field);
        f->utf8_check =
            pbw_field_requires_utf8_validation(field) != 0;
        f->name = rb_utf8_str_new_cstr(pbw_field_name(field));
        rb_obj_freeze(f->name);
        f->ivar = model_ivar_id(pbw_field_name(field), "@");
        f->has_ivar = 0;
        if (!f->repeated && f->type != PBW_TYPE_MESSAGE &&
            f->type != PBW_TYPE_GROUP && !f->required &&
            (f->oneof != 0 || !pbw_descriptor_is_proto3(desc))) {
            f->has_ivar = model_ivar_id(pbw_field_name(field), "@has_");
        }
        f->sub = Qnil;
        if (f->oneof > type->oneofs) {
            type->oneofs = f->oneof;
        }
        if (f->required) {
            type->has_required = 1;
        }
        rb_hash_aset(type->by_name, f->name, UINT2NUM(i));
    }
    for (i = 0; i < count; i++) {
        const pbw_field *field = pbw_descriptor_field_at(desc, i);
        field_t *f = &type->fields[i];

        if (f->type == PBW_TYPE_MESSAGE || f->type == PBW_TYPE_GROUP) {
            f->sub = type_for(a->schema_obj, pbw_field_message_type(field));
        }
    }
    {
        uint32_t max = 0;

        for (i = 0; i < count; i++) {
            if (type->fields[i].number > max) {
                max = type->fields[i].number;
            }
        }
        if (max <= 512 && max <= (uint32_t)(count * 8 + 8)) {
            type->by_number = ALLOC_N(uint32_t, (size_t)max + 1);
            type->by_number_size = max + 1;
            for (i = 0; i <= max; i++) {
                type->by_number[i] = UINT32_MAX;
            }
            for (i = 0; i < count; i++) {
                type->by_number[type->fields[i].number] = (uint32_t)i;
            }
        }
    }
    return Qnil;
}

/* A Type object for `desc`, cached on the Schema; recursive schemas resolve
 * because the Type is published before its sub-types are built. */
static VALUE
type_for(VALUE schema_obj, const pbw_descriptor *desc)
{
    schema_t *schema;
    VALUE types;
    VALUE key;
    VALUE found;
    VALUE obj;
    type_t *type;
    size_t count;

    TypedData_Get_Struct(schema_obj, schema_t, &schema_data_type, schema);
    types = schema->types;
    if (NIL_P(types)) {
        types = rb_hash_new();
        schema->types = types;
    }
    key = rb_utf8_str_new_cstr(pbw_descriptor_name(desc));
    rb_obj_freeze(key);
    found = rb_hash_aref(types, key);
    if (!NIL_P(found)) {
        return found;
    }
    count = pbw_descriptor_field_count(desc);
    obj = typed_object_alloc(cType, &type_data_type, (void **)&type);
    type->desc = desc;
    type->name_str = key;
    /* A Type outlives the Schema object it came from: it keeps the C schema
     * alive (the descriptor pointers it holds point into it). */
    type->holder = schema->holder;
    holder_ref(type->holder);
    /* Allocate the field table before publishing the count: the GC can
     * run inside ZALLOC_N, and type_mark walks fields[0..count) the
     * moment this object is reachable (it is not yet, but the marker
     * must never dereference a NULL table behind a nonzero count). */
    type->fields = count == 0 ? NULL : ZALLOC_N(field_t, count);
    type->count = count;
    type->by_name = rb_hash_new();
    rb_hash_aset(types, key, obj); /* before the subs: recursive schemas */
    {
        type_fill_args args;
        int state = 0;

        args.schema_obj = schema_obj;
        args.types = types;
        args.key = key;
        args.desc = desc;
        args.count = count;
        args.type = type;
        rb_protect(type_fill, (VALUE)(void *)&args, &state);
        if (state != 0) {
            /* A half-built Type must not stay reachable: a later lookup would
             * hand out one whose field names or sub-types are still unset, and
             * the codec would take those as real values. Drop the entry (the
             * key stays, mapped to nil, so the next lookup rebuilds it) and
             * carry on unwinding. */
            rb_hash_aset(types, key, Qnil);
            rb_jump_tag(state);
        }
    }
    return obj;
}

static type_t *
message_type_of(VALUE message)
{
    message_t *m;
    type_t *type;

    TypedData_Get_Struct(message, message_t, &message_data_type, m);
    if (NIL_P(m->type)) {
        /* A bare allocate: no Type was ever attached, so there is no name
         * to format; report it like any other closed message. */
        rb_raise(eError, "message is closed");
    }
    TypedData_Get_Struct(m->type, type_t, &type_data_type, type);
    return type;
}

/* One indexed load for a dense field-number space, binary search otherwise
 * (descriptor fields are sorted by number). */
static field_t *
type_field_by_number(type_t *type, uint32_t number)
{
    if (type->by_number != NULL) {
        if (number < type->by_number_size) {
            uint32_t index = type->by_number[number];

            if (index != UINT32_MAX) {
                return &type->fields[index];
            }
        }
        return NULL;
    }
    {
        uint32_t lo = 0;
        uint32_t hi = (uint32_t)type->count;

        while (lo < hi) {
            uint32_t mid = lo + (hi - lo) / 2;

            if (type->fields[mid].number < number) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo < type->count && type->fields[lo].number == number) {
            return &type->fields[lo];
        }
        return NULL;
    }
}

static field_t *
field_lookup(type_t *type, VALUE key)
{
    VALUE index;

    if (RB_INTEGER_TYPE_P(key)) {
        long number = NUM2LONG(key);
        field_t *field = NULL;

        if (number >= 0 && number <= 536870911L) {
            field = type_field_by_number(type, (uint32_t)number);
        }
        if (field != NULL) {
            return field;
        }
        rb_raise(eError, "%s: no field %ld", type_name(type), number);
    }
    if (SYMBOL_P(key)) {
        key = rb_sym2str(key);
    } else {
        key = StringValue(key);
    }
    index = rb_hash_aref(type->by_name, key);
    if (NIL_P(index)) {
        rb_raise(eError, "%s: no field %s", type_name(type),
                 StringValueCStr(key));
    }
    return &type->fields[NUM2UINT(index)];
}

/* --------------------------------------------------------------- wire read */

typedef struct {
    const uint8_t *p;
    const uint8_t *end;
} rdr;

static int
rd_bytes(rdr *r, size_t n)
{
    if ((size_t)(r->end - r->p) < n) {
        return 0;
    }
    r->p += n;
    return 1;
}

static int
rd_varint(rdr *r, uint64_t *out)
{
    const uint8_t *p = r->p;
    const uint8_t *end = r->end;
    uint64_t value = 0;
    unsigned shift = 0;

    while (p < end && shift < 64) {
        uint8_t byte = *p++;

        value |= (uint64_t)(byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) {
            r->p = p;
            *out = value;
            return 1;
        }
        shift += 7;
    }
    return 0;
}

static int
rd_fixed(rdr *r, uint64_t *out, size_t width)
{
    const uint8_t *p;

    if ((size_t)(r->end - r->p) < width) {
        return 0;
    }
    p = r->p;
    *out = (uint64_t)p[0] | ((uint64_t)p[1] << 8) | ((uint64_t)p[2] << 16) |
           ((uint64_t)p[3] << 24);
    if (width == 8) {
        *out |= ((uint64_t)p[4] << 32) | ((uint64_t)p[5] << 40) |
                ((uint64_t)p[6] << 48) | ((uint64_t)p[7] << 56);
    }
    r->p += width;
    return 1;
}

/* A field tag is a varint32: at most five bytes, a field number above zero and
 * a wire type at most 5. */
static int
rd_tag(rdr *r, uint32_t *fnum, unsigned *wt)
{
    const uint8_t *start = r->p;
    uint64_t value;

    if (!rd_varint(r, &value)) {
        return 0;
    }
    if ((size_t)(r->p - start) > 5) {
        return 0;
    }
    if ((value >> 3) == 0 || (value >> 3) > 0x1fffffffull) {
        return 0;
    }
    *wt = (unsigned)(value & 7);
    if (*wt > 5) {
        return 0;
    }
    *fnum = (uint32_t)(value >> 3);
    return 1;
}

/* Unknown or wrongly typed field: skip its value, groups included. */
static int
rd_skip(rdr *r, uint32_t fnum, unsigned wt, unsigned depth)
{
    switch (wt) {
    case 0: {
        uint64_t value;

        return rd_varint(r, &value);
    }
    case 1:
        return rd_bytes(r, 8);
    case 2: {
        uint64_t n;

        if (!rd_varint(r, &n) || n > (uint64_t)(r->end - r->p)) {
            return 0;
        }
        r->p += (size_t)n;
        return 1;
    }
    case 3:
        if (depth >= RB_PBW_MAX_DEPTH) {
            return 0;
        }
        for (;;) {
            uint32_t inner_fnum;
            unsigned inner_wt;

            if (!rd_tag(r, &inner_fnum, &inner_wt)) {
                return 0;
            }
            if (inner_wt == 4) {
                return inner_fnum == fnum;
            }
            if (!rd_skip(r, inner_fnum, inner_wt, depth + 1)) {
                return 0;
            }
        }
    case 5:
        return rd_bytes(r, 4);
    default:
        return 0; /* stray END_GROUP */
    }
}

/* Body of a group field: bytes from here to the matching END_GROUP tag.
 * Nested groups (known or skipped) are consumed whole by rd_skip; an
 * END_GROUP for another number is malformed. */
static int
rd_group_body(rdr *r, uint32_t fnum, unsigned depth, const uint8_t **body,
              size_t *body_len)
{
    const uint8_t *start = r->p;

    if (depth >= RB_PBW_MAX_DEPTH) {
        return 0;
    }
    for (;;) {
        const uint8_t *tag_start = r->p;
        uint32_t inner_fnum;
        unsigned inner_wt;

        if (!rd_tag(r, &inner_fnum, &inner_wt)) {
            return 0;
        }
        if (inner_wt == 4) {
            if (inner_fnum != fnum) {
                return 0;
            }
            *body = start;
            *body_len = (size_t)(tag_start - start);
            return 1;
        }
        if (!rd_skip(r, inner_fnum, inner_wt, depth + 1)) {
            return 0;
        }
    }
}

/* A packed run must hold a whole number of complete values; returns the count
 * or -1. */
static long
scan_run(field_t *f, const uint8_t *p, size_t len)
{
    rdr r;
    long n = 0;

    if (f->wire != 0) {
        size_t width = f->wire == 1 ? 8 : 4;

        if (len % width != 0) {
            return -1;
        }
        return (long)(len / width);
    }
    r.p = p;
    r.end = p + len;
    while (r.p < r.end) {
        uint64_t value;

        if (!rd_varint(&r, &value)) {
            return -1;
        }
        n++;
    }
    return n;
}

/* ------------------------------------------------------------- wire scan */

static int
slice_reserve(message_t *m, uint32_t need)
{
    uint32_t cap;
    slice_t *grown;

    if (need <= m->cap) {
        return 1;
    }
    cap = m->cap;
    while (cap < need) {
        if (cap > UINT32_MAX / 2) {
            return 0;
        }
        cap *= 2;
    }
    if (m->slices == m->inline_slices) {
        grown = (slice_t *)malloc((size_t)cap * sizeof(*grown));
        if (grown != NULL) {
            memcpy(grown, m->inline_slices,
                   (size_t)m->nslices * sizeof(*grown));
        }
    } else {
        grown = (slice_t *)realloc(m->slices, (size_t)cap * sizeof(*grown));
    }
    if (grown == NULL) {
        return 0;
    }
    m->slices = grown;
    m->cap = cap;
    return 1;
}

/* Records one field, keeping at most one live slice per oneof group. */
static int
slice_add(message_t *m, field_t *f, size_t off, size_t len, uint32_t n,
          int delimited, uint32_t *oneof_last)
{
    uint32_t slot = f->oneof == 0 ? 0 : (uint32_t)f->oneof - 1;

    if (f->oneof != 0 && oneof_last[slot] != 0 &&
        m->slices[oneof_last[slot] - 1].fidx != f->index) {
        /* Another member of the group: it is gone. Repeats of this same member
         * stay, because a message merges with itself. */
        m->slices[oneof_last[slot] - 1].fidx = SLICE_DEAD;
    }
    if (!slice_reserve(m, m->nslices + 1)) {
        return 0;
    }
    m->slices[m->nslices].off = off;
    m->slices[m->nslices].len = len;
    m->slices[m->nslices].fidx = f->index;
    m->slices[m->nslices].n = n;
    m->slices[m->nslices].delimited = (uint8_t)delimited;
    m->nslices++;
    if (f->oneof != 0) {
        oneof_last[slot] = m->nslices;
    }
    return 1;
}

/* One tag scan of one message range: every tag, length and packed run checked.
 * With `m` set it also records a slice per wire field; with `m` NULL it only
 * validates, which is how sub-messages are checked without being materialized. */
static pbw_status
scan_message(message_t *m, type_t *type, const uint8_t *data, size_t off,
             size_t len, uint32_t depth, const char **missing)
{
    rdr r;
    unsigned char *seen = NULL;
    uint32_t oneof_stack[8];
    uint32_t *oneof_last = oneof_stack;
    int oneof_heap = 0;
    pbw_status status = PBW_OK;
    size_t i;

    if (depth >= RB_PBW_MAX_DEPTH) {
        return PBW_ERR_LIMIT;
    }
    if (type->has_required) {
        seen = (unsigned char *)calloc(type->count, 1);
        if (seen == NULL) {
            return PBW_ERR_NOMEM;
        }
    }
    if (m != NULL && type->oneofs > 0) {
        if (type->oneofs > (uint32_t)(sizeof(oneof_stack) /
                                      sizeof(*oneof_last))) {
            oneof_last =
                (uint32_t *)calloc(type->oneofs, sizeof(*oneof_last));
            if (oneof_last == NULL) {
                free(seen);
                return PBW_ERR_NOMEM;
            }
            oneof_heap = 1;
        } else {
            memset(oneof_stack, 0, type->oneofs * sizeof(*oneof_last));
        }
    }
    r.p = data + off;
    r.end = r.p + len;
    while (r.p < r.end) {
        uint32_t fnum;
        unsigned wt;
        field_t *f = NULL;

        if (!rd_tag(&r, &fnum, &wt)) {
            status = PBW_ERR_INVALID;
            goto done;
        }
        if (m == NULL && wt != 2 && !type->has_required) {
            /* Validating only: a non-delimited value holds no fields, so only
             * the bytes matter. */
            if (!rd_skip(&r, fnum, wt, depth)) {
                status = PBW_ERR_INVALID;
                goto done;
            }
            continue;
        }
        f = type_field_by_number(type, fnum);
        if (f == NULL ||
            (wt != (unsigned)f->wire &&
             !(wt == 2 && f->repeated && packable((pbw_type)f->type)))) {
            if (!rd_skip(&r, fnum, wt, depth)) {
                status = PBW_ERR_INVALID;
                goto done;
            }
            continue;
        }
        if (seen != NULL && f->required) {
            seen[f->index] = 1;
        }
        /* Groups share the sub-message scan: the body runs to the matching
         * END_GROUP tag instead of a length prefix. */
        if (f->type == PBW_TYPE_GROUP) {
            const uint8_t *body;
            size_t body_len;

            if (!rd_group_body(&r, fnum, depth, &body, &body_len)) {
                status = PBW_ERR_INVALID;
                goto done;
            }
            {
                type_t *sub = NULL;

                TypedData_Get_Struct(f->sub, type_t, &type_data_type, sub);
                status = scan_message(NULL, sub, body, 0, body_len,
                                      depth + 1, missing);
                if (status != PBW_OK) {
                    goto done;
                }
            }
            if (m != NULL &&
                !slice_add(m, f, (size_t)(body - data), body_len, 1, 1,
                           oneof_last)) {
                status = PBW_ERR_NOMEM;
                goto done;
            }
            continue;
        }
        if (wt == 2) {
            uint64_t plen;
            size_t payload;
            uint32_t n = 1;

            if (!rd_varint(&r, &plen) || plen > (uint64_t)(r.end - r.p)) {
                status = PBW_ERR_INVALID;
                goto done;
            }
            payload = (size_t)(r.p - data);
            if (f->type == PBW_TYPE_STRING && f->utf8_check &&
                !pbw_utf8_valid(r.p, (size_t)plen)) {
                /* The core decoder rejects invalid UTF-8 in VERIFY string
                 * fields; the lazy scan must reject it too, or decode()
                 * would hand out strings to_builder/to_json refuse. */
                status = PBW_ERR_INVALID;
                goto done;
            }
            if (f->type == PBW_TYPE_MESSAGE) {
                type_t *sub = NULL;

                TypedData_Get_Struct(f->sub, type_t, &type_data_type, sub);
                status = scan_message(NULL, sub, data, payload, (size_t)plen,
                                      depth + 1, missing);
                if (status != PBW_OK) {
                    goto done;
                }
            } else if (f->wire != 2) {
                long count = scan_run(f, r.p, (size_t)plen);

                if (count < 0) {
                    status = PBW_ERR_INVALID;
                    goto done;
                }
                n = (uint32_t)count;
            }
            r.p += (size_t)plen;
            if (m != NULL &&
                !slice_add(m, f, payload, (size_t)plen, n, 1, oneof_last)) {
                status = PBW_ERR_NOMEM;
                goto done;
            }
            continue;
        }
        {
            size_t value_off = (size_t)(r.p - data);

            if (!rd_skip(&r, fnum, wt, depth)) {
                status = PBW_ERR_INVALID;
                goto done;
            }
            if (m != NULL &&
                !slice_add(m, f, value_off, 0, 1, 0, oneof_last)) {
                status = PBW_ERR_NOMEM;
                goto done;
            }
        }
    }
    if (seen != NULL) {
        for (i = 0; i < type->count; i++) {
            if (type->fields[i].required && !seen[i]) {
                *missing = pbw_field_name(type->fields[i].df);
                status = PBW_ERR_REQUIRED;
                goto done;
            }
        }
    }

done:
    if (oneof_heap) {
        free(oneof_last);
    }
    free(seen);
    return status;
}

static void
scan_check(pbw_status status, type_t *type, const char *missing)
{
    switch (status) {
    case PBW_OK:
        return;
    case PBW_ERR_NOMEM:
        rb_raise(eError, "out of memory");
        return;
    case PBW_ERR_LIMIT:
        rb_raise(eError, "%s: nesting limit exceeded", type_name(type));
        return;
    case PBW_ERR_REQUIRED:
        rb_raise(eError, "%s: required field %s is missing", type_name(type),
                 missing != NULL ? missing : "?");
        return;
    default:
        rb_raise(eError, "%s: invalid serialized data", type_name(type));
        return;
    }
}

/* ----------------------------------------------------------- wire -> Ruby */

static VALUE
scalar_to_ruby(uint8_t type, uint64_t bits)
{
    switch ((pbw_type)type) {
    case PBW_TYPE_INT32:
    case PBW_TYPE_SINT32:
    case PBW_TYPE_SFIXED32:
    case PBW_TYPE_ENUM:
        return LL2NUM((int32_t)bits);
    case PBW_TYPE_UINT32:
    case PBW_TYPE_FIXED32:
        return ULL2NUM((uint32_t)bits);
    case PBW_TYPE_INT64:
    case PBW_TYPE_SINT64:
    case PBW_TYPE_SFIXED64:
        return LL2NUM((int64_t)bits);
    case PBW_TYPE_UINT64:
    case PBW_TYPE_FIXED64:
        return ULL2NUM(bits);
    case PBW_TYPE_BOOL:
        return bits != 0 ? Qtrue : Qfalse;
    case PBW_TYPE_FLOAT: {
        uint32_t u = (uint32_t)bits;
        float f;

        memcpy(&f, &u, 4);
        return rb_float_new((double)f);
    }
    case PBW_TYPE_DOUBLE: {
        double d;

        memcpy(&d, &bits, 8);
        return rb_float_new(d);
    }
    default:
        rb_raise(eError, "unsupported scalar type");
        return Qnil;
    }
}

static uint64_t
unzigzag(uint64_t value, unsigned width)
{
    uint64_t mask = width == 32 ? 0xffffffffull : ~0ull;

    value &= mask;
    return ((value >> 1) ^ (0ull - (value & 1))) & mask;
}

static VALUE
string_from(uint8_t type, const uint8_t *p, size_t len)
{
    if (type == PBW_TYPE_STRING) {
        return rb_utf8_str_new((const char *)p, (long)len);
    }
    return rb_str_new((const char *)p, (long)len);
}

/* One scalar at `p`, bounded by `end`; `used` reports the bytes consumed. */
static VALUE
scalar_at(field_t *f, const uint8_t *p, const uint8_t *end, size_t *used)
{
    rdr r;
    uint64_t bits = 0;

    r.p = p;
    r.end = end;
    if (f->wire == 0) {
        if (!rd_varint(&r, &bits)) {
            rb_raise(eError, "invalid serialized data");
        }
        if (f->type == PBW_TYPE_SINT32 || f->type == PBW_TYPE_SINT64) {
            bits = unzigzag(bits, f->type == PBW_TYPE_SINT32 ? 32 : 64);
        }
    } else if (!rd_fixed(&r, &bits, f->wire == 1 ? 8 : 4)) {
        rb_raise(eError, "invalid serialized data");
    }
    if (used != NULL) {
        *used = (size_t)(r.p - p);
    }
    return scalar_to_ruby(f->type, bits);
}

static VALUE message_wire_new(VALUE type, VALUE buffer, size_t off, size_t len,
                              uint32_t depth);
static VALUE field_value(message_t *m, field_t *f);
static pbw_message *message_read_tree(VALUE obj, message_t **out);
static pbw_message *ctx_tree_checked(VALUE obj, message_t *message);
static void parse_limits(VALUE opts, pbw_limits *storage,
                         const pbw_limits **out);

/* One repeated slice: a single unpacked value, or a whole packed run. */
static void
push_slice(message_t *m, field_t *f, const slice_t *s, VALUE array)
{
    const uint8_t *p = m->data + s->off;
    const uint8_t *end = s->delimited ? p + s->len : m->data + m->off + m->len;

    for (;;) {
        size_t used = 0;

        rb_ary_push(array, scalar_at(f, p, end, &used));
        if (!s->delimited) {
            return;
        }
        p += used;
        if (p >= end) {
            return;
        }
    }
}

/* A singular message field that appears more than once merges: the payloads
 * concatenate, which is what parsing them as one message means. */
static VALUE
joined_message(message_t *m, field_t *f)
{
    size_t total = 0;
    size_t i;
    VALUE buffer;
    char *dst;

    for (i = 0; i < m->nslices; i++) {
        if (m->slices[i].fidx == f->index) {
            total += m->slices[i].len;
        }
    }
    buffer = rb_str_new(NULL, (long)total);
    dst = RSTRING_PTR(buffer);
    for (i = 0; i < m->nslices; i++) {
        if (m->slices[i].fidx == f->index) {
            memcpy(dst, m->data + m->slices[i].off, m->slices[i].len);
            dst += m->slices[i].len;
        }
    }
    return message_wire_new(f->sub, rb_str_new_frozen(buffer), 0, total,
                            m->depth + 1);
}

static VALUE
field_value(message_t *m, field_t *f)
{
    ssize_t last = -1;
    uint32_t i;

    if (!f->repeated) {
        for (i = m->nslices; i > 0; i--) {
            if (m->slices[i - 1].fidx == f->index) {
                last = (ssize_t)(i - 1);
                break;
            }
        }
        if (last < 0) {
            return Qnil;
        }
        if (f->type == PBW_TYPE_MESSAGE || f->type == PBW_TYPE_GROUP) {
            uint32_t n = 0;

            for (i = 0; i < m->nslices; i++) {
                n += m->slices[i].fidx == f->index;
            }
            if (n > 1) {
                return joined_message(m, f);
            }
            return message_wire_new(f->sub, m->buffer,
                                    m->slices[last].off, m->slices[last].len,
                                    m->depth + 1);
        }
        if (f->type == PBW_TYPE_STRING || f->type == PBW_TYPE_BYTES) {
            return string_from(f->type, m->data + m->slices[last].off,
                               m->slices[last].len);
        }
        return scalar_at(f, m->data + m->slices[last].off,
                         m->data + m->off + m->len, NULL);
    }

    {
        uint32_t count = 0;
        size_t total = 0;

        for (i = 0; i < m->nslices; i++) {
            if (m->slices[i].fidx == f->index) {
                count++;
                total += m->slices[i].n;
            }
        }
        if (count == 0) {
            return rb_ary_new();
        }
        {
            VALUE array = rb_ary_new_capa((long)total);

            for (i = 0; i < m->nslices; i++) {
                const slice_t *s = &m->slices[i];

                if (s->fidx != f->index) {
                    continue;
                }
                if (f->type == PBW_TYPE_MESSAGE ||
                    f->type == PBW_TYPE_GROUP) {
                    rb_ary_push(array, message_wire_new(f->sub, m->buffer,
                                                        s->off, s->len,
                                                        m->depth + 1));
                } else if (f->type == PBW_TYPE_STRING ||
                           f->type == PBW_TYPE_BYTES) {
                    rb_ary_push(array,
                                string_from(f->type, m->data + s->off, s->len));
                } else {
                    push_slice(m, f, s, array);
                }
            }
            return array;
        }
    }
}

/* ------------------------------------------------------ message lifecycle */

static VALUE
message_wire_new(VALUE type, VALUE buffer, size_t off, size_t len,
                 uint32_t depth)
{
    message_t *message;
    type_t *t;
    const char *missing = NULL;
    pbw_status status;
    VALUE obj;

    TypedData_Get_Struct(type, type_t, &type_data_type, t);
    obj = typed_object_alloc(cMessage, &message_data_type,
                                    (void **)&message);
    message->kind = MSG_WIRE;
    message->type = type;
    /* A decoded message reads its descriptor on every call, so it must keep
     * the C schema alive exactly like a builder does. */
    message->holder = t->holder;
    holder_ref(t->holder);
    message->buffer = buffer;
    message->data = (const uint8_t *)RSTRING_PTR(buffer);
    message->off = off;
    message->len = len;
    message->depth = depth;
    status = scan_message(message, t, message->data, off, len, depth, &missing);
    if (status != PBW_OK) {
        scan_check(status, t, missing);
    }
    return obj;
}

/* A builder: an empty C message of the type. */
static VALUE message_builder_new(VALUE type, pbw_holder *holder,
                                 pbw_message *tree, VALUE parent, int owned);

/* A sub-message reached through a builder: the parent owns the tree, so the
 * Ruby object only borrows it (and marks the parent alive). */
/* The owned builder at the top of `obj`'s parent chain: its message_t
 * holds the borrow-serial map for the whole tree. */
static VALUE
message_root_obj(VALUE obj)
{
    message_t *m;

    TypedData_Get_Struct(obj, message_t, &message_data_type, m);
    while (!NIL_P(m->parent)) {
        obj = m->parent;
        TypedData_Get_Struct(obj, message_t, &message_data_type, m);
    }
    return obj;
}

static VALUE
borrow_serials_hash(VALUE root_obj, int create)
{
    message_t *root;

    TypedData_Get_Struct(root_obj, message_t, &message_data_type, root);
    if (NIL_P(root->borrow_serials) && create) {
        root->borrow_serials = rb_hash_new();
    }
    return root->borrow_serials;
}

/* The serial `tree` currently has in the root's map (0 when never retired
 * or never registered; `create` registers it so a later retire is seen). */
static unsigned long
borrow_current_serial(VALUE root_obj, pbw_message *tree, int create)
{
    VALUE hash = borrow_serials_hash(root_obj, create);
    VALUE key;
    VALUE cur;

    if (NIL_P(hash)) {
        return 0;
    }
    key = ULL2NUM((unsigned long long)(uintptr_t)tree);
    cur = rb_hash_aref(hash, key);
    if (NIL_P(cur)) {
        if (create) {
            rb_hash_aset(hash, key, ULONG2NUM(0));
        }
        return 0;
    }
    return NUM2ULONG(cur);
}

/* A subtree pointer is about to be freed by a field replacement: bump its
 * serial so every borrow taken at the old serial stays dead even if the
 * address is reused for the replacement. */
static void
borrow_retire_ptr(VALUE any_obj, pbw_message *tree)
{
    VALUE root_obj;
    VALUE hash;
    VALUE key;
    VALUE cur;
    unsigned long serial;

    if (tree == NULL) {
        return;
    }
    root_obj = message_root_obj(any_obj);
    hash = borrow_serials_hash(root_obj, 1);
    key = ULL2NUM((unsigned long long)(uintptr_t)tree);
    cur = rb_hash_aref(hash, key);
    serial = NIL_P(cur) ? 0 : NUM2ULONG(cur);
    rb_hash_aset(hash, key, ULONG2NUM(serial + 1));
}

/* Is `kid` still stored in `parent`'s tree under some message field?
 * Pointer comparison only: when the parent replaces a field the core frees
 * the old subtree, so a borrowed view of it must be recognized by its
 * address and never dereferenced. */
static int
tree_contains_child(pbw_message *tree, VALUE parent_obj, pbw_message *kid)
{
    type_t *ptype = message_type_of(parent_obj);
    size_t i;

    for (i = 0; i < ptype->count; i++) {
        field_t *f = &ptype->fields[i];
        pbw_value *value;

        if (f->type != PBW_TYPE_MESSAGE && f->type != PBW_TYPE_GROUP) {
            continue;
        }
        value = pbw_message_get_field(tree, f->df);
        if (value == NULL) {
            continue;
        }
        if (f->repeated) {
            size_t n = pbw_value_count(value);
            size_t j;

            for (j = 0; j < n; j++) {
                if (pbw_value_get_message(pbw_value_at(value, j)) == kid) {
                    return 1;
                }
            }
        } else if (pbw_value_get_message(value) == kid) {
            return 1;
        }
    }
    return 0;
}

/* A borrowed chain stays live while every link is still stored in its
 * parent. Validated root-down: the root tree is alive (its owner is a
 * builder), and each link is confirmed present in its parent before that
 * node's own tree is dereferenced for the next link, so a replaced subtree
 * is never read through. Returns 1 live, 0 replaced, -1 out of memory. */
static int
borrowed_chain_live(VALUE obj, message_t *message)
{
    VALUE *anc;
    VALUE p;
    size_t count = 0;
    size_t i;
    int live = 1;

    p = message->parent;
    while (!NIL_P(p)) {
        message_t *pm;

        TypedData_Get_Struct(p, message_t, &message_data_type, pm);
        count++;
        p = pm->parent;
    }
    anc = (VALUE *)malloc(count * sizeof(VALUE));
    if (anc == NULL) {
        return -1;
    }
    p = message->parent;
    for (i = 0; i < count; i++) {
        message_t *pm;

        anc[i] = p;
        TypedData_Get_Struct(p, message_t, &message_data_type, pm);
        p = pm->parent;
    }
    for (i = count; i > 0; i--) {
        VALUE parent_obj = anc[i - 1];
        VALUE node_obj = i > 1 ? anc[i - 2] : obj;
        message_t *pm;
        message_t *nm;

        TypedData_Get_Struct(parent_obj, message_t, &message_data_type, pm);
        TypedData_Get_Struct(node_obj, message_t, &message_data_type, nm);
        /* Containment alone is not identity: the freed address may have
         * been reused for the replacement subtree. The serial the borrow
         * was taken at must still be current. */
        if (nm->borrow_serial !=
                borrow_current_serial(anc[count - 1], nm->tree, 0) ||
            !tree_contains_child(pm->tree, parent_obj, nm->tree)) {
            live = 0;
            break;
        }
    }
    free(anc);
    return live;
}

static VALUE
message_borrowed(VALUE parent, VALUE type, pbw_message *tree)
{
    message_t *message;
    message_t *owner;
    VALUE obj = typed_object_alloc(cMessage, &message_data_type,
                                          (void **)&message);

    TypedData_Get_Struct(parent, message_t, &message_data_type, owner);
    message->kind = MSG_BUILDER;
    message->type = type;
    message->tree = tree;
    message->holder = owner->holder;
    message->parent = parent;
    message->owned = 0;
    message->borrow_serial =
        borrow_current_serial(message_root_obj(parent), tree, 1);
    holder_ref(owner->holder);
    return obj;
}

static VALUE
message_builder_new(VALUE type, pbw_holder *holder, pbw_message *tree,
                    VALUE parent, int owned)
{
    message_t *message;
    VALUE obj = typed_object_alloc(cMessage, &message_data_type,
                                          (void **)&message);

    message->kind = MSG_BUILDER;
    message->type = type;
    message->tree = tree;
    message->holder = holder;
    message->parent = parent;
    message->owned = owned;
    holder_ref(holder);
    return obj;
}

static pbw_message *
message_tree(VALUE obj, message_t **out)
{
    message_t *message;
    VALUE parent;

    TypedData_Get_Struct(obj, message_t, &message_data_type, message);
    if (out != NULL) {
        *out = message;
    }
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(obj)));
    }
    if (message->kind != MSG_BUILDER) {
        rb_raise(eError, "%s: decoded messages are read-only",
                 type_name(message_type_of(obj)));
    }
    parent = message->parent;
    while (!NIL_P(parent)) {
        message_t *owner;

        TypedData_Get_Struct(parent, message_t, &message_data_type, owner);
        if (owner->kind != MSG_BUILDER) {
            rb_raise(eError, "%s: parent message is closed",
                     type_name(message_type_of(obj)));
        }
        parent = owner->parent;
    }
    if (!NIL_P(message->parent)) {
        /* The ancestors are builders, but a replaced field frees the old
         * subtree under this view: refuse it like a closed one. */
        int live = borrowed_chain_live(obj, message);

        if (live < 0) {
            rb_raise(eError, "out of memory");
        }
        if (!live) {
            rb_raise(eError, "%s: message is closed",
                     type_name(message_type_of(obj)));
        }
    }
    return message->tree;
}

/* Drops this object's view of the tree without freeing it (hand-over). */
static void
message_forget(message_t *message)
{
    pbw_holder *holder = message->holder;

    message->tree = NULL;
    message->holder = NULL;
    message->parent = Qnil;
    message->kind = MSG_CLOSED;
    holder_release(holder);
}

/* ---------------------------------------------------- builder: Ruby -> core */

static void
value_error(VALUE owner, field_t *f, const char *expected)
{
    rb_raise(rb_eTypeError, "%s.%s: expected %s",
             type_name(message_type_of(owner)), RSTRING_PTR(f->name), expected);
}

/* The core stores integers in 64 bits and truncates to the field width on
 * encode, so an out-of-width value would silently wrap (-1 into a uint32
 * reads back as 2^64-1, 2^40 into an int32 round-trips as 0). Reject it at
 * the boundary instead. The 64-bit signed conversion runs here too, so a
 * bignum that NUM2LL would refuse raises before any element of a repeated
 * assignment is built. */
static void
int_range_check(field_t *f, VALUE value)
{
    /* The builder already requires an Integer; the generated model is a
     * plain Ruby object, where rb_num2ll would otherwise silently truncate
     * a Float or Rational (and run a custom to_int) on its way through. */
    if (!RB_INTEGER_TYPE_P(value)) {
        rb_raise(rb_eTypeError, "%s: expected an Integer",
                 RSTRING_PTR(f->name));
    }
    switch ((pbw_type)f->type) {
    case PBW_TYPE_INT32:
    case PBW_TYPE_SINT32:
    case PBW_TYPE_SFIXED32:
    case PBW_TYPE_ENUM: {
        long long v = NUM2LL(value);

        if (v < INT32_MIN || v > INT32_MAX) {
            rb_raise(rb_eRangeError, "%s: value out of range for a 32-bit "
                                     "signed integer",
                     RSTRING_PTR(f->name));
        }
        return;
    }
    case PBW_TYPE_UINT32:
    case PBW_TYPE_FIXED32:
        if (NUM2ULL(value) > 0xffffffffull) {
            rb_raise(rb_eRangeError, "%s: value out of range for a 32-bit "
                                     "unsigned integer",
                     RSTRING_PTR(f->name));
        }
        return;
    case PBW_TYPE_UINT64:
    case PBW_TYPE_FIXED64:
        /* NUM2ULL wraps a negative fixnum instead of raising; only the exact
         * value round-trips. */
        if (!rb_equal(ULL2NUM(NUM2ULL(value)), value)) {
            rb_raise(rb_eRangeError, "%s: value out of range for an unsigned "
                                     "64-bit integer",
                     RSTRING_PTR(f->name));
        }
        return;
    default:
        (void)NUM2LL(value);
        return;
    }
}

/* Everything value_build() would reject, checked before any value is allocated,
 * so a bad element cannot leave a half-applied repeated field behind. */
static void
validate_value(VALUE owner, field_t *f, VALUE value)
{
    switch ((pbw_type)f->type) {
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES:
        if (!RB_TYPE_P(value, T_STRING)) {
            value_error(owner, f, "a String");
        }
        if (f->type == PBW_TYPE_STRING && f->utf8_check &&
            !pbw_utf8_valid((const uint8_t *)RSTRING_PTR(value),
                            (size_t)RSTRING_LEN(value))) {
            rb_raise(rb_eArgError, "%s.%s: invalid UTF-8",
                     type_name(message_type_of(owner)),
                     RSTRING_PTR(f->name));
        }
        return;
    case PBW_TYPE_MESSAGE:
    case PBW_TYPE_GROUP: {
        message_t *sub;

        if (!rb_obj_is_kind_of(value, cMessage)) {
            value_error(owner, f, "a message");
        }
        {
            /* Refuse the owner itself and every ancestor it was borrowed
             * from, before anything is moved: handing an ancestor to its
             * own descendant would close a cycle in the C tree, and the
             * core's rejection would then destroy the caller's message
             * (value_build has already forgotten it by then). */
            VALUE ancestor = owner;

            while (!NIL_P(ancestor)) {
                message_t *am;

                if (ancestor == value) {
                    rb_raise(eError, "a message cannot contain itself");
                }
                TypedData_Get_Struct(ancestor, message_t,
                                     &message_data_type, am);
                ancestor = am->parent;
            }
        }
        TypedData_Get_Struct(value, message_t, &message_data_type, sub);
        if (sub->kind == MSG_CLOSED || sub->tree == NULL) {
            rb_raise(eError, "message is closed");
        }
        if (!sub->owned) {
            rb_raise(eError,
                     "a borrowed sub-message cannot be moved to another "
                     "message");
        }
        if (sub->type != f->sub) {
            type_t *subtype;

            TypedData_Get_Struct(f->sub, type_t, &type_data_type, subtype);
            rb_raise(rb_eTypeError, "%s.%s: expected a %s message",
                     type_name(message_type_of(owner)), RSTRING_PTR(f->name),
                     type_name(subtype));
        }
        return;
    }
    case PBW_TYPE_FLOAT:
    case PBW_TYPE_DOUBLE:
        if (!RB_INTEGER_TYPE_P(value) && !RB_FLOAT_TYPE_P(value)) {
            value_error(owner, f, "a Numeric");
        }
        return;
    case PBW_TYPE_BOOL:
        if (value != Qtrue && value != Qfalse && !NIL_P(value)) {
            value_error(owner, f, "true or false");
        }
        return;
    default:
        if (!RB_INTEGER_TYPE_P(value)) {
            value_error(owner, f, "an Integer");
        }
        int_range_check(f, value);
        return;
    }
}

/* A value the caller either stores or frees. NULL means allocation failure, or
 * - when `moved` is set - a message that was already handed to another field by
 * an earlier element of the same repeated assignment. */
static pbw_value *
value_build(field_t *f, VALUE value, int *moved)
{
    switch ((pbw_type)f->type) {
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES:
        StringValue(value);
        return pbw_value_new_bytes(RSTRING_PTR(value),
                                   (size_t)RSTRING_LEN(value));
    case PBW_TYPE_MESSAGE:
    case PBW_TYPE_GROUP: {
        message_t *sub;
        pbw_message *tree;
        pbw_value *built;

        TypedData_Get_Struct(value, message_t, &message_data_type, sub);
        tree = sub->tree;
        if (tree == NULL) {
            *moved = 1;
            return NULL;
        }
        built = pbw_value_new_message(tree);
        if (built == NULL) {
            pbw_message_free(tree);
            return NULL;
        }
        message_forget(sub);
        return built;
    }
    case PBW_TYPE_FLOAT:
        return pbw_value_new_float((float)NUM2DBL(value));
    case PBW_TYPE_DOUBLE:
        return pbw_value_new_double(NUM2DBL(value));
    case PBW_TYPE_BOOL:
        return pbw_value_new_bool(value == Qtrue ? 1 : 0);
    case PBW_TYPE_INT32:
    case PBW_TYPE_INT64:
    case PBW_TYPE_SINT32:
    case PBW_TYPE_SINT64:
    case PBW_TYPE_SFIXED32:
    case PBW_TYPE_SFIXED64:
    case PBW_TYPE_ENUM:
        return pbw_value_new_int(NUM2LL(value));
    default:
        return pbw_value_new_uint(NUM2ULL(value));
    }
}

/* --------------------------------------------------------- Ruby methods */

/* One value of a builder's tree as the Ruby value of its field. */
static VALUE
item_to_ruby(VALUE owner, field_t *f, pbw_value *value)
{
    switch ((pbw_type)f->type) {
    case PBW_TYPE_MESSAGE:
    case PBW_TYPE_GROUP: {
        pbw_message *child = pbw_value_get_message(value);

        return child == NULL ? Qnil : message_borrowed(owner, f->sub, child);
    }
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES: {
        size_t len = 0;
        const uint8_t *data = (const uint8_t *)pbw_value_get_bytes(value, &len);

        return string_from(f->type, data, len);
    }
    case PBW_TYPE_FLOAT:
        return rb_float_new((double)pbw_value_get_float(value));
    case PBW_TYPE_DOUBLE:
        return rb_float_new(pbw_value_get_double(value));
    case PBW_TYPE_BOOL:
        return pbw_value_get_bool(value) ? Qtrue : Qfalse;
    case PBW_TYPE_INT32:
    case PBW_TYPE_INT64:
    case PBW_TYPE_SINT32:
    case PBW_TYPE_SINT64:
    case PBW_TYPE_SFIXED32:
    case PBW_TYPE_SFIXED64:
    case PBW_TYPE_ENUM:
        return LL2NUM(pbw_value_get_int(value));
    default:
        return ULL2NUM(pbw_value_get_uint(value));
    }
}

/* ------------------------------------------------- object codec (shim) */

/* The generated model is the native object: encode walks its instance
 * variables inside C (one entry call, no Ruby loop), decode materializes the
 * model classes inside C. `to_h` is deliberately not used: a Hash per call is
 * exactly the per-field allocation this arm removes. */

static type_t *
field_sub_type(field_t *f)
{
    type_t *sub;

    TypedData_Get_Struct(f->sub, type_t, &type_data_type, sub);
    return sub;
}

static int
scalar_is_unsigned(uint8_t type)
{
    switch ((pbw_type)type) {
    case PBW_TYPE_UINT32:
    case PBW_TYPE_UINT64:
    case PBW_TYPE_FIXED32:
    case PBW_TYPE_FIXED64:
        return 1;
    default:
        return 0;
    }
}

/* The generated model's presence rule: has_ fields are explicit, a string is
 * present when non-nil and non-empty, everything else when non-zero/true. */
static int
object_scalar_present(field_t *f, VALUE value)
{
    switch ((pbw_type)f->type) {
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES:
        if (NIL_P(value)) {
            return 0;
        }
        Check_Type(value, T_STRING);
        return RSTRING_LEN(value) > 0;
    case PBW_TYPE_BOOL:
        return RTEST(value);
    case PBW_TYPE_FLOAT:
    case PBW_TYPE_DOUBLE:
        return !NIL_P(value) && NUM2DBL(value) != 0.0;
    default:
        if (NIL_P(value)) {
            return 0;
        }
        if (!RB_INTEGER_TYPE_P(value)) {
            rb_raise(rb_eTypeError, "%s: expected an Integer",
                     RSTRING_PTR(f->name));
        }
        return scalar_is_unsigned(f->type) ? rb_num2ull(value) != 0
                                           : rb_num2ll(value) != 0;
    }
}

/* One scalar/string value as a core value. UINT64_MAX must go through
 * rb_num2ull: rb_num2ll raises on it. */
static pbw_value *
object_scalar_value(field_t *f, VALUE value, pbw_ctx *ctx)
{
    uint64_t bits;

    switch ((pbw_type)f->type) {
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES:
        Check_Type(value, T_STRING);
        if (f->type == PBW_TYPE_STRING && f->utf8_check &&
            !pbw_utf8_valid((const uint8_t *)RSTRING_PTR(value),
                            (size_t)RSTRING_LEN(value))) {
            rb_raise(rb_eArgError, "%s: invalid UTF-8",
                     RSTRING_PTR(f->name));
        }
        return pbw_value_new_bytes_ctx(ctx, RSTRING_PTR(value),
                                       (size_t)RSTRING_LEN(value));
    case PBW_TYPE_FLOAT: {
        float fv = (float)NUM2DBL(value);

        memcpy(&bits, &fv, 4);
        return pbw_value_new_uint_ctx(ctx, bits);
    }
    case PBW_TYPE_DOUBLE: {
        double dv = NUM2DBL(value);

        memcpy(&bits, &dv, 8);
        return pbw_value_new_uint_ctx(ctx, bits);
    }
    case PBW_TYPE_BOOL:
        return pbw_value_new_uint_ctx(ctx, RTEST(value) ? 1u : 0u);
    case PBW_TYPE_INT32:
    case PBW_TYPE_INT64:
    case PBW_TYPE_SINT32:
    case PBW_TYPE_SINT64:
    case PBW_TYPE_SFIXED32:
    case PBW_TYPE_SFIXED64:
    case PBW_TYPE_ENUM:
        int_range_check(f, value);
        return pbw_value_new_uint_ctx(ctx, (uint64_t)rb_num2ll(value));
    default:
        int_range_check(f, value);
        return pbw_value_new_uint_ctx(ctx, rb_num2ull(value));
    }
}

/* One tag scan straight into the generated model, no pbw_message tree. The
 * Type's field table is the layout: field number -> wire facts -> model
 * ivar, resolved per type. Singular scalars/strings land on their ivar
 * as they parse (last wins, the merge the tree used to do); repeated values
 * push straight into the array created up front; singular sub-messages
 * remember their payload range and decode once at the end, so a repeated
 * singular still parses as one message. Oneof losers are reset to their
 * defaults after the scan. Every gate-checked field is materialized before
 * return, so the timer needs no Ruby-side fold. Raises Pbwire::Error on
 * malformed bytes, like pbw_decode did.
 *
 * GC rooting: every Ruby VALUE the scan creates is reachable from `obj`
 * (repeated arrays and singular values are set on their ivar the moment
 * they are built). Singular sub-message payloads stay as (offset, length)
 * integers into the input buffer while seen once, so the common case
 * copies nothing; only a repeated singular allocates an accumulator
 * String, and that String is stored on the model's ivar before any further
 * Ruby allocation, so the recursive decode at the end reads memory that is
 * anchored by `obj` (or by the caller's wire String, as every C extension
 * relies on). No RSTRING_PTR is ever held across an allocation that could
 * free its String. Plain C scratch (seen/winner/ranges) lives on the
 * stack, so a raise unwinds with nothing to free.
 *
 * The host-class map is resolved through a tiny per-call cache: a 3000-deep
 * payload names two classes, so one Hash lookup per type per top-level call
 * replaces one per message. The 8-entry cap only bounds stack use: a deeper
 * schema falls back to the uncached Hash lookup with identical results. */
typedef struct {
    VALUE classes;
    const type_t *types[8];
    VALUE klasses[8];
    size_t count;
} klass_cache_t;

static VALUE
cached_klass(klass_cache_t *cache, type_t *type)
{
    size_t i;
    VALUE klass;

    for (i = 0; i < cache->count; i++) {
        if (cache->types[i] == type) {
            return cache->klasses[i];
        }
    }
    if (RB_TYPE_P(cache->classes, T_HASH)) {
        klass = rb_hash_aref(cache->classes, type->name_str);
    } else if (RB_TYPE_P(cache->classes, T_CLASS)) {
        klass = cache->classes;
    } else {
        klass = Qnil;
    }
    if (!RB_TYPE_P(klass, T_CLASS)) {
        rb_raise(rb_eArgError,
                 "decode_object: no class for %s (pass a full-name => Class "
                 "Hash)", type_name(type));
    }
    if (cache->count < 8) {
        cache->types[cache->count] = type;
        cache->klasses[cache->count] = klass;
        cache->count++;
    }
    return klass;
}

static VALUE object_decode_bytes(type_t *type, const uint8_t *data,
                                 size_t len, uint32_t depth,
                                 klass_cache_t *cache);
static VALUE object_default(field_t *f);

static void
object_note_singular(VALUE obj, field_t *f, unsigned char *seen,
                       uint32_t *winner)
{
    seen[f->index] = 1;
    if (f->has_ivar != 0) {
        rb_ivar_set(obj, f->has_ivar, Qtrue);
    }
    if (f->oneof != 0 && winner != NULL) {
        winner[f->oneof - 1] = f->index + 1;
    }
}

/* One occurrence of a singular sub-message (message or group) payload.
 * The first occurrence only records its range; a repeat concatenates into
 * an accumulator String that is stored on the model's own ivar before any
 * further Ruby allocation, so the end-of-scan decode reads rooted memory.
 * `data` is the current frame base; ranges are frame-relative. */
static void
object_accumulate_submsg(VALUE obj, field_t *f, const uint8_t *data,
                          const uint8_t *body, size_t body_len,
                          size_t *acc_off, size_t *acc_len,
                          unsigned char *seen, uint32_t *winner)
{
    if (!seen[f->index]) {
        acc_off[f->index] = (size_t)(body - data);
        acc_len[f->index] = body_len;
    } else {
        VALUE cur = rb_ivar_get(obj, f->ivar);

        if (NIL_P(cur)) {
            /* Second occurrence: materialize the pending first range. */
            cur = rb_str_new((const char *)(data + acc_off[f->index]),
                             (long)acc_len[f->index]);
            rb_ivar_set(obj, f->ivar, cur);
        }
        rb_str_cat(cur, (const char *)body, (long)body_len);
    }
    object_note_singular(obj, f, seen, winner);
}

static VALUE
object_decode_bytes(type_t *type, const uint8_t *data, size_t len,
                      uint32_t depth, klass_cache_t *cache)
{
    VALUE obj;
    rdr r;
    unsigned char *seen;
    uint32_t *winner;
    VALUE *rep; /* repeated arrays, also rooted via obj */
    /* First payload range of each singular sub-message, frame-relative.
     * Plain integers: no GC hazard. A repeated singular additionally
     * builds an accumulator String stored on the model's own ivar (see
     * object_accumulate_submsg), so it stays rooted by `obj`. */
    size_t *acc_off;
    size_t *acc_len;
    size_t count = type->count;
    size_t i;

    if (depth >= RB_PBW_MAX_DEPTH) {
        rb_raise(eError, "%s: nesting limit exceeded", type_name(type));
    }
    obj = rb_obj_alloc(cached_klass(cache, type));

    seen = ALLOCA_N(unsigned char, count != 0 ? count : 1);
    if (count != 0) {
        memset(seen, 0, count);
    }
    winner = type->oneofs != 0 ? ALLOCA_N(uint32_t, type->oneofs) : NULL;
    if (winner != NULL) {
        memset(winner, 0, type->oneofs * sizeof(*winner));
    }
    rep = ALLOCA_N(VALUE, count != 0 ? count : 1);
    acc_off = ALLOCA_N(size_t, count != 0 ? count : 1);
    acc_len = ALLOCA_N(size_t, count != 0 ? count : 1);

    /* Defaults first, so every ivar is rooted via obj for the whole scan. */
    for (i = 0; i < count; i++) {
        field_t *f = &type->fields[i];

        if (f->repeated) {
            rep[i] = rb_ary_new();
            rb_ivar_set(obj, f->ivar, rep[i]);
        } else if (f->type == PBW_TYPE_MESSAGE ||
                   f->type == PBW_TYPE_GROUP) {
            rb_ivar_set(obj, f->ivar, Qnil);
        } else {
            rb_ivar_set(obj, f->ivar, object_default(f));
            if (f->has_ivar != 0) {
                rb_ivar_set(obj, f->has_ivar, Qfalse);
            }
        }
    }

    r.p = data;
    r.end = data + len;
    while (r.p < r.end) {
        uint32_t fnum;
        unsigned wt;
        field_t *f;

        if (!rd_tag(&r, &fnum, &wt)) {
            rb_raise(eError, "%s: invalid serialized data",
                     type_name(type));
        }
        f = type_field_by_number(type, fnum);
        if (f == NULL ||
            (wt != (unsigned)f->wire &&
             !(wt == 2 && f->repeated && packable((pbw_type)f->type)))) {
            /* A length-delimited run for a singular scalar is not packed
             * (core parity: read_packed runs only for REPEATED packable
             * fields), so skip it as unknown, like PHP/C#/Node. */
            if (!rd_skip(&r, fnum, wt, depth)) {
                rb_raise(eError, "%s: invalid serialized data",
                         type_name(type));
            }
            continue;
        }
        if (f->required) {
            seen[f->index] = 1;
        }
        if (f->type == PBW_TYPE_GROUP) {
            const uint8_t *body;
            size_t body_len;

            if (!rd_group_body(&r, fnum, depth, &body, &body_len)) {
                rb_raise(eError, "%s: invalid serialized data",
                         type_name(type));
            }
            if (f->repeated) {
                rb_ary_push(rep[f->index],
                            object_decode_bytes(field_sub_type(f), body,
                                                body_len, depth + 1,
                                                cache));
            } else {
                object_accumulate_submsg(obj, f, data, body, body_len,
                                         acc_off, acc_len, seen, winner);
            }
            continue;
        }
        if (wt == 2) {
            uint64_t plen;

            if (!rd_varint(&r, &plen) ||
                plen > (uint64_t)(r.end - r.p)) {
                rb_raise(eError, "%s: invalid serialized data",
                         type_name(type));
            }
            if (f->type == PBW_TYPE_STRING && f->utf8_check &&
                !pbw_utf8_valid(r.p, (size_t)plen)) {
                rb_raise(eError, "%s: invalid serialized data",
                         type_name(type));
            }
            if (f->type != PBW_TYPE_MESSAGE &&
                f->type != PBW_TYPE_STRING &&
                f->type != PBW_TYPE_BYTES) {
                /* A packed run of scalars: the filter above only lets
                 * repeated packable fields through with wt == 2. */
                const uint8_t *end = r.p + (size_t)plen;

                while (r.p < end) {
                    size_t used = 0;
                    VALUE v = scalar_at(f, r.p, end, &used);

                    r.p += used;
                    rb_ary_push(rep[f->index], v);
                }
                continue;
            }
            if (f->type == PBW_TYPE_MESSAGE) {
                if (f->repeated) {
                    rb_ary_push(rep[f->index],
                                object_decode_bytes(field_sub_type(f), r.p,
                                                    (size_t)plen, depth + 1,
                                                    cache));
                } else {
                    object_accumulate_submsg(obj, f, data, r.p,
                                             (size_t)plen, acc_off, acc_len,
                                             seen, winner);
                }
            } else if (f->repeated) {
                rb_ary_push(rep[f->index],
                            string_from(f->type, r.p, (size_t)plen));
            } else {
                rb_ivar_set(obj, f->ivar,
                            string_from(f->type, r.p, (size_t)plen));
                object_note_singular(obj, f, seen, winner);
            }
            r.p += (size_t)plen;
            continue;
        }
        {
            size_t used = 0;
            VALUE v = scalar_at(f, r.p, r.end, &used);

            r.p += used;
            if (f->repeated) {
                rb_ary_push(rep[f->index], v);
            } else {
                rb_ivar_set(obj, f->ivar, v);
                object_note_singular(obj, f, seen, winner);
            }
        }
    }

    for (i = 0; i < count; i++) {
        if (type->fields[i].required && !seen[i]) {
            rb_raise(eError, "%s: required field %s is missing",
                     type_name(type),
                     pbw_field_name(type->fields[i].df));
        }
    }
    /* Oneof: every member but the last one seen goes back to its default. */
    for (i = 0; i < count; i++) {
        field_t *f = &type->fields[i];

        if (f->oneof != 0 && seen[i] &&
            winner[f->oneof - 1] != (uint32_t)(i + 1)) {
            if (f->type == PBW_TYPE_MESSAGE ||
                f->type == PBW_TYPE_GROUP) {
                rb_ivar_set(obj, f->ivar, Qnil);
            } else {
                rb_ivar_set(obj, f->ivar, object_default(f));
                if (f->has_ivar != 0) {
                    rb_ivar_set(obj, f->has_ivar, Qfalse);
                }
            }
            acc_off[i] = 0;
            acc_len[i] = 0;
        }
    }
    /* Singular sub-messages: one recursive decode of the merged payloads. */
    for (i = 0; i < count; i++) {
        field_t *f = &type->fields[i];

        if ((f->type == PBW_TYPE_MESSAGE ||
             f->type == PBW_TYPE_GROUP) &&
            !f->repeated && seen[i] &&
            (f->oneof == 0 || winner[f->oneof - 1] == (uint32_t)(i + 1))) {
            VALUE cur = rb_ivar_get(obj, f->ivar);
            VALUE child;

            if (NIL_P(cur)) {
                /* Seen once: decode the recorded range in place. */
                child = object_decode_bytes(field_sub_type(f),
                                            data + acc_off[i], acc_len[i],
                                            depth + 1, cache);
            } else {
                /* Seen more than once: decode the accumulator, which has
                 * been rooted on the model's ivar since it was built. */
                child = object_decode_bytes(field_sub_type(f),
                                            (const uint8_t *)RSTRING_PTR(cur),
                                            (size_t)RSTRING_LEN(cur),
                                            depth + 1, cache);
            }
            rb_ivar_set(obj, f->ivar, child);
        }
    }
    RB_GC_GUARD(cache->classes);
    return obj;
}

/* What an absent field looks like on the generated model. Explicit-presence
 * fields stay nil (the model's from_message does the same); implicit scalars
 * get the generated initialize defaults. */
static VALUE
object_default(field_t *f)
{
    if (f->has_ivar != 0) {
        return Qnil;
    }
    switch ((pbw_type)f->type) {
    case PBW_TYPE_STRING:
    case PBW_TYPE_BYTES:
    case PBW_TYPE_MESSAGE:
    case PBW_TYPE_GROUP:
        return Qnil;
    case PBW_TYPE_BOOL:
        return Qfalse;
    case PBW_TYPE_FLOAT:
    case PBW_TYPE_DOUBLE:
        return DBL2NUM(0.0);
    default:
        return INT2FIX(0);
    }
}

static void object_fill(pbw_message *msg, type_t *type, VALUE obj,
                        pbw_ctx *ctx, uint32_t depth);

typedef struct {
    pbw_message *msg;
    type_t *type;
    VALUE obj;
    pbw_ctx *ctx;
    uint32_t depth;
} object_fill_args;

static VALUE
object_fill_protected(VALUE argp)
{
    object_fill_args *a = (object_fill_args *)(void *)argp;

    object_fill(a->msg, a->type, a->obj, a->ctx, a->depth);
    return Qnil;
}

/* Walk the generated model's ivars in descriptor order and fill the tree.
 * The model is a plain Ruby object graph: a self-referential one (a Node
 * whose next is itself) would recurse here until the Ruby stack guard (or
 * the C stack) gave out, instead of the nesting error decode raises. */
static void
object_fill(pbw_message *msg, type_t *type, VALUE obj, pbw_ctx *ctx,
            uint32_t depth)
{
    size_t i;

    if (depth >= RB_PBW_MAX_DEPTH) {
        rb_raise(eError, "%s: nesting limit exceeded", type_name(type));
    }

    for (i = 0; i < type->count; i++) {
        field_t *f = &type->fields[i];
        const pbw_field *df = f->df;
        pbw_status status;

        if (f->repeated) {
            VALUE array = rb_ivar_get(obj, f->ivar);
            long count;
            long j;

            if (NIL_P(array)) {
                continue;
            }
            Check_Type(array, T_ARRAY);
            count = RARRAY_LEN(array);
            for (j = 0; j < count; j++) {
                VALUE item = RARRAY_AREF(array, j);

                if (f->type == PBW_TYPE_MESSAGE ||
                    f->type == PBW_TYPE_GROUP) {
                    pbw_message *child =
                        pbw_message_set_message(msg, f->number);

                    if (child == NULL) {
                        rb_raise(eError, "%s.%s: out of memory",
                                 type_name(type), RSTRING_PTR(f->name));
                    }
                    object_fill(child, field_sub_type(f), item, ctx,
                                depth + 1);
                } else {
                    pbw_value *built = object_scalar_value(f, item, ctx);

                    status = pbw_message_set_field(msg, df, built);
                    if (status != PBW_OK) {
                        pbw_value_free(built);
                        rb_raise(eError, "%s.%s: %s", type_name(type),
                                 RSTRING_PTR(f->name), pbw_strerror(status));
                    }
                }
            }
            continue;
        }

        if (f->type == PBW_TYPE_MESSAGE || f->type == PBW_TYPE_GROUP) {
            VALUE child_obj = rb_ivar_get(obj, f->ivar);
            pbw_message *child;

            if (NIL_P(child_obj)) {
                continue;
            }
            child = pbw_message_set_message(msg, f->number);
            if (child == NULL) {
                rb_raise(eError, "%s.%s: out of memory", type_name(type),
                         RSTRING_PTR(f->name));
            }
            object_fill(child, field_sub_type(f), child_obj, ctx,
                        depth + 1);
            continue;
        }

        {
            VALUE value = rb_ivar_get(obj, f->ivar);
            int present;

            if (f->required) {
                present = 1;
            } else if (f->has_ivar != 0 &&
                       rb_ivar_defined(obj, f->has_ivar)) {
                present = RTEST(rb_ivar_get(obj, f->has_ivar));
            } else {
                present = object_scalar_present(f, value);
            }
            if (!present) {
                continue;
            }
            {
                pbw_value *built = object_scalar_value(f, value, ctx);

                status = pbw_message_set_field(msg, df, built);
                if (status != PBW_OK) {
                    pbw_value_free(built);
                    rb_raise(eError, "%s.%s: %s", type_name(type),
                             RSTRING_PTR(f->name), pbw_strerror(status));
                }
            }
        }
    }
}

/* One decoded message as an instance of the mapped host class. See
 * object_decode_bytes above: decode goes straight from the wire, no tree. */

static size_t
size_arg(VALUE value, const char *what)
{
    long long n;

    if (!RB_INTEGER_TYPE_P(value)) {
        rb_raise(rb_eTypeError, "%s: expected an Integer", what);
    }
    n = NUM2LL(value);
    if (n < 0) {
        /* NUM2SIZET would silently wrap a negative cap to SIZE_MAX. */
        rb_raise(eError, "%s must not be negative", what);
    }
    return (size_t)n;
}

static VALUE
type_encode_object(VALUE self, VALUE obj)
{
    type_t *type;
    pbw_message *tree;
    object_fill_args args;
    int state = 0;
    size_t len = 0;
    VALUE out;
    pbw_status status;

    TypedData_Get_Struct(self, type_t, &type_data_type, type);
    if (type->desc == NULL) {
        rb_raise(eError, "type is not initialized");
    }
    if (type->encoding) {
        rb_raise(eError, "%s: reentrant encode_object", type_name(type));
    }
    if (type->ctx == NULL) {
        type->ctx = pbw_ctx_new();
        if (type->ctx == NULL) {
            rb_raise(eError, "%s: out of memory", type_name(type));
        }
    }
    pbw_ctx_reset(type->ctx);
    tree = pbw_message_new_ctx(type->ctx, type->desc);
    if (tree == NULL) {
        rb_raise(eError, "%s: out of memory", type_name(type));
    }
    args.msg = tree;
    args.type = type;
    args.obj = obj;
    args.ctx = type->ctx;
    args.depth = 0;
    /* The fill converts Ruby numerics, which can run user code (a Numeric
     * subclass overriding to_f/to_int) that re-enters encode_object on this
     * Type and resets the shared ctx arena under the tree being filled.
     * Refuse the inner call (checked above, before the reset) instead of
     * corrupting the outer encode. No Ruby call runs between the check and
     * this set, so the window cannot be entered. */
    type->encoding = 1;
    rb_protect(object_fill_protected, (VALUE)(void *)&args, &state);
    type->encoding = 0;
    if (state != 0) {
        rb_jump_tag(state);
    }
    {
        const uint8_t *data = NULL;

        status = pbw_encode_ctx(type->ctx, tree, &data, &len);
        if (status != PBW_OK) {
            rb_raise(eError, "%s: %s", type_name(type),
                     pbw_strerror(status));
        }
        out = rb_str_new((const char *)data, (long)len);
    }
    return out;
}

static VALUE
type_decode_object(int argc, VALUE *argv, VALUE self)
{
    type_t *type;
    VALUE wire;
    VALUE classes = Qnil;

    rb_scan_args(argc, argv, "11", &wire, &classes);
    TypedData_Get_Struct(self, type_t, &type_data_type, type);
    if (type->desc == NULL) {
        rb_raise(eError, "type is not initialized");
    }
    StringValue(wire);
    /* One C call: the layout table walks the bytes straight into the model.
     * No tree, no per-field API; stack scratch only, so a raise unwinds
     * with nothing to free. */
    {
        klass_cache_t cache;

        cache.classes = classes;
        cache.count = 0;
        return object_decode_bytes(type, (const uint8_t *)RSTRING_PTR(wire),
                                   (size_t)RSTRING_LEN(wire), 0, &cache);
    }
}

static VALUE
schema_do_load(VALUE klass, VALUE bytes, const pbw_limits *limits)
{
    pbw_schema *schema = NULL;
    pbw_status status;
    schema_t *self;
    VALUE obj;

    StringValue(bytes);
    status = pbw_descriptor_set_load_limits(RSTRING_PTR(bytes),
                                            (size_t)RSTRING_LEN(bytes),
                                            limits, &schema);
    if (status != PBW_OK) {
        /* the reason lives inside the schema: copy it before freeing */
        char reason[192];
        const char *why = pbw_schema_error(schema);

        snprintf(reason, sizeof(reason), "%s",
                 why != NULL ? why : "");
        pbw_schema_free(schema);
        rb_raise(eError, "descriptor set rejected: %s",
                 reason[0] != '\0' ? reason : pbw_strerror(status));
    }
    obj = typed_object_alloc(klass, &schema_data_type, (void **)&self);
    self->holder = holder_new(schema);
    self->types = Qnil;
    self->closed = 0;
    return obj;
}

static VALUE
schema_s_load(int argc, VALUE *argv, VALUE klass)
{
    VALUE bytes;
    VALUE opts = Qnil;
    pbw_limits storage;
    const pbw_limits *limits;

    rb_scan_args(argc, argv, "11", &bytes, &opts);
    parse_limits(opts, &storage, &limits);
    return schema_do_load(klass, bytes, limits);
}

static VALUE
schema_s_from_file(int argc, VALUE *argv, VALUE klass)
{
    VALUE path;
    VALUE opts = Qnil;
    VALUE bytes;
    pbw_limits storage;
    const pbw_limits *limits;

    rb_scan_args(argc, argv, "11", &path, &opts);
    parse_limits(opts, &storage, &limits);
    bytes = rb_funcall(rb_cFile, rb_intern2("binread", 7), 1, path);
    return schema_do_load(klass, bytes, limits);
}

static VALUE
schema_message(VALUE self, VALUE name)
{
    pbw_schema *schema = schema_ptr(self);
    const pbw_descriptor *desc;
    pbw_message *tree;
    schema_t *own;
    VALUE type;

    StringValue(name);
    desc = pbw_schema_find(schema, StringValueCStr(name));
    if (desc == NULL || pbw_descriptor_is_enum(desc)) {
        rb_raise(eError, "no message %" PRIsVALUE " in the schema", name);
    }
    tree = pbw_message_new(desc);
    if (tree == NULL) {
        rb_raise(eError, "out of memory");
    }
    TypedData_Get_Struct(self, schema_t, &schema_data_type, own);
    type = type_for(self, desc);
    return message_builder_new(type, own->holder, tree, Qnil, 1);
}

/* The Type behind a message name: the C-side field table, and the receiver
 * of encode_object/decode_object. Keeping it reachable lets a caller compile
 * the type once and skip schema_message()'s builder allocation. */
static VALUE
schema_type(VALUE self, VALUE name)
{
    pbw_schema *schema = schema_ptr(self);
    const pbw_descriptor *desc;

    StringValue(name);
    desc = pbw_schema_find(schema, StringValueCStr(name));
    if (desc == NULL || pbw_descriptor_is_enum(desc)) {
        rb_raise(eError, "no message %" PRIsVALUE " in the schema", name);
    }
    return type_for(self, desc);
}

static VALUE
schema_close(VALUE self)
{
    schema_t *schema;

    TypedData_Get_Struct(self, schema_t, &schema_data_type, schema);
    if (!schema->closed && schema->holder != NULL) {
        schema->closed = 1;
        schema->types = Qnil;
        holder_close(schema->holder);
    }
    return self;
}

static VALUE
schema_closed_p(VALUE self)
{
    schema_t *schema;

    TypedData_Get_Struct(self, schema_t, &schema_data_type, schema);
    return (schema->closed || schema->holder == NULL) ? Qtrue : Qfalse;
}

static VALUE
schema_inspect(VALUE self)
{
    schema_t *schema;

    TypedData_Get_Struct(self, schema_t, &schema_data_type, schema);
    return rb_sprintf("#<%" PRIsVALUE " %s>", rb_obj_class(self),
                      (schema->closed || schema->holder == NULL)
                          ? "closed"
                          : "open");
}

static VALUE
message_type(VALUE self)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    return rb_utf8_str_new_cstr(type_name(message_type_of(self)));
}

/* Retire the subtree pointers a set on `self` is about to free: the field's
 * old value, plus any oneof sibling the core clears when the winner changes.
 * Runs after the new value is built and before it is stored, while the old
 * subtree is still readable; a store that then fails only over-invalidates
 * borrows, it never resurrects one. */
static void
borrow_retire_on_set(VALUE self, pbw_message *tree, type_t *type, field_t *f)
{
    if (f->type == PBW_TYPE_MESSAGE || f->type == PBW_TYPE_GROUP) {
        pbw_value *value = pbw_message_get_field(tree, f->df);

        if (f->repeated) {
            if (value != NULL) {
                size_t n = pbw_value_count(value);
                size_t j;

                for (j = 0; j < n; j++) {
                    borrow_retire_ptr(
                        self, pbw_value_get_message(pbw_value_at(value, j)));
                }
            }
        } else {
            borrow_retire_ptr(self, pbw_value_get_message(value));
        }
    }
    if (f->oneof != 0 && !f->repeated) {
        size_t i;

        for (i = 0; i < type->count; i++) {
            field_t *g = &type->fields[i];

            if (g != f && g->oneof == f->oneof &&
                (g->type == PBW_TYPE_MESSAGE || g->type == PBW_TYPE_GROUP)) {
                borrow_retire_ptr(self,
                                  pbw_value_get_message(
                                      pbw_message_get_field(tree, g->df)));
            }
        }
    }
}

static VALUE
message_set(VALUE self, VALUE key, VALUE value)
{
    message_t *message;
    pbw_message *tree = message_tree(self, &message);
    type_t *type = message_type_of(self);
    field_t *f = field_lookup(type, key);
    const pbw_field *descriptor_field = f->df;
    pbw_status status;
    int moved = 0;

    if (!f->repeated) {
        pbw_value *built;

        validate_value(self, f, value);
        built = value_build(f, value, &moved);
        if (built == NULL) {
            if (moved) {
                rb_raise(eError, "%s.%s: the message was already moved",
                         type_name(type), RSTRING_PTR(f->name));
            }
            rb_raise(eError, "out of memory");
        }
        borrow_retire_on_set(self, tree, type, f);
        status = pbw_message_set_field(tree, descriptor_field, built);
        if (status != PBW_OK) {
            pbw_value_free(built);
            rb_raise(eError, "%s.%s: %s", type_name(type),
                     RSTRING_PTR(f->name), pbw_strerror(status));
        }
        return self;
    }
    {
        long count;
        long i;
        pbw_value **values;

        Check_Type(value, T_ARRAY);
        count = RARRAY_LEN(value);
        for (i = 0; i < count; i++) {
            validate_value(self, f, RARRAY_AREF(value, i));
        }
        if (f->type == PBW_TYPE_MESSAGE || f->type == PBW_TYPE_GROUP) {
            /* The same object twice would move on the first element and
             * fail (destroying the earlier elements) on the second:
             * reject it while nothing has been handed over yet. */
            long j;

            for (i = 0; i < count; i++) {
                for (j = 0; j < i; j++) {
                    if (RARRAY_AREF(value, i) == RARRAY_AREF(value, j)) {
                        rb_raise(eError,
                                 "%s.%s: the message was already moved",
                                 type_name(type), RSTRING_PTR(f->name));
                    }
                }
            }
        }
        values = count > 0 ? ALLOC_N(pbw_value *, (size_t)count) : NULL;
        for (i = 0; i < count; i++) {
            values[i] = value_build(f, RARRAY_AREF(value, i), &moved);
            if (values[i] == NULL) {
                long j;

                for (j = 0; j < i; j++) {
                    pbw_value_free(values[j]);
                }
                xfree(values);
                if (moved) {
                    rb_raise(eError, "%s.%s: the message was already moved",
                             type_name(type), RSTRING_PTR(f->name));
                }
                rb_raise(eError, "out of memory");
            }
        }
        borrow_retire_on_set(self, tree, type, f);
        pbw_message_clear(tree, f->number);
        for (i = 0; i < count; i++) {
            status = pbw_message_set_field(tree, descriptor_field, values[i]);
            if (status != PBW_OK) {
                long j;

                for (j = i; j < count; j++) {
                    pbw_value_free(values[j]);
                }
                xfree(values);
                rb_raise(eError, "%s.%s: %s", type_name(type),
                         RSTRING_PTR(f->name), pbw_strerror(status));
            }
        }
        xfree(values);
        return self;
    }
}

static VALUE
message_get(VALUE self, VALUE key)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    {
        type_t *type = message_type_of(self);
        field_t *f = field_lookup(type, key);

        if (message->kind == MSG_WIRE) {
            return field_value(message, f);
        }
        {
            /* Also checks that no parent this builder was borrowed from has
             * been closed under it. */
            pbw_message *tree = message_read_tree(self, &message);
            pbw_value *value = pbw_message_get_field(tree, f->df);

            if (f->repeated) {
                VALUE array;
                size_t count;
                size_t i;

                if (value == NULL) {
                    return rb_ary_new();
                }
                count = pbw_value_count(value);
                array = rb_ary_new_capa((long)count);
                for (i = 0; i < count; i++) {
                    rb_ary_push(array,
                                item_to_ruby(self, f, pbw_value_at(value, i)));
                }
                return array;
            }
            if (value == NULL) {
                return Qnil;
            }
            return item_to_ruby(self, f, value);
        }
    }
}

static VALUE
message_encode(VALUE self)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    if (message->kind == MSG_WIRE) {
        VALUE out = rb_str_new((const char *)message->data + message->off,
                              (long)message->len);

        return out;
    }
    {
        pbw_message *tree = message_read_tree(self, &message);
        size_t cap = message->enc_cap;
        size_t wire = 0;
        pbw_status sizing =
            pbw_message_encoded_size(tree, &wire);

        /* pbw_encode_to reports PBW_ERR_LIMIT for a too-small buffer and
         * for an over-deep tree alike: sizing first refuses the deep tree
         * here, instead of the retry loop below doubling forever (until
         * rb_str_buf_new raises NoMemoryError) for a limit size cannot fix. */
        if (sizing != PBW_OK) {
            rb_raise(eError, "%s: %s", type_name(message_type_of(self)),
                     pbw_strerror(sizing));
        }

        if (cap == 0) {
            cap = wire > 0 ? wire + 32 : 256;
        } else {
            cap += 32;
        }
        for (;;) {
            VALUE out = rb_str_buf_new((long)cap);
            size_t len = 0;
            pbw_status status =
                pbw_encode_to(tree, RSTRING_PTR(out), cap, &len);

            if (status == PBW_OK) {
                rb_str_set_len(out, (long)len);
                message->enc_cap = len;
                return out;
            }
            if (status != PBW_ERR_LIMIT) {
                rb_raise(eError, "%s: %s",
                         type_name(message_type_of(self)),
                         pbw_strerror(status));
            }
            if (cap >= wire + PBW_ENCODE_SLACK) {
                /* A buffer this size always fits: the limit is not size. */
                rb_raise(eError, "%s: %s",
                         type_name(message_type_of(self)),
                         pbw_strerror(PBW_ERR_LIMIT));
            }
            if (cap > ((size_t)-1) / 2) {
                rb_raise(eError, "%s: message too large to encode",
                         type_name(message_type_of(self)));
            }
            cap *= 2;
        }
    }
}

static VALUE
message_decode(int argc, VALUE *argv, VALUE self)
{
    message_t *message;
    type_t *type;
    VALUE bytes;
    VALUE opts = Qnil;
    pbw_limits storage;
    const pbw_limits *limits;
    VALUE buffer;

    rb_scan_args(argc, argv, "11", &bytes, &opts);
    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    StringValue(bytes);
    parse_limits(opts, &storage, &limits);
    if (limits != NULL) {
        /* The view itself stays lazy: validate eagerly, then hand back
         * the usual bytes. */
        pbw_message *tmp = NULL;
        pbw_status status = pbw_decode_limits(type->desc,
                                              RSTRING_PTR(bytes),
                                              (size_t)RSTRING_LEN(bytes),
                                              limits, &tmp);

        if (status != PBW_OK) {
            rb_raise(eError, "%s: %s", type_name(type),
                     pbw_strerror(status));
        }
        pbw_message_free(tmp);
    }
    buffer = rb_str_new_frozen(bytes);
    return message_wire_new(message->type, buffer, 0,
                            (size_t)RSTRING_LEN(buffer), 0);
}

/* The tree behind a message for printing/encoding: builders hold one, wire
 * views decode their bytes into a fresh tree the caller frees. */
static pbw_message *
message_print_tree(VALUE self, message_t *message, int *free_tree)
{
    if (message->kind == MSG_BUILDER) {
        *free_tree = 0;
        return message_tree(self, NULL);
    }
    if (message->kind == MSG_CTX) {
        *free_tree = 0;
        return ctx_tree_checked(self, message);
    }
    {
        type_t *type = message_type_of(self);
        pbw_message *tree = NULL;
        pbw_status status = pbw_decode(type->desc,
                                       (const uint8_t *)message->data + message->off,
                                       message->len, &tree);
        if (status != PBW_OK) {
            rb_raise(eError, "%s: %s", type_name(type),
                     pbw_strerror(status));
        }
        *free_tree = 1;
        return tree;
    }
}

static VALUE
message_to_json(VALUE self)
{
    message_t *message;
    pbw_message *tree;
    int free_tree = 0;
    char *text = NULL;
    size_t len = 0;
    pbw_status status;
    VALUE out;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    tree = message_print_tree(self, message, &free_tree);
    status = pbw_json_print(tree, &text, &len);
    if (free_tree) {
        pbw_message_free(tree);
    }
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(message_type_of(self)),
                 pbw_strerror(status));
    }
    out = rb_utf8_str_new(text, (long)len);
    pbw_free(text);
    return out;
}

/* Text format of a message; an optional false argument drops unknown
 * fields (the runner's print_unknown_fields flag) instead of printing
 * them numerically. */
static VALUE
message_to_text(int argc, VALUE *argv, VALUE self)
{
    message_t *message;
    pbw_message *tree;
    int free_tree = 0;
    char *text = NULL;
    size_t len = 0;
    pbw_status status;
    VALUE out;
    /* Absent means print (the binding's standing behavior). */
    int print_unknown = 1;
    VALUE flag;

    if (rb_scan_args(argc, argv, "01", &flag) == 1) {
        print_unknown = RTEST(flag);
    }
    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    tree = message_print_tree(self, message, &free_tree);
    status = pbw_text_print_opts(tree, print_unknown, &text, &len);
    if (free_tree) {
        pbw_message_free(tree);
    }
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(message_type_of(self)),
                 pbw_strerror(status));
    }
    out = rb_utf8_str_new(text, (long)len);
    pbw_free(text);
    return out;
}

/* Parses text (JSON mapping or text format) into a new builder tree. */
static VALUE
message_parse(VALUE self, VALUE text, int json, int ignore_unknown,
              const pbw_limits *limits)
{
    message_t *message;
    type_t *type;
    pbw_message *tree = NULL;
    pbw_status status;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    StringValue(text);
    if (json) {
        pbw_json_parse_options opts;

        opts.ignore_unknown_fields = ignore_unknown;
        status = pbw_json_parse_limits(type->desc, RSTRING_PTR(text),
                                       (size_t)RSTRING_LEN(text), limits,
                                       &opts, &tree);
    } else {
        status = pbw_text_parse_limits(type->desc, RSTRING_PTR(text),
                                       (size_t)RSTRING_LEN(text), limits,
                                       &tree);
    }
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(type), pbw_strerror(status));
    }
    return message_builder_new(message->type, message->holder, tree, Qnil,
                               1);
}

/* An optional trailing true ignores unknown JSON fields (the conformance
 * JSON_IGNORE_UNKNOWN category); by default they fail, like text. */
static VALUE
message_from_json(int argc, VALUE *argv, VALUE self)
{
    VALUE text;
    VALUE ignore = Qfalse;
    VALUE opts = Qnil;
    pbw_limits storage;
    const pbw_limits *limits;

    rb_scan_args(argc, argv, "12", &text, &ignore, &opts);
    parse_limits(opts, &storage, &limits);
    return message_parse(self, text, 1, RTEST(ignore), limits);
}

/* Materializes a decoded view into a builder holding the parsed tree, so
 * re-encoding is canonical (oneof collapses to the last member, like the
 * reference): wire views hand their own bytes back instead. */
static VALUE
message_to_builder(VALUE self)
{
    message_t *message;
    type_t *type;
    pbw_message *tree = NULL;
    pbw_status status;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    if (message->kind == MSG_BUILDER) {
        return self;
    }
    if (message->kind == MSG_CTX) {
        pbw_message *borrowed = ctx_tree_checked(self, message);
        uint8_t *wire = NULL;
        size_t wire_len = 0;
        pbw_message *fresh = NULL;

        type = message_type_of(self);
        status = pbw_encode(borrowed, &wire, &wire_len);
        if (status != PBW_OK) {
            rb_raise(eError, "%s: %s", type_name(type),
                     pbw_strerror(status));
        }
        status = pbw_decode(type->desc, wire, wire_len, &fresh);
        pbw_free(wire);
        if (status != PBW_OK) {
            rb_raise(eError, "%s: %s", type_name(type),
                     pbw_strerror(status));
        }
        return message_builder_new(message->type, message->holder, fresh,
                                   Qnil, 1);
    }
    type = message_type_of(self);
    status = pbw_decode(type->desc,
                        (const uint8_t *)message->data + message->off,
                        message->len, &tree);
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(type), pbw_strerror(status));
    }
    return message_builder_new(message->type, message->holder, tree, Qnil,
                               1);
}

static VALUE
message_from_text(int argc, VALUE *argv, VALUE self)
{
    VALUE text;
    VALUE opts = Qnil;
    pbw_limits storage;
    const pbw_limits *limits;
    message_t *message;
    type_t *type;
    pbw_message *tree = NULL;
    pbw_status status;

    rb_scan_args(argc, argv, "11", &text, &opts);
    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    StringValue(text);
    parse_limits(opts, &storage, &limits);
    status = pbw_text_parse_limits(type->desc, RSTRING_PTR(text),
                                   (size_t)RSTRING_LEN(text), limits, &tree);
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(type), pbw_strerror(status));
    }
    return message_builder_new(message->type, message->holder, tree, Qnil,
                               1);
}

static VALUE
message_encode_deterministic(VALUE self)
{
    message_t *message;
    pbw_message *tree;
    int free_tree = 0;
    uint8_t *wire = NULL;
    size_t wire_len = 0;
    pbw_status status;
    VALUE out;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    tree = message_print_tree(self, message, &free_tree);
    status = pbw_encode_deterministic(tree, &wire, &wire_len);
    if (free_tree) {
        pbw_message_free(tree);
    }
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(message_type_of(self)),
                 pbw_strerror(status));
    }
    out = rb_str_new((const char *)wire, (long)wire_len);
    pbw_free(wire);
    return out;
}

static VALUE
message_encode_delimited(VALUE self)
{
    message_t *message;
    pbw_message *tree;
    int free_tree = 0;
    uint8_t *wire = NULL;
    size_t wire_len = 0;
    pbw_status status;
    VALUE out;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    tree = message_print_tree(self, message, &free_tree);
    status = pbw_encode_delimited(tree, &wire, &wire_len);
    if (free_tree) {
        pbw_message_free(tree);
    }
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(message_type_of(self)),
                 pbw_strerror(status));
    }
    out = rb_str_new((const char *)wire, (long)wire_len);
    pbw_free(wire);
    return out;
}

/* One frame from a byte string: [message, bytes consumed]. The message is
 * a builder holding the decoded tree. */
static VALUE
message_decode_delimited(int argc, VALUE *argv, VALUE self)
{
    message_t *message;
    type_t *type;
    VALUE bytes;
    VALUE opts = Qnil;
    pbw_limits storage;
    const pbw_limits *limits;
    pbw_message *tree = NULL;
    size_t consumed = 0;
    pbw_status status;
    VALUE out;
    VALUE pair[2];

    rb_scan_args(argc, argv, "11", &bytes, &opts);
    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    StringValue(bytes);
    parse_limits(opts, &storage, &limits);
    status = pbw_decode_delimited_limits(type->desc, RSTRING_PTR(bytes),
                                         (size_t)RSTRING_LEN(bytes), limits,
                                         &tree, &consumed);
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(type), pbw_strerror(status));
    }
    pair[0] = message_builder_new(message->type, message->holder, tree,
                                  Qnil, 1);
    pair[1] = SIZET2NUM(consumed);
    out = rb_ary_new_from_values(2, pair);
    return out;
}

/* Pool/context handles; the message borrow (MSG_CTX, below) anchors a
 * context object and checks its generation on every read. */
typedef struct {
    pbw_ctx *ctx;
    pbw_pool *pool; /* NULL for standalone contexts */
    VALUE pool_obj; /* anchor while pooled */
    int released;
    unsigned gen; /* bumped by reset/release; messages hold their own */
    size_t retain_cap; /* tracked here; the core only takes a setter */
} ctx_t;

typedef struct {
    pbw_pool *pool;
    long live;         /* contexts currently acquired from this pool */
    int close_pending; /* closed while acquired: free at the last return */
} pool_t;

static VALUE cPool;
static VALUE cContext;

static const rb_data_type_t ctx_data_type;
static const rb_data_type_t pool_data_type;

/* Optional limits hash (nil = core defaults): {max_bytes:, max_depth:}. */
static void
parse_limits(VALUE opts, pbw_limits *storage, const pbw_limits **out)
{
    VALUE v;

    storage->max_bytes = 0;
    storage->max_depth = 0;
    if (NIL_P(opts)) {
        *out = NULL;
        return;
    }
    Check_Type(opts, T_HASH);
    /* NUM2SIZET/NUM2UINT convert -1 to the unsigned maximum instead of
     * failing, which would silently turn a cap into "no cap"; check the sign
     * on a signed value first. */
    v = rb_hash_lookup(opts, ID2SYM(rb_intern("max_bytes")));
    if (!NIL_P(v)) {
        long long n = NUM2LL(v);

        if (n < 0) {
            rb_raise(eError, "pbwire: max_bytes must not be negative");
        }
        storage->max_bytes = (size_t)n;
    }
    v = rb_hash_lookup(opts, ID2SYM(rb_intern("max_depth")));
    if (!NIL_P(v)) {
        long long n = NUM2LL(v);

        if (n < 0 || n > (long long)UINT32_MAX) {
            rb_raise(eError, "pbwire: max_depth must be between 0 and %u",
                     UINT32_MAX);
        }
        storage->max_depth = (uint32_t)n;
    }
    *out = storage;
}

/* The tree behind a read: a builder's own tree, or a context borrow after
 * a generation check (dies with the context's reset). */
static pbw_message *
ctx_tree_checked(VALUE obj, message_t *message)
{
    ctx_t *ctx;

    TypedData_Get_Struct(message->ctx_obj, ctx_t, &ctx_data_type, ctx);
    if (ctx->ctx == NULL || ctx->released || ctx->gen != message->ctx_gen) {
        rb_raise(eError, "%s: context was reset",
                 type_name(message_type_of(obj)));
    }
    return message->tree;
}

/* Builder tree for writes, context borrow or builder tree for reads. */
static pbw_message *
message_read_tree(VALUE obj, message_t **out)
{
    message_t *message;

    TypedData_Get_Struct(obj, message_t, &message_data_type, message);
    if (out != NULL) {
        *out = message;
    }
    if (message->kind == MSG_CTX) {
        return ctx_tree_checked(obj, message);
    }
    return message_tree(obj, out);
}

/* Exact number of bytes encode() writes: for callers that must know the
 * length before encoding (a length-prefixed frame, encode_to). */
static VALUE
message_encoded_size(VALUE self)
{
    message_t *message;
    type_t *type;
    pbw_message *tree;
    size_t n = 0;
    pbw_status status;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    if (message->kind == MSG_WIRE) {
        /* Wire views only borrow their bytes: size a throwaway tree. */
        pbw_message *tmp = NULL;

        status = pbw_decode(type->desc, message->data + message->off,
                            message->len, &tmp);
        if (status != PBW_OK) {
            rb_raise(eError, "%s: %s", type_name(type),
                     pbw_strerror(status));
        }
        status = pbw_message_encoded_size(tmp, &n);
        pbw_message_free(tmp);
    } else {
        tree = message_read_tree(self, &message);
        status = pbw_message_encoded_size(tree, &n);
    }
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(type), pbw_strerror(status));
    }
    return SIZET2NUM(n);
}

/* Encode into a fixed cap: no growth, PBW_ERR_LIMIT when it does not fit
 * (size + PBW_ENCODE_SLACK always fits; the exact size may not, as the
 * writer over-reserves tag/varint room). */
static VALUE
message_encode_cap(VALUE self, VALUE capval, int delimited)
{
    message_t *message;
    pbw_message *tree;
    size_t cap = size_arg(capval, "cap");
    VALUE out;
    size_t len = 0;
    pbw_status status;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    if (message->kind == MSG_WIRE) {
        rb_raise(eError, "%s: decoded messages encode their own bytes",
                 type_name(message_type_of(self)));
    }
    tree = message_read_tree(self, &message);
    out = rb_str_buf_new((long)(cap > 0 ? cap : 1));
    status = delimited
        ? pbw_encode_delimited_to(tree, RSTRING_PTR(out), cap, &len)
        : pbw_encode_to(tree, RSTRING_PTR(out), cap, &len);
    if (status != PBW_OK) {
        if (status == PBW_ERR_LIMIT) {
            rb_raise(eError, "%s: buffer too small",
                     type_name(message_type_of(self)));
        }
        rb_raise(eError, "%s: %s", type_name(message_type_of(self)),
                 pbw_strerror(status));
    }
    rb_str_set_len(out, (long)len);
    return out;
}

static VALUE
message_encode_to(VALUE self, VALUE cap)
{
    return message_encode_cap(self, cap, 0);
}

static VALUE
message_encode_delimited_to(VALUE self, VALUE cap)
{
    return message_encode_cap(self, cap, 1);
}

/* Streams 8 KiB chunks to the block; the block aborts by returning false.
 * The message is encoded whole first: the block is Ruby code and may
 * mutate or close the message, which would free the tree (or, for a wire
 * view, the bytes) the core is still walking. Chunking the snapshot keeps
 * the output the encoding of the message as it was at the call. */
static VALUE
message_encode_sink(VALUE self)
{
    VALUE bytes;
    message_t *message;
    int wire;
    size_t len;
    size_t off = 0;

    if (!rb_block_given_p()) {
        rb_raise(eError, "encode_sink needs a block");
    }
    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    wire = message->kind == MSG_WIRE;
    bytes = message_encode(self);
    len = (size_t)RSTRING_LEN(bytes);
    if (len == 0) {
        /* Keep the old per-kind empty behavior: the core sink fed no
         * chunk for an empty builder, the wire arm fed one empty chunk. */
        if (wire && !RTEST(rb_yield(rb_str_new("", 0)))) {
            rb_raise(eError, "%s: sink aborted",
                     type_name(message_type_of(self)));
        }
        return self;
    }
    while (off < len) {
        size_t n = len - off < 8192 ? len - off : 8192;
        VALUE chunk =
            rb_str_new(RSTRING_PTR(bytes) + off, (long)n);

        if (!RTEST(rb_yield(chunk))) {
            rb_raise(eError, "%s: sink aborted",
                     type_name(message_type_of(self)));
        }
        off += n;
    }
    return self;
}

struct visit_state {
    VALUE events; /* Array of [number, wire_type, value] */
    VALUE buffer; /* frozen String: the scanned bytes, kept alive */
    type_t *type;
    uint32_t depth;
    pbw_status status;
};

/* Best-effort value: typed through the schema when the number is known
 * (sub-messages become wire-view Messages), raw otherwise. */
static VALUE
visit_value(struct visit_state *st, uint32_t number, uint32_t wire_type,
            const pbw_visit_value *value)
{
    field_t *f = type_field_by_number(st->type, number);

    if (f != NULL && f->type == PBW_TYPE_MESSAGE && wire_type == 2) {
        VALUE sub = rb_str_new_frozen(rb_str_new((const char *)value->data,
                                                (long)value->len));

        return message_wire_new(f->sub, sub, 0, value->len, st->depth + 1);
    }
    if (f != NULL && f->type == PBW_TYPE_GROUP && wire_type == 3) {
        VALUE sub = rb_str_new_frozen(rb_str_new((const char *)value->data,
                                                (long)value->len));

        return message_wire_new(f->sub, sub, 0, value->len, st->depth + 1);
    }
    if (wire_type == 2 || wire_type == 3) {
        if (f != NULL && (f->type == PBW_TYPE_STRING ||
                          f->type == PBW_TYPE_BYTES)) {
            return string_from(f->type, value->data, value->len);
        }
        return rb_str_new((const char *)value->data, (long)value->len);
    }
    if (f != NULL && wire_type == (uint32_t)f->wire) {
        if (f->type == PBW_TYPE_STRING || f->type == PBW_TYPE_BYTES) {
            return Qnil; /* cannot happen: strings are LEN */
        }
        return scalar_to_ruby(f->type, value->u64);
    }
    return ULL2NUM(value->u64);
}

static pbw_status
visit_collect(void *ud, const pbw_field *field, uint32_t number,
              uint32_t wire_type, const pbw_visit_value *value)
{
    struct visit_state *st = (struct visit_state *)ud;
    VALUE ev;

    (void)field;
    if (st->status != PBW_OK) {
        return st->status;
    }
    ev = rb_ary_new_capa(3);
    rb_ary_push(ev, UINT2NUM(number));
    rb_ary_push(ev, UINT2NUM(wire_type));
    rb_ary_push(ev, visit_value(st, number, wire_type, value));
    rb_ary_push(st->events, ev);
    return PBW_OK;
}

/* Single-level scan of bytes: an Array of [number, wire_type, value] with
 * no message tree. Scalars arrive typed through the schema (varints
 * unfolded), LEN payloads and whole group fields as Strings, known
 * sub-messages as wire-view Messages. */
static VALUE
message_visit(int argc, VALUE *argv, VALUE self)
{
    message_t *message;
    type_t *type;
    VALUE bytes;
    VALUE opts = Qnil;
    pbw_limits storage;
    const pbw_limits *limits;
    struct visit_state st;
    size_t fail_off = 0;
    pbw_status status;

    rb_scan_args(argc, argv, "11", &bytes, &opts);
    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    StringValue(bytes);
    parse_limits(opts, &storage, &limits);
    st.events = rb_ary_new();
    st.buffer = rb_str_new_frozen(bytes);
    st.type = type;
    st.depth = 0;
    st.status = PBW_OK;
    status = pbw_visit_limits(type->desc, RSTRING_PTR(st.buffer),
                              (size_t)RSTRING_LEN(st.buffer), limits,
                              visit_collect, &st, &fail_off);
    RB_GC_GUARD(st.events);
    RB_GC_GUARD(st.buffer);
    if (status != PBW_OK) {
        rb_raise(eError, "%s @%lu: %s", type_name(type),
                 (unsigned long)fail_off, pbw_strerror(status));
    }
    return st.events;
}

/* Loaded service names, for routing. */
static VALUE
schema_services(VALUE self)
{
    pbw_schema *schema = schema_ptr(self);
    size_t n = pbw_schema_service_count(schema);
    size_t i;
    VALUE out = rb_ary_new_capa((long)n);

    for (i = 0; i < n; i++) {
        rb_ary_push(out,
                    rb_utf8_str_new_cstr(pbw_service_name(pbw_schema_service_at(schema, i))));
    }
    return out;
}

static VALUE
method_hash(const pbw_method *m)
{
    VALUE h = rb_hash_new();

    rb_hash_aset(h, ID2SYM(rb_intern("name")),
                 rb_utf8_str_new_cstr(pbw_method_name(m)));
    rb_hash_aset(h, ID2SYM(rb_intern("input_type")),
                 rb_utf8_str_new_cstr(pbw_method_input_type(m)));
    rb_hash_aset(h, ID2SYM(rb_intern("output_type")),
                 rb_utf8_str_new_cstr(pbw_method_output_type(m)));
    rb_hash_aset(h, ID2SYM(rb_intern("client_streaming")),
                 pbw_method_client_streaming(m) ? Qtrue : Qfalse);
    rb_hash_aset(h, ID2SYM(rb_intern("server_streaming")),
                 pbw_method_server_streaming(m) ? Qtrue : Qfalse);
    return h;
}

/* One service and its methods. */
static VALUE
schema_service(VALUE self, VALUE name)
{
    pbw_schema *schema = schema_ptr(self);
    const pbw_service *svc;
    size_t n;
    size_t i;
    VALUE out;
    VALUE methods;

    StringValue(name);
    svc = pbw_schema_service_find(schema, StringValueCStr(name));
    if (svc == NULL) {
        rb_raise(eError, "no service %" PRIsVALUE " in the schema", name);
    }
    n = pbw_service_method_count(svc);
    out = rb_hash_new();
    methods = rb_ary_new_capa((long)n);
    rb_hash_aset(out, ID2SYM(rb_intern("name")),
                 rb_utf8_str_new_cstr(pbw_service_name(svc)));
    for (i = 0; i < n; i++) {
        rb_ary_push(methods, method_hash(pbw_service_method_at(svc, i)));
    }
    rb_hash_aset(out, ID2SYM(rb_intern("methods")), methods);
    return out;
}

/* Resolve a method to its input/output message names for routing. */
static VALUE
schema_resolve(VALUE self, VALUE svc_name, VALUE method_name)
{
    pbw_schema *schema = schema_ptr(self);
    const pbw_descriptor *in_desc = NULL;
    const pbw_descriptor *out_desc = NULL;
    VALUE out;
    pbw_status status;

    StringValue(svc_name);
    StringValue(method_name);
    status = pbw_service_resolve(schema, StringValueCStr(svc_name),
                                 StringValueCStr(method_name), &in_desc,
                                 &out_desc);
    if (status != PBW_OK) {
        rb_raise(eError, "%" PRIsVALUE "/%" PRIsVALUE ": %s", svc_name,
                 method_name, pbw_strerror(status));
    }
    out = rb_hash_new();
    rb_hash_aset(out, ID2SYM(rb_intern("input")),
                 rb_utf8_str_new_cstr(pbw_descriptor_name(in_desc)));
    rb_hash_aset(out, ID2SYM(rb_intern("output")),
                 rb_utf8_str_new_cstr(pbw_descriptor_name(out_desc)));
    return out;
}

/* Pack already-encoded payload into a new Any tree of this type. */
static VALUE
message_any_pack(VALUE self, VALUE type_url, VALUE payload)
{
    message_t *message;
    type_t *type;
    pbw_message *packed = NULL;
    pbw_status status;
    VALUE out;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    StringValue(type_url);
    StringValue(payload);
    if (memchr(RSTRING_PTR(type_url), '\0',
               (size_t)RSTRING_LEN(type_url)) != NULL) {
        rb_raise(eError, "%s: NUL in type_url", type_name(type));
    }
    status = pbw_any_pack(type->desc, RSTRING_PTR(type_url),
                          RSTRING_PTR(payload), (size_t)RSTRING_LEN(payload),
                          &packed);
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(type), pbw_strerror(status));
    }
    out = message_builder_new(message->type, message->holder, packed, Qnil,
                              1);
    return out;
}

static VALUE
message_any_type_url(VALUE self)
{
    message_t *message;
    pbw_message *tree = message_read_tree(self, &message);
    const char *url = pbw_any_type_url(tree);

    if (url == NULL) {
        return Qnil;
    }
    return rb_utf8_str_new_cstr(url);
}

static VALUE
message_any_payload(VALUE self)
{
    message_t *message;
    pbw_message *tree = message_read_tree(self, &message);
    size_t len = 0;
    const void *data = pbw_any_payload(tree, &len);

    if (data == NULL) {
        return Qnil;
    }
    return rb_str_new((const char *)data, (long)len);
}

/* A Timestamp/Duration tree of this type holding ms. */
static VALUE
message_time_from_millis(VALUE self, VALUE ms, int duration)
{
    message_t *message;
    type_t *type;
    pbw_message *tree = NULL;
    int64_t millis = NUM2LL(ms);
    pbw_status status;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    type = message_type_of(self);
    status = duration ? pbw_duration_from_millis(type->desc, millis, &tree)
                      : pbw_timestamp_from_millis(type->desc, millis, &tree);
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(type), pbw_strerror(status));
    }
    return message_builder_new(message->type, message->holder, tree, Qnil,
                               1);
}

static VALUE
message_timestamp_from_millis(VALUE self, VALUE ms)
{
    return message_time_from_millis(self, ms, 0);
}

static VALUE
message_duration_from_millis(VALUE self, VALUE ms)
{
    return message_time_from_millis(self, ms, 1);
}

static VALUE
message_time_millis(VALUE self, int duration)
{
    message_t *message;
    pbw_message *tree = message_read_tree(self, &message);
    int64_t ms = 0;
    pbw_status status = duration ? pbw_duration_to_millis(tree, &ms)
                                 : pbw_timestamp_to_millis(tree, &ms);

    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(message_type_of(self)),
                 pbw_strerror(status));
    }
    return LL2NUM(ms);
}

static VALUE
message_timestamp_millis(VALUE self)
{
    return message_time_millis(self, 0);
}

static VALUE
message_duration_millis(VALUE self)
{
    return message_time_millis(self, 1);
}

/* A FieldMask's paths without materializing the list. */
static VALUE
message_fieldmask_paths(VALUE self)
{
    message_t *message;
    pbw_message *tree = message_read_tree(self, &message);
    size_t n = pbw_fieldmask_path_count(tree);
    size_t i;
    VALUE out = rb_ary_new_capa((long)n);

    for (i = 0; i < n; i++) {
        const char *path = pbw_fieldmask_path_at(tree, i);

        rb_ary_push(out, rb_utf8_str_new_cstr(path != NULL ? path : ""));
    }
    return out;
}

/* ------------------------------------------------- pool and context */

static void
ctx_mark(void *ptr)
{
    ctx_t *ctx = (ctx_t *)ptr;

    if (ctx != NULL) {
        rb_gc_mark(ctx->pool_obj);
    }
}

/* One acquired context came back: a pool closed underneath it is freed
 * only now, when nobody can release into it any more. Releasing into a
 * freed (and possibly reused) pool would corrupt a stranger's freelist. */
static void
pool_live_done(pool_t *pool)
{
    if (--pool->live == 0 && pool->close_pending && pool->pool != NULL) {
        pbw_pool_free(pool->pool);
        pool->pool = NULL;
    }
}

static void
ctx_free(void *ptr)
{
    ctx_t *ctx = (ctx_t *)ptr;

    if (ctx == NULL) {
        return;
    }
    if (ctx->ctx != NULL) {
        if (ctx->pool != NULL && !ctx->released) {
            /* Collected while acquired: hand it back so the pool's
             * freelist never dangles. */
            pool_t *pool = NULL;

            pbw_pool_release(ctx->pool, ctx->ctx);
            if (!NIL_P(ctx->pool_obj)) {
                TypedData_Get_Struct(ctx->pool_obj, pool_t,
                                     &pool_data_type, pool);
                pool_live_done(pool);
            }
        } else if (ctx->pool == NULL) {
            pbw_ctx_free(ctx->ctx);
        }
    }
    xfree(ctx);
}

static const rb_data_type_t ctx_data_type = {
    "pbwire/context",
    {ctx_mark, ctx_free, NULL},
    0,
    0,
    RUBY_TYPED_FREE_IMMEDIATELY,
};

static void
pool_free(void *ptr)
{
    pool_t *pool = (pool_t *)ptr;

    if (pool == NULL) {
        return;
    }
    if (pool->pool != NULL) {
        pbw_pool_free(pool->pool);
    }
    xfree(pool);
}

static const rb_data_type_t pool_data_type = {
    "pbwire/pool",
    {NULL, pool_free, NULL},
    0,
    0,
    RUBY_TYPED_FREE_IMMEDIATELY,
};

/* Allocators so rb_obj_alloc works for Context/Pool (typed_object_alloc
 * goes through the class allocator): without one, Context.new/Pool.new
 * raise TypeError. Zero-fill then set immediates explicitly, like the
 * Schema/Message allocators above, so a bare allocate never trips the
 * marker. */
static VALUE
ctx_alloc(VALUE klass)
{
    ctx_t *ctx;
    VALUE obj = TypedData_Make_Struct(klass, ctx_t, &ctx_data_type, ctx);

    ctx->ctx = NULL;
    ctx->pool = NULL;
    ctx->pool_obj = Qnil;
    ctx->released = 1;
    ctx->gen = 0;
    ctx->retain_cap = 0;
    return obj;
}

static VALUE
pool_alloc(VALUE klass)
{
    pool_t *pool;
    VALUE obj = TypedData_Make_Struct(klass, pool_t, &pool_data_type, pool);

    pool->pool = NULL;
    return obj;
}

static ctx_t *
ctx_ptr(VALUE obj)
{
    ctx_t *ctx;

    TypedData_Get_Struct(obj, ctx_t, &ctx_data_type, ctx);
    if (ctx->ctx == NULL || ctx->released) {
        rb_raise(eError, "context was released");
    }
    return ctx;
}

/* Bounded freelist of contexts: acquire instead of Context.new, release
 * instead of reset. A released context is already reset. */
static VALUE
pool_s_new(int argc, VALUE *argv, VALUE klass)
{
    VALUE max_idle = Qnil;
    VALUE retain_cap = Qnil;
    pool_t *pool;
    VALUE obj;

    rb_scan_args(argc, argv, "02", &max_idle, &retain_cap);
    obj = typed_object_alloc(klass, &pool_data_type, (void **)&pool);
    pool->pool = pbw_pool_new(NIL_P(max_idle) ? 0 : size_arg(max_idle, "max_idle"),
                              NIL_P(retain_cap) ? 0 : size_arg(retain_cap, "retain_cap"));
    if (pool->pool == NULL) {
        rb_raise(eError, "out of memory");
    }
    return obj;
}

/* Exclusive use until release; the context is already reset. */
static VALUE
pool_acquire(VALUE self)
{
    pool_t *pool;
    pbw_ctx *ctx;
    ctx_t *c;
    VALUE obj;

    TypedData_Get_Struct(self, pool_t, &pool_data_type, pool);
    if (pool->pool == NULL || pool->close_pending) {
        rb_raise(eError, "pool is closed");
    }
    ctx = pbw_pool_acquire(pool->pool);
    if (ctx == NULL) {
        rb_raise(eError, "out of memory");
    }
    obj = typed_object_alloc(cContext, &ctx_data_type, (void **)&c);
    c->ctx = ctx;
    c->pool = pool->pool;
    c->pool_obj = self;
    c->released = 0;
    c->gen = 0;
    c->retain_cap = 0;
    pool->live++;
    return obj;
}

static VALUE
pool_release(VALUE self, VALUE ctx_obj)
{
    pool_t *pool;
    ctx_t *ctx;

    TypedData_Get_Struct(self, pool_t, &pool_data_type, pool);
    TypedData_Get_Struct(ctx_obj, ctx_t, &ctx_data_type, ctx);
    if (pool->pool == NULL) {
        rb_raise(eError, "pool is closed");
    }
    if (ctx->ctx == NULL || ctx->released || ctx->pool != pool->pool) {
        rb_raise(eError, "context does not belong to this pool");
    }
    pbw_pool_release(pool->pool, ctx->ctx);
    ctx->released = 1;
    ctx->gen++;
    pool_live_done(pool);
    return self;
}

static VALUE
pool_idle(VALUE self)
{
    pool_t *pool;

    TypedData_Get_Struct(self, pool_t, &pool_data_type, pool);
    if (pool->pool == NULL) {
        rb_raise(eError, "pool is closed");
    }
    return SIZET2NUM(pbw_pool_idle(pool->pool));
}

static VALUE
pool_close(VALUE self)
{
    pool_t *pool;

    TypedData_Get_Struct(self, pool_t, &pool_data_type, pool);
    if (pool->pool != NULL && !pool->close_pending) {
        if (pool->live > 0) {
            /* Acquired contexts are still out there holding the raw C
             * pointer: defer the free to the last release (see
             * pool_live_done) instead of freeing under them. */
            pool->close_pending = 1;
        } else {
            pbw_pool_free(pool->pool);
            pool->pool = NULL;
        }
    }
    return self;
}

static VALUE
context_s_new(VALUE klass)
{
    ctx_t *ctx;
    VALUE obj = typed_object_alloc(klass, &ctx_data_type, (void **)&ctx);

    ctx->ctx = pbw_ctx_new();
    if (ctx->ctx == NULL) {
        rb_raise(eError, "out of memory");
    }
    ctx->pool = NULL;
    ctx->pool_obj = Qnil;
    ctx->released = 0;
    ctx->gen = 0;
    ctx->retain_cap = 0;
    return obj;
}

/* Release every allocation since the last reset, keeping the buffers.
 * Bumps the generation: outstanding borrows raise on next use. */
static VALUE
context_reset(VALUE self)
{
    ctx_t *ctx = ctx_ptr(self);

    pbw_ctx_reset(ctx->ctx);
    ctx->gen++;
    return self;
}

static VALUE
context_used(VALUE self)
{
    ctx_t *ctx = ctx_ptr(self);

    return SIZET2NUM(pbw_ctx_used(ctx->ctx));
}

static VALUE
context_retain_cap(VALUE self)
{
    ctx_t *ctx = ctx_ptr(self);

    return SIZET2NUM(ctx->retain_cap);
}

static VALUE
context_set_retain_cap(VALUE self, VALUE cap)
{
    ctx_t *ctx = ctx_ptr(self);

    ctx->retain_cap = size_arg(cap, "retain_cap");
    pbw_ctx_set_retain_cap(ctx->ctx, ctx->retain_cap);
    return self;
}

static VALUE
context_released_p(VALUE self)
{
    ctx_t *ctx;

    TypedData_Get_Struct(self, ctx_t, &ctx_data_type, ctx);
    return (ctx->ctx == NULL || ctx->released) ? Qtrue : Qfalse;
}

static VALUE
context_close(VALUE self)
{
    ctx_t *ctx;

    TypedData_Get_Struct(self, ctx_t, &ctx_data_type, ctx);
    if (ctx->ctx != NULL && !ctx->released) {
        if (ctx->pool != NULL) {
            pool_t *pool = NULL;

            pbw_pool_release(ctx->pool, ctx->ctx);
            if (!NIL_P(ctx->pool_obj)) {
                TypedData_Get_Struct(ctx->pool_obj, pool_t,
                                     &pool_data_type, pool);
                pool_live_done(pool);
            }
        } else {
            pbw_ctx_free(ctx->ctx);
        }
        ctx->ctx = NULL;
        ctx->released = 1;
        ctx->gen++;
    }
    return self;
}

/* Decode into the arena: the message borrows the context (read-only, dies
 * with reset). */
static VALUE
context_decode(int argc, VALUE *argv, VALUE self)
{
    ctx_t *ctx = ctx_ptr(self);
    VALUE schema_obj;
    VALUE type_name_val;
    VALUE bytes;
    VALUE opts = Qnil;
    pbw_schema *schema;
    const pbw_descriptor *desc;
    pbw_limits storage;
    const pbw_limits *limits;
    pbw_message *tree = NULL;
    pbw_status status;
    message_t *message;
    VALUE obj;
    VALUE type_obj;

    rb_scan_args(argc, argv, "31", &schema_obj, &type_name_val, &bytes,
                 &opts);
    schema = schema_ptr(schema_obj);
    StringValue(type_name_val);
    desc = pbw_schema_find(schema, StringValueCStr(type_name_val));
    if (desc == NULL || pbw_descriptor_is_enum(desc)) {
        rb_raise(eError, "no message %" PRIsVALUE " in the schema",
                 type_name_val);
    }
    StringValue(bytes);
    parse_limits(opts, &storage, &limits);
    status = pbw_decode_ctx_limits(ctx->ctx, desc, RSTRING_PTR(bytes),
                                   (size_t)RSTRING_LEN(bytes), limits, &tree);
    if (status != PBW_OK) {
        rb_raise(eError, "%" PRIsVALUE ": %s", type_name_val,
                 pbw_strerror(status));
    }
    type_obj = type_for(schema_obj, desc);
    obj = typed_object_alloc(cMessage, &message_data_type,
                             (void **)&message);
    message->kind = MSG_CTX;
    message->type = type_obj;
    message->tree = tree;
    {
        schema_t *own;

        TypedData_Get_Struct(schema_obj, schema_t, &schema_data_type, own);
        message->holder = own->holder;
        holder_ref(own->holder);
    }
    message->parent = Qnil;
    message->owned = 0;
    message->enc_cap = 0;
    message->buffer = Qnil;
    message->data = NULL;
    message->off = 0;
    message->len = 0;
    message->depth = 0;
    message->slices = message->inline_slices;
    message->nslices = 0;
    message->cap = SLICE_INLINE;
    message->ctx_obj = self;
    message->ctx_gen = ctx->gen;
    return obj;
}

/* Encode a message through the context's buffer. */
static VALUE
context_encode(VALUE self, VALUE msg)
{
    ctx_t *ctx = ctx_ptr(self);
    message_t *message;
    pbw_message *tree;
    const uint8_t *out = NULL;
    size_t len = 0;
    pbw_status status;
    VALUE str;

    TypedData_Get_Struct(msg, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(msg)));
    }
    if (message->kind == MSG_WIRE) {
        return rb_str_new((const char *)message->data + message->off,
                          (long)message->len);
    }
    tree = message_read_tree(msg, &message);
    status = pbw_encode_ctx(ctx->ctx, tree, &out, &len);
    if (status != PBW_OK) {
        rb_raise(eError, "%s: %s", type_name(message_type_of(msg)),
                 pbw_strerror(status));
    }
    str = rb_str_new((const char *)out, (long)len);
    return str;
}
static VALUE
message_close(VALUE self)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_BUILDER || message->kind == MSG_CTX ||
        message->kind == MSG_WIRE) {
        if (message->owned && message->tree != NULL) {
            pbw_message_free(message->tree);
        }
        message->tree = NULL;
        holder_release(message->holder);
        message->holder = NULL;
        message->parent = Qnil;
        message->ctx_obj = Qnil;
    }
    if (message->slices != message->inline_slices) {
        free(message->slices);
        message->slices = message->inline_slices;
        message->nslices = 0;
        message->cap = SLICE_INLINE;
    }
    message->buffer = Qnil;
    message->data = NULL;
    message->kind = MSG_CLOSED;
    return self;
}

static VALUE
message_closed_p(VALUE self)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    return message->kind == MSG_CLOSED ? Qtrue : Qfalse;
}

static VALUE
message_inspect(VALUE self)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        return rb_sprintf("#<%" PRIsVALUE " closed>", rb_obj_class(self));
    }
    return rb_sprintf("#<%" PRIsVALUE " %s>", rb_obj_class(self),
                      type_name(message_type_of(self)));
}

/* Message-side twins of the Type object codec: a builder already carries its
 * type, so pbench can compile one handle and use it for both arms. */
static VALUE
message_encode_object(VALUE self, VALUE obj)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    return type_encode_object(message->type, obj);
}

static VALUE
message_decode_object(int argc, VALUE *argv, VALUE self)
{
    message_t *message;

    TypedData_Get_Struct(self, message_t, &message_data_type, message);
    if (message->kind == MSG_CLOSED) {
        rb_raise(eError, "%s: message is closed",
                 type_name(message_type_of(self)));
    }
    return type_decode_object(argc, argv, message->type);
}

/* ------------------------------------------------------------- extension */

void
Init_pbwire_ext(void)
{
    mPbwire = rb_define_module("Pbwire");
    eError = rb_define_class_under(mPbwire, "Error", rb_eStandardError);

    rb_define_const(mPbwire, "ABI_VERSION", INT2NUM(PBW_ABI_VERSION));

    cSchema = rb_define_class_under(mPbwire, "Schema", rb_cObject);
    rb_define_alloc_func(cSchema, schema_alloc);
    rb_define_singleton_method(cSchema, "from_bytes", schema_s_load, -1);
    rb_define_singleton_method(cSchema, "from_file", schema_s_from_file, -1);
    rb_define_method(cSchema, "services", schema_services, 0);
    rb_define_method(cSchema, "service", schema_service, 1);
    rb_define_method(cSchema, "resolve", schema_resolve, 2);
    rb_define_method(cSchema, "message", schema_message, 1);
    rb_define_method(cSchema, "type", schema_type, 1);
    rb_define_method(cSchema, "close", schema_close, 0);
    rb_define_method(cSchema, "release", schema_close, 0);
    rb_define_method(cSchema, "closed?", schema_closed_p, 0);
    rb_define_method(cSchema, "inspect", schema_inspect, 0);
    rb_define_method(cSchema, "to_s", schema_inspect, 0);

    cType = rb_define_class_under(mPbwire, "Type", rb_cObject);
    rb_define_alloc_func(cType, type_alloc);
    rb_define_method(cType, "encode_object", type_encode_object, 1);
    rb_define_method(cType, "decode_object", type_decode_object, -1);

    cPool = rb_define_class_under(mPbwire, "Pool", rb_cObject);
    rb_define_alloc_func(cPool, pool_alloc);
    rb_define_singleton_method(cPool, "new", pool_s_new, -1);
    rb_define_method(cPool, "acquire", pool_acquire, 0);
    rb_define_method(cPool, "release", pool_release, 1);
    rb_define_method(cPool, "idle", pool_idle, 0);
    rb_define_method(cPool, "close", pool_close, 0);

    cContext = rb_define_class_under(mPbwire, "Context", rb_cObject);
    rb_define_alloc_func(cContext, ctx_alloc);
    rb_define_singleton_method(cContext, "new", context_s_new, 0);
    rb_define_method(cContext, "decode", context_decode, -1);
    rb_define_method(cContext, "encode", context_encode, 1);
    rb_define_method(cContext, "reset", context_reset, 0);
    rb_define_method(cContext, "used", context_used, 0);
    rb_define_method(cContext, "retain_cap", context_retain_cap, 0);
    rb_define_method(cContext, "retain_cap=", context_set_retain_cap, 1);
    rb_define_method(cContext, "released?", context_released_p, 0);
    rb_define_method(cContext, "close", context_close, 0);

    cMessage = rb_define_class_under(mPbwire, "Message", rb_cObject);
    rb_define_alloc_func(cMessage, message_alloc);
    rb_define_method(cMessage, "type", message_type, 0);
    rb_define_method(cMessage, "set", message_set, 2);
    rb_define_method(cMessage, "[]=", message_set, 2);
    rb_define_method(cMessage, "get", message_get, 1);
    rb_define_method(cMessage, "[]", message_get, 1);
    rb_define_method(cMessage, "encode", message_encode, 0);
    rb_define_method(cMessage, "decode", message_decode, -1);
    rb_define_method(cMessage, "encode_object", message_encode_object, 1);
    rb_define_method(cMessage, "decode_object", message_decode_object, -1);
    rb_define_method(cMessage, "encoded_size", message_encoded_size, 0);
    rb_define_method(cMessage, "encode_to", message_encode_to, 1);
    rb_define_method(cMessage, "encode_delimited_to",
                     message_encode_delimited_to, 1);
    rb_define_method(cMessage, "encode_sink", message_encode_sink, 0);
    rb_define_method(cMessage, "visit", message_visit, -1);
    rb_define_method(cMessage, "any_pack", message_any_pack, 2);
    rb_define_method(cMessage, "any_type_url", message_any_type_url, 0);
    rb_define_method(cMessage, "any_payload", message_any_payload, 0);
    rb_define_method(cMessage, "timestamp_millis", message_timestamp_millis,
                     0);
    rb_define_method(cMessage, "duration_millis", message_duration_millis,
                     0);
    rb_define_method(cMessage, "timestamp_from_millis",
                     message_timestamp_from_millis, 1);
    rb_define_method(cMessage, "duration_from_millis",
                     message_duration_from_millis, 1);
    rb_define_method(cMessage, "fieldmask_paths", message_fieldmask_paths,
                     0);
    rb_define_method(cMessage, "to_json", message_to_json, 0);
    rb_define_method(cMessage, "to_text", message_to_text, -1);
    rb_define_method(cMessage, "from_json", message_from_json, -1);
    rb_define_method(cMessage, "to_builder", message_to_builder, 0);
    rb_define_method(cMessage, "from_text", message_from_text, -1);
    rb_define_method(cMessage, "encode_deterministic", message_encode_deterministic, 0);
    rb_define_method(cMessage, "encode_delimited", message_encode_delimited, 0);
    rb_define_method(cMessage, "decode_delimited", message_decode_delimited,
                       -1);
    rb_define_method(cMessage, "close", message_close, 0);
    rb_define_method(cMessage, "release", message_close, 0);
    rb_define_method(cMessage, "closed?", message_closed_p, 0);
    rb_define_method(cMessage, "inspect", message_inspect, 0);
    rb_define_method(cMessage, "to_s", message_inspect, 0);
}
