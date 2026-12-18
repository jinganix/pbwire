;; Self-check against the pinned protoc bytes: build structtest.Scalars3
;; from bindings/c/tests/data/matrix3.txt, encode, compare with matrix3.bin
;; (the same oracle the C binding uses), then decode it back and check the
;; values. Plus the edge payload (tests/data/edge.bin) the host bindings
;; share: NUL bytes, non-ASCII text, a negative enum, empty elements, oneof.
(ns pbwire.test-pbwire
  (:require [clojure.test :refer [deftest is run-tests]]
            [clojure.java.io :as io]
            [pbwire.core :as pb])
  (:import (java.nio.file Files)
           (java.util Arrays)))

(def matrix3-fill
  {:i32 Integer/MIN_VALUE
   :i64 Long/MAX_VALUE
   :u32 0xffffffff
   :u64 -1 ;; u64::MAX bits
   :s32 Integer/MIN_VALUE
   :s64 Long/MIN_VALUE
   :fx32 0xdeadbeef
   :fx64 72623859790382856
   :sfx32 Integer/MIN_VALUE
   :sfx64 Long/MIN_VALUE
   :f32 Double/POSITIVE_INFINITY
   :f64 -123456.789
   :flag true
   :str "hello"
   :color 2
   :opt_i32 -7
   :opt_str "opt"
   :nums [1 -5 300]
   :tags ["a" "bb"]
   :inners [{:name "x" :value 1} {:name "y" :value -2}]
   :flags [true false true]
   :inner {:name "kid" :value 42}})

(defn- slurp-bytes [path]
  (Files/readAllBytes (.toPath (io/file path))))

(defn- bytes= [^bytes a ^bytes b]
  (Arrays/equals a b))

(deftest matrix3-round-trip
  (let [desc (or (System/getenv "PBWIRE_MATRIX3_DESC")
                 "../c/tests/data/matrix3.desc")
        dir (.getParent (io/file desc))
        oracle (slurp-bytes (str dir "/matrix3.bin"))
        schema (pb/load-schema desc)
        ty (pb/message-type schema "structtest.Scalars3")
        inner-ty (pb/message-type schema "structtest.Inner3")]
    (try
      (is (bytes= oracle (pb/encode ty matrix3-fill))
          "encoded bytes differ from protoc")
      (let [back (pb/decode ty oracle)]
        (is (= Integer/MIN_VALUE (:i32 back)))
        (is (= true (:flag back)))
        (is (= "hello" (:str back)))
        (is (= -123456.789 (:f64 back)))
        (is (= 2 (:color back)))
        (is (contains? back :opt_str))
        (is (= [1 -5 300] (:nums back)))
        (is (= ["a" "bb"] (:tags back)))
        (is (= [true false true] (:flags back)))
        (is (= "kid" (get-in back [:inner :name])))
        (is (= 2 (count (:inners back))))
        (is (bytes= oracle (pb/encode ty back))
            "decode -> encode is not byte-exact"))
      ;; A field the schema does not declare (99, varint 7) has no name,
      ;; so it decodes to nothing -- and an unknown map key is refused.
      (let [unknown (byte-array [(unchecked-byte 0x98) 0x06 0x07])]
        (is (= {} (pb/decode inner-ty unknown)))
        (is (thrown? Exception (pb/encode inner-ty {:nope 1}))))
      ;; Bad input is an error, not a crash.
      (is (thrown? Exception (pb/decode ty (byte-array [(unchecked-byte 0x80)])))
          "truncated tag accepted")
      (is (thrown? Exception (pb/message-type schema "structtest.Nope"))
          "unknown message accepted")
      (finally (pb/close! schema)))))

(deftest concurrent-encode
  ;; 4 workers x 2000 iters over one shared MessageType, three phases per
  ;; worker: (a) independent-map encode == want bytes, (b) SHARED read-only
  ;; map concurrent encode == want bytes (the map IS the shared message here:
  ;; pb/encode builds a fresh tree per call, so the shared input map is the
  ;; exact analogue of the shared read-only message), (c) fresh-target decode
  ;; of want with field checks, NOT re-encode. Only the type, the shared map
  ;; and the want bytes cross threads. Timing prints only, never asserted;
  ;; failures name the worker and the phase.
  (let [desc (or (System/getenv "PBWIRE_MATRIX3_DESC")
                 "../c/tests/data/matrix3.desc")
        dir (.getParent (io/file desc))
        oracle (slurp-bytes (str dir "/matrix3.bin"))
        schema (pb/load-schema desc)
        ty (pb/message-type schema "structtest.Scalars3")]
    (try
      ;; Serial oracle pin: must hold before any worker starts.
      (is (bytes= oracle (pb/encode ty matrix3-fill))
          "serial encode equals the protoc oracle")
      (let [want (pb/encode ty matrix3-fill)
            serial-iters 2000
            t0 (System/nanoTime)]
        (dotimes [_ serial-iters] (pb/encode ty matrix3-fill))
        (let [serial-secs (/ (- (System/nanoTime) t0) 1e9)
              start (System/nanoTime)
              futs (doall
                      (for [worker (range 4)]
                        (future
                          (let [problems (java.util.ArrayList.)]
                            (dotimes [_ 2000]
                              ;; (a) independent-map encode == want bytes.
                              (try
                                (when-not (bytes= want (pb/encode ty (into {} matrix3-fill)))
                                  (.add problems (str "worker " worker
                                                      ": phase (a) independent-encode != want bytes")))
                                (catch Throwable t
                                  (.add problems (str "worker " worker ": phase (a) threw "
                                                      (.getSimpleName (class t))))))
                              ;; (b) SHARED read-only map concurrent encode == want bytes.
                              (try
                                (when-not (bytes= want (pb/encode ty matrix3-fill))
                                  (.add problems (str "worker " worker
                                                      ": phase (b) shared-read-only-encode != want bytes")))
                                (catch Throwable t
                                  (.add problems (str "worker " worker ": phase (b) threw "
                                                      (.getSimpleName (class t))))))
                              ;; (c) fresh-target decode with field checks.
                              (try
                                (let [back (pb/decode ty want)]
                                  (when-not (and (= Integer/MIN_VALUE (:i32 back))
                                                 (= true (:flag back))
                                                 (= "hello" (:str back))
                                                 (= -123456.789 (:f64 back))
                                                 (= 2 (:color back))
                                                 (= [1 -5 300] (:nums back))
                                                 (= ["a" "bb"] (:tags back))
                                                 (= "kid" (get-in back [:inner :name])))
                                    (.add problems (str "worker " worker
                                                        ": phase (c) fresh-decode field mismatch"))))
                                (catch Throwable t
                                  (.add problems (str "worker " worker ": phase (c) threw "
                                                      (.getSimpleName (class t)))))))
                            (vec problems)))))
              problems (vec (mapcat deref futs))
              parallel-secs (/ (- (System/nanoTime) start) 1e9)
              total (* 4 2000 3)]
          (is (empty? problems)
              (str "4 threads share one type: " (pr-str (take 8 problems))))
          (println (format "OK   threads: serial %d encodes in %.3f s (%.0f/s), 4-thread %d phase ops in %.3f s (%.0f/s)"
                           serial-iters (double serial-secs) (/ serial-iters serial-secs)
                           total (double parallel-secs) (/ total parallel-secs)))))
      (finally (pb/close! schema)))))

(deftest edge-payload
  (let [root "../.."
        oracle (slurp-bytes (str root "/tests/data/edge.bin"))
        schema (pb/load-schema (str root "/tests/data/edge.desc"))
        ty (pb/message-type schema "edge.Edge")]
    (try
      (let [back (pb/decode ty oracle)]
        (is (bytes= (byte-array [0 1 (unchecked-byte 0xff)]) (:raw back)))
        (is (= "héllo ☃" (:text back)))
        (is (= -3 (:sign back)))
        (is (= ["a" "" "b"] (:tags back)))
        (is (= -1 (get-in back [:inner :n])))
        (is (contains? back :maybe))
        (is (contains? back :pick_str))
        (is (not (contains? back :pick_num)) "oneof keeps only the last member")
        (is (bytes= oracle (pb/encode ty back))
            "edge decode -> encode is not byte-exact"))
      ;; A default message is zero bytes both ways.
      (is (zero? (count (pb/encode ty {}))))
      (let [empty (pb/decode ty (byte-array 0))]
        (is (= {} empty))
        (is (not (contains? empty :text))))
      ;; A wrong value kind is refused, not written.
      (is (thrown? Exception (pb/encode ty {:pick_num "not a number"})))
      (is (thrown? Exception (pb/encode ty {:text {:nested "map"}})))
      (finally (pb/close! schema)))))

(deftest wire-edge-semantics
  ;; T7-style typed decode edges (bindings/java/tests/TestGenerated.java)
  ;; on the map API: a repeated singular scalar keeps the last value,
  ;; repeated singular sub-messages merge, packed and unpacked forms both
  ;; decode on repeated numerics, a packed run for a singular field is
  ;; skipped, and malformed/truncated/over-deep inputs fail loudly.
  ;; The map holds only schema fields, so a map round-trip drops unknown
  ;; fields -- the typed-model behavior T7 pins for Java.
  (let [desc (or (System/getenv "PBWIRE_MATRIX3_DESC")
                 "../c/tests/data/matrix3.desc")
        schema (pb/load-schema desc)
        ty (pb/message-type schema "structtest.Scalars3")
        inner-ty (pb/message-type schema "structtest.Inner3")
        wire (fn [& xs] (byte-array (map unchecked-byte xs)))]
    (try
      (is (= 7 (:i32 (pb/decode ty (wire 0x08 0x05 0x08 0x07))))
          "singular last wins")
      (let [a (pb/encode inner-ty {:name "a"})
            b (pb/encode inner-ty {:value 9})
            merged (byte-array (concat [0x82 0x01 (count a)] (seq a)
                                         [0x82 0x01 (count b)] (seq b)))]
        (is (= {:name "a" :value 9} (:inner (pb/decode ty merged)))
            "singular message merges"))
      (is (= [1 2 3]
             (:nums (pb/decode ty (wire 0x8A 0x01 0x03 0x01 0x02 0x03))))
          "packed repeated decodes")
      (is (= [1 2]
             (:nums (pb/decode ty (wire 0x88 0x01 0x01 0x88 0x01 0x02))))
          "unpacked repeated decodes")
      (is (not (contains? (pb/decode ty (wire 0x0A 0x01 0x05)) :i32))
          "packed-for-singular skipped")
      (let [with-unknown (wire 0x08 0x01 0xF8 0x03 0x2A)
            back (pb/decode ty with-unknown)]
        (is (= 1 (:i32 back)))
        (is (bytes= (wire 0x08 0x01) (pb/encode ty back))
            "map re-encode drops unknown fields"))
      (is (= -1 (:u64 (pb/decode ty (pb/encode ty {:u64 -1}))))
          "uint64 full bits round-trip")
      (doseq [bad [(wire 0x00)
                   (wire 0x72)
                   (wire 0x3D 0x01 0x02)
                   (wire 0x72 0x05 0x61)
                   (byte-array (repeat 300 (unchecked-byte 0x0B)))]]
        (is (thrown? Exception (pb/decode ty bad)) "bad wire is loud"))
      (finally (pb/close! schema)))))

(deftest field-kind-dispatch
  ;; Dispatch follows the field kind: an integer literal is a valid
  ;; float/double value, a fractional literal is not an integer, and a
  ;; BigInteger past 64 bits is refused instead of silently truncated
  ;; by (long v) (2^65 used to encode as 2, 2^40 into an i32 as 0).
  (let [schema (pb/load-schema (or (System/getenv "PBWIRE_MATRIX3_DESC")
                                   "../c/tests/data/matrix3.desc"))
        ty (pb/message-type schema "structtest.Scalars3")]
    (try
      (is (= 1.0 (:f64 (pb/decode ty (pb/encode ty {:f64 1}))))"integer literal for a double field")
      (is (= 2.0 (:f32 (pb/decode ty (pb/encode ty {:f32 2}))))"integer literal for a float field")
      (is (= 1.5 (:f64 (pb/decode ty (pb/encode ty {:f64 3/2}))))"ratio for a double field")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {:i32 1.5}))"fraction for an integer field")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {:flag 1}))"integer for a bool field")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {:i64 (* (bigint 4611686018427387904) 8)}))"2^65 is out of range")
      (is (= -1 (:u64 (pb/decode ty (pb/encode ty {:u64 -1}))))"raw-bits -1 for u64 still fits")
      (finally (pb/close! schema)))))

(deftest schema-order-fill
  ;; fill! walks schema order (like the generated fill-!): the oneof
  ;; winner and a duplicated keyword/string key must not depend on the
  ;; map's iteration order. The later schema field wins the oneof.
  (let [schema (pb/load-schema "../../tests/data/edge.desc")
        ty (pb/message-type schema "edge.Edge")]
    (try
      (is (= {:pick_str "x"}
             (pb/decode ty (pb/encode ty (array-map :pick_num 5 :pick_str "x"))))
            "array-map num-then-str: later schema member wins")
      (is (= {:pick_str "x"}
             (pb/decode ty (pb/encode ty (array-map :pick_str "x" :pick_num 5))))
            "array-map str-then-num: same winner")
      (is (= {:pick_str "x"}
             (pb/decode ty (pb/encode ty (hash-map :pick_num 5 :pick_str "x"
                                                   :raw nil :text nil :sign nil
                                                   :tags nil :blobs nil
                                                   :maybe nil :inner nil
                                                   :pick_inner nil))))
            "hash-map (>8 entries): same winner despite hash iteration order")
      (is (= {:pick_num 5} (pb/decode ty (pb/encode ty {"pick_num" 5})))
          "string keys still work")
      (is (= {:pick_num 3}
             (pb/decode ty (pb/encode ty {:pick_num 3 "pick_num" 9})))
          "keyword spelling wins over the string spelling")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {1 2}))
          "non-Named key is an ex-info, not a ClassCastException")
      (finally (pb/close! schema)))))

(deftest key-and-range-validation
  ;; Keys the fill cannot look up (symbols, namespaced keywords) are
  ;; refused instead of silently dropped, a non-map message is refused
  ;; instead of encoding as empty or throwing ClassCastException, a nil
  ;; keyword entry falls through to the string spelling, and 32-bit
  ;; kinds refuse values outside the raw 32-bit range instead of
  ;; wrapping (2^32 into a u32 used to encode as 0).
  (let [schema (pb/load-schema (or (System/getenv "PBWIRE_MATRIX3_DESC")
                                   "../c/tests/data/matrix3.desc"))
        ty (pb/message-type schema "structtest.Scalars3")]
    (try
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {'i32 7}))
          "symbol key is refused, not silently dropped")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {:foo/i32 7}))
          "namespaced keyword is refused, not silently dropped")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty nil))
          "nil message is refused")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty "hello"))
          "string message is an ex-info, not a ClassCastException")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty [1 2]))
          "vector message is an ex-info, not a ClassCastException")
      (is (= 7 (:i32 (pb/decode ty (pb/encode ty {:i32 nil "i32" 7}))))
          "nil keyword entry falls through to the string spelling")
      (is (= 7 (:i32 (pb/decode ty (pb/encode ty (into (sorted-map) {"i32" 7})))))"sorted-map with string keys encodes (tree comparator cannot compare across key types)")
      (is (= "x" (:str (pb/decode ty (pb/encode ty (into (sorted-map) {:i32 7 :str "x"})))))
          "sorted-map with keyword keys encodes")
      (is (= "x" (get-in (pb/decode ty (pb/encode ty {:inner (into (sorted-map) {"name" "x"})})) [:inner :name]))
          "nested sorted-map encodes")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {:i32 4294967296}))
          "2^32 into an i32 is refused instead of wrapping to 0")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {:u32 4294967296}))
          "2^32 into a u32 is refused instead of wrapping to 0")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode ty {:fx32 4294967296}))
          "2^32 into an fx32 is refused")
      (is (= 4294967295 (:u32 (pb/decode ty (pb/encode ty {:u32 -1}))))
          "raw-bits -1 for a u32 still reads back zero-extended")
      (is (= 1099511627776 (:i64 (pb/decode ty (pb/encode ty {:i64 1099511627776}))))
          "2^40 still fits an i64")
      (finally (pb/close! schema)))))

(deftest deep-nesting-capped
  ;; A deeply nested map for a recursive type is refused with an ex-info
  ;; at PBW_MAX_DEPTH, not a StackOverflowError that escapes
  ;; `catch Exception` in host code (5000 levels did exactly that).
  (let [schema (pb/load-schema "../java/tests/data/svc.desc")
        node (pb/message-type schema "pbwire.test.Node")
        deep (fn [n] (loop [i (long n) m {:v 0}]
                       (if (zero? i) m (recur (dec i) {:v i :next m}))))]
    (try
      (is (some? (pb/encode node (deep 50))) "50 levels still encode")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode node (deep 500)))
          "500 levels refused as ExceptionInfo")
      (is (thrown? clojure.lang.ExceptionInfo (pb/encode node (deep 5000)))
          "5000 levels refused as ExceptionInfo, not StackOverflowError")
      (finally (pb/close! schema)))))

(defn -main [& args]
  (let [{:keys [fail error]} (run-tests 'pbwire.test-pbwire)]
    (System/exit (if (zero? (+ fail error)) 0 1))))
