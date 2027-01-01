;;;; Catalog-only signatures, planner support, aggregates and window descriptors.

(in-package #:pg)

(defparameter +sql-operator-estimators+
  '((101 "eqsel" "=" nil)
    (102 "neqsel" "<>" nil)
    (103 "scalarltsel" "<" nil)
    (104 "scalargtsel" ">" nil)
    (105 "eqjoinsel" "=" t)
    (106 "neqjoinsel" "<>" t)
    (107 "scalarltjoinsel" "<" t)
    (108 "scalargtjoinsel" ">" t)
    (336 "scalarlesel" "<=" nil)
    (337 "scalargesel" ">=" nil)
    (386 "scalarlejoinsel" "<=" t)
    (398 "scalargejoinsel" ">=" t)
    (3437 "prefixsel" "^@" nil "restriction selectivity of exact prefix")
    (3438 "prefixjoinsel" "^@" t "join selectivity of exact prefix")
    (3560 "networksel" nil nil "restriction selectivity for network operators")
    (3561 "networkjoinsel" nil t "join selectivity for network operators")
    (3817 "arraycontsel" nil nil "restriction selectivity for array-containment operators")
    (3818 "arraycontjoinsel" nil t "join selectivity for array-containment operators")
    (5040 "matchingsel" nil nil "restriction selectivity for generic match operators")
    (5041 "matchingjoinsel" nil t "join selectivity for generic match operators"))
  "Bootstrap OIDs and names of the planner estimators linked by pg_operator.")

(defparameter +sql-estimator-catalog-descriptor+
  (make-scalar-builtin :result-type :float8 :volatility :stable :strict-p t)
  "Common pg_proc properties of estimator functions that take internal arguments.")

(defparameter +native-aggregate-window-signatures+
  '(("avg" (:int8) :numeric 2100 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all bigint values")
    ("avg" (:int4) :numeric 2101 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all integer values")
    ("avg" (:int2) :numeric 2102 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all smallint values")
    ("avg" (:numeric) :numeric 2103 "aggregate_dummy" #\a
     "the average (arithmetic mean) as numeric of all numeric values")
    ("avg" (:float4) :float8 2104 "aggregate_dummy" #\a
     "the average (arithmetic mean) as float8 of all float4 values")
    ("avg" (:float8) :float8 2105 "aggregate_dummy" #\a
     "the average (arithmetic mean) as float8 of all float8 values")
    ("avg" (:interval) :interval 2106 "aggregate_dummy" #\a
     "the average (arithmetic mean) as interval of all interval values")
    ("sum" (:int8) :numeric 2107 "aggregate_dummy" #\a
     "sum as numeric across all bigint input values")
    ("sum" (:int4) :int8 2108 "aggregate_dummy" #\a
     "sum as bigint across all integer input values")
    ("sum" (:int2) :int8 2109 "aggregate_dummy" #\a
     "sum as bigint across all smallint input values")
    ("sum" (:float4) :float4 2110 "aggregate_dummy" #\a
     "sum as float4 across all float4 input values")
    ("sum" (:float8) :float8 2111 "aggregate_dummy" #\a
     "sum as float8 across all float8 input values")
    ("sum" (:interval) :interval 2113 "aggregate_dummy" #\a
     "sum as interval across all interval input values")
    ("sum" (:numeric) :numeric 2114 "aggregate_dummy" #\a
     "sum as numeric across all numeric input values")
    ("bool_and" (:bool) :bool 2517 "aggregate_dummy" #\a "boolean-and aggregate")
    ("bool_or" (:bool) :bool 2518 "aggregate_dummy" #\a "boolean-or aggregate")
    ("every" (:bool) :bool 2519 "aggregate_dummy" #\a "boolean-and aggregate")
    ("string_agg" (:text :text) :text 3538 "aggregate_dummy" #\a
     "concatenate aggregate input into a string" nil ("value" "delimiter"))
    ("string_agg" (:bytea :bytea) :bytea 3545 "aggregate_dummy" #\a
     "concatenate aggregate input into a bytea" nil ("value" "delimiter"))
    ("max" (:int8) :int8 2115 "aggregate_dummy" #\a
     "maximum value of all bigint input values")
    ("max" (:int4) :int4 2116 "aggregate_dummy" #\a
     "maximum value of all integer input values")
    ("max" (:int2) :int2 2117 "aggregate_dummy" #\a
     "maximum value of all smallint input values")
    ("max" (:oid) :oid 2118 "aggregate_dummy" #\a
     "maximum value of all oid input values")
    ("max" (:float4) :float4 2119 "aggregate_dummy" #\a
     "maximum value of all float4 input values")
    ("max" (:float8) :float8 2120 "aggregate_dummy" #\a
     "maximum value of all float8 input values")
    ("max" (:date) :date 2122 "aggregate_dummy" #\a
     "maximum value of all date input values")
    ("max" (:time) :time 2123 "aggregate_dummy" #\a
     "maximum value of all time input values")
    ("max" (:timetz) :timetz 2124 "aggregate_dummy" #\a
     "maximum value of all time with time zone input values")
    ("max" (:timestamp) :timestamp 2126 "aggregate_dummy" #\a
     "maximum value of all timestamp input values")
    ("max" (:timestamptz) :timestamptz 2127 "aggregate_dummy" #\a
     "maximum value of all timestamp with time zone input values")
    ("max" (:interval) :interval 2128 "aggregate_dummy" #\a
     "maximum value of all interval input values")
    ("max" (:text) :text 2129 "aggregate_dummy" #\a
     "maximum value of all text input values")
    ("max" (:numeric) :numeric 2130 "aggregate_dummy" #\a
     "maximum value of all numeric input values")
    ("max" (:inet) :inet 3564 "aggregate_dummy" #\a
     "maximum value of all inet input values")
    ("max" (:pg-lsn) :pg-lsn 4189 "aggregate_dummy" #\a
     "maximum value of all pg_lsn input values")
    ("max" (:uuid) :uuid 6517 "aggregate_dummy" #\a
     "maximum value of all UUID input values")
    ("min" (:int8) :int8 2131 "aggregate_dummy" #\a
     "minimum value of all bigint input values")
    ("min" (:int4) :int4 2132 "aggregate_dummy" #\a
     "minimum value of all integer input values")
    ("min" (:int2) :int2 2133 "aggregate_dummy" #\a
     "minimum value of all smallint input values")
    ("min" (:oid) :oid 2134 "aggregate_dummy" #\a
     "minimum value of all oid input values")
    ("min" (:float4) :float4 2135 "aggregate_dummy" #\a
     "minimum value of all float4 input values")
    ("min" (:float8) :float8 2136 "aggregate_dummy" #\a
     "minimum value of all float8 input values")
    ("min" (:date) :date 2138 "aggregate_dummy" #\a
     "minimum value of all date input values")
    ("min" (:time) :time 2139 "aggregate_dummy" #\a
     "minimum value of all time input values")
    ("min" (:timetz) :timetz 2140 "aggregate_dummy" #\a
     "minimum value of all time with time zone input values")
    ("min" (:timestamp) :timestamp 2142 "aggregate_dummy" #\a
     "minimum value of all timestamp input values")
    ("min" (:timestamptz) :timestamptz 2143 "aggregate_dummy" #\a
     "minimum value of all timestamp with time zone input values")
    ("min" (:interval) :interval 2144 "aggregate_dummy" #\a
     "minimum value of all interval input values")
    ("min" (:text) :text 2145 "aggregate_dummy" #\a
     "minimum value of all text values")
    ("min" (:numeric) :numeric 2146 "aggregate_dummy" #\a
     "minimum value of all numeric input values")
    ("min" (:inet) :inet 3565 "aggregate_dummy" #\a
     "minimum value of all inet input values")
    ("min" (:pg-lsn) :pg-lsn 4190 "aggregate_dummy" #\a
     "minimum value of all pg_lsn input values")
    ("min" (:uuid) :uuid 6518 "aggregate_dummy" #\a
     "minimum value of all UUID input values")
    ("percentile_disc" (:float8 :anyelement) :anyelement 3972 "aggregate_dummy" #\a "discrete percentile")
    ("percentile_cont" (:float8 :float8) :float8 3974 "aggregate_dummy" #\a "continuous distribution percentile")
    ("percentile_cont" (:float8 :interval) :interval 3976 "aggregate_dummy" #\a "continuous distribution percentile")
    ("percentile_disc" (:float8-array :anyelement) :anyarray 3978 "aggregate_dummy" #\a "multiple discrete percentiles")
    ("percentile_cont" (:float8-array :float8) :float8-array 3980 "aggregate_dummy" #\a "multiple continuous percentiles")
    ("percentile_cont" (:float8-array :interval) :interval-array 3982 "aggregate_dummy" #\a "multiple continuous percentiles")
    ("rank" (:variadic-any) :int8 3986 "aggregate_dummy" #\a "rank of hypothetical row")
    ("percent_rank" (:variadic-any) :float8 3988 "aggregate_dummy" #\a "fractional rank of hypothetical row")
    ("cume_dist" (:variadic-any) :float8 3990 "aggregate_dummy" #\a "cumulative distribution of hypothetical row")
    ("dense_rank" (:variadic-any) :int8 3992 "aggregate_dummy" #\a "rank of hypothetical row without gaps")
    ("mode" (:anyelement) :anyelement 3984 "aggregate_dummy" #\a "most common value")
    ("json_agg" (:anyelement) :json 3175 "aggregate_dummy" #\a
     "aggregate input into json" :stable)
    ("array_agg" (:anynonarray) :anyarray 2335 "aggregate_dummy" #\a
     "concatenate aggregate input into an array")
    ("array_agg" (:anyarray) :anyarray 4053 "aggregate_dummy" #\a
     "concatenate aggregate input into an array")
    ("count" (:any) :int8 2147 "aggregate_dummy" #\a
     "number of input rows for which the input expression is not null")
    ("count" () :int8 2803 "aggregate_dummy" #\a
     "number of input rows")
    ("row_number" () :int8 3100 "window_row_number" #\w
     "row number within partition")
    ("rank" () :int8 3101 "window_rank" #\w
     "integer rank with gaps")
    ("dense_rank" () :int8 3102 "window_dense_rank" #\w
     "integer rank without gaps")
    ("percent_rank" () :float8 3103 "window_percent_rank" #\w
     "fractional rank within partition")
    ("cume_dist" () :float8 3104 "window_cume_dist" #\w
     "fractional row number within partition")
    ("ntile" (:int4) :int4 3105 "window_ntile" #\w
     "split rows into N groups")
    ("lag" (:anyelement) :anyelement 3106 "window_lag" #\w "fetch the preceding row value")
    ("lag" (:anyelement :int4) :anyelement 3107 "window_lag_with_offset" #\w "fetch the Nth preceding row value")
    ("lag" (:anycompatible :int4 :anycompatible) :anycompatible 3108 "window_lag_with_offset_and_default" #\w
     "fetch the Nth preceding row value with default")
    ("lead" (:anyelement) :anyelement 3109 "window_lead" #\w "fetch the following row value")
    ("lead" (:anyelement :int4) :anyelement 3110 "window_lead_with_offset" #\w "fetch the Nth following row value")
    ("lead" (:anycompatible :int4 :anycompatible) :anycompatible 3111 "window_lead_with_offset_and_default" #\w
     "fetch the Nth following row value with default")
    ("first_value" (:anyelement) :anyelement 3112 "window_first_value" #\w "fetch the first row value")
    ("last_value" (:anyelement) :anyelement 3113 "window_last_value" #\w "fetch the last row value")
    ("nth_value" (:anyelement :int4) :anyelement 3114 "window_nth_value" #\w "fetch the Nth row value"))
  "Catalog identities of routines executed by aggregate and window plans, from pg_proc.dat.")

(defparameter +native-planner-support+
  '((3994 "generate_series_int4_support" "planner support for generate_series" 1066 1067)
    (1173 "network_subset_support" "planner support for network_sub/superset" 927 928 929 930)
    (3995 "generate_series_int8_support" "planner support for generate_series" 1068 1069)
    (3996 "array_unnest_support" "planner support for array_unnest" 2331)
    (6233 "window_row_number_support" "planner support for row_number" 3100)
    (6234 "window_rank_support" "planner support for rank" 3101)
    (6235 "window_dense_rank_support" "planner support for dense_rank" 3102)
    (6306 "window_percent_rank_support" "planner support for percent_rank" 3103)
    (6307 "window_cume_dist_support" "planner support for cume_dist" 3104)
    (6308 "window_ntile_support" "planner support for ntile" 3105)
    (6236 "int8inc_support" "planner support for count run condition" 2147 2803)
    (1023 "textlike_support" "planner support for textlike" 850)
    (1025 "texticlike_support" "planner support for texticlike" 1633)
    (6242 "text_starts_with_support" "planner support for text_starts_with" 3696)
    (6357 "generate_series_numeric_support" "planner support for generate_series" 3259 3260))
  "Bootstrap support procedure OIDs, names, descriptions and referenced routine OIDs.
These identities let pg_proc expose the support references of admitted routines.")

(defparameter +native-planner-support-descriptors+
  (loop for (nil name) in +native-planner-support+
        collect (cons name (make-scalar-builtin :name name :argument-types '(:internal)
                                                :result-type :internal :volatility :immutable
                                                :strict-p t)))
  "Catalog identities of the referenced C planner support procedures.")

(defparameter +catalog-only-procedures+
  (append
   '((2246 "fmgr_internal_validator" (:oid) :void :internal :stable t #\s "(internal)")
     (2247 "fmgr_c_validator" (:oid) :void :internal :stable t #\s "(internal)")
     (2248 "fmgr_sql_validator" (:oid) :void :internal :stable t #\s "(internal)")
     (15996 "plpgsql_call_handler" () :language-handler :c :volatile nil #\u)
     (15997 "plpgsql_inline_handler" (:internal) :void :c :volatile t #\u)
     (15998 "plpgsql_validator" (:oid) :void :c :volatile t #\u))
   (loop for (nil oid name types result) in (append +gin-jsonb-support+ (rest +gin-trigram-support+) +brin-minmax-support+)
         collect (list oid name types result :internal :immutable t #\s)))
  "Catalog-only support routines. PL/pgSQL callbacks use reserved virtual OIDs.")
