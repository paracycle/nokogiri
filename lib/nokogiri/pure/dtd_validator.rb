# frozen_string_literal: true

require_relative "xsd_datatypes"

module Nokogiri
  module Pure
    # Pure-Ruby XML 1.0 DTD validator (for Nokogiri::XML::DTD#validate).
    # Validates root name, element declarations, content models (EMPTY/ANY/MIXED/ELEMENT),
    # attribute declarations (#REQUIRED, #FIXED, ID/IDREF/IDREFS, NMTOKEN/NMTOKENS,
    # ENUMERATION, NOTATION, ENTITY/ENTITIES).
    class DtdValidator
      XML_FROM_VALID  = 23
      ERR_LEVEL_ERROR = 2

      class ContentMatcher
        ELEMENT = Nokogiri::XML::ElementContent::ELEMENT
        SEQ = Nokogiri::XML::ElementContent::SEQ
        OR = Nokogiri::XML::ElementContent::OR
        PCDATA = Nokogiri::XML::ElementContent::PCDATA
        OPT = Nokogiri::XML::ElementContent::OPT
        MULT = Nokogiri::XML::ElementContent::MULT
        PLUS = Nokogiri::XML::ElementContent::PLUS

        def initialize(content)
          @epsilon = []
          @transitions = []
          @start_state, final_state = build(content)
          @closures = build_closures
          @initial = @closures[@start_state]
          @accept_bit = 1 << final_state
          @transitions.each do |edges|
            edges.each(&:freeze)
            edges.freeze
          end
          @transitions.freeze
          @closures.freeze
          @epsilon = nil
          freeze
        end

        def initial
          @initial
        end

        def advance(states, child)
          return 0 if states == 0

          namespace = child._namespace
          prefix = namespace && namespace.prefix
          prefix = nil if prefix && prefix.empty?
          local = child._name
          next_states = 0
          remaining = states
          while remaining != 0
            bit = remaining & -remaining
            state = bit.bit_length - 1
            edges = @transitions[state]
            i = 0
            while i < edges.length
              edge = edges[i]
              edge_prefix = edge[0]
              edge_local = edge[1]
              if (edge_prefix.nil? ? prefix.nil? : (prefix.equal?(edge_prefix) || prefix == edge_prefix)) &&
                 (local.equal?(edge_local) || local == edge_local)
                next_states |= @closures[edge[2]]
              end
              i += 1
            end
            remaining ^= bit
          end
          next_states
        end

        def accepting?(states)
          (states & @accept_bit) != 0
        end

        # XML 1.0 Appendix E 1-unambiguity / determinism check over the Thompson NFA.
        # Every ELEMENT leaf has a unique transition edge [prefix, local, to].
        # The content model is deterministic iff from every reachable state bitmask,
        # no two edges with the same (prefix, local) lead to distinct target states.
        def deterministic?
          visited = { @initial => true }
          queue = [@initial]
          qi = 0
          while qi < queue.length
            states = queue[qi]
            qi += 1
            seen_target = {}
            next_by_sym = {}
            remaining = states
            while remaining != 0
              bit = remaining & -remaining
              state = bit.bit_length - 1
              edges = @transitions[state]
              ei = 0
              while ei < edges.length
                edge = edges[ei]
                sym = edge[0] ? "#{edge[0]}:#{edge[1]}" : edge[1]
                to = edge[2]
                prev_to = seen_target[sym]
                if prev_to && prev_to != to
                  return false
                end
                seen_target[sym] = to
                next_by_sym[sym] = (next_by_sym[sym] || 0) | @closures[to]
                ei += 1
              end
              remaining ^= bit
            end
            next_by_sym.each_value do |ns|
              unless visited[ns]
                visited[ns] = true
                queue << ns
                return true if visited.size > 2048
              end
            end
          end
          true
        end

        private

        def new_state
          @epsilon << []
          @transitions << []
          @epsilon.length - 1
        end

        def epsilon(from, to)
          @epsilon[from] << to
        end

        def build(content)
          return [new_state, new_state] unless content

          start, finish = case content.type
          when ELEMENT
            from = new_state
            to = new_state
            prefix = content.prefix
            prefix = nil if prefix && prefix.empty?
            prefix = prefix.dup.freeze if prefix && !prefix.frozen?
            local = content.name
            local = local.dup.freeze if local && !local.frozen?
            @transitions[from] << [prefix, local, to]
            [from, to]
          when SEQ
            from = new_state
            to = new_state
            left_start, left_end = build(content.c1)
            right_start, right_end = build(content.c2)
            epsilon(from, left_start)
            epsilon(left_end, right_start)
            epsilon(right_end, to)
            [from, to]
          when OR
            from = new_state
            to = new_state
            left_start, left_end = build(content.c1)
            right_start, right_end = build(content.c2)
            epsilon(from, left_start)
            epsilon(from, right_start)
            epsilon(left_end, to)
            epsilon(right_end, to)
            [from, to]
          when PCDATA
            from = new_state
            to = new_state
            epsilon(from, to)
            [from, to]
          else
            [new_state, new_state]
          end

          case content.occur
          when OPT
            from = new_state
            to = new_state
            epsilon(from, start)
            epsilon(from, to)
            epsilon(finish, to)
            [from, to]
          when MULT
            from = new_state
            to = new_state
            epsilon(from, start)
            epsilon(from, to)
            epsilon(finish, start)
            epsilon(finish, to)
            [from, to]
          when PLUS
            from = new_state
            to = new_state
            epsilon(from, start)
            epsilon(finish, start)
            epsilon(finish, to)
            [from, to]
          else
            [start, finish]
          end
        end

        def build_closures
          closures = Array.new(@epsilon.length)
          state = 0
          while state < @epsilon.length
            mask = 1 << state
            stack = [state]
            until stack.empty?
              current = stack.pop
              targets = @epsilon[current]
              i = 0
              while i < targets.length
                target = targets[i]
                bit = 1 << target
                unless (mask & bit) != 0
                  mask |= bit
                  stack << target
                end
                i += 1
              end
            end
            closures[state] = mask
            state += 1
          end
          closures
        end
      end

      class ElementRule
        attr_reader :decl, :element_type, :content_model, :mixed_names, :attrs, :required_names, :fixed_map, :from_external

        def initialize(decl, content_model, mixed_names, attrs, required_names, fixed_map, from_external = false)
          @decl           = decl
          @element_type   = decl ? decl.element_type : -1
          @content_model  = content_model
          @mixed_names    = mixed_names
          @attrs          = attrs
          @required_names = required_names
          @fixed_map      = fixed_map
          @from_external  = from_external
          freeze
        end
      end

      class DeclarationPlan
        attr_reader :rules, :entities, :notations, :schema_errors, :det_errors

        def initialize(dtd, external_subset = nil)
          @elements = {}
          @elem_from_ext = {}
          @attrs_by_elem = {}
          @required_by_e = {}
          @fixed_by_e = {}
          @entities = {}
          @notations = {}
          @schema_errors = []
          @det_errors = []
          @id_attr_by_elem = {}
          @not_attr_by_elem = {}

          # XML 1.0: internal subset declarations take precedence over external subset declarations!
          collect_declarations(dtd, false) if dtd
          collect_declarations(external_subset, true) if external_subset && !external_subset.equal?(dtd)

          # Check cross-subset duplicate elements & DTD-level declaration VCs
          check_dtd_declaration_vcs(dtd, external_subset)

          rules = {}
          all_names = {}
          @elements.each_key { |k| all_names[k] = true }
          @attrs_by_elem.each_key { |k| all_names[k] = true }
          all_names.each_key do |qname|
            decl = @elements[qname]
            cm = nil
            mixed = nil
            if decl
              if decl.element_type == Nokogiri::XML::ElementDecl::ELEMENT && decl.content
                cm = ContentMatcher.new(decl.content)
                unless cm.deterministic?
                  @det_errors << ["Content model of #{qname} is not deterministic", -1, 506]
                end
              elsif decl.element_type == Nokogiri::XML::ElementDecl::MIXED
                names = {}
                dups = {}
                collect_mixed_names(decl.content, names, dups)
                dups.each_key do |dup_n|
                  @schema_errors << ["Definition of #{qname} has duplicate references of #{dup_n}", -1, 507]
                end
                mixed = names.freeze
              end
            end
            a = @attrs_by_elem[qname]&.freeze
            req = @required_by_e[qname]
            req_names = req ? req.map { |r| -r.name }.freeze : nil
            fix = @fixed_by_e[qname]&.freeze
            rules[-qname] = ElementRule.new(decl, cm, mixed, a, req_names, fix, @elem_from_ext[qname] == true)
          end
          @rules = rules.freeze
          @entities.freeze
          @notations.freeze
          @schema_errors.freeze
          @det_errors.freeze
          freeze
        end

        private

        def collect_declarations(dtd, is_ext)
          dtd.elements.each_value do |declaration|
            qname = (declaration.prefix && !declaration.prefix.empty?) ? "#{declaration.prefix}:#{declaration.name}" : declaration.name
            if @elements.key?(qname)
              @schema_errors << ["Redefinition of element #{qname}", -1, 508]
            else
              @elements[qname] = declaration
              @elem_from_ext[qname] = is_ext
            end
          end
          if (dups = dtd._dup_elements)
            dups.each { |qn| @schema_errors << ["Redefinition of element #{qn}", -1, 508] }
          end
          dtd.entities.each { |name, declaration| @entities[name] ||= declaration }
          dtd.notations.each { |name, declaration| @notations[name] ||= declaration }

          child = dtd._first_child
          while child
            if child._node_type == Nokogiri::XML::Node::ATTRIBUTE_DECL
              element_name = child._elem_name
              if element_name
                attrs = (@attrs_by_elem[element_name] ||= {})
                unless attrs.key?(child.name)
                  attrs[child.name] = child
                  if child.attribute_type == Nokogiri::XML::AttributeDecl::ID
                    if @id_attr_by_elem[element_name]
                      @schema_errors << ["Element #{element_name} has 2 ID attributes: #{child.name}", -1, 512]
                    else
                      @id_attr_by_elem[element_name] = child.name
                    end
                  elsif child.attribute_type == Nokogiri::XML::AttributeDecl::NOTATION
                    if @not_attr_by_elem[element_name]
                      @schema_errors << ["Element #{element_name} has 2 NOTATION attributes: #{child.name}", -1, 512]
                    else
                      @not_attr_by_elem[element_name] = child.name
                    end
                  end
                  mode = child._default_decl_type || attr_default_mode(child.to_s, child.name)
                  if mode == :required
                    (@required_by_e[element_name] ||= []) << child
                  elsif mode == :fixed
                    (@fixed_by_e[element_name] ||= {})[child.name] = child.default
                  end
                end
              end
            end
            child = child._next_sibling
          end
        end

        def check_dtd_declaration_vcs(dtd, external_subset)
          # Check unparsed entity NDATA notation references
          @entities.each_value do |ent|
            if ent.entity_type == Nokogiri::XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED && ent.content
              unless @notations.key?(ent.content)
                @schema_errors << ["NOTATION #{ent.content} is not declared", -1, 523]
              end
            end
          end

          # Check attribute declarations (ID default, duplicate enum tokens, NOTATION on EMPTY, NOTATION declared, valid defaults)
          @attrs_by_elem.each do |elem_name, amap|
            edecl = @elements[elem_name]
            amap.each do |aname, adecl|
              atype = adecl.attribute_type
              mode = adecl._default_decl_type || attr_default_mode(adecl.to_s, aname)

              if atype == Nokogiri::XML::AttributeDecl::ID
                if mode != :required && mode != :implied
                  @schema_errors << ["ID #{aname} of #{elem_name} must be #IMPLIED or #REQUIRED", -1, 518]
                end
              end

              if atype == Nokogiri::XML::AttributeDecl::NOTATION
                if edecl && edecl.element_type == Nokogiri::XML::ElementDecl::EMPTY
                  @schema_errors << ["NOTATION attribute #{aname} declared for EMPTY element #{elem_name}", -1, 519]
                end
                seen_tok = {}
                adecl.enumeration.each do |nt|
                  if seen_tok[nt]
                    @schema_errors << ["attribute #{aname} value token #{nt} duplicated", -1, 519]
                  else
                    seen_tok[nt] = true
                  end
                  unless @notations.key?(nt)
                    @schema_errors << ["NOTATION #{nt} is not declared", -1, 523]
                  end
                end
              elsif atype == Nokogiri::XML::AttributeDecl::ENUMERATION
                seen_tok = {}
                adecl.enumeration.each do |ev|
                  if seen_tok[ev]
                    @schema_errors << ["attribute #{aname} value token #{ev} duplicated", -1, 519]
                  else
                    seen_tok[ev] = true
                  end
                end
              end

              # Validate declared default / #FIXED attribute value against its declared type
              if (mode == :fixed || mode == :default || (!adecl.default.nil? && mode != :required && mode != :implied)) && !adecl.default.nil?
                dval = adecl.default
                case atype
                when Nokogiri::XML::AttributeDecl::ENUMERATION
                  unless adecl.enumeration.include?(dval)
                    @schema_errors << ["Default value \"#{dval}\" for attribute #{aname} of #{elem_name} is not among the enumerated set", -1, 516]
                  end
                when Nokogiri::XML::AttributeDecl::NOTATION
                  unless adecl.enumeration.include?(dval) && @notations.key?(dval)
                    @schema_errors << ["Default value \"#{dval}\" for attribute #{aname} of #{elem_name} is not among the enumerated notations", -1, 516]
                  end
                when Nokogiri::XML::AttributeDecl::IDREF
                  unless DtdValidator.valid_xml_name?(dval)
                    @schema_errors << ["Attribute #{aname} of #{elem_name} invalid default value", -1, 520]
                  end
                when Nokogiri::XML::AttributeDecl::IDREFS
                  toks = dval.split(" ", -1)
                  if dval.empty? || toks.any? { |t| t.empty? || !DtdValidator.valid_xml_name?(t) }
                    @schema_errors << ["Attribute #{aname} of #{elem_name} invalid default value", -1, 520]
                  end
                when Nokogiri::XML::AttributeDecl::NMTOKEN
                  unless DtdValidator.valid_xml_nmtoken?(dval)
                    @schema_errors << ["Attribute #{aname} of #{elem_name} invalid default value", -1, 520]
                  end
                when Nokogiri::XML::AttributeDecl::NMTOKENS
                  toks = dval.split(" ", -1)
                  if dval.empty? || toks.any? { |t| t.empty? || !DtdValidator.valid_xml_nmtoken?(t) }
                    @schema_errors << ["Attribute #{aname} of #{elem_name} invalid default value", -1, 520]
                  end
                when Nokogiri::XML::AttributeDecl::ENTITY
                  # XML 1.0 Errata E06/E9a: only syntactic Name check at declaration time;
                  # entity existence is checked when actually defaulted on an element.
                  unless DtdValidator.valid_xml_name?(dval)
                    @schema_errors << ["Attribute #{aname} of #{elem_name} invalid default value", -1, 521]
                  end
                when Nokogiri::XML::AttributeDecl::ENTITIES
                  toks = dval.split(" ", -1)
                  if dval.empty? || toks.any? { |t| t.empty? || !DtdValidator.valid_xml_name?(t) }
                    @schema_errors << ["Attribute #{aname} of #{elem_name} invalid default value", -1, 521]
                  end
                end
              end
            end
          end
        end

        def collect_mixed_names(content, names, dups = nil)
          return unless content

          if content.type == Nokogiri::XML::ElementContent::ELEMENT
            qname = (content.prefix && !content.prefix.empty?) ? "#{content.prefix}:#{content.name}" : content.name
            if names[qname]
              dups[qname] = true if dups
            else
              names[qname] = true
            end
          else
            collect_mixed_names(content.c1, names, dups) if content.c1
            collect_mixed_names(content.c2, names, dups) if content.c2
          end
        end

        def attr_default_mode(raw_decl, attr_name)
          return nil unless raw_decl.is_a?(String)

          if raw_decl.match?(/\b#{Regexp.escape(attr_name)}\s+(?:\([^)]*\)|NOTATION\s*\([^)]*\)|\S+)\s+#REQUIRED\b/)
            :required
          elsif raw_decl.match?(/\b#{Regexp.escape(attr_name)}\s+(?:\([^)]*\)|NOTATION\s*\([^)]*\)|\S+)\s+#FIXED\b/)
            :fixed
          else
            :optional
          end
        end
      end

      class PlanCache
        def initialize
          @dtds = Array.new(16)
          @external_subsets = Array.new(16)
          @plans = Array.new(16)
          @next = 0
        end

        def fetch(dtd, external_subset)
          i = 0
          while i < @dtds.length
            if @dtds[i].equal?(dtd) && @external_subsets[i].equal?(external_subset)
              return @plans[i]
            end
            i += 1
          end

          plan = DeclarationPlan.new(dtd, external_subset)
          slot = @next
          @dtds[slot] = dtd
          @external_subsets[slot] = external_subset
          @plans[slot] = plan
          @next = (slot + 1) & 15
          plan
        end
      end

      def self.declaration_plan(dtd, external_subset)
        cache = Thread.current.thread_variable_get(:nokogiri_pure_dtd_plan_cache)
        unless cache
          cache = PlanCache.new
          Thread.current.thread_variable_set(:nokogiri_pure_dtd_plan_cache, cache)
        end
        cache.fetch(dtd, external_subset)
      end

      def self.valid_xml_name?(s, old10 = false)
        len = s.bytesize
        return false if len == 0
        b0 = s.getbyte(0)
        if b0 < 128
          return false unless (b0 >= 65 && b0 <= 90) || (b0 >= 97 && b0 <= 122) || b0 == 95 || b0 == 58
          pos = 1
        else
          cp, clen = decode_utf8(s, 0, len)
          return false unless cp && valid_name_start_cp?(cp, old10)
          pos = clen
        end
        while pos < len
          b = s.getbyte(pos)
          if b < 128
            return false unless (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || b == 95 || b == 45 || b == 46 || b == 58
            pos += 1
          else
            cp, clen = decode_utf8(s, pos, len)
            return false unless cp && valid_name_char_cp?(cp, old10)
            pos += clen
          end
        end
        true
      end

      def self.valid_xml_nmtoken?(s, old10 = false)
        len = s.bytesize
        return false if len == 0
        pos = 0
        while pos < len
          b = s.getbyte(pos)
          if b < 128
            return false unless (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || b == 95 || b == 45 || b == 46 || b == 58
            pos += 1
          else
            cp, clen = decode_utf8(s, pos, len)
            return false unless cp && valid_name_char_cp?(cp, old10)
            pos += clen
          end
        end
        true
      end

      def self.decode_utf8(str, pos, len)
        b0 = str.getbyte(pos)
        if b0 >= 0xC2 && b0 <= 0xDF && pos + 1 < len
          b1 = str.getbyte(pos + 1)
          return [((b0 & 0x1F) << 6) | (b1 & 0x3F), 2] if (b1 & 0xC0) == 0x80
        elsif b0 >= 0xE0 && b0 <= 0xEF && pos + 2 < len
          b1 = str.getbyte(pos + 1); b2 = str.getbyte(pos + 2)
          if (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80
            cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F)
            return [cp, 3] if cp >= 0x800 && !(cp >= 0xD800 && cp <= 0xDFFF)
          end
        elsif b0 >= 0xF0 && b0 <= 0xF4 && pos + 3 < len
          b1 = str.getbyte(pos + 1); b2 = str.getbyte(pos + 2); b3 = str.getbyte(pos + 3)
          if (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80
            cp = ((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F)
            return [cp, 4] if cp >= 0x10000 && cp <= 0x10FFFF
          end
        end
        nil
      end

      def self.valid_name_start_cp?(cp, old10)
        if old10
          return cp_in_ranges?(cp, XmlParser::OLD10_START_RANGES)
        end
        (cp >= 0xC0 && cp <= 0xD6) || (cp >= 0xD8 && cp <= 0xF6) || (cp >= 0xF8 && cp <= 0x2FF) ||
          (cp >= 0x370 && cp <= 0x37D) || (cp >= 0x37F && cp <= 0x1FFF) || (cp >= 0x200C && cp <= 0x200D) ||
          (cp >= 0x2070 && cp <= 0x218F) || (cp >= 0x2C00 && cp <= 0x2FEF) || (cp >= 0x3001 && cp <= 0xD7FF) ||
          (cp >= 0xF900 && cp <= 0xFDCF) || (cp >= 0xFDF0 && cp <= 0xFFFD) || (cp >= 0x10000 && cp <= 0xEFFFF)
      end

      def self.valid_name_char_cp?(cp, old10)
        if old10
          return cp_in_ranges?(cp, XmlParser::OLD10_CHAR_RANGES)
        end
        valid_name_start_cp?(cp, false) || cp == 0xB7 || (cp >= 0x0300 && cp <= 0x036F) || (cp >= 0x203F && cp <= 0x2040)
      end

      def self.cp_in_ranges?(cp, ranges)
        lo = 0
        hi = (ranges.length >> 1) - 1
        while lo <= hi
          mid = (lo + hi) >> 1
          idx = mid << 1
          if cp < ranges[idx]
            hi = mid - 1
          elsif cp > ranges[idx + 1]
            lo = mid + 1
          else
            return true
          end
        end
        false
      end

      def self.validate(dtd, document, external_subset: nil, old10: false, check_schema_vcs: false)
        new(dtd, document, external_subset: external_subset, old10: old10, check_schema_vcs: check_schema_vcs).validate
      end

      def initialize(dtd, document, external_subset: nil, old10: false, check_schema_vcs: false)
        @dtd           = dtd
        @doc           = document
        @file          = document.url
        @old10         = old10
        @check_schema_vcs = check_schema_vcs
        @errors        = []
        @plan          = self.class.declaration_plan(dtd, external_subset)
        @rules         = @plan.rules
        @entities      = @plan.entities
        @notations     = @plan.notations
        @seen_ids      = {}
        @idrefs        = []
        @standalone    = document._standalone == "yes"
      end

      def validate
        unless @doc.is_a?(Nokogiri::XML::Document)
          raise TypeError, "expected Nokogiri::XML::Document, got #{@doc.class}"
        end

        @plan.det_errors.each do |(msg, line, code)|
          add_error(msg, line, code)
        end
        if @check_schema_vcs
          @plan.schema_errors.each do |(msg, line, code)|
            add_error(msg, line, code)
          end
        end

        root = @doc.root
        if root.nil?
          add_error("The document has no document element.", -1, 500)
          return @errors
        end

        root_qname = element_qname(root)
        if @dtd.name && !@dtd.name.empty? && root_qname != @dtd.name
          add_error("root and DTD name do not match '#{root_qname}' and '#{@dtd.name}'", root._line, 504)
        end

        validate_element(root)
        check_idrefs!
        @errors
      end

      private

      def add_error(msg, line, code)
        @errors << Nokogiri::XML::SyntaxError.new(
          msg,
          domain: XML_FROM_VALID,
          code: code,
          level: ERR_LEVEL_ERROR,
          file: @file,
          line: line || 0,
          column: 0,
          path: nil,
        )
      end

      def element_qname(elem)
        ns = elem._namespace
        if ns && ns.prefix && !ns.prefix.empty?
          "#{ns.prefix}:#{elem._name}"
        else
          elem._name
        end
      end

      def validate_element(elem)
        qname = element_qname(elem)
        rule = @rules[qname]

        if rule.nil? || rule.decl.nil?
          add_error("No declaration for element #{qname}", elem._line, 534)
        else
          validate_content(elem, qname, rule)
        end

        validate_attributes(elem, qname, rule)

        # Recurse into child elements
        c = elem._first_child
        while c
          validate_element(c) if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
          c = c._next_sibling
        end
      end

      def validate_attributes(elem, qname, rule)
        attrs = elem._attrs
        ns_defs = elem._ns_defs
        req_names = rule ? rule.required_names : nil
        fixed_map = rule ? rule.fixed_map : nil
        return if (attrs.nil? || attrs.empty?) && (ns_defs.nil? || ns_defs.empty?) && req_names.nil?

        elem_attrs = rule ? rule.attrs : nil
        required_mask = 0

        if ns_defs && !ns_defs.empty? && (fixed_map || req_names)
          ni = 0
          nlen = ns_defs.length
          while ni < nlen
            nd = ns_defs[ni]
            nqname = nd.prefix ? "xmlns:#{nd.prefix}" : "xmlns"
            if req_names
              ri = 0
              rlen = req_names.length
              while ri < rlen
                rn = req_names[ri]
                if rn.equal?(nqname) || rn == nqname
                  required_mask |= (1 << ri)
                  break
                end
                ri += 1
              end
            end
            if fixed_map && fixed_map.key?(nqname)
              expected = fixed_map[nqname]
              if nd.href != expected
                add_error("Value for attribute #{nqname} of #{qname} is different from default \"#{expected}\"", elem._line, 517)
              end
            end
            ni += 1
          end
        end

        if attrs && !attrs.empty?
          i = 0
          len = attrs.length
          while i < len
            aname   = attrs[i]
            aval    = attrs[i + 1]
            ans_obj = attrs[i + 2]
            aqname  = (ans_obj && ans_obj.prefix && !ans_obj.prefix.empty?) ? "#{ans_obj.prefix}:#{aname}" : aname

            # Skip xmlns declarations if present
            if aqname.getbyte(0) == 120 && (aqname == "xmlns" || aqname.start_with?("xmlns:"))
              i += 4
              next
            end

            if req_names
              ri = 0
              rlen = req_names.length
              while ri < rlen
                rn = req_names[ri]
                if rn.equal?(aqname) || rn == aqname
                  required_mask |= (1 << ri)
                  break
                end
                ri += 1
              end
            end

            adecl = elem_attrs ? elem_attrs[aqname] : nil
            if adecl.nil?
              add_error("No declaration for attribute #{aqname} of element #{qname}", elem._line, 533)
            else
              validate_attribute_value(elem, qname, aqname, aval, adecl, fixed_map)
            end
            i += 4
          end
        end

        if req_names
          i = 0
          rlen = req_names.length
          while i < rlen
            unless (required_mask & (1 << i)) != 0
              add_error("Element #{qname} does not carry attribute #{req_names[i]}", elem._line, 514)
            end
            i += 1
          end
        end
      end

      def strip_xml_spaces(s)
        len = s.bytesize
        return s if len == 0
        st = 0
        st += 1 while st < len && s.getbyte(st) == 32
        en = len
        en -= 1 while en > st && s.getbyte(en - 1) == 32
        (st == 0 && en == len) ? s : s.byteslice(st, en - st)
      end

      def split_xml_spaces(s)
        norm = strip_xml_spaces(s)
        return [] if norm.empty?
        # XML 1.0 §3.3.3 & 2e errata E20: tokens in IDREFS/NMTOKENS/ENTITIES are separated ONLY by 0x20 space!
        norm.split(/ +/)
      end

      def valid_ascii_xml_name?(s)
        self.class.valid_xml_name?(s, @old10)
      end

      def valid_xml_nmtoken?(s)
        self.class.valid_xml_nmtoken?(s, @old10)
      end

      def validate_attribute_value(elem, qname, aqname, aval, adecl, fixed_map)
        if fixed_map && fixed_map.key?(aqname)
          expected = fixed_map[aqname]
          if aval != expected
            add_error("Value for attribute #{aqname} of #{qname} must be \"#{expected}\"", elem._line, 517)
          end
        end

        atype = adecl.attribute_type
        if atype == Nokogiri::XML::AttributeDecl::ID
          norm = strip_xml_spaces(aval)
          if !valid_ascii_xml_name?(norm)
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          elsif @seen_ids[norm]
            add_error("ID #{norm} already defined", elem._line, 513)
          else
            @seen_ids[norm] = true
          end
        elsif atype == Nokogiri::XML::AttributeDecl::ENUMERATION
          norm = strip_xml_spaces(aval)
          enum = adecl.enumeration
          found = false
          ei = 0
          elen = enum.length
          while ei < elen
            ev = enum[ei]
            if ev.equal?(norm) || ev == norm
              found = true
              break
            end
            ei += 1
          end
          unless found
            add_error("Value \"#{aval}\" for attribute #{aqname} of #{qname} is not among the enumerated set", elem._line, 516)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::IDREF
          norm = strip_xml_spaces(aval)
          if valid_ascii_xml_name?(norm)
            @idrefs << [norm, elem._line]
          else
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::IDREFS
          tokens = split_xml_spaces(aval)
          if tokens.empty? || !tokens.all? { |t| valid_ascii_xml_name?(t) }
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          else
            tokens.each { |t| @idrefs << [t, elem._line] }
          end
        elsif atype == Nokogiri::XML::AttributeDecl::NMTOKEN
          unless valid_xml_nmtoken?(strip_xml_spaces(aval))
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::NMTOKENS
          tokens = split_xml_spaces(aval)
          if tokens.empty? || !tokens.all? { |t| valid_xml_nmtoken?(t) }
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::NOTATION
          norm = strip_xml_spaces(aval)
          if (!adecl.enumeration.empty? && !adecl.enumeration.include?(norm)) || !@notations.key?(norm)
            add_error("Value \"#{aval}\" for attribute #{aqname} of #{qname} is not a valid NOTATION", elem._line, 516)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::ENTITY
          ent = @entities[strip_xml_spaces(aval)]
          unless ent && ent.entity_type == Nokogiri::XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
            add_error("ENTITY attribute #{aqname} reference an unknown or parsed entity \"#{aval}\"", elem._line, 521)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::ENTITIES
          tokens = split_xml_spaces(aval)
          if tokens.empty? || !tokens.all? { |t| (e = @entities[t]) && e.entity_type == Nokogiri::XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED }
            add_error("ENTITIES attribute #{aqname} references an invalid entity", elem._line, 521)
          end
        end
      end

      def validate_content(elem, qname, rule)
        etype = rule.element_type
        if etype == Nokogiri::XML::ElementDecl::ELEMENT
          matcher = rule.content_model
          if matcher
            states = matcher.initial
            c = elem._first_child
            while c
              nt = c._node_type
              if nt == Nokogiri::XML::Node::ELEMENT_NODE
                states = matcher.advance(states, c)
              elsif nt == Nokogiri::XML::Node::ENTITY_REF_NODE
                states = advance_entity_ref_content(matcher, states, elem, qname, c, rule)
                return if states == -1
              elsif (nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE) && c._content && !c._content.empty?
                if !blank_ws?(c._content) || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE
                  add_error("Element #{qname} content does not follow the DTD, Text not allowed", elem._line, 505)
                  return
                elsif @standalone && rule.from_external
                  add_error("standalone: #{qname} declared in the external subset contains white spaces nodes", elem._line, 525)
                end
              end
              c = c._next_sibling
            end

            unless matcher.accepting?(states)
              add_error("Element #{qname} content does not follow the DTD", elem._line, 505)
            end
          end
        elsif etype == Nokogiri::XML::ElementDecl::MIXED
          allowed = rule.mixed_names
          c = elem._first_child
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              cn = element_qname(c)
              unless allowed && allowed[cn]
                add_error("Element #{qname} content does not follow the DTD, Misplaced #{cn}", c._line, 505)
                return
              end
            elsif nt == Nokogiri::XML::Node::ENTITY_REF_NODE
              return unless validate_mixed_entity_ref(elem, qname, c, allowed)
            end
            c = c._next_sibling
          end
        elsif etype == Nokogiri::XML::ElementDecl::EMPTY
          if elem._first_child
            add_error("Element #{qname} was declared EMPTY this one has content", elem._line, 522)
          end
        end
      end

      def expand_entity_ref_nodes(ent_ref)
        ent = @entities[ent_ref._name] || @doc._entities&.[](ent_ref._name)
        return nil unless ent && ent.content && !ent.content.empty?
        opts = Nokogiri::XML::ParseOptions::RECOVER | Nokogiri::XML::ParseOptions::NOENT | Nokogiri::XML::ParseOptions::NONET
        XmlParser.parse_in_context(@doc.root || @doc, ent.content, opts)
      rescue StandardError
        nil
      end

      def advance_entity_ref_content(matcher, states, elem, qname, ent_ref, rule)
        nodes = expand_entity_ref_nodes(ent_ref)
        return states unless nodes
        nodes.each do |c|
          nt = c._node_type
          if nt == Nokogiri::XML::Node::ELEMENT_NODE
            states = matcher.advance(states, c)
            validate_element(c)
          elsif (nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE) && c._content && !c._content.empty?
            if !blank_ws?(c._content) || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE
              add_error("Element #{qname} content does not follow the DTD, Text not allowed", elem._line, 505)
              return -1
            end
          end
        end
        states
      end

      def validate_mixed_entity_ref(elem, qname, ent_ref, allowed)
        nodes = expand_entity_ref_nodes(ent_ref)
        return true unless nodes
        nodes.each do |c|
          if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            cn = element_qname(c)
            unless allowed && allowed[cn]
              add_error("Element #{qname} content does not follow the DTD, Misplaced #{cn}", elem._line, 505)
              return false
            end
            validate_element(c)
          end
        end
        true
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

      def check_idrefs!
        @idrefs.each do |(ref, line)|
          unless @seen_ids[ref]
            add_error("IDREF attribute references an unknown ID \"#{ref}\"", line, 515)
          end
        end
      end
    end
  end
end
