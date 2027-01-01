;;;; Information schema wire columns from src/backend/catalog/information_schema.sql.

(in-package #:pg)

(defparameter +information-schema-domains+
  ;; pg_type and the array OIDs in an initdb of this checkout. Only
  ;; catalog declarations use these identities. RowDescription sends
  ;; the domain base type and typmod, as in SendRowDescriptionMessage.
  '((12477 "cardinal_number" :int4 -1 12476)
    (12480 "character_data" :varchar -1 12479)
    (12482 "sql_identifier" :name -1 12481)
    (12488 "time_stamp" :timestamptz 2 12487 "CURRENT_TIMESTAMP(2)")
    (12490 "yes_or_no" :varchar 7 12489)))

(defparameter +information-domain-checks+
  ;; Constraint OID, domain OID, name, regular and pretty check expressions.
  ;; These fixed bootstrap domains have no user-defined expression tree.
  '((12478 12477 "cardinal_number_domain_check" "(VALUE >= 0)" "VALUE >= 0")
    (12491 12490 "yes_or_no_check"
     "((VALUE)::text = ANY ((ARRAY['YES'::character varying, 'NO'::character varying])::text[]))"
     "VALUE::text = ANY (ARRAY['YES'::character varying, 'NO'::character varying]::text[])")))

(defun information-field-domain (type typmod)
  "Each supported domain has a distinct base type and typmod pair."
  (or (find-if (lambda (item)
                 (and (eq (third item) type) (eql (fourth item) (or typmod -1))))
               +information-schema-domains+)
      (error "Unregistered information_schema field: ~a ~a" type typmod)))

(defun information-domain-by-oid (oid)
  (dolist (item +information-schema-domains+)
    (cond ((eql (first item) oid) (return (values item nil)))
          ((eql (fifth item) oid) (return (values item t))))))

(defun information-domain-type-oid (name array-p)
  (let* ((underscore (and (plusp (length name)) (char= (char name 0) #\_)))
         (item (find (if underscore (subseq name 1) name) +information-schema-domains+
                     :test #'equal :key #'second)))
    (when (and item (not (and underscore array-p)))
      (if (or underscore array-p) (fifth item) (first item)))))

(defparameter +information-schema-views+
  ;; Use the checkout's initdb identities. Like C RowDescription, expose
  ;; the domain base types and typmods. yes_or_no is varchar(3).
  '((12483 "information_schema_catalog_name" information-catalog-rows
     ("catalog_name" :name))
    (12680 "tables" information-tables-rows
     ("table_catalog" :name) ("table_schema" :name) ("table_name" :name) ("table_type" :varchar)
     ("self_referencing_column_name" :name) ("reference_generation" :varchar)
     ("user_defined_type_catalog" :name) ("user_defined_type_schema" :name)
     ("user_defined_type_name" :name) ("is_insertable_into" :varchar 7) ("is_typed" :varchar 7)
     ("commit_action" :varchar))
    (12566 "domain_constraints" information-domain-constraints-rows
     ("constraint_catalog" :name) ("constraint_schema" :name) ("constraint_name" :name)
     ("domain_catalog" :name) ("domain_schema" :name) ("domain_name" :name)
     ("is_deferrable" :varchar 7) ("initially_deferred" :varchar 7))
    (12571 "domain_udt_usage" information-domain-udt-usage-rows
     ("udt_catalog" :name) ("udt_schema" :name) ("udt_name" :name)
     ("domain_catalog" :name) ("domain_schema" :name) ("domain_name" :name))
    (12575 "domains" information-domains-rows
     ("domain_catalog" :name) ("domain_schema" :name) ("domain_name" :name) ("data_type" :varchar)
     ("character_maximum_length" :int4) ("character_octet_length" :int4)
     ("character_set_catalog" :name) ("character_set_schema" :name) ("character_set_name" :name)
     ("collation_catalog" :name) ("collation_schema" :name) ("collation_name" :name)
     ("numeric_precision" :int4) ("numeric_precision_radix" :int4) ("numeric_scale" :int4)
     ("datetime_precision" :int4) ("interval_type" :varchar) ("interval_precision" :int4)
     ("domain_default" :varchar) ("udt_catalog" :name) ("udt_schema" :name) ("udt_name" :name)
     ("scope_catalog" :name) ("scope_schema" :name) ("scope_name" :name)
     ("maximum_cardinality" :int4) ("dtd_identifier" :name))
    (12551 "columns" information-columns-rows
     ("table_catalog" :name) ("table_schema" :name) ("table_name" :name) ("column_name" :name)
     ("ordinal_position" :int4) ("column_default" :varchar) ("is_nullable" :varchar 7)
     ("data_type" :varchar) ("character_maximum_length" :int4) ("character_octet_length" :int4)
     ("numeric_precision" :int4) ("numeric_precision_radix" :int4) ("numeric_scale" :int4)
     ("datetime_precision" :int4) ("interval_type" :varchar) ("interval_precision" :int4)
     ("character_set_catalog" :name) ("character_set_schema" :name) ("character_set_name" :name)
     ("collation_catalog" :name) ("collation_schema" :name) ("collation_name" :name)
     ("domain_catalog" :name) ("domain_schema" :name) ("domain_name" :name) ("udt_catalog" :name)
     ("udt_schema" :name) ("udt_name" :name) ("scope_catalog" :name) ("scope_schema" :name)
     ("scope_name" :name) ("maximum_cardinality" :int4) ("dtd_identifier" :name)
     ("is_self_referencing" :varchar 7) ("is_identity" :varchar 7) ("identity_generation" :varchar)
     ("identity_start" :varchar) ("identity_increment" :varchar) ("identity_maximum" :varchar)
     ("identity_minimum" :varchar) ("identity_cycle" :varchar 7) ("is_generated" :varchar)
     ("generation_expression" :varchar) ("is_updatable" :varchar 7))
    (12584 "key_column_usage" information-key-column-usage-rows
     ("constraint_catalog" :name) ("constraint_schema" :name) ("constraint_name" :name)
     ("table_catalog" :name) ("table_schema" :name) ("table_name" :name) ("column_name" :name)
     ("ordinal_position" :int4) ("position_in_unique_constraint" :int4))
    (12666 "table_constraints" information-table-constraints-rows
     ("constraint_catalog" :name) ("constraint_schema" :name) ("constraint_name" :name)
     ("table_catalog" :name) ("table_schema" :name) ("table_name" :name) ("constraint_type" :varchar)
     ("is_deferrable" :varchar 7) ("initially_deferred" :varchar 7) ("enforced" :varchar 7)
     ("nulls_distinct" :varchar 7))
    (12516 "check_constraints" information-check-constraints-rows
     ("constraint_catalog" :name) ("constraint_schema" :name) ("constraint_name" :name)
     ("check_clause" :varchar))
    (12594 "referential_constraints" information-referential-constraints-rows
     ("constraint_catalog" :name) ("constraint_schema" :name) ("constraint_name" :name)
     ("unique_constraint_catalog" :name) ("unique_constraint_schema" :name)
     ("unique_constraint_name" :name) ("match_option" :varchar) ("update_rule" :varchar)
     ("delete_rule" :varchar))
    (12556 "constraint_column_usage" information-constraint-column-usage-rows
     ("table_catalog" :name) ("table_schema" :name) ("table_name" :name) ("column_name" :name)
     ("constraint_catalog" :name) ("constraint_schema" :name) ("constraint_name" :name))
    (12561 "constraint_table_usage" information-constraint-table-usage-rows
     ("table_catalog" :name) ("table_schema" :name) ("table_name" :name) ("constraint_catalog" :name)
     ("constraint_schema" :name) ("constraint_name" :name))
    (12641 "sequences" information-sequences-rows
     ("sequence_catalog" :name) ("sequence_schema" :name) ("sequence_name" :name)
     ("data_type" :varchar) ("numeric_precision" :int4) ("numeric_precision_radix" :int4)
     ("numeric_scale" :int4) ("start_value" :varchar) ("minimum_value" :varchar)
     ("maximum_value" :varchar) ("increment" :varchar) ("cycle_option" :varchar 7))
    (12637 "schemata" information-schemata-rows
     ("catalog_name" :name) ("schema_name" :name) ("schema_owner" :name)
     ("default_character_set_catalog" :name) ("default_character_set_schema" :name)
     ("default_character_set_name" :name) ("sql_path" :varchar))
    (12738 "views" information-views-rows
     ("table_catalog" :name) ("table_schema" :name) ("table_name" :name) ("view_definition" :varchar)
     ("check_option" :varchar) ("is_updatable" :varchar 7) ("is_insertable_into" :varchar 7)
     ("is_trigger_updatable" :varchar 7) ("is_trigger_deletable" :varchar 7)
     ("is_trigger_insertable_into" :varchar 7))
    (12748 "element_types" information-element-types-rows
     ("object_catalog" :name) ("object_schema" :name) ("object_name" :name) ("object_type" :varchar)
     ("collection_type_identifier" :name) ("data_type" :varchar) ("character_maximum_length" :int4)
     ("character_octet_length" :int4) ("character_set_catalog" :name) ("character_set_schema" :name)
     ("character_set_name" :name) ("collation_catalog" :name) ("collation_schema" :name)
     ("collation_name" :name) ("numeric_precision" :int4) ("numeric_precision_radix" :int4)
     ("numeric_scale" :int4) ("datetime_precision" :int4) ("interval_type" :varchar)
     ("interval_precision" :int4) ("udt_catalog" :name) ("udt_schema" :name) ("udt_name" :name)
     ("scope_catalog" :name) ("scope_schema" :name) ("scope_name" :name)
     ("maximum_cardinality" :int4) ("dtd_identifier" :name))
    (12580 "enabled_roles" information-enabled-roles-rows
     ("role_name" :name))
    (12521 "collations" information-collations-rows
     ("collation_catalog" :name) ("collation_schema" :name) ("collation_name" :name)
     ("pad_attribute" :varchar))
    (12506 "character_sets" information-character-sets-rows
     ("character_set_catalog" :name) ("character_set_schema" :name) ("character_set_name" :name)
     ("character_repertoire" :name) ("form_of_use" :name) ("default_collate_catalog" :name)
     ("default_collate_schema" :name) ("default_collate_name" :name))))
