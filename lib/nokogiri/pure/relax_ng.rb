# frozen_string_literal: true

require_relative "xsd_datatypes"

module Nokogiri
  module Pure
    # Pure-Ruby RELAX NG (ISO/IEC 19757-2 XML syntax) compiler and Brzozowski
    # derivative validator (James Clark's algorithm).
    # Shape-stable, integer-tagged pattern nodes for ZJIT speed, zero DOM mutation,
    # and re-entrant per-call validation.
    module RelaxNG
      RNG_NS           = XsdDatatypes::RELAXNG_NS
      XSD_DATATYPES_NS = XsdDatatypes::XSD_DATATYPES_NS
      XML_NS           = XsdDatatypes::XML_NS

      XML_FROM_RELAXNGP = 18
      XML_FROM_RELAXNGV = 19
      ERR_LEVEL_ERROR   = 2
      ERR_LEVEL_FATAL   = 3

      # Pattern integer kind tags (monomorphic dispatch for ZJIT)
      P_NOT_ALLOWED = 0
      P_EMPTY       = 1
      P_TEXT        = 2
      P_CHOICE      = 3
      P_GROUP       = 4
      P_INTERLEAVE  = 5
      P_ONE_OR_MORE = 6
      P_ELEMENT     = 7
      P_ATTRIBUTE   = 8
      P_DATA        = 9
      P_VALUE       = 10
      P_LIST        = 11
      P_AFTER       = 12
      P_REF         = 13

      # Name class integer kind tags
      NC_NAME    = 1
      NC_ANY     = 2
      NC_NS      = 3
      NC_CHOICE  = 4

      class NameClass
        attr_reader :kind, :ns, :local, :a, :b

        def initialize(kind, ns, local, a, b)
          @kind  = kind
          @ns    = ns || ""
          @local = local
          @a     = a # except NameClass for ANY/NS, or left NameClass for CHOICE
          @b     = b # right NameClass for CHOICE
        end

        def matches?(ns, local)
          case @kind
          when NC_NAME
            @local == local && @ns == ns
          when NC_ANY
            @a.nil? || !@a.matches?(ns, local)
          when NC_NS
            @ns == ns && (@a.nil? || !@a.matches?(ns, local))
          when NC_CHOICE
            @a.matches?(ns, local) || @b.matches?(ns, local)
          else
            false
          end
        end

        def describe
          case @kind
          when NC_NAME
            @ns.empty? ? @local : "{#{@ns}}#{@local}"
          when NC_ANY
            "*"
          when NC_NS
            "{#{@ns}}*"
          when NC_CHOICE
            "#{@a.describe}|#{@b.describe}"
          else
            "?"
          end
        end
      end

      # Unified shape-stable Pattern class (all ivars initialized in deterministic order)
      class Pattern
        attr_reader :kind, :p1, :p2, :nc, :data_lib, :data_type, :data_val, :data_facets, :ns_map, :name
        attr_accessor :nullable, :target, :id

        def initialize(kind, p1 = nil, p2 = nil, nc = nil,
                       data_lib = nil, data_type = nil, data_val = nil,
                       data_facets = nil, ns_map = nil, name = nil, nullable = false)
          @kind        = kind
          @p1          = p1
          @p2          = p2
          @nc          = nc
          @data_lib    = data_lib
          @data_type   = data_type
          @data_val    = data_val
          @data_facets = data_facets
          @ns_map      = ns_map
          @name        = name
          @nullable    = nullable
          @target      = nil
          @id          = 0
        end
      end

      # Canonical singleton patterns (non-zero IDs so assign_id never mutates them)
      NOT_ALLOWED = Pattern.new(P_NOT_ALLOWED, nil, nil, nil, nil, nil, nil, nil, nil, nil, false)
      NOT_ALLOWED.id = 3
      NOT_ALLOWED.freeze
      EMPTY       = Pattern.new(P_EMPTY, nil, nil, nil, nil, nil, nil, nil, nil, nil, true)
      EMPTY.id = 1
      EMPTY.freeze
      TEXT        = Pattern.new(P_TEXT, nil, nil, nil, nil, nil, nil, nil, nil, nil, true)
      TEXT.id = 2
      TEXT.freeze

      # Smart pattern constructors (algebraic simplification)
      module Builders
        def make_choice(p1, p2)
          return p2 if p1.equal?(NOT_ALLOWED)
          return p1 if p2.equal?(NOT_ALLOWED)
          return p1 if p1.equal?(p2)
          return p1 if same_pattern?(p1, p2)

          Pattern.new(P_CHOICE, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable || p2.nullable)
        end

        def same_pattern?(a, b)
          return true if a.equal?(b)
          return false unless a.kind == b.kind

          case a.kind
          when P_EMPTY, P_TEXT, P_NOT_ALLOWED
            true
          when P_CHOICE, P_GROUP, P_INTERLEAVE, P_AFTER
            a.p1.equal?(b.p1) && a.p2.equal?(b.p2)
          when P_ONE_OR_MORE
            a.p1.equal?(b.p1)
          else
            false
          end
        end

        def make_group(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)
          return p2 if p1.equal?(EMPTY)
          return p1 if p2.equal?(EMPTY)

          Pattern.new(P_GROUP, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable && p2.nullable)
        end

        def make_interleave(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)
          return p2 if p1.equal?(EMPTY)
          return p1 if p2.equal?(EMPTY)

          Pattern.new(P_INTERLEAVE, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable && p2.nullable)
        end

        def make_one_or_more(p1)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED)
          return EMPTY if p1.equal?(EMPTY)

          Pattern.new(P_ONE_OR_MORE, p1, nil, nil, nil, nil, nil, nil, nil, nil, p1.nullable)
        end

        def make_after(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)

          Pattern.new(P_AFTER, p1, p2, nil, nil, nil, nil, nil, nil, nil, false)
        end
      end

      class CompiledRelaxNG
        MAX_CACHE_SIZE = 4096

        attr_reader :start, :errors, :open_cache, :close_cache, :end_cache

        def initialize(start, errors)
          @start       = start
          @errors      = errors
          @next_id     = 10
          @open_cache  = {}
          @close_cache = {}
          @end_cache   = {}
          assign_id(@start)
        end

        def assign_id(pat)
          return pat.id if pat.id != 0

          id = @next_id
          @next_id += 1
          pat.id = id
          id
        end

        def validate_document(doc)
          Validator.new(self, doc).validate
        end

        def validate_file(filename)
          doc = Nokogiri::XML::Document.parse(File.read(filename), filename)
          if !doc.errors.empty? || doc.root.nil?
            msg = doc.errors.first ? doc.errors.first.message : "The document has no document element."
            return [Nokogiri::XML::SyntaxError.new(
              msg,
              domain: XML_FROM_RELAXNGV,
              code: 22,
              level: ERR_LEVEL_ERROR,
              file: filename,
              line: doc.errors.first ? doc.errors.first.line : -1,
              column: 0,
              path: nil,
            )]
          end
          Validator.new(self, doc).validate
        rescue SystemCallError => e
          [Nokogiri::XML::SyntaxError.new(e.message, domain: XML_FROM_RELAXNGV, level: ERR_LEVEL_ERROR, file: filename, line: 0, column: 0, path: nil)]
        end
      end

      # Lexical grammar scope for <grammar>, <start>, <define>, <ref>, <parentRef>
      class GrammarScope
        attr_reader :parent, :defs, :refs
        attr_accessor :start_entries

        def initialize(parent = nil)
          @parent        = parent
          @start_entries = [] # Array of [pattern, combine_str]
          @defs          = {} # name => Array of [pattern, combine_str]
          @refs          = {} # name => Pattern(P_REF)
        end

        def ref_for(name)
          @refs[name] ||= Pattern.new(P_REF, nil, nil, nil, nil, nil, nil, nil, nil, name, false)
        end
      end

      # --- RELAX NG XML Syntax Compiler ---

      class Compiler
        include Builders

        def self.compile(doc, parse_options)
          new(doc, parse_options).compile
        end

        def initialize(doc, parse_options)
          @doc           = doc
          @parse_options = parse_options.to_i
          @errors        = []
          @all_refs      = []
          @all_patterns  = []
          @include_stack = {}
        end

        def compile
          if @doc.errors && !@doc.errors.empty?
            err = Nokogiri::XML::SyntaxError.aggregate(@doc.errors)
            raise err if err
          end

          root = @doc.root
          if root.nil?
            raise syntax_error("The RELAX NG schema document has no root element.", 0)
          end

          unless rng_elem?(root)
            raise syntax_error("The root element '#{root._name}' is not in the RELAX NG namespace.", root._line)
          end

          start_pat = compile_pattern(root, "", "", nil, @doc.url)
          resolve_refs!
          compute_nullable_fixpoint!
          CompiledRelaxNG.new(start_pat, @errors)
        end

        private

        def syntax_error(msg, line)
          Nokogiri::XML::SyntaxError.new(
            msg,
            domain: XML_FROM_RELAXNGP,
            level: ERR_LEVEL_FATAL,
            file: @doc.url,
            line: line || 0,
            column: 0,
          )
        end

        def rng_elem?(node, local_name = nil)
          return false unless node._node_type == Nokogiri::XML::Node::ELEMENT_NODE

          ns = node._namespace
          return false unless ns && ns.href == RNG_NS

          local_name.nil? || node._name == local_name
        end

        def rng_children(elem)
          out = []
          c = elem._first_child
          while c
            out << c if rng_elem?(c)
            c = c._next_sibling
          end
          out
        end

        def attr_val(elem, name)
          attrs = elem._attrs
          return nil unless attrs

          i = 0
          len = attrs.length
          while i < len
            if attrs[i] == name && attrs[i + 2].nil?
              return attrs[i + 1]
            end
            i += 4
          end
          nil
        end

        def effective_ns(elem, inherited_ns)
          ns_attr = attr_val(elem, "ns")
          ns_attr.nil? ? inherited_ns : ns_attr
        end

        def effective_dtlib(elem, inherited_dtlib)
          dt_attr = attr_val(elem, "datatypeLibrary")
          dt_attr.nil? ? inherited_dtlib : dt_attr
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

        def track(pat)
          @all_patterns << pat
          pat
        end

        def compile_pattern(elem, ns, dtlib, scope, base_uri)
          ns    = effective_ns(elem, ns)
          dtlib = effective_dtlib(elem, dtlib)

          case elem._name
          when "element"
            compile_element(elem, ns, dtlib, scope, base_uri)
          when "attribute"
            compile_attribute(elem, ns, dtlib, scope, base_uri)
          when "group"
            compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
          when "interleave"
            compile_interleave_children(rng_children(elem), ns, dtlib, scope, base_uri)
          when "choice"
            compile_choice_children(rng_children(elem), ns, dtlib, scope, base_uri)
          when "optional"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_choice(inner, EMPTY))
          when "zeroOrMore"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_choice(track(make_one_or_more(inner)), EMPTY))
          when "oneOrMore"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_one_or_more(inner))
          when "mixed"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_interleave(inner, TEXT))
          when "list"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(Pattern.new(P_LIST, inner))
          when "empty"
            EMPTY
          when "text"
            TEXT
          when "notAllowed"
            NOT_ALLOWED
          when "value"
            type_attr = attr_val(elem, "type")
            if type_attr
              v_lib  = dtlib
              v_type = type_attr.strip
            else
              v_lib  = ""
              v_type = "token"
            end
            track(Pattern.new(P_VALUE, nil, nil, nil, v_lib, v_type, elem.content, nil, collect_ns_map(elem)))
          when "data"
            compile_data(elem, ns, dtlib, scope, base_uri)
          when "grammar"
            compile_grammar(elem, ns, dtlib, scope, base_uri)
          when "ref"
            rname = attr_val(elem, "name")&.strip
            raise syntax_error("<ref> outside <grammar> or missing name", elem._line) unless scope && rname

            ref = scope.ref_for(rname)
            @all_refs << [ref, scope, rname, elem._line]
            ref
          when "parentRef"
            rname = attr_val(elem, "name")&.strip
            raise syntax_error("<parentRef> without parent <grammar> or missing name", elem._line) unless scope && scope.parent && rname

            ref = scope.parent.ref_for(rname)
            @all_refs << [ref, scope.parent, rname, elem._line]
            ref
          when "externalRef"
            compile_external_ref(elem, ns, dtlib, scope, base_uri)
          else
            raise syntax_error("Unexpected RELAX NG element '#{elem._name}'", elem._line)
          end
        end

        def resolve_qname_nc(elem, raw_name, default_ns)
          str = raw_name.strip
          if (colon = str.byteindex(":"))
            prefix = str.byteslice(0, colon)
            local  = str.byteslice(colon + 1, str.bytesize - colon - 1)
            uri = prefix == "xml" ? XML_NS : lookup_ns_prefix(elem, prefix)
            raise syntax_error("Undeclared namespace prefix '#{prefix}' in '#{str}'", elem._line) unless uri

            NameClass.new(NC_NAME, uri, local, nil, nil)
          else
            NameClass.new(NC_NAME, default_ns, str, nil, nil)
          end
        end

        def lookup_ns_prefix(elem, prefix)
          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                return ns.href if ns.prefix == prefix

                i += 1
              end
            end
            cur = cur._parent
          end
          nil
        end

        def compile_element(elem, ns, dtlib, scope, base_uri)
          name_attr = attr_val(elem, "name")
          children = rng_children(elem)

          if name_attr
            nc = resolve_qname_nc(elem, name_attr, ns)
            body_children = children
          else
            raise syntax_error("<element> missing name attribute or name class child", elem._line) if children.empty?

            nc = compile_name_class(children[0], ns)
            body_children = children[1..]
          end

          raise syntax_error("<element> must have a content pattern", elem._line) if body_children.empty?

          body = compile_group_children(body_children, ns, dtlib, scope, base_uri)
          track(Pattern.new(P_ELEMENT, body, nil, nc))
        end

        def compile_attribute(elem, ns, dtlib, scope, base_uri)
          # Per RELAX NG 4.8: shorthand <attribute name="..."> uses explicit ns attr if present,
          # otherwise "" (NOT inherited ns). Explicit child name classes inherit ns normally.
          explicit_ns = attr_val(elem, "ns")
          attr_ns = explicit_ns.nil? ? "" : explicit_ns
          name_attr = attr_val(elem, "name")
          children = rng_children(elem)

          if name_attr
            nc = resolve_qname_nc(elem, name_attr, attr_ns)
            body_children = children
          else
            raise syntax_error("<attribute> missing name attribute or name class child", elem._line) if children.empty?

            nc = compile_name_class(children[0], ns)
            body_children = children[1..]
          end

          body = body_children.empty? ? TEXT : compile_group_children(body_children, ns, dtlib, scope, base_uri)
          track(Pattern.new(P_ATTRIBUTE, body, nil, nc))
        end

        def compile_name_class(elem, inherited_ns)
          ns = effective_ns(elem, inherited_ns)
          case elem._name
          when "name"
            resolve_qname_nc(elem, elem.content, ns)
          when "anyName"
            exc = compile_name_class_except(elem, ns)
            NameClass.new(NC_ANY, "", nil, exc, nil)
          when "nsName"
            exc = compile_name_class_except(elem, ns)
            NameClass.new(NC_NS, ns, nil, exc, nil)
          when "choice"
            children = rng_children(elem)
            raise syntax_error("Empty <choice> in name class", elem._line) if children.empty?

            acc = compile_name_class(children[0], ns)
            i = 1
            while i < children.length
              acc = NameClass.new(NC_CHOICE, "", nil, acc, compile_name_class(children[i], ns))
              i += 1
            end
            acc
          else
            raise syntax_error("Invalid name class element '#{elem._name}'", elem._line)
          end
        end

        def compile_name_class_except(elem, ns)
          children = rng_children(elem)
          return nil if children.empty?

          exc_elem = children.find { |c| c._name == "except" }
          return nil unless exc_elem

          exc_ns = effective_ns(exc_elem, ns)
          ec = rng_children(exc_elem)
          return nil if ec.empty?

          acc = compile_name_class(ec[0], exc_ns)
          i = 1
          while i < ec.length
            acc = NameClass.new(NC_CHOICE, "", nil, acc, compile_name_class(ec[i], exc_ns))
            i += 1
          end
          acc
        end

        def compile_data(elem, ns, dtlib, scope, base_uri)
          dtype = attr_val(elem, "type")&.strip
          raise syntax_error("<data> missing type attribute", elem._line) unless dtype

          facets = {}
          patterns = []
          except_pat = nil

          rng_children(elem).each do |ch|
            case ch._name
            when "param"
              pname = attr_val(ch, "name")&.strip
              pval  = ch.content
              next unless pname

              case pname
              when "pattern"
                patterns << XsdDatatypes.compile_xsd_regex(pval)
              when "minLength", "maxLength", "length", "totalDigits", "fractionDigits"
                facets[pname.to_sym] = pval.strip.to_i
              when "minInclusive", "maxInclusive", "minExclusive", "maxExclusive"
                facets[pname.to_sym] = pval.strip
              when "whiteSpace"
                facets[:whiteSpace] = pval.strip
              end
            when "except"
              ec = rng_children(ch)
              except_pat = compile_choice_children(ec, ns, dtlib, scope, base_uri) unless ec.empty?
            end
          end

          facets[:patterns] = patterns unless patterns.empty?
          track(Pattern.new(P_DATA, except_pat, nil, nil, dtlib, dtype, nil, facets, collect_ns_map(elem)))
        end

        def compile_grammar(elem, ns, dtlib, parent_scope, base_uri)
          scope = GrammarScope.new(parent_scope)
          load_grammar_content(elem, ns, dtlib, scope, base_uri, nil, nil)

          if scope.start_entries.empty?
            raise syntax_error("<grammar> has no <start> element", elem._line)
          end

          combine_entries(scope.start_entries, elem._line)
        end

        def load_grammar_content(container, ns, dtlib, scope, base_uri, skip_start, skip_defs)
          rng_children(container).each do |ch|
            ch_ns    = effective_ns(ch, ns)
            ch_dtlib = effective_dtlib(ch, dtlib)
            case ch._name
            when "start"
              next if skip_start

              comb = attr_val(ch, "combine")&.strip
              pat = compile_group_children(rng_children(ch), ch_ns, ch_dtlib, scope, base_uri)
              scope.start_entries << [pat, comb]
            when "define"
              dname = attr_val(ch, "name")&.strip
              raise syntax_error("<define> missing name attribute", ch._line) unless dname
              next if skip_defs && skip_defs[dname]

              comb = attr_val(ch, "combine")&.strip
              pat = compile_group_children(rng_children(ch), ch_ns, ch_dtlib, scope, base_uri)
              (scope.defs[dname] ||= []) << [pat, comb]
            when "div"
              load_grammar_content(ch, ch_ns, ch_dtlib, scope, base_uri, skip_start, skip_defs)
            when "include"
              handle_include(ch, ch_ns, ch_dtlib, scope, base_uri)
            else
              raise syntax_error("Unexpected element '#{ch._name}' in <grammar>", ch._line)
            end
          end
        end

        def handle_include(elem, ns, dtlib, scope, base_uri)
          href = attr_val(elem, "href")&.strip
          raise syntax_error("<include> missing href attribute", elem._line) unless href

          # Collect overrides defined inside <include>
          overridden_start = false
          overridden_defs = {}
          collect_include_overrides(elem, overridden_defs) { overridden_start = true }

          # Compile overrides first into scope
          load_grammar_content(elem, ns, dtlib, scope, base_uri, nil, nil)

          # Resolve & load external grammar (local only)
          path = XsdDatatypes.resolve_local_path(href, base_uri)
          raise syntax_error("Cannot resolve <include href='#{href}'>", elem._line) unless path

          canon = File.realpath(path) rescue File.expand_path(path)
          raise syntax_error("Recursive <include> detected for '#{href}'", elem._line) if @include_stack[canon]

          @include_stack[canon] = true
          begin
            ext_doc = Nokogiri::XML::Document.parse(File.read(path), path)
            raise syntax_error("Included grammar '#{href}' has syntax errors", elem._line) unless ext_doc.errors.empty?
            raise syntax_error("Included document '#{href}' root must be <grammar>", elem._line) unless ext_doc.root && rng_elem?(ext_doc.root, "grammar")

            ext_ns    = effective_ns(ext_doc.root, ns)
            ext_dtlib = effective_dtlib(ext_doc.root, dtlib)
            load_grammar_content(ext_doc.root, ext_ns, ext_dtlib, scope, path, overridden_start, overridden_defs)
          ensure
            @include_stack.delete(canon)
          end
        end

        def collect_include_overrides(container, overridden_defs, &on_start)
          rng_children(container).each do |ch|
            case ch._name
            when "start"
              on_start.call
            when "define"
              dname = attr_val(ch, "name")&.strip
              overridden_defs[dname] = true if dname
            when "div"
              collect_include_overrides(ch, overridden_defs, &on_start)
            end
          end
        end

        def compile_external_ref(elem, ns, dtlib, _scope, base_uri)
          href = attr_val(elem, "href")&.strip
          raise syntax_error("<externalRef> missing href attribute", elem._line) unless href

          path = XsdDatatypes.resolve_local_path(href, base_uri)
          raise syntax_error("Cannot resolve <externalRef href='#{href}'>", elem._line) unless path

          canon = File.realpath(path) rescue File.expand_path(path)
          raise syntax_error("Recursive <externalRef> detected for '#{href}'", elem._line) if @include_stack[canon]

          @include_stack[canon] = true
          begin
            ext_doc = Nokogiri::XML::Document.parse(File.read(path), path)
            raise syntax_error("External RELAX NG '#{href}' has syntax errors", elem._line) unless ext_doc.errors.empty?
            raise syntax_error("External RELAX NG '#{href}' has no root", elem._line) unless ext_doc.root && rng_elem?(ext_doc.root)

            compile_pattern(ext_doc.root, ns, dtlib, nil, path)
          ensure
            @include_stack.delete(canon)
          end
        end

        def combine_entries(entries, line)
          return entries[0][0] if entries.length == 1

          comb = nil
          entries.each do |(_pat, c)|
            if c
              if comb && comb != c
                raise syntax_error("Conflicting combine attributes '#{comb}' and '#{c}'", line)
              end
              comb = c
            end
          end
          raise syntax_error("Multiple definitions without combine attribute", line) unless comb

          acc = entries[0][0]
          i = 1
          while i < entries.length
            acc = if comb == "choice"
              track(make_choice(acc, entries[i][0]))
            elsif comb == "interleave"
              track(make_interleave(acc, entries[i][0]))
            else
              raise syntax_error("Invalid combine attribute '#{comb}'", line)
            end
            i += 1
          end
          acc
        end

        def compile_group_children(children, ns, dtlib, scope, base_uri)
          return EMPTY if children.empty?

          acc = compile_pattern(children[0], ns, dtlib, scope, base_uri)
          i = 1
          while i < children.length
            acc = track(make_group(acc, compile_pattern(children[i], ns, dtlib, scope, base_uri)))
            i += 1
          end
          acc
        end

        def compile_interleave_children(children, ns, dtlib, scope, base_uri)
          return EMPTY if children.empty?

          acc = compile_pattern(children[0], ns, dtlib, scope, base_uri)
          i = 1
          while i < children.length
            acc = track(make_interleave(acc, compile_pattern(children[i], ns, dtlib, scope, base_uri)))
            i += 1
          end
          acc
        end

        def compile_choice_children(children, ns, dtlib, scope, base_uri)
          return NOT_ALLOWED if children.empty?

          acc = compile_pattern(children[0], ns, dtlib, scope, base_uri)
          i = 1
          while i < children.length
            acc = track(make_choice(acc, compile_pattern(children[i], ns, dtlib, scope, base_uri)))
            i += 1
          end
          acc
        end

        def resolve_refs!
          resolved_scopes = {}
          @all_refs.each do |ref, scope, name, line|
            next if ref.target

            entries = scope.defs[name]
            if entries.nil? || entries.empty?
              raise syntax_error("Reference to undefined pattern '#{name}'", line)
            end

            key = [scope.object_id, name]
            target = resolved_scopes[key] ||= combine_entries(entries, line)
            ref.target = target
            @all_patterns << ref
          end
        end

        def compute_nullable_fixpoint!
          changed = true
          while changed
            changed = false
            i = 0
            len = @all_patterns.length
            while i < len
              p = @all_patterns[i]
              old_n = p.nullable
              new_n = case p.kind
              when P_EMPTY, P_TEXT then true
              when P_CHOICE then p.p1.nullable || p.p2.nullable
              when P_GROUP, P_INTERLEAVE then p.p1.nullable && p.p2.nullable
              when P_ONE_OR_MORE then p.p1.nullable
              when P_REF then p.target ? p.target.nullable : false
              else false
              end
              if new_n != old_n
                p.nullable = new_n
                changed = true
              end
              i += 1
            end
          end
        end
      end

      # --- Brzozowski Derivative Validator ---

      class Validator
        include Builders

        def initialize(schema, doc)
          @schema = schema
          @doc    = doc
          @file   = doc.url
          @errors = []
        end

        def validate
          root = @doc.root
          if root.nil?
            add_error("The document has no document element.", -1)
            return @errors
          end

          res = validate_element(@schema.start, root)
          if res.equal?(NOT_ALLOWED)
            if @errors.empty?
              add_error("Document failed to validate against RELAX NG schema.", root._line)
            end
          elsif !res.nullable
            if @errors.empty?
              add_error("Document failed to validate against RELAX NG schema.", root._line)
            end
          end
          @errors
        end

        private

        def add_error(msg, line)
          @errors << Nokogiri::XML::SyntaxError.new(
            msg,
            domain: XML_FROM_RELAXNGV,
            code: 22,
            level: ERR_LEVEL_ERROR,
            file: @file,
            line: line || 0,
            column: 0,
            path: nil,
          )
        end

        def elem_ns(node)
          ns = node._namespace
          return "" unless ns

          ns.href || ""
        end

        def validate_element(p, elem)
          ns = elem_ns(elem)
          local = elem._name

          # 1. Start tag open derivative (memoized by pattern id + tag key)
          d = memo_start_tag_open_deriv(p, ns, local)
          if d.equal?(NOT_ALLOWED)
            expected = expected_elements(p)
            if expected.empty?
              add_error("Did not expect element #{local} there", elem._line)
            else
              add_error("Expecting element #{expected.join(" or ")}, got #{local}", elem._line)
            end
            return NOT_ALLOWED
          end

          # 2. Attribute derivatives (all attributes on this element)
          attrs = elem._attrs
          if attrs && !attrs.empty?
            i = 0
            len = attrs.length
            while i < len
              aname   = attrs[i]
              aval    = attrs[i + 1]
              ans_obj = attrs[i + 2]
              ans     = ans_obj ? (ans_obj.href || "") : ""

              ad = att_deriv(d, ans, aname, aval, elem)
              if ad.equal?(NOT_ALLOWED)
                add_error("Invalid attribute #{aname} for element #{local}", elem._line)
                return NOT_ALLOWED
              end
              d = ad
              i += 4
            end
          end

          # 3. Start tag close derivative (memoized by pattern id)
          d = memo_start_tag_close_deriv(d)
          if d.equal?(NOT_ALLOWED)
            add_error("Element #{local} failed to validate attributes", elem._line)
            return NOT_ALLOWED
          end

          # 4. Children derivative
          d = children_deriv(d, elem)
          return NOT_ALLOWED if d.equal?(NOT_ALLOWED)

          # 5. End tag derivative (memoized by pattern id)
          res = memo_end_tag_deriv(d)
          if res.equal?(NOT_ALLOWED)
            expected = expected_in_after(d)
            if expected.empty?
              add_error("Element #{local} failed to validate content", elem._line)
            else
              add_error("Expecting an element #{expected.join(" or ")}, got nothing", elem._line)
            end
            return NOT_ALLOWED
          end

          res
        end

        def memo_start_tag_open_deriv(p, ns, local)
          pid = @schema.assign_id(p)
          tag_key = ns.empty? ? local : "#{ns}\0#{local}"
          oc = @schema.open_cache
          by_tag = oc[pid]
          if by_tag
            cached = by_tag[tag_key]
            return cached if cached
          end

          res = start_tag_open_deriv(p, ns, local)
          if oc.size < CompiledRelaxNG::MAX_CACHE_SIZE
            @schema.assign_id(res)
            by_tag ||= (oc[pid] = {})
            by_tag[tag_key] = res if by_tag.size < 256
          end
          res
        end

        def memo_start_tag_close_deriv(p)
          pid = @schema.assign_id(p)
          cc = @schema.close_cache
          cached = cc[pid]
          return cached if cached

          res = start_tag_close_deriv(p)
          if cc.size < CompiledRelaxNG::MAX_CACHE_SIZE
            @schema.assign_id(res)
            cc[pid] = res
          end
          res
        end

        def memo_end_tag_deriv(p)
          pid = @schema.assign_id(p)
          ec = @schema.end_cache
          cached = ec[pid]
          return cached if cached

          res = end_tag_deriv(p)
          if ec.size < CompiledRelaxNG::MAX_CACHE_SIZE
            @schema.assign_id(res)
            ec[pid] = res
          end
          res
        end

        def children_deriv(p, elem)
          first = elem._first_child
          # Fast path 1: empty element (<foo/> or <foo></foo>)
          if first.nil?
            td = text_deriv(p, "", elem)
            return make_choice(p, td)
          end

          # Fast path 2: single text node child (<name>John Smith</name>)
          if first._node_type == Nokogiri::XML::Node::TEXT_NODE && first._next_sibling.nil?
            s = first._content || ""
            return p if p.kind == P_AFTER && p.p1.kind == P_TEXT

            td = text_deriv(p, s, elem)
            if blank_ws?(s)
              return make_choice(p, td)
            elsif td.equal?(NOT_ALLOWED)
              add_error("Element #{elem._name} failed to validate text content '#{s}'", elem._line)
              return NOT_ALLOWED
            else
              return td
            end
          end

          # Fast path 3: element children with only whitespace text between them (zero Array alloc)
          c = first
          has_elem = false
          needs_general = false
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              has_elem = true
            elsif nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE
              txt = c._content
              if txt && !blank_ws?(txt)
                needs_general = true
                break
              end
            end
            c = c._next_sibling
          end

          if has_elem && !needs_general
            cur = p
            c = first
            while c
              if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
                cur = validate_element(cur, c)
                return NOT_ALLOWED if cur.equal?(NOT_ALLOWED)
              end
              c = c._next_sibling
            end
            return cur
          end

          # General path: mixed content, adjacent text/CDATA runs, or whitespace-only element
          items = []
          has_element = false
          text_buf = nil

          c = first
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              if text_buf
                items << text_buf
                text_buf = nil
              end
              items << c
              has_element = true
            elsif nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE
              txt = c._content
              if txt && !txt.empty?
                if text_buf
                  text_buf = "#{text_buf}#{txt}"
                else
                  text_buf = txt
                end
              end
            end
            c = c._next_sibling
          end
          items << text_buf if text_buf

          # Case 1: Empty element (only comments/PIs)
          if items.empty?
            td = text_deriv(p, "", elem)
            return make_choice(p, td)
          end

          # Case 2: Single text run (no element children)
          if !has_element && items.length == 1
            s = items[0]
            td = text_deriv(p, s, elem)
            if blank_ws?(s)
              return make_choice(p, td)
            elsif td.equal?(NOT_ALLOWED)
              add_error("Element #{elem._name} failed to validate text content '#{s}'", elem._line)
              return NOT_ALLOWED
            else
              return td
            end
          end

          # Case 3: Element children mixed with non-whitespace text
          cur = p
          i = 0
          len = items.length
          while i < len
            item = items[i]
            if item.is_a?(String)
              unless blank_ws?(item)
                nxt = text_deriv(cur, item, elem)
                if nxt.equal?(NOT_ALLOWED)
                  add_error("Did not expect text in element #{elem._name} content", elem._line)
                  return NOT_ALLOWED
                end
                cur = nxt
              end
            else
              cur = validate_element(cur, item)
              return NOT_ALLOWED if cur.equal?(NOT_ALLOWED)
            end
            i += 1
          end
          cur
        end

        def start_tag_open_deriv(p, ns, local)
          case p.kind
          when P_ELEMENT
            p.nc.matches?(ns, local) ? make_after(p.p1, EMPTY) : NOT_ALLOWED
          when P_CHOICE
            make_choice(start_tag_open_deriv(p.p1, ns, local), start_tag_open_deriv(p.p2, ns, local))
          when P_GROUP
            d1 = apply_after_group(start_tag_open_deriv(p.p1, ns, local), p.p2)
            p.p1.nullable ? make_choice(d1, start_tag_open_deriv(p.p2, ns, local)) : d1
          when P_INTERLEAVE
            d1 = apply_after_interleave_left(start_tag_open_deriv(p.p1, ns, local), p.p2)
            d2 = apply_after_interleave_right(start_tag_open_deriv(p.p2, ns, local), p.p1)
            make_choice(d1, d2)
          when P_ONE_OR_MORE
            opt_self = make_choice(p, EMPTY)
            apply_after_group(start_tag_open_deriv(p.p1, ns, local), opt_self)
          when P_AFTER
            apply_after_after(start_tag_open_deriv(p.p1, ns, local), p.p2)
          when P_REF
            start_tag_open_deriv(p.target, ns, local)
          else
            NOT_ALLOWED
          end
        end

        def apply_after_group(p, following)
          case p.kind
          when P_AFTER
            make_after(p.p1, make_group(p.p2, following))
          when P_CHOICE
            make_choice(apply_after_group(p.p1, following), apply_after_group(p.p2, following))
          else
            NOT_ALLOWED
          end
        end

        def apply_after_interleave_left(p, right)
          case p.kind
          when P_AFTER
            make_after(p.p1, make_interleave(p.p2, right))
          when P_CHOICE
            make_choice(apply_after_interleave_left(p.p1, right), apply_after_interleave_left(p.p2, right))
          else
            NOT_ALLOWED
          end
        end

        def apply_after_interleave_right(p, left)
          case p.kind
          when P_AFTER
            make_after(p.p1, make_interleave(left, p.p2))
          when P_CHOICE
            make_choice(apply_after_interleave_right(p.p1, left), apply_after_interleave_right(p.p2, left))
          else
            NOT_ALLOWED
          end
        end

        def apply_after_after(p, outer_following)
          case p.kind
          when P_AFTER
            make_after(p.p1, make_after(p.p2, outer_following))
          when P_CHOICE
            make_choice(apply_after_after(p.p1, outer_following), apply_after_after(p.p2, outer_following))
          else
            NOT_ALLOWED
          end
        end

        def att_deriv(p, ns, local, value, elem)
          case p.kind
          when P_ATTRIBUTE
            if p.nc.matches?(ns, local) && value_match?(p.p1, value, elem)
              EMPTY
            else
              NOT_ALLOWED
            end
          when P_CHOICE
            make_choice(att_deriv(p.p1, ns, local, value, elem), att_deriv(p.p2, ns, local, value, elem))
          when P_GROUP
            make_choice(
              make_group(att_deriv(p.p1, ns, local, value, elem), p.p2),
              make_group(p.p1, att_deriv(p.p2, ns, local, value, elem)),
            )
          when P_INTERLEAVE
            make_choice(
              make_interleave(att_deriv(p.p1, ns, local, value, elem), p.p2),
              make_interleave(p.p1, att_deriv(p.p2, ns, local, value, elem)),
            )
          when P_ONE_OR_MORE
            make_group(att_deriv(p.p1, ns, local, value, elem), make_choice(p, EMPTY))
          when P_AFTER
            make_after(att_deriv(p.p1, ns, local, value, elem), p.p2)
          when P_REF
            att_deriv(p.target, ns, local, value, elem)
          else
            NOT_ALLOWED
          end
        end

        def start_tag_close_deriv(p)
          case p.kind
          when P_ATTRIBUTE
            NOT_ALLOWED
          when P_CHOICE
            make_choice(start_tag_close_deriv(p.p1), start_tag_close_deriv(p.p2))
          when P_GROUP
            make_group(start_tag_close_deriv(p.p1), start_tag_close_deriv(p.p2))
          when P_INTERLEAVE
            make_interleave(start_tag_close_deriv(p.p1), start_tag_close_deriv(p.p2))
          when P_ONE_OR_MORE
            make_one_or_more(start_tag_close_deriv(p.p1))
          when P_AFTER
            make_after(start_tag_close_deriv(p.p1), p.p2)
          when P_REF
            start_tag_close_deriv(p.target)
          else
            p
          end
        end

        def text_deriv(p, str, elem)
          case p.kind
          when P_TEXT
            p
          when P_DATA
            if datatype_allows?(p, str, elem)
              (p.p1 && value_match?(p.p1, str, elem)) ? NOT_ALLOWED : EMPTY
            else
              NOT_ALLOWED
            end
          when P_VALUE
            datatype_equals?(p, str, elem) ? EMPTY : NOT_ALLOWED
          when P_LIST
            tokens = str.strip.empty? ? [] : str.strip.split(/[ \t\r\n]+/)
            list_deriv(p.p1, tokens, elem).nullable ? EMPTY : NOT_ALLOWED
          when P_CHOICE
            make_choice(text_deriv(p.p1, str, elem), text_deriv(p.p2, str, elem))
          when P_GROUP
            d1 = make_group(text_deriv(p.p1, str, elem), p.p2)
            p.p1.nullable ? make_choice(d1, text_deriv(p.p2, str, elem)) : d1
          when P_INTERLEAVE
            make_choice(
              make_interleave(text_deriv(p.p1, str, elem), p.p2),
              make_interleave(p.p1, text_deriv(p.p2, str, elem)),
            )
          when P_ONE_OR_MORE
            make_group(text_deriv(p.p1, str, elem), make_choice(p, EMPTY))
          when P_AFTER
            make_after(text_deriv(p.p1, str, elem), p.p2)
          when P_REF
            text_deriv(p.target, str, elem)
          else
            NOT_ALLOWED
          end
        end

        def list_deriv(p, tokens, elem)
          cur = p
          i = 0
          len = tokens.length
          while i < len
            cur = text_deriv(cur, tokens[i], elem)
            return NOT_ALLOWED if cur.equal?(NOT_ALLOWED)

            i += 1
          end
          cur
        end

        def value_match?(p, str, elem)
          return true if p.nullable && blank_ws?(str)

          text_deriv(p, str, elem).nullable
        end

        def end_tag_deriv(p)
          case p.kind
          when P_AFTER
            p.p1.nullable ? p.p2 : NOT_ALLOWED
          when P_CHOICE
            make_choice(end_tag_deriv(p.p1), end_tag_deriv(p.p2))
          else
            NOT_ALLOWED
          end
        end

        # --- RELAX NG Datatype Library Support (built-in + XSD datatypes) ---

        def datatype_allows?(pat, str, elem)
          lib = pat.data_lib
          dtype = pat.data_type
          if lib.nil? || lib.empty?
            dtype == "string" || dtype == "token"
          elsif lib == XSD_DATATYPES_NS || lib == XsdDatatypes::XSD_NS
            return false unless XsdDatatypes.builtin?(dtype)

            ns_res = (dtype == "QName" || dtype == "NOTATION") ? ->(pr) { resolve_elem_ns(elem, pr) } : nil
            ws = pat.data_facets ? pat.data_facets[:whiteSpace] : nil
            pv = XsdDatatypes.parse_builtin(dtype, str, ws, ns_res)
            return false unless pv.valid

            XsdDatatypes.check_facets(pv, pat.data_facets, dtype).nil?
          else
            false
          end
        end

        def datatype_equals?(pat, str, elem)
          lib = pat.data_lib
          dtype = pat.data_type
          expected = pat.data_val

          if lib.nil? || lib.empty?
            if dtype == "string"
              str == expected
            else
              # "token": collapse whitespace on both sides
              XsdDatatypes.normalize_whitespace(str, "collapse") ==
                XsdDatatypes.normalize_whitespace(expected, "collapse")
            end
          elsif lib == XSD_DATATYPES_NS || lib == XsdDatatypes::XSD_NS
            return false unless XsdDatatypes.builtin?(dtype)

            ns_res_doc = (dtype == "QName" || dtype == "NOTATION") ? ->(pr) { resolve_elem_ns(elem, pr) } : nil
            ns_res_sch = (dtype == "QName" || dtype == "NOTATION") ? ->(pr) { pr == "xml" ? XML_NS : pat.ns_map[pr] } : nil
            p1 = XsdDatatypes.parse_builtin(dtype, str, nil, ns_res_doc)
            p2 = XsdDatatypes.parse_builtin(dtype, expected, nil, ns_res_sch)
            return false unless p1.valid && p2.valid

            XsdDatatypes.values_equal?(p1.value, p2.value)
          else
            false
          end
        end

        def resolve_elem_ns(elem, prefix)
          return XML_NS if prefix == "xml"

          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                if prefix.nil?
                  return ns.href.empty? ? nil : ns.href if ns.prefix.nil? || ns.prefix.empty?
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

        def blank_ws?(str)
          i = 0
          len = str.bytesize
          while i < len
            b = str.getbyte(i)
            return false unless b == 32 || b == 9 || b == 10 || b == 13

            i += 1
          end
          true
        end

        # Diagnostic helper: collect expected element names from a pattern
        def expected_elements(p, acc = [], seen = {})
          return acc if p.nil? || seen[p.object_id]

          seen[p.object_id] = true
          case p.kind
          when P_ELEMENT
            desc = p.nc.describe
            acc << desc unless acc.include?(desc)
          when P_CHOICE, P_INTERLEAVE
            expected_elements(p.p1, acc, seen)
            expected_elements(p.p2, acc, seen)
          when P_GROUP
            expected_elements(p.p1, acc, seen)
            expected_elements(p.p2, acc, seen) if p.p1.nullable
          when P_ONE_OR_MORE, P_AFTER
            expected_elements(p.p1, acc, seen)
          when P_REF
            expected_elements(p.target, acc, seen) if p.target
          end
          acc
        end

        def expected_in_after(p, acc = [], seen = {})
          return acc if p.nil? || seen[p.object_id]

          seen[p.object_id] = true
          case p.kind
          when P_AFTER
            expected_elements(p.p1, acc, {})
          when P_CHOICE
            expected_in_after(p.p1, acc, seen)
            expected_in_after(p.p2, acc, seen)
          end
          acc
        end
      end

      def self.compile(doc, parse_options)
        Compiler.compile(doc, parse_options)
      end
    end
  end
end
