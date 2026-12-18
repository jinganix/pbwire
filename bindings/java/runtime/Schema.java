import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * A loaded {@code FileDescriptorSet}: the runtime schema every MessageType comes
 * from. No generated code, no protoc plugin, no native library -- the parser
 * in {@code Proto} reads the bytes protoc emitted, and {@code GenericCodec}
 * owns the wire format.
 *
 * <p>Closing the schema marks it unusable; messages and types created from it
 * must not be used afterwards (they throw {@link IllegalStateException}).
 */
public final class Schema implements AutoCloseable {
    private final GenericCodec.Schema schema;
    /* Volatile: a schema is shared between threads, so a close() on one
     * thread must become visible to checkOpen() on the others. */
    private volatile boolean closed;

    private Schema(GenericCodec.Schema schema) {
        this.schema = schema;
    }

    /** Loads a descriptor set written by {@code protoc --descriptor_set_out}. */
    public static Schema fromFile(String path) {
        try {
            return fromBytes(Files.readAllBytes(Path.of(path)));
        } catch (IOException e) {
            throw new UncheckedIOException(path, e);
        }
    }

    /**
     * Loads descriptor-set bytes; use {@code --include_imports} so every type resolves.
     * Capped at 1 MiB by default, like the C core; an explicit
     * {@code new Limits(0, 0)} stays uncapped for trusted input.
     */
    public static Schema fromBytes(byte[] descriptorSet) {
        return fromBytes(descriptorSet, Limits.schemaDefaults());
    }

    /**
     * Bounded descriptor load: rejects oversized inputs up front. A null limit
     * behaves like the plain load (1 MiB cap).
     */
    public static Schema fromBytes(byte[] descriptorSet, Limits lim) {
        try {
            return new Schema(GenericCodec.Schema.load(descriptorSet, lim));
        } catch (IllegalArgumentException e) {
            throw new PbwireException("descriptor set: " + e.getMessage(), 1);
        } catch (PbwireException e) {
            throw new PbwireException("descriptor set: " + e.getMessage(), e.status());
        }
    }

    /** Loads a descriptor set with explicit bounds. */
    public static Schema fromFile(String path, Limits lim) {
        try {
            return fromBytes(Files.readAllBytes(Path.of(path)), lim);
        } catch (IOException e) {
            throw new UncheckedIOException(path, e);
        }
    }

    /**
     * Builds a schema from generated message classes: no descriptor set file.
     * Each class (or its OrBuilder interface) resolves to its generated Meta
     * table, so the dynamic Message API runs on the same facts the typed codec
     * uses; sub-messages follow Meta links, so callers pass only the roots.
     */
    public static Schema fromClasses(Class<?>... classes) {
        if (classes == null || classes.length == 0) {
            throw new PbwireException("fromClasses needs at least one message class");
        }
        java.util.List<Meta<?, ?>> metas = new java.util.ArrayList<>(classes.length);
        for (Class<?> c : classes) {
            if (c == null) {
                throw new PbwireException("fromClasses got a null class");
            }
            try {
                // .class literals do not run static initializers, but the
                // generated register calls live there: force them first.
                Class.forName(c.getName(), true, c.getClassLoader());
            } catch (ClassNotFoundException e) {
                throw new PbwireException("no such class: " + c.getName());
            } catch (ExceptionInInitializerError e) {
                throw new PbwireException("codec init failed for " + c.getName());
            }
            try {
                metas.add(PbCodec.metaOf(c));
            } catch (IllegalArgumentException e) {
                throw new PbwireException("no codec registered for " + c.getName());
            }
        }
        return new Schema(GenericCodec.Schema.fromMetas(metas));
    }

    /** Looks up a service by its fully qualified name, e.g. {@code "pbwire.test.Search"}. */
    public ServiceType service(String fullName) {
        checkOpen();
        try {
            return new ServiceType(this, schema.service(fullName));
        } catch (IllegalArgumentException e) {
            throw new PbwireException("no such service: " + fullName);
        }
    }

    /** Looks up a message by its fully qualified name, e.g. {@code "pbwire.test.Sample"}. */
    public MessageType message(String fullName) {
        checkOpen();
        try {
            return new MessageType(this, schema.message(fullName));
        } catch (IllegalArgumentException e) {
            throw new PbwireException("no such message type: " + fullName);
        }
    }

    void checkOpen() {
        if (closed) {
            throw new IllegalStateException("schema is closed");
        }
    }

    @Override
    public void close() {
        closed = true;
    }
}
