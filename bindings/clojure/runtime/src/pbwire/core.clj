;; The Clojure binding: plain interop over the Java binding's runtime
;; (bindings/java/runtime, a pure-Java codec with no JNI and no native
;; library). Clojure adds only idiomatic persistent maps in and out plus thin
;; encode/decode fns -- exactly how Kotlin reuses the same runtime. There is
;; no second codec and no second schema path: a FileDescriptorSet is loaded
;; at run time and the Java codec owns the bytes.
;;
;; Maps use keywords or strings for field names (both work, they are looked
;; up by (name k)). Singular integers are longs (uint64 above Long/MAX_VALUE
;; reads as the same raw bits, i.e. negative), floats and doubles are
;; doubles, bytes fields are byte arrays, nested messages are maps, and
;; repeated fields are sequentials. Absent fields are absent from decoded
;; maps; encoding skips nil values.
(ns pbwire.core)

(import 'Schema 'Message 'MessageType)

;; Field enumeration: MessageType keeps its definition in the
;; package-private `def` slot (see MessageType.java), so one reflective read
;; per type exposes the public GenericCodec$MessageDef field table. Cached
;; per type; a schema is read-only after load, so the cache never goes stale.
(defonce ^:private ^java.lang.reflect.Field def-slot
  (doto (.getDeclaredField MessageType "def") (.setAccessible true)))

;; Weak keys: the cache must not keep a dropped schema's field tables alive,
;; and keying on the MessageDef (not the type name) keeps two schemas that
;; share a type name from reading each other's table.
;; Hinted as java.util.Map so the per-call cache probe on the timed path
;; compiles to a direct interface call: an unhinted var compiles to
;; reflection (~3 us a probe here), which once dominated every encode and
;; every nested-message fill/decode of this binding.
(defonce ^:private ^java.util.Map field-cache
  (java.util.Collections/synchronizedMap (java.util.WeakHashMap.)))

(defn- type-info
  "Cached {:defs :by-name} for a MessageType: the field table in schema
   order plus a name -> field map, so filling a message never rebuilds it."
  [^MessageType t]
  (let [d (.get def-slot t)]
    (or (.get field-cache d)
        (let [defs (mapv (fn [f] {:name (.-fieldName f)
                                  :kw (keyword (.-fieldName f))
                                  :kind (.-kind f)
                                  :repeated (.-repeated f)})
                         (.-fields d))
              info {:defs defs
                      :by-name (into {} (map (juxt :name identity) defs))}]
          (.put field-cache d info)
          info))))

(defn load-schema
  "Loads a descriptor set written by `protoc --descriptor_set_out`."
  [path]
  (Schema/fromFile path))

(defn load-schema-bytes
  "Loads descriptor-set bytes; use `--include_imports` so every type resolves."
  [^bytes blob]
  (Schema/fromBytes blob))

(defn message-type
  "Looks up a message by fully qualified name, e.g. \"structtest.Scalars3\"."
  [schema full-name]
  (.message schema full-name))

(defn close!
  "Closes a schema or a message root; child views need no closing."
  [x]
  (.close ^java.lang.AutoCloseable x))

(declare ^:private fill!)

;; Storage kinds (GenericCodec.Field.kind): ints/enum are 0-5,7-9,11,12;
;; bool 6, float 10, double 13, string 14, bytes 15, message 16, group 17.
;; Dispatch on the field kind, not the Clojure value type: {:f64 1} must
;; encode, and {:i32 1.5} must fail naming the field, not the reverse.
(defonce ^:private max-depth 100) ;; Wire.MAX_DEPTH / PBW_MAX_DEPTH

(defn- bad-value! [what nm v]
  (throw (ex-info (str "field " nm " " what) {:field nm :value v})))

;; nm stays a ^String-hinted param and lv a primitive long local: an
;; unhinted name or a boxed long makes .set resolve reflectively
;; (~1 us/call, paid per element) instead of compiling direct.
(defn- set-scalar!
  [^Message msg ^String nm kind v]
  (cond
    (#{10 13} kind) (if (number? v)
                     (.set msg nm (double v))
                     (bad-value! "needs a number" nm v))
    (= 6 kind) (if (instance? Boolean v)
                 (.set msg nm (boolean v))
                 (bad-value! "needs a boolean" nm v))
    (= 14 kind) (if (string? v)
                  (.set msg nm ^String v)
                  (bad-value! "needs a string" nm v))
    (= 15 kind) (if (bytes? v)
                  (.set msg nm ^bytes v)
                  (bad-value! "needs bytes" nm v))
    (#{16 17} kind) (bad-value! "needs a map" nm v)
    :else (if (integer? v)
            (let [^long lv (try (long v)
                                (catch IllegalArgumentException _
                                  (bad-value! "integer out of 64-bit range" nm v)))]
              (when (not= lv v) ;; a truncating (long v) must not pass either
                (bad-value! "integer out of 64-bit range" nm v))
              ;; 32-bit kinds (0-2, 7-9 here; bool/float/double/string/
              ;; bytes/message were dispatched above) take raw 32-bit
              ;; patterns only: -1 and 0xffffffff both pass (decoded
              ;; u32/fx32 read zero-extended and Java narrows), but 2^32
              ;; must not wrap to 0 silently.
              (when (and (or (<= kind 2) (<= 7 kind 9))
                         (not (<= -2147483648 lv 4294967295)))
                (bad-value! "integer out of 32-bit range" nm v))
              (.set msg nm lv))
            (bad-value! "needs an integer" nm v))))

(defn- set-one!
  "Sets one field value: a map becomes a nested message, anything else a scalar."
  [^Message msg ^String nm kind v depth]
  (if (map? v)
    (if (#{16 17} kind)
      (fill! (.newMessage msg nm) v (inc depth))
      (bad-value! "needs a scalar value, not a map" nm v))
    (set-scalar! msg nm kind v)))

(defn- fill!
  "Fills a message from a map in schema order, so encoding is canonical
   and oneof resolution does not depend on map iteration order."
  ([^Message msg m] (fill! msg m 0))
  ([^Message msg m depth]
   (when-not (map? m)
     (throw (ex-info (str "message must be a map: " m) {:value m})))
   (when (> depth max-depth)
     (throw (ex-info (str "message nesting exceeds " max-depth)
                     {:depth depth})))
   (let [t (.type msg)
         {:keys [defs by-name]} (type-info t)]
     (doseq [k (keys m)]
       ;; Only the two spellings the fill below looks up: an unqualified
       ;; keyword or a string. A namespaced keyword or a symbol passed
       ;; (name k) validation but was never found, silently dropping
       ;; the field -- refuse it instead.
       (when-not (or (string? k)
                     (and (keyword? k) (nil? (namespace k))))
         (throw (ex-info (str "field key must be an unqualified keyword or string: " k)
                         {:field k})))
       (let [nm (name k)]
         (when-not (contains? by-name nm)
           (throw (ex-info (str "no such field: " nm " in " (.name t))
                           {:field nm})))))
     ;; A sorted map's comparator cannot compare a keyword against a
     ;; string, so the cross-spelling finds below throw ClassCastException
     ;; on tree maps: normalize those once, keyed by field name.
     (let [tree? (instance? clojure.lang.PersistentTreeMap m)
           normalized (when tree?
                        (reduce-kv (fn [acc k v]
                                     (let [nm (name k)]
                                       (cond (keyword? k) (if (some? v)
                                                            (assoc acc nm v)
                                                            acc)
                                             (contains? acc nm) acc
                                             :else (assoc acc nm v))))
                                   {} m))]
       (doseq [{:keys [name kw kind repeated]} defs]
         ;; Keyword key wins over the string spelling when both are present
         ;; with values; a nil keyword entry falls through to the string.
         (let [v (if tree?
                   (get normalized name)
                   (let [e (find m kw)]
                     (if (and e (some? (val e)))
                       (val e)
                       (when-let [e2 (find m name)] (val e2)))))]
           (when (some? v)
             (if (sequential? v)
               (if repeated
                 (doseq [item v] (set-one! msg name kind item depth))
                 (throw (ex-info (str "field " name " is not repeated")
                                 {:field name})))
               (set-one! msg name kind v depth))))))
     msg)))

(declare ^:private ->clj)

(defn- ->clj
  "A message view as a persistent map: only present fields.
   A singular field reads null exactly when absent, so one `get` is both
   the presence test and the read."
  [^Message msg]
  (let [t (.type msg)]
    (into {}
          (keep (fn [{nm :name :keys [repeated]}]
                  (if repeated
                    (let [items (.getList msg ^String nm)]
                      (when (seq items)
                        [(keyword nm) (mapv #(if (instance? Message %)
                                               (->clj ^Message %)
                                               %)
                                            items)]))
                    (let [v (.get msg ^String nm)]
                      (when (some? v)
                        [(keyword nm) (if (instance? Message v)
                                        (->clj ^Message v)
                                        v)]))))
                (:defs (type-info t))))))

(defn encode
  "Encodes a map to wire bytes. Unknown map keys are an error, not silence."
  [^MessageType t m]
  (let [msg (.newMessage t)]
    (try
      (fill! msg m)
      (.encode msg)
      (finally (close! msg)))))

(defn decode
  "Decodes wire bytes to a persistent map. Unknown fields have no schema
   names so they do not appear in the map, and re-encoding the map drops
   them (use decode-message for the mutable view that keeps them); a
   truncated or malformed payload throws."
  [^MessageType t ^bytes wire]
  (let [msg (.decode t wire)]
    (try
      (->clj msg)
      (finally (close! msg)))))

(defn to-json
  "Protobuf JSON mapping text of a message (mutable Message)."
  [^Message msg]
  (.toJson msg))

(defn from-json
  "Parses JSON mapping text into a persistent map. Unknown field names throw
   unless `ignore-unknown?` is true; `limits` is nil or a Java Limits."
  ([t text] (from-json t text false nil))
  ([^MessageType t ^String text ignore-unknown? limits]
   (let [msg (.parseJson t text (boolean ignore-unknown?) ^Limits limits)]
     (try (->clj msg) (finally (close! msg))))))

(defn to-text
  "Protobuf text format; unknown fields print as numeric lines unless
   `print-unknown?` is false."
  ([^Message msg] (.toText msg true))
  ([^Message msg print-unknown?] (.toText msg (boolean print-unknown?))))

(defn from-text
  "Parses text format into a persistent map; `limits` is nil or a Limits."
  ([t text] (from-text t text nil))
  ([^MessageType t ^String text limits]
   (let [msg (.parseText t text ^Limits limits)]
     (try (->clj msg) (finally (close! msg))))))

(defn encode-deterministic
  "Wire bytes with map entries sorted by key, so equal messages encode to
   equal bytes regardless of insertion order."
  [^Message msg]
  (.encodeDeterministic msg))

(defn encode-delimited
  "One length-delimited frame (varint length + message)."
  [^Message msg]
  (.encodeDelimited msg))

(defn- map->message
  "A mutable Message of `t` holding `m`: one wire round trip through the
   fast path, so printing a map costs no second representation."
  [^MessageType t m]
  (.decode t (encode t m)))

(defn json-of-map
  "JSON mapping text for a map of this type."
  [^MessageType t m]
  (let [msg (map->message t m)]
    (try (.toJson msg)
         (finally (close! msg)))))

(defn text-of-map
  "Text format for a map of this type; unknown fields print unless
   `print-unknown?` is false."
  ([t m] (text-of-map t m true))
  ([^MessageType t m print-unknown?]
   (let [msg (map->message t m)]
     (try (.toText msg (boolean print-unknown?)) (finally (close! msg))))))

(defn new-message
  "A new mutable message of this type; close it when done. Fill once with fill-message!, then encode-message reuses it without a map walk."
  [t]
  (.newMessage ^MessageType t))

(defn fill-message!
  "Fills a mutable message from a map (schema order, canonical bytes). For hot loops: fill once, encode-message many times."
  [msg m]
  (fill! msg m))

(defn encode-message
  "Encodes an already-filled mutable message. No map walk."
  [msg]
  (.encode ^Message msg))

(defn decode-message
  "Decodes wire bytes to a mutable message. No map materialization. Close it when done."
  [t wire]
  (.decode ^MessageType t ^bytes wire))
