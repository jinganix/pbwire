;; Generated-conformance check for the Clojure binding: build matrix3.proto's
;; Scalars3 as a map, encode, require the protoc reference bytes
;; (matrix3.bin), then decode those bytes back and check every field.
;; The schema travels embedded in tests/gen/matrix3.clj.
;;
;;   java -cp <jars>:../../java/out/classes:../runtime/src:tests:tests/gen \
;;     clojure.main -m generated-test [matrix3.bin]
(ns generated-test
  (:require [clojure.java.io :as io]
            [maptest :as mt]
            [matrix3 :as m]
            [matrix3-meta :as mm])
  (:import (java.nio.file Files)
           (java.util Arrays)))

(def checks (atom 0))

(defn check [ok what]
  (swap! checks inc)
  (assert ok what))

(def payload
  {:i32 Integer/MIN_VALUE
   :i64 Long/MAX_VALUE
   :u32 0xffffffff
   :u64 -1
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

(defn -main [& args]
  (let [bin (or (first args) "../c/tests/data/matrix3.bin")
        reference (Files/readAllBytes (.toPath (io/file bin)))
        wire (m/encode-structtest-scalars3 payload)]
    (check (Arrays/equals ^bytes reference ^bytes wire)
           "generated encode equals the protoc reference bytes")
    (let [back (m/decode-structtest-scalars3 reference)]
      (check (= (:i32 back) Integer/MIN_VALUE) "i32")
      (check (= (:i64 back) Long/MAX_VALUE) "i64")
      (check (= (:u32 back) 0xffffffff) "u32")
      (check (= (:u64 back) -1) "u64")
      (check (= (:flag back) true) "flag")
      (check (= (:str back) "hello") "str")
      (check (= (:color back) 2) "color")
      (check (= (:inner back) {:name "kid" :value 42}) "inner")
      (check (= (:nums back) [1 -5 300]) "nums")
      (check (= (:tags back) ["a" "bb"]) "tags")
      (check (= (:inners back) [{:name "x" :value 1} {:name "y" :value -2}]) "inners")
      (check (= (:opt_i32 back) -7) "opt_i32")
      (check (= (:opt_str back) "opt") "opt_str")
      (check (= (:flags back) [true false true]) "flags"))
    (check (= 0 (count (m/encode-structtest-scalars3 {})))
           "empty generated message encodes to nothing")
    ;; Builder-mirror shape: a zero-map build through set!/add! hits the
    ;; same bytes as the map API (inner via map form, inners via child-fn).
    (let [b (m/new-structtest-scalars3)]
      (m/set-structtest-scalars3-i32! b Integer/MIN_VALUE)
      (m/set-structtest-scalars3-i64! b Long/MAX_VALUE)
      (m/set-structtest-scalars3-u32! b 0xffffffff)
      (m/set-structtest-scalars3-u64! b -1)
      (m/set-structtest-scalars3-s32! b Integer/MIN_VALUE)
      (m/set-structtest-scalars3-s64! b Long/MIN_VALUE)
      (m/set-structtest-scalars3-fx32! b 0xdeadbeef)
      (m/set-structtest-scalars3-fx64! b 72623859790382856)
      (m/set-structtest-scalars3-sfx32! b Integer/MIN_VALUE)
      (m/set-structtest-scalars3-sfx64! b Long/MIN_VALUE)
      (m/set-structtest-scalars3-f32! b Double/POSITIVE_INFINITY)
      (m/set-structtest-scalars3-f64! b -123456.789)
      (m/set-structtest-scalars3-flag! b true)
      (m/set-structtest-scalars3-str! b "hello")
      (m/set-structtest-scalars3-color! b 2)
      (m/set-structtest-scalars3-inner! b {:name "kid" :value 42})
      (m/set-structtest-scalars3-opt_i32! b -7)
      (m/set-structtest-scalars3-opt_str! b "opt")
      (doseq [x [1 -5 300]] (m/add-structtest-scalars3-nums! b x))
      (doseq [x ["a" "bb"]] (m/add-structtest-scalars3-tags! b x))
      (doseq [{nm :name v :value} [{:name "x" :value 1} {:name "y" :value -2}]]
        (m/add-structtest-scalars3-inners! b (fn [g]
                                              (m/set-structtest-inner3-name! g nm)
                                              (m/set-structtest-inner3-value! g v))))
      (doseq [x [true false true]] (m/add-structtest-scalars3-flags! b x))
      (check (Arrays/equals ^bytes reference ^bytes (m/encode-structtest-scalars3! b))
             "builder zero-map build equals the protoc reference bytes"))
    ;; Positional shape: -of! for nested messages, add-all-! for repeated
    ;; scalars -- same bytes, no maps, no per-element closures or var calls.
    ;; Positional fill arity matches the map arity, field for field.
    (let [via-map (m/encode-structtest-inner3! (m/fill-structtest-inner3! (m/new-structtest-inner3) {:name "x" :value 1}))
          via-pos (m/encode-structtest-inner3! (m/fill-structtest-inner3! (m/new-structtest-inner3) "x" 1))]
      (check (Arrays/equals ^bytes via-map ^bytes via-pos)
             "fill-! positional arity equals the map arity"))
    (let [b (m/new-structtest-scalars3)]
      (m/set-structtest-scalars3-i32! b Integer/MIN_VALUE)
      (m/set-structtest-scalars3-i64! b Long/MAX_VALUE)
      (m/set-structtest-scalars3-u32! b 0xffffffff)
      (m/set-structtest-scalars3-u64! b -1)
      (m/set-structtest-scalars3-s32! b Integer/MIN_VALUE)
      (m/set-structtest-scalars3-s64! b Long/MIN_VALUE)
      (m/set-structtest-scalars3-fx32! b 0xdeadbeef)
      (m/set-structtest-scalars3-fx64! b 72623859790382856)
      (m/set-structtest-scalars3-sfx32! b Integer/MIN_VALUE)
      (m/set-structtest-scalars3-sfx64! b Long/MIN_VALUE)
      (m/set-structtest-scalars3-f32! b Double/POSITIVE_INFINITY)
      (m/set-structtest-scalars3-f64! b -123456.789)
      (m/set-structtest-scalars3-flag! b true)
      (m/set-structtest-scalars3-str! b "hello")
      (m/set-structtest-scalars3-color! b 2)
      (m/set-structtest-scalars3-inner-of! b "kid" 42)
      (m/set-structtest-scalars3-opt_i32! b -7)
      (m/set-structtest-scalars3-opt_str! b "opt")
      (m/add-all-structtest-scalars3-nums! b [1 -5 300])
      (m/add-all-structtest-scalars3-tags! b ["a" "bb"])
      (m/add-structtest-scalars3-inners-of! b "x" 1)
      (m/add-structtest-scalars3-inners-of! b "y" -2)
      (m/add-all-structtest-scalars3-flags! b [true false true])
      (check (Arrays/equals ^bytes reference ^bytes (m/encode-structtest-scalars3! b))
             "positional -of!/add-all-! build equals the protoc reference bytes"))
    ;; add-all-! threads the message, adds nothing for a nil or empty seq, and
    ;; still rejects a nil element exactly like add-!.
    (let [b (m/new-structtest-scalars3)]
      (check (identical? b (m/add-all-structtest-scalars3-nums! b nil))
             "add-all-! threads the message over a nil seq")
      (check (identical? b (m/add-all-structtest-scalars3-tags! b []))
             "add-all-! threads the message over an empty seq")
      (check (try (m/add-all-structtest-scalars3-nums! b [1 nil])
                  false
                  (catch clojure.lang.ExceptionInfo _ true))
             "add-all-! still rejects a nil element")
      (m/encode-structtest-scalars3! b))
    (check (Arrays/equals ^bytes reference
                           ^bytes (m/encode-structtest-scalars3!
                                   (m/fill-structtest-scalars3! (m/new-structtest-scalars3) payload)))
           "fill-! of the payload map equals the protoc reference bytes")
    ;; nil on a singular clears it, like a missing map key.
    (check (Arrays/equals ^bytes (m/encode-structtest-scalars3 (dissoc payload :str))
                           ^bytes (m/encode-structtest-scalars3!
                                   (m/fill-structtest-scalars3! (m/new-structtest-scalars3)
                                                               (assoc payload :str nil))))
           "builder nil clears like a missing key")
    (let [zero (m/decode-structtest-scalars3
                (m/encode-structtest-scalars3 {:opt_i32 0}))]
      (check (= (:opt_i32 zero) 0) "explicit zero with presence survives"))
    ;; Map fields ride as repeated entry structs in this binding (the
    ;; committed maptest model had no test at all): encode the three
    ;; map shapes and decode them back.
    (let [maps {:by_int [{:key 1 :value "one"}]
                :by_str [{:key "a" :value 1}]
                :by_msg [{:key "k" :value {:name "n" :value 42}}]}]
      (check (= maps (mt/decode-spectest-maptest
                      (mt/encode-spectest-maptest maps)))
             "maptest entries round-trip"))
    ;; Registry: whole-file list plus preload; models keep working.
    (check (some #{"structtest.Scalars3"} mm/message-names) "registry lists every message")
    (mm/preload)
    (check (= (:str (m/decode-structtest-scalars3 reference)) "hello") "decode after preload")
    (println (str "generated test ok: " @checks " checks"))))
