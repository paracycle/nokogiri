# frozen_string_literal: true

require_relative "xsd_datatypes"

module Nokogiri
  module Pure
    # Pure-Ruby W3C XML Schema (XSD 1.0) compiler and validator.
    # Designed for ZJIT: fixed ivar shapes, monomorphic walkers, intrusive DOM traversal,
    # zero mutation of input XML documents, and re-entrant per-call validation contexts.
    module XmlSchema
      XSD_NS = XsdDatatypes::XSD_NS
      XSI_NS = XsdDatatypes::XSI_NS
      XML_NS = XsdDatatypes::XML_NS

      XML_FROM_SCHEMASP = 16
      XML_FROM_SCHEMASV = 17
      ERR_LEVEL_ERROR   = 2
      ERR_LEVEL_FATAL   = 3

      UNBOUNDED = -1

      # Interned XSI attribute local names for fast pointer comparison
      STR_TYPE                   = -"type"
      STR_NIL                    = -"nil"
      STR_SCHEMA_LOCATION        = -"schemaLocation"
      STR_NO_NS_SCHEMA_LOCATION  = -"noNamespaceSchemaLocation"

      # Pre-compiled SimpleType fast-path dispatch codes (Fixnum, zero String compare)
      FAST_NONE                  = 0
      FAST_STRING_PLAIN          = 1
      FAST_STRING_PATTERN        = 2
      FAST_STRING_FACETS         = 3
      FAST_DECIMAL_PLAIN         = 4
      FAST_INTEGER               = 5
      FAST_DATE_PLAIN            = 6
      FAST_DATETIME_PLAIN        = 7
      FAST_TIME_PLAIN            = 8
      FAST_BOOLEAN_PLAIN         = 9
      FAST_FLOAT_PLAIN           = 10
      FAST_OTHER_BUILTIN_PLAIN   = 11

      def self.qname_key(ns, local)
        (ns.nil? || ns.empty?) ? local : "#{ns}\0#{local}"
      end

      # --- Compiled Schema AST Components (fixed ivar shapes for ZJIT) ---

      class Wildcard
        attr_reader :ns_constraint, :target_ns, :allowed_ns, :process_contents, :min_occurs, :max_occurs

        def initialize(ns_constraint, target_ns, allowed_ns, process_contents, min_occurs, max_occurs)
          @ns_constraint    = ns_constraint    # :any, :other, :list
          @target_ns        = target_ns        # String or nil
          @allowed_ns       = allowed_ns       # Array<String|nil> or nil
          @process_contents = process_contents # :strict, :lax, :skip
          @min_occurs       = min_occurs       # Integer
          @max_occurs       = max_occurs       # Integer (-1 = unbounded)
        end

        def matches_namespace?(ns)
          ns_val = (ns.nil? || ns.empty?) ? nil : ns
          case @ns_constraint
          when :any
            true
          when :other
            # ##other matches any namespace that is NOT absent AND NOT targetNamespace
            return false if ns_val.nil?
            return true if @target_ns.nil? || @target_ns.empty?

            ns_val != @target_ns
          when :list
            @allowed_ns.include?(ns_val)
          when :union
            @allowed_ns.any? { |wildcard| wildcard.matches_namespace?(ns_val) }
          when :intersection
            @allowed_ns.all? { |wildcard| wildcard.matches_namespace?(ns_val) }
          else
            false
          end
        end
      end

      class IdentityConstraint
        attr_reader :kind, :name, :ns, :refer_ref, :selector, :fields, :ns_map

        def initialize(kind, name, ns, refer_ref, selector, fields, ns_map)
          @kind      = kind      # :unique, :key, :keyref
          @name      = name
          @ns        = ns
          @refer_ref = refer_ref # [ns, local] or nil
          @selector  = selector  # String XPath
          @fields    = fields    # Array<String>
          @ns_map    = ns_map    # Hash<prefix|nil, uri>
        end
      end

      class AttributeDecl
        attr_reader :name, :ns, :key, :type_ref, :inline_type, :ref, :use, :default_val, :fixed_val
        attr_accessor :resolved_type, :resolved_ref

        def initialize(name, ns, type_ref, inline_type, ref, use, default_val, fixed_val)
          @name          = name ? -name : nil
          @ns            = (ns && !ns.empty?) ? -ns : nil
          @key           = @name ? XmlSchema.qname_key(@ns, @name) : nil
          @type_ref      = type_ref
          @inline_type   = inline_type
          @ref           = ref
          @use           = use # :optional, :required, :prohibited
          @default_val   = default_val
          @fixed_val     = fixed_val
          @resolved_type = nil
          @resolved_ref  = nil
        end

        def effective_decl
          @resolved_ref || self
        end
      end

      class AttributeGroupDecl
        attr_reader :name, :ns, :key, :attributes, :attr_group_refs, :any_attribute

        def initialize(name, ns, attributes, attr_group_refs, any_attribute)
          @name            = name
          @ns              = ns
          @key             = XmlSchema.qname_key(ns, name)
          @attributes      = attributes
          @attr_group_refs = attr_group_refs
          @any_attribute   = any_attribute
        end
      end

      class SimpleType
        attr_reader :name, :ns, :key, :variety, :base_ref, :builtin_name,
                    :item_type_ref, :item_inline_type, :member_type_refs, :member_inline_types,
                    :facets, :whitespace
        attr_accessor :resolved, :resolved_base, :resolved_item, :resolved_members,
                      :effective_builtin, :effective_ws, :effective_facets, :has_facets, :id_kind,
                      :builtin_kind, :ws_mode, :fast_path, :int_min, :int_max, :is_qname_or_notation,
                      :facet_single_pattern, :facet_ascii_pat_lo, :facet_ascii_pat_hi, :facet_ascii_pat_len,
                      :facet_pattern_groups, :facet_patterns, :facet_enumeration,
                      :facet_length, :facet_min_length, :facet_max_length, :facet_has_length,
                      :facet_total_digits, :facet_fraction_digits,
                      :facet_min_inclusive, :facet_max_inclusive, :facet_min_exclusive, :facet_max_exclusive,
                      :facet_has_range

        def initialize(name, ns, variety, base_ref, builtin_name,
                       item_type_ref, item_inline_type, member_type_refs, member_inline_types,
                       facets, whitespace)
          @name                  = name
          @ns                    = ns
          @key                   = name ? XmlSchema.qname_key(ns, name) : nil
          @variety               = variety # :atomic, :list, :union
          @base_ref              = base_ref
          @builtin_name          = builtin_name
          @item_type_ref         = item_type_ref
          @item_inline_type      = item_inline_type
          @member_type_refs      = member_type_refs
          @member_inline_types   = member_inline_types
          @facets                = facets
          @whitespace            = whitespace
          @resolved              = false
          @resolved_base         = nil
          @resolved_item         = nil
          @resolved_members      = nil
          @effective_builtin     = builtin_name
          @effective_ws          = whitespace
          @effective_facets      = facets
          @has_facets            = !facets.nil? && !facets.empty?
          @id_kind               = nil # :id, :idref, :idrefs, or nil
          @builtin_kind          = XsdDatatypes::DT_UNKNOWN
          @ws_mode               = XsdDatatypes::WS_COLLAPSE
          @fast_path             = FAST_NONE
          @int_min               = nil
          @int_max               = nil
          @is_qname_or_notation  = false
          @facet_single_pattern  = nil
          @facet_ascii_pat_lo    = nil
          @facet_ascii_pat_hi    = nil
          @facet_ascii_pat_len   = 0
          @facet_pattern_groups  = nil
          @facet_patterns        = nil
          @facet_enumeration     = nil
          @facet_length          = nil
          @facet_min_length      = nil
          @facet_max_length      = nil
          @facet_has_length      = false
          @facet_total_digits    = nil
          @facet_fraction_digits = nil
          @facet_min_inclusive   = nil
          @facet_max_inclusive   = nil
          @facet_min_exclusive   = nil
          @facet_max_exclusive   = nil
          @facet_has_range       = false
        end

        def compile_fast_path!
          builtin = @effective_builtin || "anySimpleType"
          kind = XsdDatatypes.builtin_kind_id(builtin)
          @builtin_kind = kind
          @ws_mode = XsdDatatypes.ws_mode_id(@effective_ws || XsdDatatypes.default_whitespace(builtin))
          @is_qname_or_notation = (kind == XsdDatatypes::DT_QNAME || kind == XsdDatatypes::DT_NOTATION)

          f = @effective_facets
          if f && !f.empty?
            @facet_pattern_groups  = f[:pattern_groups]
            @facet_patterns        = f[:patterns]
            @facet_enumeration     = f[:enumeration]
            @facet_length          = f[:length]
            @facet_min_length      = f[:minLength]
            @facet_max_length      = f[:maxLength]
            @facet_has_length      = !(@facet_length.nil? && @facet_min_length.nil? && @facet_max_length.nil?)
            @facet_total_digits    = f[:totalDigits]
            @facet_fraction_digits = f[:fractionDigits]
            @facet_min_inclusive   = f[:minInclusive]
            @facet_max_inclusive   = f[:maxInclusive]
            @facet_min_exclusive   = f[:minExclusive]
            @facet_max_exclusive   = f[:maxExclusive]
            @facet_has_range       = !(@facet_min_inclusive.nil? && @facet_max_inclusive.nil? &&
                                       @facet_min_exclusive.nil? && @facet_max_exclusive.nil?)
            if @facet_pattern_groups && @facet_pattern_groups.length == 1 &&
               @facet_pattern_groups[0].length == 1 && @facet_patterns.nil?
              @facet_single_pattern = @facet_pattern_groups[0][0]
              psrcs = f[:pattern_sources]
              if psrcs && psrcs.length == 1 && psrcs[0].length == 1
                compiled = XsdDatatypes.compile_ascii_pattern(psrcs[0][0])
                if compiled
                  @facet_ascii_pat_lo = compiled[0]
                  @facet_ascii_pat_hi = compiled[1]
                  @facet_ascii_pat_len = compiled[0].length
                else
                  @facet_ascii_pat_lo = nil
                  @facet_ascii_pat_hi = nil
                  @facet_ascii_pat_len = 0
                end
              else
                @facet_ascii_pat_lo = nil
                @facet_ascii_pat_hi = nil
                @facet_ascii_pat_len = 0
              end
            else
              @facet_single_pattern = nil
              @facet_ascii_pat_lo = nil
              @facet_ascii_pat_hi = nil
              @facet_ascii_pat_len = 0
            end
          else
            @facet_pattern_groups  = nil
            @facet_patterns        = nil
            @facet_single_pattern  = nil
            @facet_ascii_pat_lo    = nil
            @facet_ascii_pat_hi    = nil
            @facet_ascii_pat_len   = 0
            @facet_enumeration     = nil
            @facet_length          = nil
            @facet_min_length      = nil
            @facet_max_length      = nil
            @facet_has_length      = false
            @facet_total_digits    = nil
            @facet_fraction_digits = nil
            @facet_min_inclusive   = nil
            @facet_max_inclusive   = nil
            @facet_min_exclusive   = nil
            @facet_max_exclusive   = nil
            @facet_has_range       = false
          end

          # Reset fast path & bounds
          @int_min = nil
          @int_max = nil
          @fast_path = FAST_NONE

          return unless @variety == :atomic
          return if @resolved_base && @resolved_base.simple? && @resolved_base.variety != :atomic
          return unless @id_kind.nil?

          if XsdDatatypes.string_family_kind?(kind)
            if !@has_facets
              @fast_path = FAST_STRING_PLAIN
            elsif @facet_single_pattern && @facet_enumeration.nil? && !@facet_has_length && !@facet_has_range
              @fast_path = FAST_STRING_PATTERN
            else
              # Check range bounds are String if present
              range_ok = (!@facet_min_inclusive || @facet_min_inclusive.is_a?(String)) &&
                         (!@facet_max_inclusive || @facet_max_inclusive.is_a?(String)) &&
                         (!@facet_min_exclusive || @facet_min_exclusive.is_a?(String)) &&
                         (!@facet_max_exclusive || @facet_max_exclusive.is_a?(String))
              @fast_path = FAST_STRING_FACETS if range_ok
            end
          elsif XsdDatatypes.integer_kind?(kind)
            bounds = XsdDatatypes::INTEGER_BOUNDS[builtin]
            lo = bounds ? bounds[0] : nil
            hi = bounds ? bounds[1] : nil
            if !@has_facets
              @int_min = lo
              @int_max = hi
              @fast_path = FAST_INTEGER
            elsif @facet_pattern_groups.nil? && @facet_patterns.nil? && @facet_enumeration.nil? &&
                  (@facet_fraction_digits.nil? || @facet_fraction_digits >= 0)
              ok = true
              if @facet_min_inclusive
                if @facet_min_inclusive.is_a?(Integer)
                  lo = lo ? (@facet_min_inclusive > lo ? @facet_min_inclusive : lo) : @facet_min_inclusive
                else
                  ok = false
                end
              end
              if @facet_min_exclusive
                if @facet_min_exclusive.is_a?(Integer)
                  v = @facet_min_exclusive + 1
                  lo = lo ? (v > lo ? v : lo) : v
                else
                  ok = false
                end
              end
              if @facet_max_inclusive
                if @facet_max_inclusive.is_a?(Integer)
                  hi = hi ? (@facet_max_inclusive < hi ? @facet_max_inclusive : hi) : @facet_max_inclusive
                else
                  ok = false
                end
              end
              if @facet_max_exclusive
                if @facet_max_exclusive.is_a?(Integer)
                  v = @facet_max_exclusive - 1
                  hi = hi ? (v < hi ? v : hi) : v
                else
                  ok = false
                end
              end
              if ok
                @int_min = lo
                @int_max = hi
                @fast_path = FAST_INTEGER
              end
            end
          elsif !@has_facets
            if kind == XsdDatatypes::DT_DECIMAL
              @fast_path = FAST_DECIMAL_PLAIN
            elsif kind == XsdDatatypes::DT_DATE
              @fast_path = FAST_DATE_PLAIN
            elsif kind == XsdDatatypes::DT_DATETIME
              @fast_path = FAST_DATETIME_PLAIN
            elsif kind == XsdDatatypes::DT_TIME
              @fast_path = FAST_TIME_PLAIN
            elsif kind == XsdDatatypes::DT_BOOLEAN
              @fast_path = FAST_BOOLEAN_PLAIN
            elsif kind == XsdDatatypes::DT_FLOAT || kind == XsdDatatypes::DT_DOUBLE
              @fast_path = FAST_FLOAT_PLAIN
            elsif kind == XsdDatatypes::DT_NMTOKEN || kind == XsdDatatypes::DT_NCNAME ||
                  kind == XsdDatatypes::DT_ENTITY || kind == XsdDatatypes::DT_ANY_URI ||
                  kind == XsdDatatypes::DT_LANGUAGE || kind == XsdDatatypes::DT_NAME ||
                  kind == XsdDatatypes::DT_HEX_BINARY
              @fast_path = FAST_OTHER_BUILTIN_PLAIN
            end
          end
        end

        def simple?
          true
        end

        def complex?
          false
        end
      end

      class ModelGroup
        attr_reader :kind, :particles, :min_occurs, :max_occurs, :ref
        attr_accessor :resolved_particles, :id, :simple_seq,
                      :seq_decls, :seq_names, :seq_nss, :seq_mins, :seq_maxs, :seq_abstracts, :seq_has_subst

        def initialize(kind, particles, min_occurs, max_occurs, ref = nil)
          @kind               = kind # :sequence, :choice, :all, :group_ref
          @particles          = particles
          @min_occurs         = min_occurs
          @max_occurs         = max_occurs
          @ref                = ref
          @resolved_particles = nil
          @id                 = 0
          @simple_seq         = false
          @seq_decls          = nil
          @seq_names          = nil
          @seq_nss            = nil
          @seq_mins           = nil
          @seq_maxs           = nil
          @seq_abstracts      = nil
          @seq_has_subst      = false
        end
      end

      class GroupDecl
        attr_reader :name, :ns, :key, :group

        def initialize(name, ns, group)
          @name  = name
          @ns    = ns
          @key   = XmlSchema.qname_key(ns, name)
          @group = group
        end
      end

      class ElementDecl
        attr_reader :name, :ns, :key, :type_ref, :inline_type, :ref,
                    :min_occurs, :max_occurs, :nillable, :abstract,
                    :subst_group_ref, :default_val, :fixed_val, :block,
                    :identity_constraints, :is_global, :has_ic
        attr_accessor :resolved_type, :resolved_ref, :id, :subst_members

        def initialize(name, ns, type_ref, inline_type, ref,
                       min_occurs, max_occurs, nillable, abstract,
                       subst_group_ref, default_val, fixed_val, block,
                       identity_constraints, is_global)
          @name                 = name ? -name : nil
          @ns                   = (ns && !ns.empty?) ? -ns : nil
          @key                  = @name ? XmlSchema.qname_key(@ns, @name) : nil
          @type_ref             = type_ref
          @inline_type          = inline_type
          @ref                  = ref
          @min_occurs           = min_occurs
          @max_occurs           = max_occurs
          @nillable             = nillable
          @abstract             = abstract
          @subst_group_ref      = subst_group_ref
          @default_val          = default_val
          @fixed_val            = fixed_val
          @block                = block
          @identity_constraints = identity_constraints
          @has_ic               = !identity_constraints.nil? && !identity_constraints.empty?
          @is_global            = is_global
          @resolved_type        = nil
          @resolved_ref         = nil
          @id                   = 0
          @subst_members        = nil
        end
      end

      class ComplexType
        attr_reader :name, :ns, :key, :abstract, :mixed, :content_kind, :particle,
                    :base_ref, :derivation, :simple_facets, :simple_inline_type,
                    :attributes, :attr_group_refs, :any_attribute
        attr_accessor :resolved, :effective_content_kind, :effective_mixed,
                      :effective_particle, :effective_simple_type,
                      :effective_attrs, :effective_attr_decls, :effective_required_attrs, :effective_any_attr,
                      :simple_seq_particle, :has_required_attrs, :single_required_attr, :attr_decl_count

        def initialize(name, ns, abstract, mixed, content_kind, particle,
                       base_ref, derivation, simple_facets, simple_inline_type,
                       attributes, attr_group_refs, any_attribute)
          @name                     = name
          @ns                       = ns
          @key                      = name ? XmlSchema.qname_key(ns, name) : nil
          @abstract                 = abstract
          @mixed                    = mixed
          @content_kind             = content_kind # :empty, :simple, :element_only, :mixed, :any
          @particle                 = particle
          @base_ref                 = base_ref
          @derivation               = derivation # nil, :extension, :restriction
          @simple_facets            = simple_facets
          @simple_inline_type       = simple_inline_type
          @attributes               = attributes
          @attr_group_refs          = attr_group_refs
          @any_attribute            = any_attribute
          @resolved                 = false
          @effective_content_kind   = content_kind
          @effective_mixed          = mixed
          @effective_particle       = particle
          @effective_simple_type    = nil
          @effective_attrs          = {}
          @effective_attr_decls     = []
          @effective_required_attrs = []
          @effective_any_attr       = any_attribute
          @simple_seq_particle      = nil
          @has_required_attrs       = false
          @single_required_attr     = nil
          @attr_decl_count          = 0
        end

        def simple?
          false
        end

        def complex?
          true
        end
      end

      # Built-in xs:anyType singleton
      ANY_TYPE = ComplexType.new("anyType", XSD_NS, false, true, :any, nil, nil, nil, nil, nil, [], [], Wildcard.new(:any, nil, nil, :lax, 0, UNBOUNDED))
      ANY_TYPE.resolved = true
      ANY_TYPE.effective_content_kind = :any
      ANY_TYPE.effective_mixed = true
      ANY_TYPE.effective_any_attr = Wildcard.new(:any, nil, nil, :lax, 0, UNBOUNDED)

      # Cache built-in SimpleType instances
      BUILTIN_TYPES = {}
      XsdDatatypes::BUILTIN_WHITESPACE.each do |name, ws|
        st = SimpleType.new(name, XSD_NS, :atomic, nil, name, nil, nil, nil, nil, {}, ws)
        st.resolved = true
        st.effective_builtin = name
        st.effective_ws = ws
        st.effective_facets = {}
        st.id_kind = case name
        when "ID" then :id
        when "IDREF" then :idref
        when "IDREFS" then :idrefs
        end
        st.compile_fast_path!
        BUILTIN_TYPES[name] = st
      end
      ANY_SIMPLE_TYPE = BUILTIN_TYPES["anySimpleType"]
      if defined?(Ractor)
        Ractor.make_shareable(ANY_TYPE)
        Ractor.make_shareable(BUILTIN_TYPES)
      else
        ANY_TYPE.freeze
        BUILTIN_TYPES.freeze
      end

      # --- Compiled Schema Container ---

      class CompiledSchema
        attr_reader :elements, :types, :attributes, :attr_groups, :groups,
                    :subst_groups, :target_namespace, :errors

        def initialize(target_namespace)
          @target_namespace = target_namespace
          @elements         = {}
          @types            = {}
          @attributes       = {}
          @attr_groups      = {}
          @groups           = {}
          @subst_groups     = {}
          @errors           = []
          @next_particle_id = 1
        end

        def alloc_particle_id
          id = @next_particle_id
          @next_particle_id += 1
          id
        end

        def lookup_type(ns, local)
          return nil if local.nil?
          if ns == XSD_NS
            return ANY_TYPE if local == "anyType"
            return BUILTIN_TYPES[local] if BUILTIN_TYPES.key?(local)
          end
          @types[XmlSchema.qname_key(ns, local)]
        end

        def lookup_element(ns, local)
          return nil if local.nil?

          @elements[XmlSchema.qname_key(ns, local)]
        end

        def lookup_attribute(ns, local)
          return nil if local.nil?

          @attributes[XmlSchema.qname_key(ns, local)]
        end

        def lookup_attr_group(ns, local)
          return nil if local.nil?

          @attr_groups[XmlSchema.qname_key(ns, local)]
        end

        def lookup_group(ns, local)
          return nil if local.nil?

          @groups[XmlSchema.qname_key(ns, local)]
        end

        def validate_document(doc)
          Validator.new(self, doc, record_path: true).validate
        end

        def validate_file(filename)
          doc = Nokogiri::XML::Document.parse(File.read(filename), filename)
          if !doc.errors.empty? || doc.root.nil?
            msg = doc.errors.first ? doc.errors.first.message : "The document has no document element."
            return [Nokogiri::XML::SyntaxError.new(
              msg,
              domain: XML_FROM_SCHEMASV,
              code: 1845,
              level: ERR_LEVEL_ERROR,
              file: filename,
              line: doc.errors.first ? doc.errors.first.line : -1,
              column: 0,
              path: nil,
            )]
          end
          Validator.new(self, doc, record_path: false).validate
        rescue SystemCallError => e
          [Nokogiri::XML::SyntaxError.new(e.message, domain: XML_FROM_SCHEMASV, level: ERR_LEVEL_ERROR, file: filename, line: 0, column: 0, path: nil)]
        end
      end

      # --- Schema Compiler ---

      class Compiler
        def self.compile(doc, parse_options)
          new(doc, parse_options).compile
        end

        def initialize(doc, parse_options)
          @doc           = doc
          @parse_options = parse_options.to_i
          @nonet         = (@parse_options & Nokogiri::XML::ParseOptions::NONET) != 0
          @loaded_files  = {}
          @schema        = nil
          @resolving     = {}.compare_by_identity
        end

        def compile
          if @doc.errors && !@doc.errors.empty?
            err = Nokogiri::XML::SyntaxError.aggregate(@doc.errors)
            raise err if err
          end

          root = @doc.root
          if root.nil?
            raise Nokogiri::XML::SyntaxError.new(
              "The schema document has no root element.",
              domain: XML_FROM_SCHEMASP,
              level: ERR_LEVEL_FATAL,
              file: @doc.url,
              line: 0,
              column: 0,
            )
          end

          unless xsd_elem?(root, "schema")
            raise Nokogiri::XML::SyntaxError.new(
              "The root element '#{root._name}' is not an XML Schema 'schema' element.",
              domain: XML_FROM_SCHEMASP,
              level: ERR_LEVEL_FATAL,
              file: @doc.url,
              line: root._line,
              column: 0,
            )
          end

          tns = attr_val(root, "targetNamespace")
          tns = nil if tns && tns.empty?
          @schema = CompiledSchema.new(tns)

          base_uri = @doc.url
          if base_uri && !base_uri.empty? && XsdDatatypes.local_resource?(base_uri)
            canon = File.expand_path(base_uri) rescue base_uri
            @loaded_files[[canon, tns]] = true
          end

          load_schema_element(root, base_uri, tns)
          resolve_all!
          validate_resolved_components!
          check_attribute_derivations!
          check_substitution_cycles!
          mark_simple_sequences!
          check_schema_consistency!
          @schema
        end

        private

        def xsd_elem?(node, local_name = nil)
          return false unless node._node_type == Nokogiri::XML::Node::ELEMENT_NODE

          ns = node._namespace
          return false unless ns && ns.href == XSD_NS

          local_name.nil? || node._name == local_name
        end

        def attr_val(elem, attr_name)
          attrs = elem._attrs
          return nil unless attrs

          i = 0
          len = attrs.length
          while i < len
            if attrs[i] == attr_name && attrs[i + 2].nil?
              return attrs[i + 1]
            end
            i += 4
          end
          nil
        end

        def schema_error!(message, node = nil)
          raise Nokogiri::XML::SyntaxError.new(
            message,
            domain: XML_FROM_SCHEMASP,
            code: 0,
            level: ERR_LEVEL_ERROR,
            file: @doc.url,
            line: node ? node._line : 0,
            column: 0,
          )
        end

        def xsd_children(elem)
          children = []
          child = elem._first_child
          while child
            children << child if xsd_elem?(child)
            child = child._next_sibling
          end
          children
        end

        def validate_schema_syntax!(schema_elem)
          walk = lambda do |elem|
            if xsd_elem?(elem, "annotation")
              attrs = elem._attrs
              i = 0
              while attrs && i < attrs.length
                name = attrs[i]
                ns = attrs[i + 2]
                schema_error!("annotation has an invalid attribute '#{name}'.", elem) unless (ns && ns != XSD_NS) || (name == "id" && ns.nil?)
                i += 4
              end
              child = elem._first_child
              while child
                if child._node_type == Nokogiri::XML::Node::ELEMENT_NODE &&
                   !(xsd_elem?(child, "appinfo") || xsd_elem?(child, "documentation"))
                  schema_error!("annotation content must contain only appinfo or documentation.", child)
                end
                child = child._next_sibling
              end
            elsif xsd_elem?(elem, "element")
              validate_element_syntax!(elem, elem._parent == schema_elem)
            elsif xsd_elem?(elem, "attribute")
              validate_attribute_syntax!(elem, elem._parent == schema_elem, attr_val(schema_elem, "targetNamespace"))
            end
            child = elem._first_child
            while child
              walk.call(child) if child._node_type == Nokogiri::XML::Node::ELEMENT_NODE
              child = child._next_sibling
            end
          end
          walk.call(schema_elem)
        end

        def validate_element_syntax!(elem, is_global)
          name = attr_val(elem, "name")
          ref = attr_val(elem, "ref")
          schema_error!("an element declaration must have a name and must not have a ref.", elem) if is_global && (name.nil? || name.empty? || ref)
          schema_error!("exactly one of name or ref must be present on an element declaration.", elem) if !is_global && ((name.nil? || name.empty?) == (ref.nil? || ref.empty?))
          schema_error!("element default and fixed are mutually exclusive.", elem) if attr_val(elem, "default") && attr_val(elem, "fixed")
          children = xsd_children(elem)
          has_inline = children.any? { |child| child._name == "simpleType" || child._name == "complexType" }
          schema_error!("element type and inline type are mutually exclusive.", elem) if attr_val(elem, "type") && has_inline
          min_s = attr_val(elem, "minOccurs")
          max_s = attr_val(elem, "maxOccurs")
          min_o, max_o = parse_occurs(elem)
          schema_error!("invalid minOccurs value.", elem) if min_s && (min_s !~ /\A\d+\z/ || min_o < 0)
          schema_error!("invalid maxOccurs value.", elem) if max_s && max_s != "unbounded" && (max_s !~ /\A\d+\z/ || max_o < 1)
          schema_error!("maxOccurs must be greater than or equal to minOccurs.", elem) if max_o != UNBOUNDED && max_o < min_o
          if ref
            forbidden = %w[name type nillable default fixed form block substitutionGroup abstract final]
            schema_error!("an element ref cannot be combined with '#{forbidden.find { |attr| attr_val(elem, attr) }}'.", elem) if forbidden.any? { |attr| !attr_val(elem, attr).nil? }
            schema_error!("an element ref cannot have inline type or identity constraints.", elem) if children.any? { |child| %w[simpleType complexType key keyref unique].include?(child._name) }
          end
        end

        def validate_attribute_syntax!(elem, is_global, target_ns)
          name = attr_val(elem, "name")
          ref = attr_val(elem, "ref")
          schema_error!("global attributes must be named declarations.", elem) if is_global && (name.nil? || name.empty? || ref)
          schema_error!("exactly one of name or ref must be present on an attribute declaration.", elem) if !is_global && (name.nil? || name.empty?) == (ref.nil? || ref.empty?)
          schema_error!("attribute default and fixed are mutually exclusive.", elem) if attr_val(elem, "default") && attr_val(elem, "fixed")
          if attr_val(elem, "default") && attr_val(elem, "use") && attr_val(elem, "use") != "optional"
            schema_error!("attribute use must be optional when default is present.", elem)
          end
          has_inline = xsd_children(elem).any? { |child| child._name == "simpleType" }
          schema_error!("attribute type and inline simpleType are mutually exclusive.", elem) if attr_val(elem, "type") && has_inline
          if ref
            forbidden = %w[name form type]
            schema_error!("an attribute ref cannot be combined with '#{forbidden.find { |attr| !attr_val(elem, attr).nil? }}'.", elem) if forbidden.any? { |attr| !attr_val(elem, attr).nil? }
            schema_error!("an attribute ref cannot have an inline simpleType.", elem) if has_inline
          end
          schema_error!("the attribute name 'xmlns' is reserved.", elem) if name == "xmlns"
          form = attr_val(elem, "form")
          attr_ns = is_global ? target_ns : (form == "qualified" ? target_ns : nil)
          schema_error!("attributes cannot be declared in the XML Schema instance namespace.", elem) if attr_ns == XSI_NS
        end

        # Resolve a QName string (like "xs:string", "ds:KeyInfo", "USAddress")
        # using in-scope namespaces of `elem`.
        def resolve_qname(elem, qname_str, default_tns = nil)
          return nil if qname_str.nil? || qname_str.empty?

          qname_str = qname_str.strip
          if (colon = qname_str.byteindex(":"))
            prefix = qname_str.byteslice(0, colon)
            local  = qname_str.byteslice(colon + 1, qname_str.bytesize - colon - 1)
            uri = lookup_ns_uri(elem, prefix)
            [uri, local]
          else
            uri = lookup_ns_uri(elem, nil)
            # For chameleon includes, an unprefixed QName with no default xmlns refers to effective targetNamespace
            uri = default_tns if uri.nil? && default_tns
            [uri, qname_str]
          end
        end

        def lookup_ns_uri(elem, prefix)
          return XML_NS if prefix == "xml"

          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                if prefix.nil?
                  if ns.prefix.nil? || ns.prefix.empty?
                    return ns.href.empty? ? nil : ns.href
                  end
                elsif ns.prefix == prefix
                  return ns.href.empty? ? nil : ns.href
                end
                i += 1
              end
            end
            cur = cur._parent
          end
          nil
        end

        def collect_ns_map(elem)
          map = {}
          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                p = (ns.prefix.nil? || ns.prefix.empty?) ? nil : ns.prefix
                map[p] = ns.href unless map.key?(p)
                i += 1
              end
            end
            cur = cur._parent
          end
          map
        end

        def parse_occurs(elem)
          min_s = attr_val(elem, "minOccurs")
          max_s = attr_val(elem, "maxOccurs")
          min_o = min_s ? min_s.to_i : 1
          max_o = if max_s.nil?
            1
          elsif max_s == "unbounded"
            UNBOUNDED
          else
            max_s.to_i
          end
          [min_o, max_o]
        end

        def load_schema_element(schema_elem, base_uri, override_tns = nil)
          validate_schema_syntax!(schema_elem)
          declared_tns = attr_val(schema_elem, "targetNamespace")
          declared_tns = nil if declared_tns && declared_tns.empty?
          chameleon = declared_tns.nil? && !override_tns.nil?
          tns = declared_tns || override_tns
          chameleon_tns = chameleon ? tns : nil

          elem_form_default = attr_val(schema_elem, "elementFormDefault") || "unqualified"
          attr_form_default = attr_val(schema_elem, "attributeFormDefault") || "unqualified"
          block_default     = attr_val(schema_elem, "blockDefault") || ""

          ctx = {
            tns: tns,
            chameleon_tns: chameleon_tns,
            elem_form_default: elem_form_default,
            attr_form_default: attr_form_default,
            block_default: block_default,
            base_uri: base_uri,
          }

          child = schema_elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "include"
                handle_include(child, ctx)
              when "import"
                handle_import(child, ctx)
              when "redefine"
                handle_redefine(child, ctx)
              when "element"
                decl = compile_element(child, ctx, true)
                store_global_component!(@schema.elements, decl, child, "element")
              when "complexType"
                ct = compile_complex_type(child, ctx, true)
                store_global_component!(@schema.types, ct, child, "type")
              when "simpleType"
                st = compile_simple_type(child, ctx, true)
                store_global_component!(@schema.types, st, child, "type")
              when "attribute"
                ad = compile_attribute(child, ctx, true)
                store_global_component!(@schema.attributes, ad, child, "attribute")
              when "attributeGroup"
                ag = compile_attribute_group(child, ctx)
                store_global_component!(@schema.attr_groups, ag, child, "attributeGroup")
              when "group"
                gd = compile_group_decl(child, ctx)
                store_global_component!(@schema.groups, gd, child, "group")
              end
            end
            child = child._next_sibling
          end
        end

        def store_global_component!(collection, component, elem, kind)
          return unless component && component.key

          schema_error!("duplicate global #{kind} declaration '#{component.key}'.", elem) if collection.key?(component.key)
          collection[component.key] = component
        end

        def handle_include(elem, ctx)
          loc = attr_val(elem, "schemaLocation")
          return if loc.nil? || loc.empty?

          load_external_schema(loc, ctx[:base_uri], ctx[:tns], elem: elem)
        end

        def handle_import(elem, ctx)
          loc = attr_val(elem, "schemaLocation")
          return if loc.nil? || loc.empty?

          ns = attr_val(elem, "namespace")
          ns = nil if ns && ns.empty?
          load_external_schema(loc, ctx[:base_uri], ns, is_import: true, elem: elem)
        end

        def handle_redefine(elem, ctx)
          loc = attr_val(elem, "schemaLocation")
          load_external_schema(loc, ctx[:base_uri], ctx[:tns], elem: elem) if loc && !loc.empty?

          # Process inline redefinitions
          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "complexType"
                ct = compile_complex_type(child, ctx, true)
                @schema.types[ct.key] = ct if ct && ct.key
              when "simpleType"
                st = compile_simple_type(child, ctx, true)
                @schema.types[st.key] = st if st && st.key
              when "attributeGroup"
                ag = compile_attribute_group(child, ctx)
                @schema.attr_groups[ag.key] = ag if ag && ag.key
              when "group"
                gd = compile_group_decl(child, ctx)
                @schema.groups[gd.key] = gd if gd && gd.key
              end
            end
            child = child._next_sibling
          end
        end

        def load_external_schema(loc, base_uri, expected_tns, is_import: false, elem: nil)
          # Never access network resources (LIBXML_HTTP_ENABLED is false, and NONET blocks remote URIs)
          unless XsdDatatypes.local_resource?(loc, base_uri)
            return
          end

          path = XsdDatatypes.resolve_local_path(loc, base_uri)
          if path.nil?
            schema_error!("failed to load imported schema '#{loc}'.", elem) if is_import
            return
          end

          canon = File.realpath(path) rescue File.expand_path(path)
          override_tns = is_import ? nil : expected_tns
          dedup_key = [canon, override_tns]
          return if @loaded_files[dedup_key]

          @loaded_files[dedup_key] = true

          ext_doc = Nokogiri::XML::Document.parse(File.read(path), path)
          return if ext_doc.root.nil? || !xsd_elem?(ext_doc.root, "schema")

          external_tns = attr_val(ext_doc.root, "targetNamespace")
          external_tns = nil if external_tns && external_tns.empty?
          if !is_import && external_tns && external_tns != expected_tns
            schema_error!("included schema targetNamespace '#{external_tns}' differs from '#{expected_tns}'.", elem)
          end
          load_schema_element(ext_doc.root, path, override_tns)
        rescue SystemCallError
          nil
        end

        def compile_element(elem, ctx, is_global)
          ref_s = attr_val(elem, "ref")
          min_o, max_o = is_global ? [1, 1] : parse_occurs(elem)

          if ref_s && !is_global
            ref_qn = resolve_qname(elem, ref_s, ctx[:chameleon_tns])
            decl = ElementDecl.new(nil, nil, nil, nil, ref_qn, min_o, max_o, false, false, nil, nil, nil, "", [], false)
            decl.id = @schema.alloc_particle_id
            return decl
          end

          name = attr_val(elem, "name")
          return nil if name.nil? || name.empty?

          ns = if is_global
            ctx[:tns]
          else
            form = attr_val(elem, "form") || ctx[:elem_form_default]
            form == "qualified" ? ctx[:tns] : nil
          end

          type_s = attr_val(elem, "type")
          type_ref = type_s ? resolve_qname(elem, type_s, ctx[:chameleon_tns]) : nil

          nillable = attr_val(elem, "nillable") == "true" || attr_val(elem, "nillable") == "1"
          abstract = attr_val(elem, "abstract") == "true" || attr_val(elem, "abstract") == "1"
          subst_s  = attr_val(elem, "substitutionGroup")
          subst_ref = subst_s ? resolve_qname(elem, subst_s, ctx[:chameleon_tns]) : nil
          default_val = attr_val(elem, "default")
          fixed_val   = attr_val(elem, "fixed")
          block       = attr_val(elem, "block") || ctx[:block_default]

          inline_type = nil
          ics = []

          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "complexType"
                inline_type = compile_complex_type(child, ctx, false)
              when "simpleType"
                inline_type = compile_simple_type(child, ctx, false)
              when "unique", "key", "keyref"
                ic = compile_identity_constraint(child, ctx)
                ics << ic if ic
              end
            end
            child = child._next_sibling
          end

          decl = ElementDecl.new(
            name, ns, type_ref, inline_type, nil,
            min_o, max_o, nillable, abstract,
            subst_ref, default_val, fixed_val, block,
            ics, is_global,
          )
          decl.id = @schema.alloc_particle_id
          decl
        end

        def compile_identity_constraint(elem, ctx)
          kind = elem._name.to_sym
          name = attr_val(elem, "name")
          refer_s = attr_val(elem, "refer")
          refer_ref = refer_s ? resolve_qname(elem, refer_s, ctx[:chameleon_tns]) : nil
          selector = nil
          fields = []
          ns_map = collect_ns_map(elem)

          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "selector"
                selector = attr_val(child, "xpath")
              when "field"
                f = attr_val(child, "xpath")
                fields << f if f
              end
            end
            child = child._next_sibling
          end

          return nil unless selector && !fields.empty?

          IdentityConstraint.new(kind, name, ctx[:tns], refer_ref, selector, fields, ns_map)
        end

        def compile_attribute(elem, ctx, is_global)
          use_s = attr_val(elem, "use") || "optional"
          use = case use_s
          when "required" then :required
          when "prohibited" then :prohibited
          else :optional
          end
          default_val = attr_val(elem, "default")
          fixed_val   = attr_val(elem, "fixed")

          ref_s = attr_val(elem, "ref")
          if ref_s && !is_global
            ref_qn = resolve_qname(elem, ref_s, ctx[:chameleon_tns])
            return AttributeDecl.new(nil, nil, nil, nil, ref_qn, use, default_val, fixed_val)
          end

          name = attr_val(elem, "name")
          return nil if name.nil? || name.empty?

          ns = if is_global
            ctx[:tns]
          else
            form = attr_val(elem, "form") || ctx[:attr_form_default]
            form == "qualified" ? ctx[:tns] : nil
          end

          type_s = attr_val(elem, "type")
          type_ref = type_s ? resolve_qname(elem, type_s, ctx[:chameleon_tns]) : nil
          inline_type = nil

          child = elem._first_child
          while child
            if xsd_elem?(child, "simpleType")
              inline_type = compile_simple_type(child, ctx, false)
              break
            end
            child = child._next_sibling
          end

          AttributeDecl.new(name, ns, type_ref, inline_type, nil, use, default_val, fixed_val)
        end

        def compile_attribute_group(elem, ctx)
          name = attr_val(elem, "name")
          return nil if name.nil? || name.empty?

          attrs = []
          ag_refs = []
          any_attr = nil

          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "attribute"
                ad = compile_attribute(child, ctx, false)
                attrs << ad if ad
              when "attributeGroup"
                rs = attr_val(child, "ref")
                ag_refs << resolve_qname(child, rs, ctx[:chameleon_tns]) if rs
              when "anyAttribute"
                any_attr = compile_wildcard(child, ctx, true)
              end
            end
            child = child._next_sibling
          end

          AttributeGroupDecl.new(name, ctx[:tns], attrs, ag_refs, any_attr)
        end

        def compile_group_decl(elem, ctx)
          name = attr_val(elem, "name")
          return nil if name.nil? || name.empty?

          group = nil
          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "sequence", "choice", "all"
                group = compile_model_group(child, ctx)
                break
              end
            end
            child = child._next_sibling
          end

          GroupDecl.new(name, ctx[:tns], group)
        end

        def compile_model_group(elem, ctx)
          kind = elem._name.to_sym
          min_o, max_o = parse_occurs(elem)
          particles = []

          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "element"
                e = compile_element(child, ctx, false)
                particles << e if e
              when "sequence", "choice", "all"
                particles << compile_model_group(child, ctx)
              when "group"
                rs = attr_val(child, "ref")
                if rs
                  gmin, gmax = parse_occurs(child)
                  mg = ModelGroup.new(:group_ref, [], gmin, gmax, resolve_qname(child, rs, ctx[:chameleon_tns]))
                  mg.id = @schema.alloc_particle_id
                  particles << mg
                end
              when "any"
                particles << compile_wildcard(child, ctx, false)
              end
            end
            child = child._next_sibling
          end

          mg = ModelGroup.new(kind, particles, min_o, max_o)
          mg.id = @schema.alloc_particle_id
          mg
        end

        def compile_wildcard(elem, ctx, is_attr)
          ns_s = attr_val(elem, "namespace") || "##any"
          pc_s = attr_val(elem, "processContents") || "strict"
          pc = case pc_s
          when "lax" then :lax
          when "skip" then :skip
          else :strict
          end
          min_o, max_o = is_attr ? [0, UNBOUNDED] : parse_occurs(elem)

          case ns_s.strip
          when "##any"
            Wildcard.new(:any, ctx[:tns], nil, pc, min_o, max_o)
          when "##other"
            Wildcard.new(:other, ctx[:tns], nil, pc, min_o, max_o)
          else
            allowed = ns_s.strip.split(/\s+/).map do |tok|
              case tok
              when "##targetNamespace" then ctx[:tns]
              when "##local" then nil
              else tok
              end
            end
            Wildcard.new(:list, ctx[:tns], allowed, pc, min_o, max_o)
          end
        end

        def compile_simple_type(elem, ctx, is_global)
          name = is_global ? attr_val(elem, "name") : nil
          ns   = is_global ? ctx[:tns] : nil

          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "restriction"
                base_s = attr_val(child, "base")
                base_ref = base_s ? resolve_qname(child, base_s, ctx[:chameleon_tns]) : nil
                inline_base = nil
                facets, ws = parse_facets(child)
                # Check for inline <xs:simpleType> base inside <xs:restriction>
                rc = child._first_child
                while rc
                  if xsd_elem?(rc, "simpleType")
                    inline_base = compile_simple_type(rc, ctx, false)
                    break
                  end
                  rc = rc._next_sibling
                end
                st = SimpleType.new(name, ns, :atomic, base_ref, nil, nil, inline_base, nil, nil, facets, ws)
                return st
              when "list"
                it_s = attr_val(child, "itemType")
                it_ref = it_s ? resolve_qname(child, it_s, ctx[:chameleon_tns]) : nil
                it_inline = nil
                lc = child._first_child
                while lc
                  if xsd_elem?(lc, "simpleType")
                    it_inline = compile_simple_type(lc, ctx, false)
                    break
                  end
                  lc = lc._next_sibling
                end
                return SimpleType.new(name, ns, :list, nil, nil, it_ref, it_inline, nil, nil, {}, "collapse")
              when "union"
                mt_s = attr_val(child, "memberTypes")
                mt_refs = mt_s ? mt_s.strip.split(/\s+/).map { |t| resolve_qname(child, t, ctx[:chameleon_tns]) } : []
                mt_inlines = []
                uc = child._first_child
                while uc
                  if xsd_elem?(uc, "simpleType")
                    mt_inlines << compile_simple_type(uc, ctx, false)
                  end
                  uc = uc._next_sibling
                end
                return SimpleType.new(name, ns, :union, nil, nil, nil, nil, mt_refs, mt_inlines, {}, nil)
              end
            end
            child = child._next_sibling
          end

          SimpleType.new(name, ns, :atomic, [XSD_NS, "anySimpleType"], "anySimpleType", nil, nil, nil, nil, {}, "preserve")
        end

        def parse_facets(container)
          facets = {}
          ws = nil
          patterns = []
          pattern_srcs = []
          enums = []

          c = container._first_child
          while c
            if xsd_elem?(c)
              val = attr_val(c, "value")
              if val
                case c._name
                when "enumeration"
                  enums << val
                when "pattern"
                  patterns << XsdDatatypes.compile_xsd_regex(val)
                  pattern_srcs << val
                when "minLength"
                  facets[:minLength] = val.to_i
                when "maxLength"
                  facets[:maxLength] = val.to_i
                when "length"
                  facets[:length] = val.to_i
                when "minInclusive"
                  facets[:minInclusive] = val
                when "maxInclusive"
                  facets[:maxInclusive] = val
                when "minExclusive"
                  facets[:minExclusive] = val
                when "maxExclusive"
                  facets[:maxExclusive] = val
                when "totalDigits"
                  facets[:totalDigits] = val.to_i
                when "fractionDigits"
                  facets[:fractionDigits] = val.to_i
                when "whiteSpace"
                  ws = val
                end
              end
            end
            c = c._next_sibling
          end

          facets[:enumeration] = enums unless enums.empty?
          unless patterns.empty?
            facets[:pattern_groups] = [patterns]
            facets[:pattern_sources] = [pattern_srcs]
          end
          [facets, ws]
        end

        def compile_complex_type(elem, ctx, is_global)
          name = is_global ? attr_val(elem, "name") : nil
          ns   = is_global ? ctx[:tns] : nil
          abstract = attr_val(elem, "abstract") == "true" || attr_val(elem, "abstract") == "1"
          mixed_attr = attr_val(elem, "mixed")
          mixed = mixed_attr == "true" || mixed_attr == "1"

          particle = nil
          attrs = []
          ag_refs = []
          any_attr = nil
          base_ref = nil
          derivation = nil
          content_kind = :empty
          simple_facets = nil
          simple_inline = nil

          child = elem._first_child
          while child
            if xsd_elem?(child)
              case child._name
              when "simpleContent"
                content_kind = :simple
                sc = child._first_child
                while sc
                  if xsd_elem?(sc) && (sc._name == "extension" || sc._name == "restriction")
                    derivation = sc._name.to_sym
                    bs = attr_val(sc, "base")
                    base_ref = bs ? resolve_qname(sc, bs, ctx[:chameleon_tns]) : nil
                    if derivation == :restriction
                      simple_facets, _ws = parse_facets(sc)
                    end
                    collect_attributes_and_inline_simple(sc, ctx, attrs, ag_refs) do |aa, st|
                      any_attr = aa if aa
                      simple_inline = st if st
                    end
                    break
                  end
                  sc = sc._next_sibling
                end
              when "complexContent"
                cc_mixed = attr_val(child, "mixed")
                mixed = (cc_mixed == "true" || cc_mixed == "1") if cc_mixed
                cc = child._first_child
                while cc
                  if xsd_elem?(cc) && (cc._name == "extension" || cc._name == "restriction")
                    derivation = cc._name.to_sym
                    bs = attr_val(cc, "base")
                    base_ref = bs ? resolve_qname(cc, bs, ctx[:chameleon_tns]) : nil
                    particle, any_attr = parse_complex_body(cc, ctx, attrs, ag_refs, any_attr)
                    content_kind = if mixed
                      :mixed
                    elsif particle
                      :element_only
                    else
                      :empty
                    end
                    break
                  end
                  cc = cc._next_sibling
                end
              when "sequence", "choice", "all"
                particle = compile_model_group(child, ctx)
                content_kind = mixed ? :mixed : :element_only
              when "group"
                rs = attr_val(child, "ref")
                if rs
                  gmin, gmax = parse_occurs(child)
                  particle = ModelGroup.new(:group_ref, [], gmin, gmax, resolve_qname(child, rs, ctx[:chameleon_tns]))
                  particle.id = @schema.alloc_particle_id
                  content_kind = mixed ? :mixed : :element_only
                end
              when "attribute"
                ad = compile_attribute(child, ctx, false)
                attrs << ad if ad
              when "attributeGroup"
                rs = attr_val(child, "ref")
                ag_refs << resolve_qname(child, rs, ctx[:chameleon_tns]) if rs
              when "anyAttribute"
                any_attr = compile_wildcard(child, ctx, true)
              end
            end
            child = child._next_sibling
          end

          content_kind = :mixed if mixed && content_kind == :empty

          ComplexType.new(
            name, ns, abstract, mixed, content_kind, particle,
            base_ref, derivation, simple_facets, simple_inline,
            attrs, ag_refs, any_attr,
          )
        end

        def parse_complex_body(container, ctx, attrs, ag_refs, any_attr)
          particle = nil
          c = container._first_child
          while c
            if xsd_elem?(c)
              case c._name
              when "sequence", "choice", "all"
                particle = compile_model_group(c, ctx)
              when "group"
                rs = attr_val(c, "ref")
                if rs
                  gmin, gmax = parse_occurs(c)
                  particle = ModelGroup.new(:group_ref, [], gmin, gmax, resolve_qname(c, rs, ctx[:chameleon_tns]))
                  particle.id = @schema.alloc_particle_id
                end
              when "attribute"
                ad = compile_attribute(c, ctx, false)
                attrs << ad if ad
              when "attributeGroup"
                rs = attr_val(c, "ref")
                ag_refs << resolve_qname(c, rs, ctx[:chameleon_tns]) if rs
              when "anyAttribute"
                any_attr = compile_wildcard(c, ctx, true)
              end
            end
            c = c._next_sibling
          end
          [particle, any_attr]
        end

        def collect_attributes_and_inline_simple(container, ctx, attrs, ag_refs)
          c = container._first_child
          while c
            if xsd_elem?(c)
              case c._name
              when "attribute"
                ad = compile_attribute(c, ctx, false)
                attrs << ad if ad
              when "attributeGroup"
                rs = attr_val(c, "ref")
                ag_refs << resolve_qname(c, rs, ctx[:chameleon_tns]) if rs
              when "anyAttribute"
                yield compile_wildcard(c, ctx, true), nil
              when "simpleType"
                yield nil, compile_simple_type(c, ctx, false)
              end
            end
            c = c._next_sibling
          end
        end

        # --- Phase 2: Reference & Derivation Resolution ---

        def resolve_all!
          @schema.types.each_value { |t| resolve_type(t) }
          @schema.attributes.each_value { |a| resolve_attribute(a) }
          @schema.groups.each_value { |g| resolve_particle(g.group) if g.group }
          @schema.elements.each_value { |e| resolve_element(e) }
          build_substitution_groups!
        end

        def validate_resolved_components!
          seen = {}.compare_by_identity
          validate_type = nil
          check_type_ref = lambda do |ref|
            return unless ref
            schema_error!("unresolved type reference '#{ref[1]}' in namespace '#{ref[0]}'.") unless @schema.lookup_type(ref[0], ref[1])
          end
          check_attribute = lambda do |ad|
            return if ad.nil? || seen[ad]
            seen[ad] = true
            if ad.ref && !@schema.lookup_attribute(ad.ref[0], ad.ref[1])
              schema_error!("unresolved attribute reference '#{ad.ref[1]}'.")
            end
            check_type_ref.call(ad.type_ref)
            validate_type.call(ad.inline_type) if ad.inline_type
          end
          check_particle = nil
          check_element = lambda do |decl|
            return if decl.nil? || seen[decl]
            seen[decl] = true
            if decl.ref && !@schema.lookup_element(decl.ref[0], decl.ref[1])
              schema_error!("unresolved element reference '#{decl.ref[1]}'.")
            end
            if decl.subst_group_ref && !@schema.lookup_element(decl.subst_group_ref[0], decl.subst_group_ref[1])
              schema_error!("unresolved substitutionGroup reference '#{decl.subst_group_ref[1]}'.")
            end
            check_type_ref.call(decl.type_ref)
            validate_type.call(decl.inline_type) if decl.inline_type
            validate_type.call(decl.resolved_type) if decl.resolved_type && decl.resolved_type != ANY_TYPE
          end
          check_particle = lambda do |particle|
            next if particle.nil?
            if particle.is_a?(ElementDecl)
              check_element.call(particle)
            elsif particle.is_a?(ModelGroup) && !seen[particle]
              seen[particle] = true
              if particle.kind == :group_ref && !@schema.lookup_group(particle.ref[0], particle.ref[1])
                schema_error!("unresolved model group reference '#{particle.ref[1]}'.")
              end
              (particle.resolved_particles || particle.particles).each { |sub| check_particle.call(sub) }
            end
          end
          validate_type = lambda do |type|
            return if type.nil? || seen[type]
            seen[type] = true
            if type.simple?
              check_type_ref.call(type.base_ref)
              check_type_ref.call(type.item_type_ref)
              type.member_type_refs&.each { |ref| check_type_ref.call(ref) }
              validate_type.call(type.item_inline_type) if type.item_inline_type
              type.member_inline_types&.each { |inline| validate_type.call(inline) }
            else
              check_type_ref.call(type.base_ref)
              check_particle.call(type.effective_particle || type.particle)
              type.attributes.each { |ad| check_attribute.call(ad) }
              type.attr_group_refs.each do |ref|
                schema_error!("unresolved attributeGroup reference '#{ref[1]}'.") unless @schema.lookup_attr_group(ref[0], ref[1])
              end
              validate_type.call(type.simple_inline_type) if type.simple_inline_type
            end
          end
          @schema.types.each_value { |type| validate_type.call(type) }
          @schema.elements.each_value { |decl| check_element.call(decl) }
          @schema.attributes.each_value { |ad| check_attribute.call(ad) }
          @schema.attr_groups.each_value do |group|
            group.attr_group_refs.each do |ref|
              schema_error!("unresolved attributeGroup reference '#{ref[1]}'.") unless @schema.lookup_attr_group(ref[0], ref[1])
            end
            group.attributes.each { |ad| check_attribute.call(ad) }
          end
          @schema.groups.each_value { |group| check_particle.call(group.group) }
        end

        def check_attribute_derivations!
          complex_types = []
          visited = {}.compare_by_identity
          visit = nil
          visit = lambda do |object|
            return if object.nil? || visited[object]
            visited[object] = true
            case object
            when ComplexType
              complex_types << object
              visit.call(object.effective_particle || object.particle)
              object.attributes.each { |ad| visit.call(ad.inline_type) }
              object.effective_attrs.each_value { |ad| visit.call(ad.inline_type) }
            when ElementDecl
              visit.call(object.resolved_type)
              visit.call(object.inline_type)
            when ModelGroup
              (object.resolved_particles || object.particles).each { |child| visit.call(child) }
            when SimpleType
              visit.call(object.item_inline_type)
              object.member_inline_types&.each { |type| visit.call(type) }
            end
          end
          @schema.types.each_value { |type| visit.call(type) }
          @schema.elements.each_value { |decl| visit.call(decl) }

          complex_types.each do |ct|
            next unless ct.base_ref && ct.derivation

            base = @schema.lookup_type(ct.base_ref[0], ct.base_ref[1])
            next unless base && base.complex?

            own_attrs = []
            own_any = ct.any_attribute
            groups_seen = {}
            collect_group = nil
            collect_group = lambda do |ref|
              group = @schema.lookup_attr_group(ref[0], ref[1])
              next unless group && !groups_seen[group.key]
              groups_seen[group.key] = true
              own_attrs.concat(group.attributes)
              own_any = merge_attribute_wildcards(own_any, group.any_attribute)
              group.attr_group_refs.each { |sub_ref| collect_group.call(sub_ref) }
            end
            ct.attr_group_refs.each { |ref| collect_group.call(ref) }
            own_attrs.concat(ct.attributes)

            own_by_key = {}
            own_attrs.each do |ad|
              resolve_attribute(ad)
              key = ad.effective_decl.key
              next unless key
              schema_error!("duplicate attribute use '#{ad.effective_decl.name}'.") if own_by_key.key?(key)
              own_by_key[key] = ad
            end

            if ct.particle && base.effective_content_kind == :simple
              schema_error!("complex content cannot extend a simple-content base with element content.")
            end
            if ct.derivation == :extension
              own_attrs.each do |ad|
                effective = ad.effective_decl
                next if ad.use == :prohibited
                if base.effective_attrs.key?(effective.key)
                  schema_error!("extension duplicates attribute use '#{effective.name}'.")
                end
              end
              next
            end

            base.effective_attrs.each do |key, base_ad|
              next unless base_ad.use == :required
              derived = own_by_key[key]
              schema_error!("restriction must retain required attribute '#{base_ad.name}'.") unless derived && derived.use == :required
            end
            own_attrs.each do |ad|
              effective = ad.effective_decl
              base_ad = base.effective_attrs[effective.key]
              unless base_ad
                if !base.effective_any_attr || !base.effective_any_attr.matches_namespace?(effective.ns)
                  schema_error!("restriction adds attribute '#{effective.name}' absent from its base type.")
                end
              else
                schema_error!("restriction cannot use prohibited base attribute '#{effective.name}'.") if base_ad.use == :prohibited && ad.use != :prohibited
                if base_ad.use == :required && ad.use != :required
                  schema_error!("restriction must preserve required attribute '#{effective.name}'.")
                end
              end
            end

            if own_any
              base_any = base.effective_any_attr
              schema_error!("restriction adds an attribute wildcard absent from its base type.") unless base_any
              schema_error!("restriction attribute wildcard is not a subset of its base wildcard.") if base_any && !wildcard_subset?(own_any, base_any)
              strength = { skip: 1, lax: 2, strict: 3 }
              if base_any && strength.fetch(own_any.process_contents, 0) < strength.fetch(base_any.process_contents, 0)
                schema_error!("restriction weakens attribute wildcard processContents.")
              end
            end
          end
        end

        def wildcard_subset?(candidate, base)
          return true if base.ns_constraint == :any
          return candidate.allowed_ns.all? { |wc| wildcard_subset?(wc, base) } if candidate.ns_constraint == :union
          return candidate.allowed_ns.any? { |wc| wildcard_subset?(wc, base) } if candidate.ns_constraint == :intersection
          return candidate.target_ns == base.target_ns if candidate.ns_constraint == :other && base.ns_constraint == :other
          if candidate.ns_constraint == :list
            return candidate.allowed_ns.all? { |ns| base.matches_namespace?(ns) }
          end
          false
        end

        def check_substitution_cycles!
          state = {}
          visit = nil
          visit = lambda do |decl|
            return if state[decl.key] == :done
            schema_error!("element declaration '#{decl.name}' defines a circular substitution group.") if state[decl.key] == :visiting
            state[decl.key] = :visiting
            if decl.subst_group_ref
              target = @schema.lookup_element(decl.subst_group_ref[0], decl.subst_group_ref[1])
              visit.call(target) if target
            end
            state[decl.key] = :done
          end
          @schema.elements.each_value { |decl| visit.call(decl) }
        end

        def resolve_type(t)
          return t if t.nil? || t.resolved
          return t if @resolving[t]

          @resolving[t] = true
          if t.simple?
            resolve_simple_type(t)
          else
            resolve_complex_type(t)
          end
          t.resolved = true
          @resolving.delete(t)
          t.freeze if t.simple?
          t
        end

        def resolve_simple_type(st)
          case st.variety
          when :atomic
            base = if st.item_inline_type
              # Inline simpleType inside <xs:restriction>
              resolve_type(st.item_inline_type)
            elsif st.base_ref
              resolve_type(@schema.lookup_type(st.base_ref[0], st.base_ref[1]))
            end
            st.resolved_base = base

            if base && base.simple?
              if base.variety == :list
                st.effective_builtin = nil
                st.effective_ws = "collapse"
                st.resolved_item = base.resolved_item
              elsif base.variety == :union
                st.effective_builtin = nil
                st.effective_ws = st.whitespace
                st.resolved_members = base.resolved_members
              else
                st.effective_builtin = base.effective_builtin
                st.effective_ws = st.whitespace || base.effective_ws || XsdDatatypes.default_whitespace(st.effective_builtin)
                st.id_kind = base.id_kind
              end
              st.effective_facets = merge_facets(base.effective_facets, st.facets, st.effective_builtin)
              st.has_facets = !st.effective_facets.empty?
            else
              st.effective_builtin = st.builtin_name || "anySimpleType"
              st.effective_ws = st.whitespace || XsdDatatypes.default_whitespace(st.effective_builtin)
              st.effective_facets = prepare_facets(st.facets, st.effective_builtin)
              st.has_facets = !st.effective_facets.empty?
            end
          when :list
            it = if st.item_inline_type
              resolve_type(st.item_inline_type)
            elsif st.item_type_ref
              resolve_type(@schema.lookup_type(st.item_type_ref[0], st.item_type_ref[1]))
            end
            st.resolved_item = it || ANY_SIMPLE_TYPE
            st.effective_ws = "collapse"
            st.effective_facets = prepare_facets(st.facets, nil)
            st.has_facets = !st.effective_facets.empty?
          when :union
            members = []
            if st.member_type_refs
              st.member_type_refs.each do |ref|
                mt = resolve_type(@schema.lookup_type(ref[0], ref[1]))
                members << mt if mt && mt.simple?
              end
            end
            if st.member_inline_types
              st.member_inline_types.each do |mt|
                members << resolve_type(mt)
              end
            end
            st.resolved_members = members
            st.effective_facets = prepare_facets(st.facets, nil)
            st.has_facets = !st.effective_facets.empty?
          end
          st.compile_fast_path!
        end

        def merge_facets(base_facets, own_facets, builtin_name)
          merged = base_facets ? base_facets.dup : {}
          if base_facets && base_facets[:pattern_groups]
            merged[:pattern_groups] = base_facets[:pattern_groups].dup
          end
          if base_facets && base_facets[:pattern_sources]
            merged[:pattern_sources] = base_facets[:pattern_sources].dup
          end
          return merged if own_facets.nil? || own_facets.empty?

          prepared = prepare_facets(own_facets, builtin_name)
          prepared.each do |k, v|
            if k == :pattern_groups
              merged[:pattern_groups] = (merged[:pattern_groups] || []) + v
            elsif k == :pattern_sources
              merged[:pattern_sources] = (merged[:pattern_sources] || []) + v
            else
              merged[k] = v
            end
          end
          merged
        end

        def prepare_facets(facets, builtin_name)
          return {} if facets.nil? || facets.empty?

          out = facets.dup
          if builtin_name && out[:enumeration]
            out[:enumeration] = out[:enumeration].map do |raw|
              if raw.is_a?(Array)
                raw
              else
                pv = XsdDatatypes.parse_builtin(builtin_name, raw)
                [pv.normalized, pv.valid ? pv.value : raw]
              end
            end
          end
          if builtin_name
            [:minInclusive, :maxInclusive, :minExclusive, :maxExclusive].each do |k|
              if out[k].is_a?(String)
                pv = XsdDatatypes.parse_builtin(builtin_name, out[k])
                out[k] = pv.value if pv.valid
              end
            end
          end
          out
        end

        def resolve_complex_type(ct)
          eff_attrs = {}
          eff_any_attr = nil

          base = ct.base_ref ? resolve_type(@schema.lookup_type(ct.base_ref[0], ct.base_ref[1])) : nil
          inherited_any_attr = nil
          if base && base.complex?
            eff_attrs.merge!(base.effective_attrs)
            inherited_any_attr = base.effective_any_attr if ct.derivation == :extension
          end
          own_any_attr = nil
          ct.attr_group_refs.each do |ag_ref|
            own_any_attr = merge_attribute_group(ag_ref, eff_attrs, own_any_attr, {})
          end
          ct.attributes.each do |ad|
            resolve_attribute(ad)
            eff = ad.effective_decl
            next unless eff.key
            next if ad.use == :prohibited && ct.derivation == :extension

            eff_attrs[eff.key] = ad.use == :prohibited ? ad : build_effective_attr(ad, eff)
          end
          own_any_attr = merge_attribute_wildcards(own_any_attr, ct.any_attribute)
          eff_any_attr = if ct.derivation == :extension
            merge_attribute_wildcards(inherited_any_attr, own_any_attr, operation: :union)
          else
            own_any_attr
          end
          # Expose attributes before resolving particles: an element in a base content model
          # may refer back to a derived type whose base is still being compiled.
          ct.effective_attrs = eff_attrs
          ct.effective_any_attr = eff_any_attr

          if ct.content_kind == :simple
            # Inherit attributes from complex base if present
            if base && base.complex?
              eff_attrs.merge!(base.effective_attrs)
              eff_any_attr = base.effective_any_attr
              base_simple = base.effective_simple_type
            elsif base && base.simple?
              base_simple = base
            else
              base_simple = BUILTIN_TYPES["anySimpleType"]
            end

            if ct.derivation == :restriction && (ct.simple_inline_type || (ct.simple_facets && !ct.simple_facets.empty?))
              eff_simple = if ct.simple_inline_type
                resolve_type(ct.simple_inline_type)
              else
                st = SimpleType.new(nil, nil, :atomic, ct.base_ref, nil, nil, nil, nil, nil, ct.simple_facets, nil)
                st.resolved_base = base_simple
                if base_simple
                  st.effective_builtin = base_simple.effective_builtin
                  st.effective_ws = base_simple.effective_ws
                  st.id_kind = base_simple.id_kind
                  st.effective_facets = merge_facets(base_simple.effective_facets, ct.simple_facets, st.effective_builtin)
                  st.has_facets = !st.effective_facets.empty?
                end
                st.compile_fast_path!
                st.resolved = true
                st.freeze
                st
              end
            else
              eff_simple = base_simple
            end

            ct.effective_content_kind = :simple
            ct.effective_simple_type  = eff_simple
            ct.effective_mixed        = false
            ct.effective_particle     = nil
          elsif ct.derivation == :extension && base && base.complex?
            base_p = base.effective_particle
            own_p  = ct.particle
            resolve_particle(own_p) if own_p

            eff_p = if base_p && own_p
              mg = ModelGroup.new(:sequence, [base_p, own_p], 1, 1)
              mg.id = @schema.alloc_particle_id
              mg.resolved_particles = [base_p, own_p]
              mg
            else
              base_p || own_p
            end

            eff_mixed = ct.mixed || base.effective_mixed
            ct.effective_mixed = eff_mixed
            ct.effective_particle = eff_p
            ct.effective_content_kind = if base.equal?(ANY_TYPE) && own_p.nil?
              :any
            elsif eff_mixed
              :mixed
            elsif eff_p
              :element_only
            else
              :empty
            end
          elsif ct.derivation == :restriction
            own_p = ct.particle
            resolve_particle(own_p) if own_p
            ct.effective_particle = own_p
            ct.effective_mixed = ct.mixed
            ct.effective_content_kind = if ct.mixed
              :mixed
            elsif own_p
              :element_only
            else
              :empty
            end
          else
            own_p = ct.particle
            resolve_particle(own_p) if own_p
            ct.effective_particle = own_p
            ct.effective_mixed = ct.mixed
            ct.effective_content_kind = if ct.mixed
              :mixed
            elsif own_p
              :element_only
            else
              :empty
            end
          end

          ct.effective_attrs = eff_attrs
          ct.effective_attr_decls = eff_attrs.values
          ct.attr_decl_count = ct.effective_attr_decls.length
          ct.effective_required_attrs = ct.effective_attr_decls.select { |a| a.use == :required }
          ct.has_required_attrs = !ct.effective_required_attrs.empty?
          ct.single_required_attr = ct.effective_required_attrs.length == 1 ? ct.effective_required_attrs[0] : nil
          ct.effective_any_attr = eff_any_attr
        end

        def merge_attribute_group(ag_ref, eff_attrs, eff_any_attr, visited)
          ag = @schema.lookup_attr_group(ag_ref[0], ag_ref[1])
          return eff_any_attr unless ag
          return eff_any_attr if visited[ag.key]

          visited[ag.key] = true
          ag.attr_group_refs.each do |sub_ref|
            eff_any_attr = merge_attribute_group(sub_ref, eff_attrs, eff_any_attr, visited)
          end
          ag.attributes.each do |ad|
            resolve_attribute(ad)
            eff = ad.effective_decl
            key = eff.key
            next unless key

            eff_attrs[key] = build_effective_attr(ad, eff)
          end
          eff_any_attr = merge_attribute_wildcards(eff_any_attr, ag.any_attribute)
          eff_any_attr
        end

        def merge_attribute_wildcards(left, right, operation: :intersection)
          return left unless right
          return right unless left
          return left if left.equal?(right)

          strength = { skip: 1, lax: 2, strict: 3 }
          process_contents = strength.fetch(left.process_contents, 0) <= strength.fetch(right.process_contents, 0) ? left.process_contents : right.process_contents
          kind = operation == :union ? :union : :intersection
          Wildcard.new(kind, nil, [left, right], process_contents, 0, UNBOUNDED)
        end

        def build_effective_attr(local_ad, target_ad)
          return target_ad if local_ad.equal?(target_ad)

          merged = AttributeDecl.new(
            target_ad.name, target_ad.ns, target_ad.type_ref, target_ad.inline_type, nil,
            local_ad.use, local_ad.default_val || target_ad.default_val, local_ad.fixed_val || target_ad.fixed_val,
          )
          merged.resolved_type = target_ad.resolved_type
          merged
        end

        def resolve_attribute(ad)
          if ad.ref
            target = @schema.lookup_attribute(ad.ref[0], ad.ref[1])
            if target
              resolve_attribute(target) if target.resolved_type.nil?
              ad.resolved_ref = target
              ad.resolved_type = target.resolved_type
            end
            return
          end

          if ad.inline_type
            ad.resolved_type = resolve_type(ad.inline_type)
          elsif ad.type_ref
            ad.resolved_type = resolve_type(@schema.lookup_type(ad.type_ref[0], ad.type_ref[1])) || BUILTIN_TYPES["anySimpleType"]
          else
            ad.resolved_type = BUILTIN_TYPES["anySimpleType"]
          end
        end

        def resolve_element(decl)
          return if @resolving[decl]

          @resolving[decl] = true
          if decl.ref
            target = @schema.lookup_element(decl.ref[0], decl.ref[1])
            if target
              decl.resolved_ref = target
              resolve_element(target) if target.resolved_type.nil?
              decl.resolved_type = target.resolved_type || ANY_TYPE
            else
              decl.resolved_type = ANY_TYPE
            end
            @resolving.delete(decl)
            return
          end

          if decl.inline_type
            decl.resolved_type = resolve_type(decl.inline_type) || ANY_TYPE
          elsif decl.type_ref
            decl.resolved_type = resolve_type(@schema.lookup_type(decl.type_ref[0], decl.type_ref[1])) || ANY_TYPE
          elsif decl.subst_group_ref
            head = @schema.lookup_element(decl.subst_group_ref[0], decl.subst_group_ref[1])
            if head
              resolve_element(head) if head.resolved_type.nil?
              decl.resolved_type = head.resolved_type || ANY_TYPE
            else
              decl.resolved_type = ANY_TYPE
            end
          else
            decl.resolved_type = ANY_TYPE
          end
          @resolving.delete(decl)
        end

        def resolve_particle(p)
          return if p.nil?

          if p.is_a?(ElementDecl)
            resolve_element(p)
          elsif p.is_a?(ModelGroup)
            return if p.resolved_particles

            if p.kind == :group_ref
              gd = @schema.lookup_group(p.ref[0], p.ref[1])
              if gd && gd.group
                p.resolved_particles = [gd.group]
                resolve_particle(gd.group)
              else
                p.resolved_particles = []
              end
            else
              p.resolved_particles = p.particles
              p.particles.each { |sub| resolve_particle(sub) }
            end
          end
        end

        def build_substitution_groups!
          direct = Hash.new { |h, k| h[k] = [] }
          @schema.elements.each_value do |decl|
            if decl.subst_group_ref
              head_key = XmlSchema.qname_key(decl.subst_group_ref[0], decl.subst_group_ref[1])
              direct[head_key] << decl
            end
          end

          direct.each_key do |head_key|
            members = []
            visited = { head_key => true }
            queue = direct[head_key].dup
            until queue.empty?
              m = queue.shift
              next if visited[m.key]

              visited[m.key] = true
              members << m
              if direct.key?(m.key)
                queue.concat(direct[m.key])
              end
            end
            @schema.subst_groups[head_key] = members
            head_decl = @schema.elements[head_key]
            if head_decl && !(head_decl.block && (head_decl.block.include?("substitution") || head_decl.block.include?("#all")))
              non_abstract = members.reject(&:abstract)
              head_decl.subst_members = non_abstract unless non_abstract.empty?
            end
          end
        end

        # Mark deterministic <xs:sequence> particles (all ElementDecl items with distinct keys)
        # so Validator can stream elem._first_child with zero allocations or backtracking.
        def mark_simple_sequences!
          check = lambda do |ct|
            return unless ct && ct.complex?

            p = ct.effective_particle
            return unless p.is_a?(ModelGroup) && p.kind == :sequence && p.min_occurs == 1 && p.max_occurs == 1

            parts = p.resolved_particles || p.particles
            return if parts.empty?

            seen_keys = {}
            all_simple = true
            parts.each do |sub|
              unless sub.is_a?(ElementDecl)
                all_simple = false
                break
              end
              eff = sub.resolved_ref || sub
              k = eff.key
              if k.nil? || seen_keys[k]
                all_simple = false
                break
              end
              seen_keys[k] = true
              # Check substitution members don't collide with other sequence keys
              if eff.is_global && (members = @schema.subst_groups[k])
                members.each do |m|
                  if seen_keys[m.key]
                    all_simple = false
                    break
                  end
                  seen_keys[m.key] = true
                end
                break unless all_simple
              end
            end
            p.simple_seq = all_simple
            if all_simple
              seq_decls = []
              seq_names = []
              seq_nss = []
              seq_mins = []
              seq_maxs = []
              seq_abstracts = []
              has_subst = false
              parts.each do |sub|
                eff = sub.resolved_ref || sub
                seq_decls << eff
                seq_names << eff.name
                seq_nss << eff.ns
                seq_mins << sub.min_occurs
                seq_maxs << sub.max_occurs
                seq_abstracts << eff.abstract
                has_subst = true if eff.subst_members
              end
              p.seq_decls = seq_decls
              p.seq_names = seq_names
              p.seq_nss = seq_nss
              p.seq_mins = seq_mins
              p.seq_maxs = seq_maxs
              p.seq_abstracts = seq_abstracts
              p.seq_has_subst = has_subst
              if ct.effective_content_kind == :element_only || ct.effective_content_kind == :mixed
                ct.simple_seq_particle = p
              end
            end
          end

          visited = {}.compare_by_identity
          complex_types = []
          collect_and_check = lambda do |ct|
            return unless ct && ct.complex?

            check.call(ct)
            complex_types << ct unless ct.frozen?
          end
          @schema.types.each_value do |t|
            if t.complex?
              collect_and_check.call(t)
              walk_particle_elements(t.effective_particle, collect_and_check, visited) if t.effective_particle
            end
          end
          @schema.elements.each_value { |e| mark_inline_sequences(e, collect_and_check, visited) }
          complex_types.each(&:freeze)
        end

        def mark_inline_sequences(decl, check, visited)
          return if decl.nil? || visited[decl]

          visited[decl] = true
          eff = decl.resolved_ref || decl
          t = eff.resolved_type
          if t && t.complex?
            check.call(t)
            walk_particle_elements(t.effective_particle, check, visited) if t.effective_particle
          end
        end

        def walk_particle_elements(p, check, visited)
          if p.is_a?(ElementDecl)
            mark_inline_sequences(p, check, visited)
          elsif p.is_a?(ModelGroup)
            parts = p.resolved_particles || p.particles
            parts.each { |sub| walk_particle_elements(sub, check, visited) }
          end
        end

        # Non-fatal schema consistency checks (cos-element-consistent, cos-nonambig)
        # Records warnings/errors in @schema.errors without raising.
        def check_schema_consistency!
          check_type = lambda do |ct|
            return unless ct && ct.complex? && ct.effective_particle

            # Check cos-element-consistent: elements with same (ns, name) in same content model must have identical type
            seen_types = {}
            collect_model_elements(ct.effective_particle, seen_types)
            # Check cos-nonambig on choices: branches sharing same initial element QName
            check_choice_ambiguity(ct.effective_particle)
          end

          @schema.types.each_value { |t| check_type.call(t) }
          @schema.elements.each_value { |e| check_type.call(e.inline_type) if e.inline_type }
        end

        def collect_model_elements(p, seen_types)
          if p.is_a?(ElementDecl)
            eff = p.resolved_ref || p
            key = eff.key
            return unless key

            prev = seen_types[key]
            if prev && !prev.equal?(eff.resolved_type)
              @schema.errors << Nokogiri::XML::SyntaxError.new(
                "cos-element-consistent: Error for element '#{eff.name}'. Multiple elements with name '#{eff.name}', with different types, appear in the model group.",
                domain: XML_FROM_SCHEMASP,
                level: ERR_LEVEL_ERROR,
                file: @doc.url,
                line: 0,
                column: 0,
              )
            else
              seen_types[key] = eff.resolved_type
            end
          elsif p.is_a?(ModelGroup) && p.resolved_particles
            p.resolved_particles.each { |sub| collect_model_elements(sub, seen_types) }
          end
        end

        def check_choice_ambiguity(p)
          return unless p.is_a?(ModelGroup) && p.resolved_particles

          if p.kind == :choice
            seen_firsts = []
            p.resolved_particles.each do |branch|
              firsts = first_element_keys(branch, [])
              firsts.each do |first|
                previous = seen_firsts.find { |entry| particles_overlap?(entry, first) }
                if previous && (previous[0] == :wildcard || first[0] == :wildcard)
                  schema_error!("cos-nonambig: wildcard particles overlap and violate the Unique Particle Attribution rule.")
                elsif previous
                  @schema.errors << Nokogiri::XML::SyntaxError.new(
                    "cos-nonambig: particles overlap and violate the Unique Particle Attribution rule.",
                    domain: XML_FROM_SCHEMASP,
                    level: ERR_LEVEL_ERROR,
                    file: @doc.url,
                    line: 0,
                    column: 0,
                  )
                else
                  seen_firsts << first
                end
              end
            end
          elsif p.kind == :sequence
            parts = p.resolved_particles
            i = 0
            while i < parts.length
              repeated = parts[i]
              if repeated.max_occurs != 0 &&
                 (repeated.max_occurs == UNBOUNDED || repeated.min_occurs < repeated.max_occurs || particle_nullable?(repeated))
                repeated_firsts = first_element_keys(repeated, [])
                j = i + 1
                while j < parts.length
                  later_firsts = first_element_keys(parts[j], [])
                  if repeated_firsts.any? { |first| later_firsts.any? { |later| particles_overlap?(first, later) } }
                    schema_error!("cos-nonambig: repeated sequence particles overlap and violate the Unique Particle Attribution rule.")
                    break
                  end
                  break unless particle_nullable?(parts[j])
                  j += 1
                end
              end
              i += 1
            end
          end

          p.resolved_particles.each { |sub| check_choice_ambiguity(sub) }
        end

        def first_element_keys(p, acc)
          if p.is_a?(ElementDecl)
            eff = p.resolved_ref || p
            acc << [:element, eff.ns, eff.name] if eff.name
          elsif p.is_a?(Wildcard)
            acc << [:wildcard, p]
          elsif p.is_a?(ModelGroup) && p.resolved_particles
            case p.kind
            when :sequence
              p.resolved_particles.each do |sub|
                first_element_keys(sub, acc)
                break unless particle_nullable?(sub)
              end
            when :choice, :all, :group_ref
              p.resolved_particles.each { |sub| first_element_keys(sub, acc) }
            end
          end
          acc
        end

        def particles_overlap?(left, right)
          if left[0] == :element && right[0] == :element
            left[1] == right[1] && left[2] == right[2]
          elsif left[0] == :element && right[0] == :wildcard
            right[1].matches_namespace?(left[1])
          elsif left[0] == :wildcard && right[0] == :element
            left[1].matches_namespace?(right[1])
          else
            wildcard_namespaces = lambda do |wildcard|
              return [] unless wildcard
              case wildcard.ns_constraint
              when :any then [nil, wildcard.target_ns, "urn:xsd-upa-probe"]
              when :other then ["urn:xsd-upa-probe", wildcard.target_ns]
              when :list then wildcard.allowed_ns
              when :union then wildcard.allowed_ns.flat_map { |part| wildcard_namespaces.call(part) }
              else []
              end
            end
            candidates = wildcard_namespaces.call(left[1]) + wildcard_namespaces.call(right[1])
            candidates.uniq.any? { |ns| left[1].matches_namespace?(ns) && right[1].matches_namespace?(ns) }
          end
        end

        def particle_nullable?(p)
          return true if p.min_occurs == 0

          if p.is_a?(ModelGroup) && p.resolved_particles
            case p.kind
            when :sequence, :all
              p.resolved_particles.all? { |sub| particle_nullable?(sub) }
            when :choice
              p.resolved_particles.any? { |sub| particle_nullable?(sub) }
            when :group_ref
              p.resolved_particles.all? { |sub| particle_nullable?(sub) }
            else
              false
            end
          else
            false
          end
        end
      end

      # --- Re-entrant Per-Call Document Validator ---

      class Validator
        def initialize(schema, doc, record_path: false)
          @schema      = schema
          @doc         = doc
          @file        = doc.url
          @record_path = record_path
          @errors      = []
          @seen_ids = nil
          @idrefs   = nil
          @furthest_idx = -1
          @furthest_expected = nil
        end

        def validate
          root = @doc.root
          if root.nil?
            add_error("The document has no document element.", -1, 1845)
            return @errors
          end

          root_ns = elem_ns(root)
          decl = @schema.lookup_element(root_ns, root._name)
          if decl.nil?
            add_error("Element '#{format_qname(root_ns, root._name)}': No matching global declaration available for the validation root.", root._line, 1845, root)
            return @errors
          end

          if decl.abstract
            add_error("Element '#{format_qname(root_ns, root._name)}': The element declaration is abstract.", root._line, 1846, root)
            return @errors
          end

          validate_element(root, decl)
          check_idrefs!
          @errors
        end

        private

        def add_error(msg, line, code = 1871, node = nil)
          @errors << Nokogiri::XML::SyntaxError.new(
            msg,
            domain: XML_FROM_SCHEMASV,
            code: code,
            level: ERR_LEVEL_ERROR,
            file: @file,
            line: line || 0,
            column: 0,
            path: (@record_path && node) ? node.path : nil,
          )
        end

        def elem_ns(node)
          ns = node._namespace
          return nil unless ns

          href = ns.href
          (href.nil? || href.empty?) ? nil : href
        end

        def format_qname(ns, local)
          (ns.nil? || ns.empty?) ? local : "{#{ns}}#{local}"
        end

        def find_xsi_attr(elem, local_name)
          attrs = elem._attrs
          return nil unless attrs

          i = 0
          len = attrs.length
          while i < len
            if attrs[i] == local_name
              ns = attrs[i + 2]
              return attrs[i + 1] if ns && ns.href == XSI_NS
            end
            i += 4
          end
          nil
        end

        def resolve_elem_ns_prefix(elem, prefix)
          return XML_NS if prefix == "xml"

          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                if prefix.nil?
                  if ns.prefix.nil? || ns.prefix.empty?
                    return ns.href.empty? ? nil : ns.href
                  end
                elsif ns.prefix == prefix
                  return ns.href.empty? ? nil : ns.href
                end
                i += 1
              end
            end
            cur = cur._parent
          end
          nil
        end

        def resolve_xsi_type(elem, xsi_type_s, fallback_type)
          t_str = xsi_type_s.strip
          if (colon = t_str.byteindex(":"))
            tp = t_str.byteslice(0, colon)
            tl = t_str.byteslice(colon + 1, t_str.bytesize - colon - 1)
            tu = resolve_elem_ns_prefix(elem, tp)
          else
            tu = resolve_elem_ns_prefix(elem, nil)
            tl = t_str
          end
          override_type = @schema.lookup_type(tu, tl)
          if override_type.nil?
            add_error("Element '#{elem._name}': The type definition '#{t_str}', specified by xsi:type, could not be resolved.", elem._line, 1848, elem)
            fallback_type
          else
            override_type
          end
        end

        def check_xsi_nil(elem, xsi_nil_s, eff_decl)
          nil_norm = XsdDatatypes.normalize_whitespace(xsi_nil_s, "collapse")
          if nil_norm == "true" || nil_norm == "1"
            unless eff_decl.nillable
              add_error("Element '#{elem._name}': The element is not nillable.", elem._line, 1850, elem)
            end
            true
          elsif nil_norm != "false" && nil_norm != "0"
            add_error("Element '#{elem._name}', attribute 'xsi:nil': '#{xsi_nil_s}' is not a valid boolean.", elem._line, 1824, elem)
            false
          else
            false
          end
        end

        def validate_nil_content(elem)
          c = elem._first_child
          while c
            nt = c._node_type
            if nt == 1 || nt == 3 || nt == 4
              add_error("Element '#{elem._name}': Element has xsi:nil='true' and must have no content.", elem._line, 1851, elem)
              return
            end
            c = c._next_sibling
          end
        end

        def validate_element(elem, decl)
          validate_element_eff(elem, decl.resolved_ref || decl)
        end

        def validate_element_eff(elem, eff_decl)
          type = eff_decl.resolved_type || ANY_TYPE
          attrs = elem._attrs
          is_nil = false

          # Scan for xsi:type / xsi:nil ONLY when attrs exist and an attr has a namespace object.
          if attrs
            i = 0
            alen = attrs.length
            while i < alen
              ns_obj = attrs[i + 2]
              if ns_obj
                href = ns_obj.href
                if href.equal?(XSI_NS) || href == XSI_NS
                  aname = attrs[i]
                  if aname.equal?(STR_TYPE) || aname == STR_TYPE
                    type = resolve_xsi_type(elem, attrs[i + 1], type)
                  elsif aname.equal?(STR_NIL) || aname == STR_NIL
                    is_nil = check_xsi_nil(elem, attrs[i + 1], eff_decl)
                  end
                end
              end
              i += 4
            end
          end

          if type.simple?
            validate_simple_attributes(elem, attrs) if attrs && !attrs.empty?
            if is_nil
              validate_nil_content(elem)
            else
              fc = elem._first_child
              if fc && fc._node_type == 3 && fc._next_sibling.nil?
                fp = type.fast_path
                if fp == FAST_STRING_PLAIN
                  if eff_decl.fixed_val
                    val = fc._content || ""
                    unless simple_values_match?(val, eff_decl.fixed_val, type, elem)
                      add_error("Element '#{elem._name}': The value '#{val}' does not match the fixed value '#{eff_decl.fixed_val}'.", elem._line, 1831, elem)
                    end
                  end
                else
                  val = fc._content || ""
                  err = validate_simple_value(val, type, elem, elem._line)
                  if err
                    add_error("Element '#{elem._name}': #{err}.", elem._line, 1824, elem)
                  elsif eff_decl.fixed_val
                    unless simple_values_match?(val, eff_decl.fixed_val, type, elem)
                      add_error("Element '#{elem._name}': The value '#{val}' does not match the fixed value '#{eff_decl.fixed_val}'.", elem._line, 1831, elem)
                    end
                  end
                end
              elsif fc.nil?
                if type.fast_path != FAST_STRING_PLAIN || eff_decl.fixed_val
                  validate_simple_text_val(elem, "", type, eff_decl)
                end
              else
                validate_simple_content(elem, type, eff_decl)
              end
            end
          else
            if type.abstract
              add_error("Element '#{elem._name}': The type definition is abstract.", elem._line, 1849, elem)
              return
            end

            if (attrs && !attrs.empty?) || type.has_required_attrs
              validate_complex_attributes(elem, type, attrs)
            end

            if is_nil
              validate_nil_content(elem)
            elsif (seq = type.simple_seq_particle)
              validate_simple_sequence(elem, seq, type.effective_mixed)
            else
              ck = type.effective_content_kind
              if ck == :element_only
                validate_complex_content(elem, type, false)
              elsif ck == :mixed
                validate_complex_content(elem, type, true)
              elsif ck == :empty
                validate_empty_content(elem)
              elsif ck == :simple
                validate_simple_content(elem, type.effective_simple_type || ANY_SIMPLE_TYPE, eff_decl)
              else
                validate_any_content(elem)
              end
            end
          end

          validate_identity_constraints(elem, eff_decl) if eff_decl.has_ic
        end

        def validate_simple_attributes(elem, attrs)
          i = 0
          len = attrs.length
          while i < len
            aname = attrs[i]
            ans_obj = attrs[i + 2]
            ans = ans_obj ? ans_obj.href : nil
            unless ans == XSI_NS && (aname.equal?(STR_TYPE) || aname.equal?(STR_NIL) || aname.equal?(STR_SCHEMA_LOCATION) || aname.equal?(STR_NO_NS_SCHEMA_LOCATION) || aname == STR_TYPE || aname == STR_NIL || aname == STR_SCHEMA_LOCATION || aname == STR_NO_NS_SCHEMA_LOCATION)
              add_error("Element '#{elem._name}', attribute '#{aname}': The attribute '#{aname}' is not allowed.", elem._line, 1866, elem)
            end
            i += 4
          end
        end

        def validate_complex_attributes(elem, type, attrs)
          eff_attrs = type.effective_attrs
          attr_decls = type.effective_attr_decls
          dlen = type.attr_decl_count
          any_attr  = type.effective_any_attr
          is_any_type = type.equal?(ANY_TYPE)
          single_req = type.single_required_attr
          single_req_found = false

          if attrs && !attrs.empty?
            i = 0
            len = attrs.length
            while i < len
              aname   = attrs[i]
              aval    = attrs[i + 1]
              ans_obj = attrs[i + 2]
              ans = nil
              if ans_obj
                ans = ans_obj.href
                ans = nil if ans && ans.empty?
                if ans && (ans.equal?(XSI_NS) || ans == XSI_NS) &&
                   (aname.equal?(STR_TYPE) || aname.equal?(STR_NIL) || aname.equal?(STR_SCHEMA_LOCATION) || aname.equal?(STR_NO_NS_SCHEMA_LOCATION) ||
                    aname == STR_TYPE || aname == STR_NIL || aname == STR_SCHEMA_LOCATION || aname == STR_NO_NS_SCHEMA_LOCATION)
                  i += 4
                  next
                end
              end

              adecl = nil
              if dlen <= 8
                j = 0
                while j < dlen
                  candidate = attr_decls[j]
                  cname = candidate.name
                  if aname.equal?(cname) || (cname && aname.bytesize == cname.bytesize && (aname.empty? || aname.getbyte(0) == cname.getbyte(0)) && aname == cname)
                    cns = candidate.ns
                    if cns.nil?
                      if ans.nil?
                        adecl = candidate
                        break
                      end
                    elsif ans && (ans.equal?(cns) || ans == cns)
                      adecl = candidate
                      break
                    end
                  end
                  j += 1
                end
              else
                key = XmlSchema.qname_key(ans, aname)
                adecl = eff_attrs[key]
              end

              if adecl
                single_req_found = true if single_req && adecl.equal?(single_req)
                if adecl.use == :prohibited
                  add_error("Element '#{elem._name}', attribute '#{aname}': The attribute '#{aname}' is not allowed.", elem._line, 1866, elem)
                else
                  atype = adecl.resolved_type || ANY_SIMPLE_TYPE
                  err = validate_simple_value(aval, atype, elem, elem._line)
                  if err
                    add_error("Element '#{elem._name}', attribute '#{aname}': #{err}.", elem._line, 1824, elem)
                  elsif adecl.fixed_val
                    unless simple_values_match?(aval, adecl.fixed_val, atype, elem)
                      add_error("Element '#{elem._name}', attribute '#{aname}': The value '#{aval}' does not match the fixed value '#{adecl.fixed_val}'.", elem._line, 1831, elem)
                    end
                  end
                end
              elsif any_attr && any_attr.matches_namespace?(ans)
                if any_attr.process_contents != :skip
                  g_attr = @schema.lookup_attribute(ans, aname)
                  if g_attr
                    atype = g_attr.resolved_type || ANY_SIMPLE_TYPE
                    err = validate_simple_value(aval, atype, elem, elem._line)
                    add_error("Element '#{elem._name}', attribute '#{aname}': #{err}.", elem._line, 1824, elem) if err
                  elsif any_attr.process_contents == :strict
                    add_error("Element '#{elem._name}', attribute '#{aname}': No matching global attribute declaration available.", elem._line, 1845, elem)
                  end
                end
              elsif !is_any_type
                add_error("Element '#{elem._name}', attribute '#{aname}': The attribute '#{aname}' is not allowed.", elem._line, 1866, elem)
              end

              i += 4
            end
          end

          # Check required attributes without a per-element Hash allocation.
          if type.has_required_attrs
            if single_req
              unless single_req_found
                add_error("Element '#{elem._name}': The attribute '#{single_req.name}' is required but missing.", elem._line, 1868, elem)
              end
            else
              reqs = type.effective_required_attrs
              i = 0
              rlen = reqs.length
              while i < rlen
                req = reqs[i]
                found = false
                if attrs
                  j = 0
                  alen = attrs.length
                  rname = req.name
                  rns = req.ns
                  while j < alen
                    an = attrs[j]
                    if an.equal?(rname) || same_string?(an, rname)
                      ans_obj = attrs[j + 2]
                      ans = ans_obj ? ans_obj.href : nil
                      ans = nil if ans && ans.empty?
                      if rns.nil? ? ans.nil? : (ans && (ans.equal?(rns) || ans == rns))
                        found = true
                        break
                      end
                    end
                    j += 4
                  end
                end
                unless found
                  add_error("Element '#{elem._name}': The attribute '#{req.name}' is required but missing.", elem._line, 1868, elem)
                end
                i += 1
              end
            end
          end
        end

        def same_string?(left, right)
          return true if left.equal?(right)
          return false if left.nil? || right.nil?
          return false unless left.bytesize == right.bytesize
          return false if !left.empty? && left.getbyte(0) != right.getbyte(0)

          left == right
        end

        def validate_any_content(elem)
          c = elem._first_child
          while c
            if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
              g = @schema.lookup_element(elem_ns(c), c._name)
              validate_element(c, g) if g && !g.abstract
            end
            c = c._next_sibling
          end
        end

        def validate_empty_content(elem)
          c = elem._first_child
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              add_error("Element '#{elem._name}': Element content is not allowed, because the type definition is empty.", c._line, 1871, c)
              return
            elsif nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE
              txt = c._content
              if txt && !txt.empty?
                add_error("Element '#{elem._name}': Character content is not allowed, because the content type is empty.", elem._line, 1872, elem)
                return
              end
            end
            c = c._next_sibling
          end
        end

        def validate_simple_text_val(elem, val, st, decl)
          err = validate_simple_value(val, st, elem, elem._line)
          if err
            add_error("Element '#{elem._name}': #{err}.", elem._line, 1824, elem)
          elsif decl.fixed_val
            unless simple_values_match?(val, decl.fixed_val, st, elem)
              add_error("Element '#{elem._name}': The value '#{val}' does not match the fixed value '#{decl.fixed_val}'.", elem._line, 1831, elem)
            end
          end
        end

        def validate_simple_content(elem, st, decl)
          text_parts = nil
          single_text = nil
          c = elem._first_child
          while c
            nt = c._node_type
            if nt == 1
              add_error("Element '#{elem._name}': Element content is not allowed, because the content type is simple.", c._line, 1871, c)
              return
            elsif nt == 3 || nt == 4
              txt = c._content
              if txt
                if text_parts
                  text_parts << txt
                elsif single_text
                  text_parts = +""
                  text_parts << single_text << txt
                else
                  single_text = txt
                end
              end
            end
            c = c._next_sibling
          end

          val = text_parts || single_text || ""
          validate_simple_text_val(elem, val, st, decl)
        end

        def validate_simple_value(raw, st, elem, line)
          fp = st.fast_path
          if fp == FAST_STRING_PLAIN
            return nil
          elsif fp == FAST_DECIMAL_PLAIN
            return nil if XsdDatatypes.valid_decimal_raw?(raw)
          elsif fp == FAST_INTEGER
            return nil if XsdDatatypes.valid_integer_raw?(raw, st.int_min, st.int_max, st.facet_total_digits)
          elsif fp == FAST_STRING_PATTERN
            str = st.ws_mode == XsdDatatypes::WS_PRESERVE ? raw : XsdDatatypes.normalize_whitespace_mode(raw, st.ws_mode)
            if (plos = st.facet_ascii_pat_lo)
              plen = st.facet_ascii_pat_len
              if str.bytesize == plen
                phis = st.facet_ascii_pat_hi
                pi = 0
                ok = true
                while pi < plen
                  pb = str.getbyte(pi)
                  if pb < plos[pi] || pb > phis[pi]
                    ok = false
                    break
                  end
                  pi += 1
                end
                return nil if ok
              end
            end
            return nil if st.facet_single_pattern.match?(str)
          elsif fp == FAST_DATE_PLAIN
            return nil if XsdDatatypes.valid_date_raw?(raw)
          elsif fp == FAST_STRING_FACETS
            return nil if validate_compiled_string_facets?(raw, st)
          elsif fp == FAST_DATETIME_PLAIN
            return nil if XsdDatatypes.valid_datetime_raw?(raw)
          elsif fp == FAST_TIME_PLAIN
            return nil if XsdDatatypes.valid_time_raw?(raw)
          elsif fp == FAST_BOOLEAN_PLAIN
            return nil if XsdDatatypes.valid_boolean_raw?(raw)
          elsif fp == FAST_FLOAT_PLAIN
            return nil if XsdDatatypes.valid_float_raw?(raw)
          elsif fp == FAST_OTHER_BUILTIN_PLAIN
            return nil if XsdDatatypes.valid_builtin_by_kind?(st.builtin_kind, raw, st.ws_mode)
          end

          validate_simple_value_slow(raw, st, elem, line)
        end

        def validate_compiled_string_facets?(raw, st)
          str = st.ws_mode == XsdDatatypes::WS_PRESERVE ? raw : XsdDatatypes.normalize_whitespace_mode(raw, st.ws_mode)

          if (single_pat = st.facet_single_pattern)
            return false unless single_pat.match?(str)
          else
            if (groups = st.facet_pattern_groups)
              i = 0
              glen = groups.length
              while i < glen
                group = groups[i]
                matched = false
                j = 0
                jlen = group.length
                while j < jlen
                  if group[j].match?(str)
                    matched = true
                    break
                  end
                  j += 1
                end
                return false unless matched

                i += 1
              end
            end
            if (patterns = st.facet_patterns)
              i = 0
              plen = patterns.length
              while i < plen
                return false unless patterns[i].match?(str)

                i += 1
              end
            end
          end

          if (enumeration = st.facet_enumeration)
            matched = false
            i = 0
            elen = enumeration.length
            while i < elen
              entry = enumeration[i]
              if entry.is_a?(Array)
                if str == entry[0] || str == entry[1]
                  matched = true
                  break
                end
              elsif str == entry
                matched = true
                break
              end
              i += 1
            end
            return false unless matched
          end

          if st.facet_has_length
            len = str.length
            exact = st.facet_length
            min_len = st.facet_min_length
            max_len = st.facet_max_length
            return false if exact && len != exact
            return false if min_len && len < min_len
            return false if max_len && len > max_len
          end

          if st.facet_has_range
            min_inc = st.facet_min_inclusive
            max_inc = st.facet_max_inclusive
            min_exc = st.facet_min_exclusive
            max_exc = st.facet_max_exclusive
            return false if min_inc && str < min_inc
            return false if max_inc && str > max_inc
            return false if min_exc && str <= min_exc
            return false if max_exc && str >= max_exc
          end

          true
        end

        def validate_simple_value_slow(raw, st, elem, line)
          ns_resolver = st.is_qname_or_notation ? ->(prefix) { resolve_elem_ns_prefix(elem, prefix) } : nil

          case st.variety
          when :atomic
            if st.resolved_base && st.resolved_base.simple? && st.resolved_base.variety != :atomic
              # Restriction of list or union
              base_err = validate_simple_value(raw, st.resolved_base, elem, line)
              return base_err if base_err

              if st.resolved_base.variety == :list
                norm = XsdDatatypes.normalize_whitespace(raw, "collapse")
                items = norm.empty? ? [] : norm.split(" ")
                pv = XsdDatatypes::ParsedValue.new(true, norm, items, items.length, nil, nil, nil)
                return XsdDatatypes.check_facets(pv, st.effective_facets, nil)
              else
                norm = XsdDatatypes.normalize_whitespace(raw, st.effective_ws || "preserve")
                pv = XsdDatatypes::ParsedValue.new(true, norm, norm, norm.length, nil, nil, nil)
                return XsdDatatypes.check_facets(pv, st.effective_facets, nil)
              end
            end

            builtin = st.effective_builtin || "anySimpleType"
            pv = XsdDatatypes.parse_builtin(builtin, raw, st.effective_ws, ns_resolver)
            return pv.error unless pv.valid

            if st.has_facets
              facet_err = XsdDatatypes.check_facets(pv, st.effective_facets, builtin)
              return facet_err if facet_err
            end

            # Track ID / IDREF / IDREFS
            case st.id_kind
            when :id
              ids = (@seen_ids ||= {})
              if ids[pv.normalized]
                return "Duplicate ID value '#{pv.normalized}'"
              end
              ids[pv.normalized] = true
            when :idref
              (@idrefs ||= []) << [pv.normalized, line]
            when :idrefs
              if pv.value.is_a?(Array)
                refs = (@idrefs ||= [])
                pv.value.each { |tok| refs << [tok, line] }
              end
            end
            nil
          when :list
            norm = XsdDatatypes.normalize_whitespace(raw, "collapse")
            items = norm.empty? ? [] : norm.split(" ")
            item_t = st.resolved_item || ANY_SIMPLE_TYPE
            i = 0
            len = items.length
            while i < len
              err = validate_simple_value(items[i], item_t, elem, line)
              return err if err

              i += 1
            end
            pv = XsdDatatypes::ParsedValue.new(true, norm, items, items.length, nil, nil, nil)
            XsdDatatypes.check_facets(pv, st.effective_facets, nil)
          when :union
            members = st.resolved_members || []
            i = 0
            len = members.length
            while i < len
              if validate_simple_value(raw, members[i], elem, line).nil?
                return nil
              end
              i += 1
            end
            "'#{raw}' is not a valid value of any member type in the union"
          else
            nil
          end
        end

        def simple_values_match?(actual_raw, fixed_raw, st, elem)
          if !st.is_qname_or_notation
            kind = st.builtin_kind
            if kind != XsdDatatypes::DT_FLOAT && kind != XsdDatatypes::DT_DOUBLE
              return true if actual_raw.equal?(fixed_raw) || actual_raw == fixed_raw
            end
          end

          builtin = st.effective_builtin || "string"
          ns_res = st.is_qname_or_notation ? ->(p) { resolve_elem_ns_prefix(elem, p) } : nil
          p1 = XsdDatatypes.parse_builtin(builtin, actual_raw, st.effective_ws, ns_res)
          p2 = XsdDatatypes.parse_builtin(builtin, fixed_raw, st.effective_ws, ns_res)
          return actual_raw == fixed_raw unless p1.valid && p2.valid

          XsdDatatypes.values_equal?(p1.value, p2.value)
        end

        def validate_complex_content(elem, type, mixed)
          particle = type.effective_particle
          # Zero-allocation streaming fast path for deterministic <xs:sequence>
          if particle && particle.is_a?(ModelGroup) && particle.simple_seq
            validate_simple_sequence(elem, particle, mixed)
            return
          end

          children = []
          c = elem._first_child
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              children << c
            elsif !mixed && (nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE)
              txt = c._content
              if txt && !blank_xml_ws?(txt)
                add_error("Element '#{elem._name}': Character content other than whitespace is not allowed because the content type is 'element-only'.", elem._line, 1872, elem)
              end
            end
            c = c._next_sibling
          end

          if particle.nil?
            unless children.empty?
              first_bad = children[0]
              add_error("Element '#{first_bad._name}': This element is not expected.", first_bad._line, 1871, first_bad)
            end
            return
          end

          # Match child elements against particle with sound local memoization
          @furthest_idx = -1
          @furthest_expected = nil
          assignments = []

          matched_end = match_particle(particle, children, 0, assignments)

          if matched_end == children.length
            # Validate all matched children recursively
            i = 0
            alen = assignments.length
            while i < alen
              pair = assignments[i]
              child_node = pair[0]
              target = pair[1]
              if target.is_a?(ElementDecl)
                validate_element(child_node, target)
              elsif target.is_a?(Wildcard)
                validate_wildcard_element(child_node, target)
              end
              i += 1
            end
          else
            # Report crisp error at the furthest failure position
            fail_idx = @furthest_idx >= 0 ? @furthest_idx : 0
            if fail_idx < children.length
              bad = children[fail_idx]
              if @furthest_expected
                add_error("Element '#{bad._name}': This element is not expected. Expected is ( #{@furthest_expected} ).", bad._line, 1871, bad)
              else
                add_error("Element '#{bad._name}': This element is not expected.", bad._line, 1871, bad)
              end
            else
              if @furthest_expected
                add_error("Element '#{elem._name}': Missing child element(s). Expected is ( #{@furthest_expected} ).", elem._line, 1871, elem)
              else
                add_error("Element '#{elem._name}': Missing child element(s).", elem._line, 1871, elem)
              end
            end
          end
        end

        def validate_simple_sequence(elem, particle, mixed)
          seq_decls = particle.seq_decls
          seq_names = particle.seq_names
          seq_nss = particle.seq_nss
          seq_mins = particle.seq_mins
          seq_maxs = particle.seq_maxs
          seq_abstracts = particle.seq_abstracts
          has_subst = particle.seq_has_subst
          plen = seq_decls.length
          p_idx = 0
          count = 0

          c = elem._first_child
          while c
            nt = c._node_type
            if nt == 1
              cname = c._name
              cns_obj = c._namespace
              matched = nil
              while p_idx < plen
                max_o = seq_maxs[p_idx]
                if max_o != UNBOUNDED && count >= max_o
                  p_idx += 1
                  count = 0
                  next
                end

                sname = seq_names[p_idx]
                if cname.equal?(sname) || (cname.bytesize == sname.bytesize && (cname.empty? || cname.getbyte(0) == sname.getbyte(0)) && cname == sname)
                  sns = seq_nss[p_idx]
                  ns_ok = if sns.nil?
                    cns_obj.nil? || (h = cns_obj.href).nil? || h.empty?
                  elsif cns_obj
                    h = cns_obj.href
                    !h.nil? && (h.equal?(sns) || h == sns)
                  else
                    false
                  end
                  if ns_ok && !seq_abstracts[p_idx]
                    matched = seq_decls[p_idx]
                    count += 1
                    break
                  end
                end

                if has_subst
                  eff = seq_decls[p_idx]
                  members = eff.subst_members
                  if members
                    ens = cns_obj ? ((h = cns_obj.href) && !h.empty? ? h : nil) : nil
                    mi = 0
                    mlen = members.length
                    while mi < mlen
                      m = members[mi]
                      mn = m.name
                      if (cname.equal?(mn) || (cname.bytesize == mn.bytesize && (cname.empty? || cname.getbyte(0) == mn.getbyte(0)) && cname == mn)) &&
                         (m.ns.nil? ? ens.nil? : (ens && (ens.equal?(m.ns) || ens == m.ns)))
                        matched = m
                        break
                      end
                      mi += 1
                    end
                    if matched
                      count += 1
                      break
                    end
                  end
                end

                if count >= seq_mins[p_idx]
                  p_idx += 1
                  count = 0
                else
                  add_error("Element '#{cname}': This element is not expected. Expected is ( #{sname} ).", c._line, 1871, c)
                  return
                end
              end

              if matched.nil?
                add_error("Element '#{cname}': This element is not expected.", c._line, 1871, c)
                return
              end

              validate_element_eff(c, matched)
            elsif !mixed && (nt == 3 || nt == 4)
              txt = c._content
              if txt
                ti = 0
                tlen = txt.bytesize
                while ti < tlen
                  tb = txt.getbyte(ti)
                  unless tb == 32 || tb == 10 || tb == 9 || tb == 13
                    add_error("Element '#{elem._name}': Character content other than whitespace is not allowed because the content type is 'element-only'.", elem._line, 1872, elem)
                    break
                  end
                  ti += 1
                end
              end
            end
            c = c._next_sibling
          end

          # Verify remaining sequence elements are optional
          while p_idx < plen
            if count < seq_mins[p_idx]
              add_error("Element '#{elem._name}': Missing child element(s). Expected is ( #{seq_names[p_idx]} ).", elem._line, 1871, elem)
              return
            end
            p_idx += 1
            count = 0
          end
        end

        def validate_wildcard_element(elem, wc)
          return if wc.process_contents == :skip

          ns = elem_ns(elem)
          g = @schema.lookup_element(ns, elem._name)
          if g
            if g.abstract
              add_error("Element '#{elem._name}': The element declaration is abstract.", elem._line, 1846)
            else
              validate_element(elem, g)
            end
          elsif wc.process_contents == :strict
            add_error("Element '#{format_qname(ns, elem._name)}': No matching global declaration available for strict wildcard.", elem._line, 1845)
          end
        end

        def blank_xml_ws?(str)
          i = 0
          len = str.bytesize
          while i < len
            b = str.getbyte(i)
            return false unless b == 32 || b == 9 || b == 10 || b == 13

            i += 1
          end
          true
        end

        # Match a particle with occurrences [min_occurs..max_occurs] starting at `idx` in `children`.
        # Returns the ending index if the ENTIRE remaining suffix can match, or nil.
        # Uses continuation-style exact matching to handle backtracking cleanly.
        def match_particle(particle, children, idx, assignments)
          match_particle_with_cont(particle, children, idx, assignments) do |end_idx|
            end_idx == children.length ? end_idx : nil
          end
        end

        def match_particle_with_cont(particle, children, idx, assignments, &cont)
          min_o = particle.min_occurs
          max_o = particle.max_occurs
          # Local failure memo scoped to THIS (particle, cont) call: 100% sound across continuations
          failed = {}
          match_occurs(particle, children, idx, 0, min_o, max_o, assignments, failed, &cont)
        end

        def match_occurs(particle, children, idx, count, min_o, max_o, assignments, failed, &cont)
          can_more = (max_o == UNBOUNDED || count < max_o)
          mkey = max_o == UNBOUNDED ? (count >= min_o ? (idx << 1) | 1 : (idx << 16) | (count & 0xFFFF) | 0x40000000) : ((idx << 16) | (count & 0xFFFF))
          return nil if failed[mkey]

          if can_more
            saved_len = assignments.length
            res = match_single_once(particle, children, idx, assignments) do |next_idx|
              # Guard against zero-length loops when min_o is already satisfied
              if next_idx == idx && count >= min_o
                nil
              else
                match_occurs(particle, children, next_idx, count + 1, min_o, max_o, assignments, failed, &cont)
              end
            end
            return res if res

            assignments.slice!(saved_len, assignments.length - saved_len) if assignments.length > saved_len
          end

          if count >= min_o
            res = cont.call(idx)
            return res if res
          end

          failed[mkey] = true
          nil
        end

        def match_single_once(particle, children, idx, assignments, &cont)
          if particle.is_a?(ElementDecl)
            if idx < children.length
              matched_decl = element_matches_decl(children[idx], particle)
              if matched_decl
                assignments << [children[idx], matched_decl]
                res = cont.call(idx + 1)
                return res if res

                assignments.pop
                return nil
              end
            end
            eff = particle.resolved_ref || particle
            record_mismatch(idx, eff.name)
            nil
          elsif particle.is_a?(Wildcard)
            if idx < children.length && particle.matches_namespace?(elem_ns(children[idx]))
              assignments << [children[idx], particle]
              res = cont.call(idx + 1)
              return res if res

              assignments.pop
              return nil
            end
            record_mismatch(idx, "##any")
            nil
          elsif particle.is_a?(ModelGroup)
            parts = particle.resolved_particles || particle.particles
            case particle.kind
            when :sequence
              match_sequence_items(parts, 0, children, idx, assignments, &cont)
            when :choice
              i = 0
              plen = parts.length
              while i < plen
                saved = assignments.length
                res = match_particle_with_cont(parts[i], children, idx, assignments, &cont)
                return res if res

                assignments.slice!(saved, assignments.length - saved) if assignments.length > saved
                i += 1
              end
              nil
            when :group_ref
              if parts.empty?
                cont.call(idx)
              else
                match_particle_with_cont(parts[0], children, idx, assignments, &cont)
              end
            when :all
              match_all_group(parts, children, idx, assignments, &cont)
            else
              nil
            end
          else
            nil
          end
        end

        def match_sequence_items(parts, p_idx, children, idx, assignments, &cont)
          return cont.call(idx) if p_idx >= parts.length

          match_particle_with_cont(parts[p_idx], children, idx, assignments) do |next_idx|
            match_sequence_items(parts, p_idx + 1, children, next_idx, assignments, &cont)
          end
        end

        def match_all_group(parts, children, idx, assignments, &cont)
          used = Array.new(parts.length, false)
          cur = idx
          saved = assignments.length

          while cur < children.length
            matched_i = -1
            matched_decl = nil
            i = 0
            plen = parts.length
            while i < plen
              unless used[i]
                d = element_matches_decl(children[cur], parts[i])
                if d
                  matched_i = i
                  matched_decl = d
                  break
                end
              end
              i += 1
            end
            break if matched_i == -1

            used[matched_i] = true
            assignments << [children[cur], matched_decl]
            cur += 1
          end

          # Verify all required items in <xs:all> were matched
          i = 0
          plen = parts.length
          while i < plen
            if !used[i] && parts[i].min_occurs > 0
              eff = parts[i].resolved_ref || parts[i]
              record_mismatch(cur, eff.name)
              assignments.slice!(saved, assignments.length - saved) if assignments.length > saved
              return nil
            end
            i += 1
          end

          res = cont.call(cur)
          return res if res

          assignments.slice!(saved, assignments.length - saved) if assignments.length > saved
          nil
        end

        def element_matches_decl(elem, decl)
          eff = decl.resolved_ref || decl
          ens = elem_ns(elem)
          if same_string?(elem._name, eff.name) && same_string?(ens, eff.ns)
            return eff.abstract ? nil : eff
          end

          # Check substitution group (pre-resolved non-abstract members on head ElementDecl)
          if (members = eff.subst_members)
            i = 0
            len = members.length
            while i < len
              m = members[i]
              if same_string?(elem._name, m.name) && same_string?(ens, m.ns)
                return m
              end
              i += 1
            end
          end

          nil
        end

        def record_mismatch(idx, expected_name)
          if idx > @furthest_idx
            @furthest_idx = idx
            @furthest_expected = expected_name
          end
        end

        # --- Identity Constraints (xs:unique, xs:key, xs:keyref) ---

        def validate_identity_constraints(scope_elem, decl)
          tables = {}
          # Evaluate unique & key first so keyrefs can look them up
          decl.identity_constraints.each do |ic|
            next if ic.kind == :keyref

            tuples = {}
            targets = eval_ic_xpath(scope_elem, ic.selector, ic.ns_map, as_value: false)
            targets.each do |target|
              vals = []
              missing = false
              ic.fields.each do |fx|
                f_nodes = eval_ic_xpath(target, fx, ic.ns_map, as_value: true)
                if f_nodes.length > 1
                  add_error("Identity constraint '#{ic.name}': field '#{fx}' matched multiple nodes.", target._line, 1877)
                  missing = true
                  break
                elsif f_nodes.empty?
                  missing = true
                  if ic.kind == :key
                    add_error("Key '#{ic.name}': Not enough values specified for <key> identity constraint.", target._line, 1877)
                  end
                  break
                else
                  vals << f_nodes[0]
                end
              end
              next if missing

              if tuples[vals]
                add_error("Duplicate key/unique sequence #{vals.inspect} declared for identity constraint '#{ic.name}'.", target._line, 1877)
              else
                tuples[vals] = true
              end
            end
            tables[XmlSchema.qname_key(ic.ns, ic.name)] = tuples if ic.name
          end

          decl.identity_constraints.each do |ic|
            next unless ic.kind == :keyref

            ref_key = ic.refer_ref ? XmlSchema.qname_key(ic.refer_ref[0], ic.refer_ref[1]) : nil
            ref_table = ref_key ? tables[ref_key] : nil
            next unless ref_table

            targets = eval_ic_xpath(scope_elem, ic.selector, ic.ns_map, as_value: false)
            targets.each do |target|
              vals = []
              missing = false
              ic.fields.each do |fx|
                f_nodes = eval_ic_xpath(target, fx, ic.ns_map, as_value: true)
                if f_nodes.length == 1
                  vals << f_nodes[0]
                else
                  missing = true
                  break
                end
              end
              next if missing

              unless ref_table[vals]
                add_error("Keyref '#{ic.name}': No match found for key-sequence #{vals.inspect}.", target._line, 1877)
              end
            end
          end
        end

        # Restricted XSD 1.0 XPath subset evaluator for xs:selector / xs:field
        # Returns Array<Node> when as_value: false (selector), or Array<String> when as_value: true (field).
        def eval_ic_xpath(context_node, expr, ns_map, as_value: false)
          results = []
          expr.split("|").each do |branch|
            eval_ic_path(context_node, branch.strip, ns_map, results, as_value)
          end
          results
        end

        def eval_ic_path(context_node, path, ns_map, results, as_value)
          if path == "."
            results << (as_value ? context_node.content.strip : context_node)
            return
          end

          descendant = false
          if path.start_with?(".//")
            descendant = true
            path = path[3..]
          elsif path.start_with?("./")
            path = path[2..]
          end

          steps = path.split("/")
          current = if descendant
            desc = [context_node]
            collect_descendant_elements(context_node, desc)
            desc
          else
            [context_node]
          end

          steps.each_with_index do |step, sidx|
            step = step.strip
            next if step == "." || step.empty?

            is_last = (sidx == steps.length - 1)
            next_nodes = []

            if step.start_with?("@")
              attr_spec = step[1..]
              a_ns, a_local = split_xpath_qname(attr_spec, ns_map)
              current.each do |el|
                attrs = el._attrs
                next unless attrs

                i = 0
                len = attrs.length
                while i < len
                  aname = attrs[i]
                  ans_obj = attrs[i + 2]
                  ans = ans_obj ? ans_obj.href : nil
                  ans = nil if ans && ans.empty?
                  if (a_local == "*" || aname == a_local) && (a_ns == :any || ans == a_ns)
                    results << attrs[i + 1].strip
                  end
                  i += 4
                end
              end
              return
            else
              e_ns, e_local = split_xpath_qname(step, ns_map)
              current.each do |el|
                c = el._first_child
                while c
                  if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
                    cns = elem_ns(c)
                    if (e_local == "*" || c._name == e_local) && (e_ns == :any || cns == e_ns)
                      next_nodes << c
                    end
                  end
                  c = c._next_sibling
                end
              end
            end

            current = next_nodes
            return if current.empty?

            if is_last
              if as_value
                current.each { |n| results << n.content.strip }
              else
                current.each { |n| results << n }
              end
            end
          end
        end

        def split_xpath_qname(qname, ns_map)
          return [:any, "*"] if qname == "*"

          if (colon = qname.byteindex(":"))
            prefix = qname.byteslice(0, colon)
            local  = qname.byteslice(colon + 1, qname.bytesize - colon - 1)
            uri = prefix == "xml" ? XML_NS : ns_map[prefix]
            [uri, local]
          else
            # Per XSD 1.0, unprefixed names in XPath selector/field are in NO namespace
            [nil, qname]
          end
        end

        def collect_descendant_elements(node, acc)
          c = node._first_child
          while c
            if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
              acc << c
              collect_descendant_elements(c, acc)
            end
            c = c._next_sibling
          end
        end

        def check_idrefs!
          return unless @idrefs

          ids = @seen_ids
          i = 0
          len = @idrefs.length
          while i < len
            entry = @idrefs[i]
            if ids.nil? || !ids[entry[0]]
              add_error("IDREF '#{entry[0]}' does not match any ID in the document.", entry[1], 1878)
            end
            i += 1
          end
        end
      end

      def self.compile(doc, parse_options)
        Compiler.compile(doc, parse_options)
      end
    end
  end
end
