/*
 * The Kotlin binding: the Java binding's pure-Java codec
 * (bindings/java/runtime, no JNI and no native library) plus the DSL sugar
 * official Kotlin support also is -- protoc --kotlin_out generates Kotlin
 * over protobuf-java, not a second runtime. So Kotlin adds no wire code and
 * no second schema path: a FileDescriptorSet is loaded at run time and the
 * Java codec owns the bytes.
 *
 * Kotlin cannot import from Java's default package, but code in the default
 * package can use it directly, which is why this file declares no package.
 */

/** Loads a descriptor set written by `protoc --descriptor_set_out`. */
fun schema(path: String): Schema = Schema.fromFile(path)

/** Loads descriptor-set bytes; use `--include_imports` so every type resolves. */
fun schema(bytes: ByteArray): Schema = Schema.fromBytes(bytes)

/** A new message, then [block] against it. If [block] throws, the half-built
 *  root is closed before the exception propagates, so a reference captured
 *  inside the block cannot be used afterwards. */
inline fun MessageType.build(block: Message.() -> Unit): Message {
    val msg = newMessage()
    try {
        msg.block()
    } catch (t: Throwable) {
        try {
            msg.close()
        } catch (c: Throwable) {
            if (c !== t) t.addSuppressed(c)
        }
        throw t
    }
    return msg
}

/** Decodes wire bytes; unknown fields are preserved and re-encoded. */
fun MessageType.parse(wire: ByteArray): Message = decode(wire)

/** A nested message as the receiver, e.g. `message("inner") { set("name", "kid") }`.
 *  If [block] throws on a singular field, the half-filled child is cleared so
 *  a caller catching the exception inside the parent does not encode a
 *  partial child. A repeated field has no remove-last operation in the Java
 *  API, so its appended partial child cannot be rolled back here and stays. */
inline fun Message.message(name: String, block: Message.() -> Unit): Message {
    val child = newMessage(name)
    try {
        child.block()
    } catch (t: Throwable) {
        try {
            try {
                getList(name) // repeated: no remove-last in the Java API
            } catch (e: PbwireException) {
                clear(name)
            }
        } catch (c: Throwable) {
            if (c !== t) t.addSuppressed(c)
        }
        throw t
    }
    return child
}
