# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # Compiles an XML::Document representing an XSLT 1.0 stylesheet (plus imports/includes
      # and EXSLT func:function definitions) into an immutable, ZJIT-friendly CompiledStylesheet.
      module Compiler
        # Instruction opcodes
        INS_TEXT            = 0
        INS_LITERAL_ELEM    = 1
        INS_APPLY_TEMPLATES = 2
        INS_APPLY_IMPORTS   = 3
        INS_CALL_TEMPLATE   = 4
        INS_FOR_EACH        = 5
        INS_VALUE_OF        = 6
        INS_COPY_OF         = 7
        INS_COPY            = 8
        INS_IF              = 9
        INS_CHOOSE          = 10
        INS_VARIABLE        = 11
        INS_PARAM           = 12
        INS_ELEMENT         = 13
        INS_ATTRIBUTE       = 14
        INS_COMMENT         = 15
        INS_PI              = 16
        INS_NUMBER          = 17
        INS_MESSAGE         = 18
        INS_FUNC_RESULT     = 19
        INS_EXTENSION_ELEM  = 20

        TOP_LEVEL_XSLT_ELEMENTS = {
          "import"          => true,
          "include"         => true,
          "strip-space"     => true,
          "preserve-space"  => true,
          "output"          => true,
          "key"             => true,
          "decimal-format"  => true,
          "namespace-alias" => true,
          "attribute-set"   => true,
          "variable"        => true,
          "param"           => true,
          "template"        => true,
        }.freeze

        STANDARD_INSTRUCTIONS = {
          "apply-templates"        => true,
          "apply-imports"          => true,
          "call-template"          => true,
          "for-each"               => true,
          "value-of"               => true,
          "copy-of"                => true,
          "copy"                   => true,
          "if"                     => true,
          "choose"                 => true,
          "variable"               => true,
          "param"                  => true,
          "element"                => true,
          "attribute"              => true,
          "text"                   => true,
          "comment"                => true,
          "processing-instruction" => true,
          "number"                 => true,
          "message"                => true,
          "fallback"               => true,
        }.freeze

        # Shape-stable Instruction AST node (fixed 6 ivars)
        class Instruction
          attr_reader :op, :a, :b, :c, :d, :ns_map

          def initialize(op, a = nil, b = nil, c = nil, d = nil, ns_map = nil)
            @op     = op
            @a      = a
            @b      = b
            @c      = c
            @d      = d
            @ns_map = ns_map
          end
        end

        # Compiled Attribute Value Template (nil if empty, String if static, Array of String|XPathParser::Expr if dynamic)
        class Avt
          attr_reader :parts, :ns_map

          def initialize(parts, ns_map)
            @parts  = parts
            @ns_map = ns_map
          end
        end

        # Compiled xsl:sort specification
        class SortSpec
          attr_reader :select_ast, :data_type_avt, :order_avt, :case_order_avt, :lang_avt, :ns_map

          def initialize(select_ast, data_type_avt, order_avt, case_order_avt, lang_avt, ns_map)
            @select_ast     = select_ast
            @data_type_avt  = data_type_avt
            @order_avt      = order_avt
            @case_order_avt = case_order_avt
            @lang_avt       = lang_avt
            @ns_map         = ns_map
          end
        end

        # Compiled xsl:with-param specification
        class WithParam
          attr_reader :name, :select_ast, :children, :ns_map

          def initialize(name, select_ast, children, ns_map)
            @name       = name
            @select_ast = select_ast
            @children   = children
            @ns_map     = ns_map
          end
        end

        # Compiled Literal Result Element metadata
        class LiteralElemInfo
          attr_reader :local, :prefix, :ns_uri, :ns_defs, :attrs, :use_attr_sets

          def initialize(local, prefix, ns_uri, ns_defs, attrs, use_attr_sets)
            @local         = local
            @prefix        = prefix
            @ns_uri        = ns_uri
            @ns_defs       = ns_defs       # Array of [prefix, uri]
            @attrs         = attrs         # Array of [local, prefix, ns_uri, avt_or_string]
            @use_attr_sets = use_attr_sets # Array of expanded names or nil
          end
        end

        # Compiled xsl:number spec
        class NumberSpec
          attr_reader :level, :count_pat, :from_pat, :value_ast,
                      :format_avt, :lang_avt, :letter_val_avt,
                      :group_sep_avt, :group_size_avt

          def initialize(level, count_pat, from_pat, value_ast, format_avt, lang_avt, letter_val_avt, group_sep_avt, group_size_avt)
            @level          = level
            @count_pat      = count_pat
            @from_pat       = from_pat
            @value_ast      = value_ast
            @format_avt     = format_avt
            @lang_avt       = lang_avt
            @letter_val_avt = letter_val_avt
            @group_sep_avt  = group_sep_avt
            @group_size_avt = group_size_avt
          end
        end

        # Compiled Template Rule (one per pattern alternative for match rules)
        class TemplateRule
          attr_reader :alt, :mode, :priority, :import_precedence, :doc_order
          attr_reader :params, :body, :ns_map, :name

          def initialize(alt, mode, priority, import_precedence, doc_order, params, body, ns_map, name = nil)
            @alt               = alt
            @mode              = mode
            @priority          = priority
            @import_precedence = import_precedence
            @doc_order         = doc_order
            @params            = params # Array of Instruction(INS_PARAM)
            @body              = body   # Array of Instruction
            @ns_map            = ns_map
            @name              = name
          end
        end

        # Pre-bucketed rules for a single mode, sorted by (-import_precedence, -priority, -doc_order)
        class ModeIndex
          attr_reader :doc_rules, :attr_rules, :text_rules, :comment_rules, :pi_rules
          attr_reader :elem_by_name, :elem_wildcards, :all_rules

          def initialize(rules)
            sorted = rules.sort_by { |r| [-r.import_precedence, -r.priority, -r.doc_order] }
            @all_rules      = sorted
            @doc_rules      = []
            @attr_rules     = []
            @text_rules     = []
            @comment_rules  = []
            @pi_rules       = []
            @elem_wildcards = []
            @elem_by_name   = Hash.new { |h, k| h[k] = [] }

            sorted.each do |r|
              kind = r.alt.bucket_kind
              case kind
              when :document
                @doc_rules << r
              when :attribute
                @attr_rules << r
              when :text
                @text_rules << r
              when :comment
                @comment_rules << r
              when :pi
                @pi_rules << r
              when :element_name
                @elem_by_name[r.alt.bucket_local] << r
              when :element_wildcard
                @elem_wildcards << r
              when :any_child
                @elem_wildcards << r
                @text_rules << r
                @comment_rules << r
                @pi_rules << r
              when :any
                @doc_rules << r
                @attr_rules << r
                @elem_wildcards << r
                @text_rules << r
                @comment_rules << r
                @pi_rules << r
              end
            end

            # Merge wildcards into each specific element bucket keeping exact sort order!
            unless @elem_wildcards.empty?
              @elem_by_name.each_key do |name|
                merged = (@elem_by_name[name] + @elem_wildcards)
                merged.sort_by! { |r| [-r.import_precedence, -r.priority, -r.doc_order] }
                @elem_by_name[name] = merged
              end
            end
            @elem_by_name.default_proc = nil
          end

          def candidates_for(node)
            t = node._node_type
            if t == XML::Node::ELEMENT_NODE
              @elem_by_name[node._name] || @elem_wildcards
            elsif t == XML::Node::TEXT_NODE || t == XML::Node::CDATA_SECTION_NODE
              @text_rules
            elsif t == XML::Node::ATTRIBUTE_NODE
              @attr_rules
            elsif t == XML::Node::DOCUMENT_NODE || t == XML::Node::HTML_DOCUMENT_NODE
              @doc_rules
            elsif t == XML::Node::COMMENT_NODE
              @comment_rules
            elsif t == XML::Node::PI_NODE
              @pi_rules
            else
              EMPTY_ARRAY
            end
          end

          EMPTY_ARRAY = [].freeze
        end

        # Top-level variable / param definition
        class GlobalVarDef
          attr_reader :name, :is_param, :select_ast, :children, :ns_map, :import_precedence, :doc_order

          def initialize(name, is_param, select_ast, children, ns_map, import_precedence, doc_order)
            @name              = name
            @is_param          = is_param
            @select_ast        = select_ast
            @children          = children
            @ns_map            = ns_map
            @import_precedence = import_precedence
            @doc_order         = doc_order
          end
        end

        # Compiled xsl:key definition
        class KeyDef
          attr_reader :name, :match_pat, :use_ast, :ns_map

          def initialize(name, match_pat, use_ast, ns_map)
            @name      = name
            @match_pat = match_pat
            @use_ast   = use_ast
            @ns_map    = ns_map
          end
        end

        # Compiled strip-space / preserve-space rule
        class SpaceRule
          attr_reader :strip, :test_type, :ns_uri, :local, :priority, :import_precedence, :doc_order

          def initialize(strip, test_type, ns_uri, local, priority, import_precedence, doc_order)
            @strip             = strip
            @test_type         = test_type
            @ns_uri            = ns_uri
            @local             = local
            @priority          = priority
            @import_precedence = import_precedence
            @doc_order         = doc_order
          end

          def matches?(elem)
            case @test_type
            when Pattern::TEST_WILDCARD
              true
            when Pattern::TEST_PREFIX_WILDCARD
              ns = elem._namespace
              ns ? (ns.href == @ns_uri) : false
            when Pattern::TEST_NAME
              return false unless elem._name == @local
              ns = elem._namespace
              if @ns_uri
                ns ? (ns.href == @ns_uri) : false
              else
                ns.nil? || ns.href.nil? || ns.href.empty?
              end
            else
              false
            end
          end
        end

        # Compiled xsl:attribute-set
        class AttributeSetDef
          attr_reader :name, :use_sets, :attrs

          def initialize(name, use_sets, attrs)
            @name     = name
            @use_sets = use_sets
            @attrs    = attrs # Array of Instruction(INS_ATTRIBUTE)
          end
        end

        # Compiled xsl:decimal-format
        class DecimalFormat
          attr_reader :decimal_separator, :grouping_separator, :infinity, :minus_sign,
                      :nan, :percent, :per_mille, :zero_digit, :digit, :pattern_separator

          def initialize(
            decimal_separator: ".",
            grouping_separator: ",",
            infinity: "Infinity",
            minus_sign: "-",
            nan: "NaN",
            percent: "%",
            per_mille: "\u2030",
            zero_digit: "0",
            digit: "#",
            pattern_separator: ";"
          )
            @decimal_separator  = decimal_separator
            @grouping_separator = grouping_separator
            @infinity           = infinity
            @minus_sign         = minus_sign
            @nan                = nan
            @percent            = percent
            @per_mille          = per_mille
            @zero_digit         = zero_digit
            @digit              = digit
            @pattern_separator  = pattern_separator
          end
        end

        DEFAULT_DECIMAL_FORMAT = DecimalFormat.new.freeze

        # Compiled xsl:output specification
        class OutputSpec
          attr_accessor :method, :version, :encoding, :omit_xml_declaration,
                        :standalone, :doctype_public, :doctype_system,
                        :cdata_section_elements, :indent, :media_type

          def initialize
            @method                 = nil # nil = auto-detect ("xml" or "html")
            @version                = nil
            @encoding               = nil
            @omit_xml_declaration   = nil
            @standalone             = nil
            @doctype_public         = nil
            @doctype_system         = nil
            @cdata_section_elements = {}
            @indent                 = nil
            @media_type             = nil
          end
        end

        # Compiled EXSLT func:function
        class ExsltFunctionDef
          attr_reader :name, :params, :body, :ns_map

          def initialize(name, params, body, ns_map)
            @name   = name
            @params = params
            @body   = body
            @ns_map = ns_map
          end
        end

        # Complete immutable compiled stylesheet
        class CompiledStylesheet
          attr_reader :stylesheet_doc, :base_url, :top_ns_map
          attr_reader :mode_indices, :named_templates
          attr_reader :global_vars, :keys, :space_rules, :has_strip_space
          attr_reader :attribute_sets, :decimal_formats, :output
          attr_reader :exslt_functions

          def initialize(
            stylesheet_doc:, base_url:, top_ns_map:,
            mode_indices:, named_templates:,
            global_vars:, keys:, space_rules:,
            attribute_sets:, decimal_formats:, output:,
            exslt_functions:
          )
            @stylesheet_doc  = stylesheet_doc
            @base_url        = base_url
            @top_ns_map      = top_ns_map
            @mode_indices    = mode_indices
            @named_templates = named_templates
            @global_vars     = global_vars
            @keys            = keys
            @space_rules     = space_rules
            @has_strip_space = space_rules.any?(&:strip)
            @attribute_sets  = attribute_sets
            @decimal_formats = decimal_formats
            @output          = output
            @exslt_functions = exslt_functions
          end
        end

        def self.compile(doc)
          Builder.new(doc).compile
        end

        # Stateful compiler walking stylesheet documents (and imports/includes)
        class Builder
          def initialize(doc)
            @root_doc         = doc
            @next_prec        = 0
            @next_order       = 0
            @loading_urls     = {}
            @rules_by_mode    = Hash.new { |h, k| h[k] = [] }
            @named_templates  = {} # name => TemplateRule
            @global_vars      = {} # name => GlobalVarDef
            @keys             = Hash.new { |h, k| h[k] = [] }
            @space_rules      = []
            @attr_set_parts   = Hash.new { |h, k| h[k] = [] }
            @decimal_formats  = {}
            @output_entries   = [] # [prec, order, OutputSpec]
            @ns_aliases       = [] # [prec, order, style_uri, result_prefix, result_uri]
            @exslt_functions  = {}
            @top_ns_map       = {}
            @deferred_templates = []
          end

          def compile
            root = @root_doc.root
            raise RuntimeError, "Empty stylesheet document" unless root

            # Collect all stylesheet modules (resolving imports/includes & namespace aliases first)
            @modules = []
            collect_module(@root_doc, @root_doc.url)

            # Build effective namespace-alias map (highest import precedence, then doc order)
            @alias_map = build_alias_map

            # Compile top-level declarations & templates across collected modules
            @modules.each do |mod|
              compile_module_body(mod)
            end

            # Finalize mode indices
            mode_indices = {}
            @rules_by_mode.each do |mode, rules|
              mode_indices[mode] = ModeIndex.new(rules)
            end

            # Finalize space rules
            space_rules = @space_rules.sort_by { |r| [-r.import_precedence, -r.priority, -r.doc_order] }

            # Finalize attribute sets (merge parts with same name)
            attribute_sets = {}
            @attr_set_parts.each do |name, parts|
              parts.sort_by! { |p| [p[0], p[1]] } # ascending prec, order so later overrides
              uses = []
              attrs = []
              parts.each do |part|
                uses.concat(part[2]) if part[2]
                attrs.concat(part[3])
              end
              attribute_sets[name] = AttributeSetDef.new(name, uses.uniq, attrs)
            end

            # Finalize xsl:output
            output = merge_outputs

            CompiledStylesheet.new(
              stylesheet_doc: @root_doc,
              base_url: @root_doc.url,
              top_ns_map: @top_ns_map.freeze,
              mode_indices: mode_indices,
              named_templates: @named_templates,
              global_vars: @global_vars,
              keys: @keys,
              space_rules: space_rules,
              attribute_sets: attribute_sets,
              decimal_formats: @decimal_formats,
              output: output,
              exslt_functions: @exslt_functions,
            )
          end

          private

          def next_order
            @next_order += 1
          end

          def next_prec
            @next_prec += 1
          end

          def collect_module(doc, url, inherited_prec = nil)
            root = doc.root
            raise RuntimeError, "Empty stylesheet document" unless root

            root_ns = root._namespace ? root._namespace.href : nil
            root_ns_map, default_ns = extend_ns_map({}, nil, root)
            @top_ns_map = root_ns_map if doc.equal?(@root_doc)

            # Check for simplified stylesheet (literal result element with xsl:version)
            if root_ns != XSLT_NS
              xsl_ver = root._get_attr_with_ns_raw("version", XSLT_NS)
              unless xsl_ver
                raise RuntimeError, "Invalid stylesheet root element '#{root.name}' (missing xsl:stylesheet or xsl:version)"
              end
              prec = inherited_prec || next_prec
              @modules << {
                simplified: true,
                root: root,
                url: url,
                prec: prec,
                ns_map: root_ns_map,
                default_ns: default_ns,
              }
              return
            end

            unless root._name == "stylesheet" || root._name == "transform"
              raise RuntimeError, "Invalid XSLT root element 'xsl:#{root._name}'"
            end

            unless root._get_attr_with_ns_raw("version", nil)
              raise RuntimeError, "xsl:#{root._name}: missing required 'version' attribute"
            end

            # Extract stylesheet-level exclude-result-prefixes & extension-element-prefixes
            excl_uris = { XSLT_NS => true }
            ext_uris = {}
            add_prefix_list(excl_uris, root._get_attr_with_ns_raw("exclude-result-prefixes", nil), root_ns_map, default_ns)
            if (ext_str = root._get_attr_with_ns_raw("extension-element-prefixes", nil))
              add_prefix_list(ext_uris, ext_str, root_ns_map, default_ns)
              add_prefix_list(excl_uris, ext_str, root_ns_map, default_ns)
            end

            # First pass over top-level children: process xsl:import (must come first!)
            seen_non_import = false
            body_nodes = []

            c = root._first_child
            while c
              if c._node_type == XML::Node::ELEMENT_NODE
                c_ns = c._namespace ? c._namespace.href : nil
                if c_ns.nil? || c_ns.empty?
                  raise RuntimeError, "Found a top-level element #{c._name} with null namespace URI"
                end

                if c_ns == XSLT_NS && c._name == "import"
                  raise RuntimeError, "xsl:import must precede all other top-level elements" if seen_non_import
                  href = c._get_attr_with_ns_raw("href", nil)
                  raise RuntimeError, "xsl:import missing required 'href' attribute" unless href
                  imp_doc, imp_url = load_external_stylesheet(href, url)
                  collect_module(imp_doc, imp_url, nil)
                elsif c_ns == XSLT_NS && c._name == "include"
                  seen_non_import = true
                  href = c._get_attr_with_ns_raw("href", nil)
                  raise RuntimeError, "xsl:include missing required 'href' attribute" unless href
                  body_nodes << [:include, href, url]
                else
                  seen_non_import = true
                  if c_ns == XSLT_NS
                    unless TOP_LEVEL_XSLT_ELEMENTS[c._name]
                      raise RuntimeError, "Unknown top-level XSLT element: xsl:#{c._name}"
                    end
                    if c._name == "namespace-alias"
                      body_nodes << [:ns_alias, c]
                    else
                      body_nodes << [:elem, c]
                    end
                  else
                    body_nodes << [:elem, c]
                  end
                end
              end
              c = c._next_sibling
            end

            # Assign import precedence AFTER all imports have been assigned lower precedences!
            prec = inherited_prec || next_prec

            # Now expand includes at the SAME precedence, recording namespace aliases immediately
            expanded = []
            body_nodes.each do |entry|
              if entry[0] == :include
                inc_doc, inc_url = load_external_stylesheet(entry[1], entry[2])
                collect_module(inc_doc, inc_url, prec)
              elsif entry[0] == :ns_alias
                record_ns_alias(entry[1], root_ns_map, default_ns, prec)
              else
                expanded << entry[1]
              end
            end

            @modules << {
              simplified: false,
              root: root,
              url: url,
              prec: prec,
              ns_map: root_ns_map,
              default_ns: default_ns,
              excl_uris: excl_uris,
              ext_uris: ext_uris,
              elements: expanded,
            }
          end

          def load_external_stylesheet(href, base_url)
            if href =~ %r{\Ahttps?://}i
              raise RuntimeError, "Network access disabled for stylesheet import/include: #{href}"
            end
            resolved = if href.start_with?("file://")
              href.sub(%r{\Afile://}, "")
            elsif href.start_with?("/")
              href
            elsif base_url && !base_url.empty?
              base_path = base_url.sub(%r{\Afile://}, "")
              File.expand_path(href, File.dirname(base_path))
            else
              File.expand_path(href)
            end

            if @loading_urls[resolved]
              raise RuntimeError, "Circular xsl:import / xsl:include detected: #{resolved}"
            end

            unless File.file?(resolved)
              raise RuntimeError, "Cannot open stylesheet '#{href}' (resolved: #{resolved})"
            end

            @loading_urls[resolved] = true
            begin
              doc = XML::Document.parse(File.read(resolved), resolved, nil, XML::ParseOptions::DEFAULT_XSLT)
              [doc, resolved]
            ensure
              @loading_urls.delete(resolved)
            end
          end

          def record_ns_alias(el, parent_ns_map, parent_default_ns, prec)
            ns_map, default_ns = extend_ns_map(parent_ns_map, parent_default_ns, el)
            sp = el._get_attr_with_ns_raw("stylesheet-prefix", nil)
            rp = el._get_attr_with_ns_raw("result-prefix", nil)
            raise RuntimeError, "xsl:namespace-alias requires stylesheet-prefix and result-prefix" unless sp && rp

            style_uri = (sp == "#default") ? default_ns : ns_map[sp]
            result_prefix = (rp == "#default") ? nil : rp
            result_uri = (rp == "#default") ? default_ns : ns_map[rp]
            raise RuntimeError, "xsl:namespace-alias: undeclared stylesheet-prefix '#{sp}'" if sp != "#default" && style_uri.nil?
            raise RuntimeError, "xsl:namespace-alias: undeclared result-prefix '#{rp}'" if rp != "#default" && result_uri.nil?

            @ns_aliases << [prec, next_order, style_uri, result_prefix, result_uri]
          end

          def build_alias_map
            map = {}
            @ns_aliases.sort_by { |a| [a[0], a[1]] }.each do |entry|
              map[entry[2]] = [entry[3], entry[4]]
            end
            map
          end

          def compile_module_body(mod)
            prec = mod[:prec]
            if mod[:simplified]
              root = mod[:root]
              ns_map = mod[:ns_map]
              default_ns = mod[:default_ns]
              excl_uris = { XSLT_NS => true }
              ext_uris = {}
              body = [compile_literal_element(root, ns_map, default_ns, excl_uris, ext_uris, false)]
              pat = Pattern.parse("/", ns_map)
              rule = TemplateRule.new(pat.alternatives[0], nil, 0.5, prec, next_order, [], body, ns_map)
              @rules_by_mode[nil] << rule
              return
            end

            root_ns_map = mod[:ns_map]
            root_default_ns = mod[:default_ns]
            excl_uris = mod[:excl_uris]
            ext_uris = mod[:ext_uris]

            mod[:elements].each do |el|
              el_ns = el._namespace ? el._namespace.href : nil
              ns_map, default_ns = extend_ns_map(root_ns_map, root_default_ns, el)

              if el_ns == XSLT_NS
                case el._name
                when "template"
                  compile_template(el, ns_map, default_ns, excl_uris, ext_uris, prec)
                when "variable", "param"
                  compile_global_var(el, el._name == "param", ns_map, default_ns, excl_uris, ext_uris, prec)
                when "output"
                  compile_output(el, ns_map, prec)
                when "key"
                  compile_key(el, ns_map)
                when "strip-space", "preserve-space"
                  compile_space_rule(el, el._name == "strip-space", ns_map, prec)
                when "attribute-set"
                  compile_attribute_set(el, ns_map, default_ns, excl_uris, ext_uris, prec)
                when "decimal-format"
                  compile_decimal_format(el, ns_map)
                end
              elsif el_ns == EXSLT_FUNC && el._name == "function"
                compile_exslt_function(el, ns_map, default_ns, excl_uris, ext_uris)
              end
              # Other non-null, non-XSLT top-level elements are user data elements and ignored
            end
          end

          def compile_template(el, ns_map, default_ns, excl_uris, ext_uris, prec)
            match_str    = el._get_attr_with_ns_raw("match", nil)
            name_str     = el._get_attr_with_ns_raw("name", nil)
            mode_str     = el._get_attr_with_ns_raw("mode", nil)
            priority_str = el._get_attr_with_ns_raw("priority", nil)

            if match_str.nil? && name_str.nil?
              raise RuntimeError, "xsl:template must have a 'match' or 'name' attribute"
            end
            if match_str.nil? && (mode_str || priority_str)
              raise RuntimeError, "xsl:template with 'mode' or 'priority' must have a 'match' attribute"
            end

            explicit_prio = nil
            if priority_str
              ps = priority_str.strip
              unless ps =~ /\A-?(?:\d+(?:\.\d*)?|\.\d+)\z/
                raise RuntimeError, "xsl:template: invalid priority '#{priority_str}'"
              end
              explicit_prio = ps.to_f
            end

            mode = mode_str ? XSLT.expanded_name(*XSLT.resolve_qname(mode_str, ns_map)) : nil
            name = name_str ? XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map)) : nil

            params, body = compile_template_children(el, ns_map, default_ns, excl_uris, ext_uris, xml_space_preserve?(el, false), allow_params: true)
            order = next_order

            if name
              existing = @named_templates[name]
              if existing.nil? || prec > existing.import_precedence || (prec == existing.import_precedence && order > existing.doc_order)
                @named_templates[name] = TemplateRule.new(nil, nil, 0.0, prec, order, params, body, ns_map, name)
              end
            end

            if match_str
              pat = Pattern.parse(match_str, ns_map)
              pat.alternatives.each do |alt|
                prio = explicit_prio || alt.default_priority
                rule = TemplateRule.new(alt, mode, prio, prec, order, params, body, ns_map, name)
                @rules_by_mode[mode] << rule
              end
            end
          end

          def compile_global_var(el, is_param, ns_map, default_ns, excl_uris, ext_uris, prec)
            name_str = el._get_attr_with_ns_raw("name", nil)
            raise RuntimeError, "xsl:#{el._name}: missing required 'name' attribute" unless name_str
            name = XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map))

            select_str = el._get_attr_with_ns_raw("select", nil)
            select_ast = select_str ? compile_xpath(select_str, "xsl:#{el._name}") : nil
            children = select_ast ? nil : compile_children(el, ns_map, default_ns, excl_uris, ext_uris, xml_space_preserve?(el, false))

            order = next_order
            existing = @global_vars[name]
            if existing.nil? || prec > existing.import_precedence || (prec == existing.import_precedence && order > existing.doc_order)
              @global_vars[name] = GlobalVarDef.new(name, is_param, select_ast, children, ns_map, prec, order)
            end
          end

          def compile_output(el, ns_map, prec)
            spec = OutputSpec.new
            spec.method               = el._get_attr_with_ns_raw("method", nil)
            spec.version              = el._get_attr_with_ns_raw("version", nil)
            spec.encoding             = el._get_attr_with_ns_raw("encoding", nil)
            spec.omit_xml_declaration = el._get_attr_with_ns_raw("omit-xml-declaration", nil)
            spec.standalone           = el._get_attr_with_ns_raw("standalone", nil)
            spec.doctype_public       = el._get_attr_with_ns_raw("doctype-public", nil)
            spec.doctype_system       = el._get_attr_with_ns_raw("doctype-system", nil)
            spec.indent               = el._get_attr_with_ns_raw("indent", nil)
            spec.media_type           = el._get_attr_with_ns_raw("media-type", nil)

            if (cdata_str = el._get_attr_with_ns_raw("cdata-section-elements", nil))
              cdata_str.split.each do |qn|
                uri, loc = XSLT.resolve_qname(qn, ns_map)
                spec.cdata_section_elements[XSLT.expanded_name(uri, loc)] = true
              end
            end

            @output_entries << [prec, next_order, spec]
          end

          def merge_outputs
            merged = OutputSpec.new
            @output_entries.sort_by { |e| [e[0], e[1]] }.each do |entry|
              s = entry[2]
              merged.method               = s.method               if s.method
              merged.version              = s.version              if s.version
              merged.encoding             = s.encoding             if s.encoding
              merged.omit_xml_declaration = s.omit_xml_declaration if s.omit_xml_declaration
              merged.standalone           = s.standalone           if s.standalone
              merged.doctype_public       = s.doctype_public       if s.doctype_public
              merged.doctype_system       = s.doctype_system       if s.doctype_system
              merged.indent               = s.indent               if s.indent
              merged.media_type           = s.media_type           if s.media_type
              s.cdata_section_elements.each_key { |k| merged.cdata_section_elements[k] = true }
            end
            merged
          end

          def compile_key(el, ns_map)
            name_str  = el._get_attr_with_ns_raw("name", nil)
            match_str = el._get_attr_with_ns_raw("match", nil)
            use_str   = el._get_attr_with_ns_raw("use", nil)
            unless name_str && match_str && use_str
              raise RuntimeError, "xsl:key requires 'name', 'match', and 'use' attributes"
            end
            name = XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map))
            pat = Pattern.parse(match_str, ns_map)
            use_ast = compile_xpath(use_str, "xsl:key")
            @keys[name] << KeyDef.new(name, pat, use_ast, ns_map)
          end

          def compile_space_rule(el, is_strip, ns_map, prec)
            elems = el._get_attr_with_ns_raw("elements", nil)
            raise RuntimeError, "xsl:#{el._name} missing required 'elements' attribute" unless elems
            order = next_order
            elems.split.each do |tok|
              if tok == "*"
                @space_rules << SpaceRule.new(is_strip, Pattern::TEST_WILDCARD, nil, nil, -0.5, prec, order)
              elsif tok.end_with?(":*")
                pref = tok.byteslice(0, tok.bytesize - 2)
                uri = ns_map[pref]
                raise RuntimeError, "Undefined prefix '#{pref}' in xsl:#{el._name}" unless uri
                @space_rules << SpaceRule.new(is_strip, Pattern::TEST_PREFIX_WILDCARD, uri, nil, -0.25, prec, order)
              else
                uri, loc = XSLT.resolve_qname(tok, ns_map)
                @space_rules << SpaceRule.new(is_strip, Pattern::TEST_NAME, uri, -loc, 0.0, prec, order)
              end
            end
          end

          def compile_attribute_set(el, ns_map, default_ns, excl_uris, ext_uris, prec)
            name_str = el._get_attr_with_ns_raw("name", nil)
            raise RuntimeError, "xsl:attribute-set missing required 'name' attribute" unless name_str
            name = XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map))
            uses = parse_use_attr_sets(el._get_attr_with_ns_raw("use-attribute-sets", nil), ns_map)
            attrs = []
            c = el._first_child
            while c
              if c._node_type == XML::Node::ELEMENT_NODE
                c_ns = c._namespace ? c._namespace.href : nil
                unless c_ns == XSLT_NS && c._name == "attribute"
                  raise RuntimeError, "xsl:attribute-set may only contain xsl:attribute elements"
                end
                c_ns_map, c_def = extend_ns_map(ns_map, default_ns, c)
                attrs << compile_attribute_inst(c, c_ns_map, c_def, excl_uris, ext_uris, false)
              end
              c = c._next_sibling
            end
            @attr_set_parts[name] << [prec, next_order, uses, attrs]
          end

          def compile_decimal_format(el, ns_map)
            name_str = el._get_attr_with_ns_raw("name", nil)
            name = name_str ? XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map)) : nil
            df = DecimalFormat.new(
              decimal_separator:  el._get_attr_with_ns_raw("decimal-separator", nil)  || ".",
              grouping_separator: el._get_attr_with_ns_raw("grouping-separator", nil) || ",",
              infinity:           el._get_attr_with_ns_raw("infinity", nil)           || "Infinity",
              minus_sign:         el._get_attr_with_ns_raw("minus-sign", nil)         || "-",
              nan:                el._get_attr_with_ns_raw("NaN", nil)                || "NaN",
              percent:            el._get_attr_with_ns_raw("percent", nil)            || "%",
              per_mille:          el._get_attr_with_ns_raw("per-mille", nil)          || "\u2030",
              zero_digit:         el._get_attr_with_ns_raw("zero-digit", nil)         || "0",
              digit:              el._get_attr_with_ns_raw("digit", nil)              || "#",
              pattern_separator:  el._get_attr_with_ns_raw("pattern-separator", nil)  || ";",
            )
            @decimal_formats[name] = df
          end

          def compile_exslt_function(el, ns_map, default_ns, excl_uris, ext_uris)
            name_str = el._get_attr_with_ns_raw("name", nil)
            raise RuntimeError, "func:function missing required 'name' attribute" unless name_str
            uri, loc = XSLT.resolve_qname(name_str, ns_map)
            raise RuntimeError, "func:function name must be in a non-null namespace" unless uri
            exp = XSLT.expanded_name(uri, loc)
            params, body = compile_template_children(el, ns_map, default_ns, excl_uris, ext_uris, xml_space_preserve?(el, false), allow_params: true)
            @exslt_functions[exp] = ExsltFunctionDef.new(exp, params, body, ns_map)
          end

          # --- Body & Instruction Compilation ---

          def compile_children(parent, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            _params, body = compile_template_children(parent, ns_map, default_ns, excl_uris, ext_uris, preserve_ws, allow_params: false)
            body
          end

          def compile_template_children(parent, ns_map, default_ns, excl_uris, ext_uris, preserve_ws, allow_params: false)
            params = []
            body = []
            seen_body = false

            c = parent._first_child
            while c
              nt = c._node_type
              if nt == XML::Node::TEXT_NODE || nt == XML::Node::CDATA_SECTION_NODE
                txt = c._content
                if txt && !txt.empty?
                  if preserve_ws || !XSLT.xml_whitespace?(txt)
                    seen_body = true
                    body << Instruction.new(INS_TEXT, txt, false)
                  end
                end
              elsif nt == XML::Node::ELEMENT_NODE
                c_ns = c._namespace ? c._namespace.href : nil
                c_ns_map, c_def = extend_ns_map(ns_map, default_ns, c)
                c_preserve = xml_space_preserve?(c, preserve_ws)

                if c_ns == XSLT_NS
                  lname = c._name
                  if lname == "param"
                    if allow_params && !seen_body
                      params << compile_var_or_param(c, true, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                    else
                      raise RuntimeError, "xsl:param is only allowed at the beginning of xsl:template or func:function"
                    end
                  elsif lname == "fallback"
                    # Ignored inside supported instructions
                  else
                    seen_body = true
                    inst = compile_xslt_instruction(c, lname, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                    body << inst if inst
                  end
                elsif c_ns == EXSLT_FUNC && c._name == "result"
                  seen_body = true
                  select_str = c._get_attr_with_ns_raw("select", nil)
                  select_ast = select_str ? compile_xpath(select_str, "func:result") : nil
                  children = select_ast ? nil : compile_children(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                  body << Instruction.new(INS_FUNC_RESULT, select_ast, children, nil, nil, c_ns_map)
                elsif c_ns && ext_uris[c_ns]
                  seen_body = true
                  body << compile_extension_element(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                else
                  seen_body = true
                  body << compile_literal_element(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                end
              end
              c = c._next_sibling
            end

            [params, body]
          end

          def compile_xslt_instruction(el, lname, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            case lname
            when "value-of"
              select_str = el._get_attr_with_ns_raw("select", nil)
              raise RuntimeError, "xsl:value-of missing required 'select' attribute" unless select_str
              ast = compile_xpath(select_str, "xsl:value-of")
              doe = el._get_attr_with_ns_raw("disable-output-escaping", nil) == "yes"
              Instruction.new(INS_VALUE_OF, ast, doe, nil, nil, ns_map)

            when "copy-of"
              select_str = el._get_attr_with_ns_raw("select", nil)
              raise RuntimeError, "xsl:copy-of missing required 'select' attribute" unless select_str
              ast = compile_xpath(select_str, "xsl:copy-of")
              Instruction.new(INS_COPY_OF, ast, nil, nil, nil, ns_map)

            when "text"
              doe = el._get_attr_with_ns_raw("disable-output-escaping", nil) == "yes"
              buf = +""
              c = el._first_child
              while c
                nt = c._node_type
                if nt == XML::Node::TEXT_NODE || nt == XML::Node::CDATA_SECTION_NODE
                  buf << c._content if c._content
                elsif nt == XML::Node::ELEMENT_NODE
                  raise RuntimeError, "xsl:text may not contain child elements"
                end
                c = c._next_sibling
              end
              buf.empty? ? nil : Instruction.new(INS_TEXT, buf, doe)

            when "apply-templates"
              select_str = el._get_attr_with_ns_raw("select", nil)
              select_ast = select_str ? compile_xpath(select_str, "xsl:apply-templates") : nil
              mode_str = el._get_attr_with_ns_raw("mode", nil)
              mode = mode_str ? XSLT.expanded_name(*XSLT.resolve_qname(mode_str, ns_map)) : nil
              sorts = []
              with_params = []
              c = el._first_child
              while c
                if c._node_type == XML::Node::ELEMENT_NODE
                  c_ns = c._namespace ? c._namespace.href : nil
                  c_ns_map, c_def = extend_ns_map(ns_map, default_ns, c)
                  if c_ns == XSLT_NS && c._name == "sort"
                    sorts << compile_sort(c, c_ns_map)
                  elsif c_ns == XSLT_NS && c._name == "with-param"
                    with_params << compile_with_param(c, c_ns_map, c_def, excl_uris, ext_uris, preserve_ws)
                  else
                    raise RuntimeError, "Unexpected child '#{c._name}' inside xsl:apply-templates"
                  end
                end
                c = c._next_sibling
              end
              Instruction.new(INS_APPLY_TEMPLATES, select_ast, mode, sorts.empty? ? nil : sorts, with_params.empty? ? nil : with_params, ns_map)

            when "apply-imports"
              Instruction.new(INS_APPLY_IMPORTS, nil, nil, nil, nil, ns_map)

            when "call-template"
              name_str = el._get_attr_with_ns_raw("name", nil)
              raise RuntimeError, "xsl:call-template missing required 'name' attribute" unless name_str
              name = XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map))
              with_params = []
              c = el._first_child
              while c
                if c._node_type == XML::Node::ELEMENT_NODE
                  c_ns = c._namespace ? c._namespace.href : nil
                  unless c_ns == XSLT_NS && c._name == "with-param"
                    raise RuntimeError, "xsl:call-template may only contain xsl:with-param"
                  end
                  c_ns_map, c_def = extend_ns_map(ns_map, default_ns, c)
                  with_params << compile_with_param(c, c_ns_map, c_def, excl_uris, ext_uris, preserve_ws)
                end
                c = c._next_sibling
              end
              Instruction.new(INS_CALL_TEMPLATE, name, with_params.empty? ? nil : with_params, nil, nil, ns_map)

            when "for-each"
              select_str = el._get_attr_with_ns_raw("select", nil)
              raise RuntimeError, "xsl:for-each missing required 'select' attribute" unless select_str
              select_ast = compile_xpath(select_str, "xsl:for-each")
              sorts = []
              body = []
              seen_body = false
              c = el._first_child
              while c
                nt = c._node_type
                if nt == XML::Node::ELEMENT_NODE && c._namespace && c._namespace.href == XSLT_NS && c._name == "sort"
                  raise RuntimeError, "xsl:sort must precede other content in xsl:for-each" if seen_body
                  c_ns_map, _ = extend_ns_map(ns_map, default_ns, c)
                  sorts << compile_sort(c, c_ns_map)
                elsif nt == XML::Node::TEXT_NODE || nt == XML::Node::CDATA_SECTION_NODE
                  txt = c._content
                  if txt && !txt.empty? && (preserve_ws || !XSLT.xml_whitespace?(txt))
                    seen_body = true
                    body << Instruction.new(INS_TEXT, txt, false)
                  end
                elsif nt == XML::Node::ELEMENT_NODE
                  seen_body = true
                  c_ns = c._namespace ? c._namespace.href : nil
                  c_ns_map, c_def = extend_ns_map(ns_map, default_ns, c)
                  c_preserve = xml_space_preserve?(c, preserve_ws)
                  if c_ns == XSLT_NS
                    if c._name != "fallback"
                      inst = compile_xslt_instruction(c, c._name, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                      body << inst if inst
                    end
                  elsif c_ns == EXSLT_FUNC && c._name == "result"
                    s_str = c._get_attr_with_ns_raw("select", nil)
                    s_ast = s_str ? compile_xpath(s_str, "func:result") : nil
                    ch = s_ast ? nil : compile_children(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                    body << Instruction.new(INS_FUNC_RESULT, s_ast, ch, nil, nil, c_ns_map)
                  elsif c_ns && ext_uris[c_ns]
                    body << compile_extension_element(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                  else
                    body << compile_literal_element(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                  end
                end
                c = c._next_sibling
              end
              Instruction.new(INS_FOR_EACH, select_ast, sorts.empty? ? nil : sorts, body, nil, ns_map)

            when "if"
              test_str = el._get_attr_with_ns_raw("test", nil)
              raise RuntimeError, "xsl:if missing required 'test' attribute" unless test_str
              test_ast = compile_xpath(test_str, "xsl:if")
              body = compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
              Instruction.new(INS_IF, test_ast, body, nil, nil, ns_map)

            when "choose"
              whens = []
              otherwise = nil
              c = el._first_child
              while c
                if c._node_type == XML::Node::ELEMENT_NODE
                  c_ns = c._namespace ? c._namespace.href : nil
                  c_ns_map, c_def = extend_ns_map(ns_map, default_ns, c)
                  c_preserve = xml_space_preserve?(c, preserve_ws)
                  if c_ns == XSLT_NS && c._name == "when"
                    raise RuntimeError, "xsl:when cannot follow xsl:otherwise" if otherwise
                    t_str = c._get_attr_with_ns_raw("test", nil)
                    raise RuntimeError, "xsl:when missing required 'test' attribute" unless t_str
                    t_ast = compile_xpath(t_str, "xsl:when")
                    ch = compile_children(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                    whens << [t_ast, ch, c_ns_map]
                  elsif c_ns == XSLT_NS && c._name == "otherwise"
                    raise RuntimeError, "xsl:choose may have at most one xsl:otherwise" if otherwise
                    otherwise = compile_children(c, c_ns_map, c_def, excl_uris, ext_uris, c_preserve)
                  else
                    raise RuntimeError, "Unexpected element '#{c._name}' inside xsl:choose"
                  end
                end
                c = c._next_sibling
              end
              raise RuntimeError, "xsl:choose must contain at least one xsl:when" if whens.empty?
              Instruction.new(INS_CHOOSE, whens, otherwise, nil, nil, ns_map)

            when "variable"
              compile_var_or_param(el, false, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)

            when "copy"
              uses = parse_use_attr_sets(el._get_attr_with_ns_raw("use-attribute-sets", nil), ns_map)
              body = compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
              Instruction.new(INS_COPY, uses, body, nil, nil, ns_map)

            when "element"
              name_str = el._get_attr_with_ns_raw("name", nil)
              raise RuntimeError, "xsl:element missing required 'name' attribute" unless name_str
              name_avt = compile_avt(name_str, ns_map)
              ns_str = el._get_attr_with_ns_raw("namespace", nil)
              ns_avt = ns_str ? compile_avt(ns_str, ns_map) : nil
              uses = parse_use_attr_sets(el._get_attr_with_ns_raw("use-attribute-sets", nil), ns_map)
              body = compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
              # Store default_ns in d so unprefixed xsl:element without namespace attr resolves default ns
              Instruction.new(INS_ELEMENT, name_avt, ns_avt, [uses, body], default_ns, ns_map)

            when "attribute"
              compile_attribute_inst(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)

            when "comment"
              body = compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
              Instruction.new(INS_COMMENT, body, nil, nil, nil, ns_map)

            when "processing-instruction"
              name_str = el._get_attr_with_ns_raw("name", nil)
              raise RuntimeError, "xsl:processing-instruction missing required 'name' attribute" unless name_str
              name_avt = compile_avt(name_str, ns_map)
              body = compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
              Instruction.new(INS_PI, name_avt, body, nil, nil, ns_map)

            when "number"
              level = el._get_attr_with_ns_raw("level", nil) || "single"
              count_str = el._get_attr_with_ns_raw("count", nil)
              from_str  = el._get_attr_with_ns_raw("from", nil)
              val_str   = el._get_attr_with_ns_raw("value", nil)
              count_pat = count_str ? Pattern.parse(count_str, ns_map) : nil
              from_pat  = from_str  ? Pattern.parse(from_str, ns_map)  : nil
              val_ast   = val_str   ? compile_xpath(val_str, "xsl:number") : nil
              fmt_avt   = compile_avt(el._get_attr_with_ns_raw("format", nil) || "1", ns_map)
              lang_avt  = (s = el._get_attr_with_ns_raw("lang", nil)) ? compile_avt(s, ns_map) : nil
              lv_avt    = (s = el._get_attr_with_ns_raw("letter-value", nil)) ? compile_avt(s, ns_map) : nil
              gsep_avt  = (s = el._get_attr_with_ns_raw("grouping-separator", nil)) ? compile_avt(s, ns_map) : nil
              gsiz_avt  = (s = el._get_attr_with_ns_raw("grouping-size", nil)) ? compile_avt(s, ns_map) : nil
              spec = NumberSpec.new(level, count_pat, from_pat, val_ast, fmt_avt, lang_avt, lv_avt, gsep_avt, gsiz_avt)
              Instruction.new(INS_NUMBER, spec, nil, nil, nil, ns_map)

            when "message"
              terminate = el._get_attr_with_ns_raw("terminate", nil) == "yes"
              body = compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
              Instruction.new(INS_MESSAGE, terminate, body, nil, nil, ns_map)

            else
              raise RuntimeError, "Unknown XSLT instruction: xsl:#{lname}"
            end
          end

          def compile_attribute_inst(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            name_str = el._get_attr_with_ns_raw("name", nil)
            raise RuntimeError, "xsl:attribute missing required 'name' attribute" unless name_str
            name_avt = compile_avt(name_str, ns_map)
            ns_str = el._get_attr_with_ns_raw("namespace", nil)
            ns_avt = ns_str ? compile_avt(ns_str, ns_map) : nil
            body = compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            Instruction.new(INS_ATTRIBUTE, name_avt, ns_avt, body, nil, ns_map)
          end

          def compile_var_or_param(el, is_param, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            name_str = el._get_attr_with_ns_raw("name", nil)
            raise RuntimeError, "xsl:#{el._name} missing required 'name' attribute" unless name_str
            name = XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map))
            select_str = el._get_attr_with_ns_raw("select", nil)
            select_ast = select_str ? compile_xpath(select_str, "xsl:#{el._name}") : nil
            children = select_ast ? nil : compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            Instruction.new(is_param ? INS_PARAM : INS_VARIABLE, name, select_ast, children, nil, ns_map)
          end

          def compile_sort(el, ns_map)
            select_str = el._get_attr_with_ns_raw("select", nil) || "."
            select_ast = compile_xpath(select_str, "xsl:sort")
            dt   = compile_avt(el._get_attr_with_ns_raw("data-type", nil) || "text", ns_map)
            ord  = compile_avt(el._get_attr_with_ns_raw("order", nil) || "ascending", ns_map)
            co   = (s = el._get_attr_with_ns_raw("case-order", nil)) ? compile_avt(s, ns_map) : nil
            lang = (s = el._get_attr_with_ns_raw("lang", nil)) ? compile_avt(s, ns_map) : nil
            SortSpec.new(select_ast, dt, ord, co, lang, ns_map)
          end

          def compile_with_param(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            name_str = el._get_attr_with_ns_raw("name", nil)
            raise RuntimeError, "xsl:with-param missing required 'name' attribute" unless name_str
            name = XSLT.expanded_name(*XSLT.resolve_qname(name_str, ns_map))
            select_str = el._get_attr_with_ns_raw("select", nil)
            select_ast = select_str ? compile_xpath(select_str, "xsl:with-param") : nil
            children = select_ast ? nil : compile_children(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            WithParam.new(name, select_ast, children, ns_map)
          end

          def compile_extension_element(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            fallbacks = []
            c = el._first_child
            while c
              if c._node_type == XML::Node::ELEMENT_NODE && c._namespace && c._namespace.href == XSLT_NS && c._name == "fallback"
                c_ns_map, c_def = extend_ns_map(ns_map, default_ns, c)
                fallbacks.concat(compile_children(c, c_ns_map, c_def, excl_uris, ext_uris, xml_space_preserve?(c, preserve_ws)))
              end
              c = c._next_sibling
            end
            Instruction.new(INS_EXTENSION_ELEM, el.name, fallbacks, nil, nil, ns_map)
          end

          def compile_literal_element(el, ns_map, default_ns, excl_uris, ext_uris, preserve_ws)
            # Check local xsl:exclude-result-prefixes / xsl:extension-element-prefixes
            local_excl = excl_uris
            local_ext = ext_uris
            if (ex = el._get_attr_with_ns_raw("exclude-result-prefixes", XSLT_NS))
              local_excl = excl_uris.dup
              add_prefix_list(local_excl, ex, ns_map, default_ns)
            end
            if (et = el._get_attr_with_ns_raw("extension-element-prefixes", XSLT_NS))
              local_ext = ext_uris.dup
              local_excl = local_excl.dup if local_excl.equal?(excl_uris)
              add_prefix_list(local_ext, et, ns_map, default_ns)
              add_prefix_list(local_excl, et, ns_map, default_ns)
            end

            # Element name & namespace (applying xsl:namespace-alias!)
            el_ns_obj = el._namespace
            el_prefix = el_ns_obj ? el_ns_obj.prefix : nil
            el_uri    = el_ns_obj ? el_ns_obj.href   : nil
            if (aliased = @alias_map[el_uri])
              el_prefix = aliased[0]
              el_uri    = aliased[1]
            end

            # Namespace nodes to copy onto result element: all in-scope non-excluded namespaces
            ns_defs = []
            if default_ns && !default_ns.empty? && !local_excl[default_ns]
              if (aliased = @alias_map[default_ns])
                ns_defs << [aliased[0], aliased[1]] if aliased[1]
              else
                ns_defs << [nil, default_ns]
              end
            end
            ns_map.each do |pref, uri|
              next if pref == "xml" || local_excl[uri]
              if (aliased = @alias_map[uri])
                ns_defs << [aliased[0], aliased[1]] if aliased[1]
              else
                ns_defs << [pref, uri]
              end
            end

            # Attributes (skipping xsl:* attributes, compiling others as AVTs)
            use_attr_sets = nil
            compiled_attrs = []
            if (raw_attrs = el._attrs)
              i = 0
              alen = raw_attrs.length
              while i < alen
                aname = raw_attrs[i]
                aval  = raw_attrs[i + 1]
                ans   = raw_attrs[i + 2]
                auri  = ans ? ans.href : nil
                apref = ans ? ans.prefix : nil
                if auri == XSLT_NS
                  if aname == "use-attribute-sets"
                    use_attr_sets = parse_use_attr_sets(aval, ns_map)
                  end
                  # Other xsl:* attributes on LREs (exclude-result-prefixes, extension-element-prefixes, version) are consumed
                else
                  if auri && (aliased = @alias_map[auri])
                    apref = aliased[0]
                    auri  = aliased[1]
                  end
                  compiled_attrs << [aname, apref, auri, compile_avt(aval, ns_map)]
                end
                i += 4
              end
            end

            children = compile_children(el, ns_map, default_ns, local_excl, local_ext, preserve_ws)
            info = LiteralElemInfo.new(el._name, el_prefix, el_uri, ns_defs, compiled_attrs, use_attr_sets)
            Instruction.new(INS_LITERAL_ELEM, info, children, nil, nil, ns_map)
          end

          # --- Helpers ---

          def compile_xpath(str, element_name)
            XPathParser.parse(str)
          rescue XML::XPath::SyntaxError => e
            raise RuntimeError, "compilation error: element #{element_name}\n#{element_name} : could not compile expression '#{str}': #{e.message}"
          end

          # W3C XSLT 1.0 Section 7.6.2 Attribute Value Templates
          def compile_avt(str, ns_map)
            return str unless str.byteindex("{") || str.byteindex("}")

            parts = []
            len = str.bytesize
            pos = 0
            lit_buf = +""

            while pos < len
              b = str.getbyte(pos)
              if b == 123 # '{'
                if pos + 1 < len && str.getbyte(pos + 1) == 123 # '{{'
                  lit_buf << "{"
                  pos += 2
                else
                  unless lit_buf.empty?
                    parts << lit_buf
                    lit_buf = +""
                  end
                  # Scan XPath expression up to matching '}' (respecting quotes)
                  p = pos + 1
                  in_quote = 0
                  found_close = nil
                  while p < len
                    ch = str.getbyte(p)
                    if in_quote != 0
                      in_quote = 0 if ch == in_quote
                    elsif ch == 34 || ch == 39
                      in_quote = ch
                    elsif ch == 125 # '}'
                      found_close = p
                      break
                    end
                    p += 1
                  end
                  raise RuntimeError, "Unmatched '{' in attribute value template '#{str}'" unless found_close
                  expr_str = str.byteslice(pos + 1, found_close - pos - 1)
                  parts << compile_xpath(expr_str, "AVT")
                  pos = found_close + 1
                end
              elsif b == 125 # '}'
                if pos + 1 < len && str.getbyte(pos + 1) == 125 # '}}'
                  lit_buf << "}"
                  pos += 2
                else
                  raise RuntimeError, "Unmatched '}' in attribute value template '#{str}'"
                end
              else
                # Bulk copy up to next '{' or '}'
                next_l = str.byteindex("{", pos)
                next_r = str.byteindex("}", pos)
                stop = if next_l && next_r
                  next_l < next_r ? next_l : next_r
                else
                  next_l || next_r || len
                end
                lit_buf << str.byteslice(pos, stop - pos)
                pos = stop
              end
            end

            parts << lit_buf unless lit_buf.empty?
            if parts.length == 1 && parts[0].is_a?(String)
              parts[0]
            else
              Avt.new(parts, ns_map)
            end
          end

          def extend_ns_map(parent_map, parent_default, el)
            defs = el._ns_defs
            return [parent_map, parent_default] if defs.nil? || defs.empty?

            new_map = nil
            new_def = parent_default
            i = 0
            len = defs.length
            while i < len
              d = defs[i]
              if d.prefix.nil? || d.prefix.empty?
                new_def = (d.href && !d.href.empty?) ? d.href : nil
              else
                new_map ||= parent_map.dup
                new_map[d.prefix] = d.href
              end
              i += 1
            end
            [(new_map ? new_map.freeze : parent_map), new_def]
          end

          def add_prefix_list(uri_set, list_str, ns_map, default_ns)
            return unless list_str
            list_str.split.each do |pref|
              if pref == "#default"
                uri_set[default_ns] = true if default_ns
              else
                uri = ns_map[pref]
                raise RuntimeError, "Undeclared namespace prefix '#{pref}' in prefix list" unless uri
                uri_set[uri] = true
              end
            end
          end

          def parse_use_attr_sets(str, ns_map)
            return nil unless str
            list = str.split
            return nil if list.empty?
            list.map { |qn| XSLT.expanded_name(*XSLT.resolve_qname(qn, ns_map)) }
          end

          def xml_space_preserve?(el, inherited)
            val = el._get_attr_with_ns_raw("space", XML_NS)
            if val == "preserve"
              true
            elsif val == "default"
              false
            else
              inherited
            end
          end
        end
      end
    end
  end
end
