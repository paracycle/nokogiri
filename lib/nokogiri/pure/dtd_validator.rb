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
        attr_reader :decl, :element_type, :content_model, :mixed_names, :attrs, :required_names, :fixed_map

        def initialize(decl, content_model, mixed_names, attrs, required_names, fixed_map)
          @decl           = decl
          @element_type   = decl ? decl.element_type : -1
          @content_model  = content_model
          @mixed_names    = mixed_names
          @attrs          = attrs
          @required_names = required_names
          @fixed_map      = fixed_map
          freeze
        end
      end

      class DeclarationPlan
        attr_reader :rules, :entities, :notations

        def initialize(dtd, external_subset)
          @elements = {}
          @attrs_by_elem = {}
          @required_by_e = {}
          @fixed_by_e = {}
          @entities = {}
          @notations = {}
          collect_declarations(external_subset) if external_subset && !external_subset.equal?(dtd)
          collect_declarations(dtd)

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
              elsif decl.element_type == Nokogiri::XML::ElementDecl::MIXED
                names = {}
                collect_mixed_names(decl.content, names)
                mixed = names.freeze
              end
            end
            a = @attrs_by_elem[qname]&.freeze
            req = @required_by_e[qname]
            req_names = req ? req.map { |r| -r.name }.freeze : nil
            fix = @fixed_by_e[qname]&.freeze
            rules[-qname] = ElementRule.new(decl, cm, mixed, a, req_names, fix)
          end
          @rules = rules.freeze
          @entities.freeze
          @notations.freeze
          freeze
        end

        private

        def collect_declarations(dtd)
          dtd.elements.each_value do |declaration|
            qname = declaration.prefix ? "#{declaration.prefix}:#{declaration.name}" : declaration.name
            @elements[qname] ||= declaration
          end
          dtd.entities.each { |name, declaration| @entities[name] ||= declaration }
          dtd.notations.each { |name, declaration| @notations[name] ||= declaration }

          child = dtd._first_child
          while child
            if child._node_type == Nokogiri::XML::Node::ATTRIBUTE_DECL
              element_name = child.instance_variable_get(:@elem_name)
              if element_name
                attrs = (@attrs_by_elem[element_name] ||= {})
                unless attrs.key?(child.name)
                  attrs[child.name] = child
                  mode = attr_default_mode(child.to_s, child.name)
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

        def collect_mixed_names(content, names)
          return unless content

          if content.type == Nokogiri::XML::ElementContent::ELEMENT
            qname = content.prefix ? "#{content.prefix}:#{content.name}" : content.name
            names[qname] = true
          else
            collect_mixed_names(content.c1, names) if content.c1
            collect_mixed_names(content.c2, names) if content.c2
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

      def self.validate(dtd, document)
        new(dtd, document).validate
      end

      def initialize(dtd, document)
        @dtd           = dtd
        @doc           = document
        @file          = document.url
        @errors        = []
        @plan          = self.class.declaration_plan(dtd, document.external_subset)
        @rules         = @plan.rules
        @entities      = @plan.entities
        @notations     = @plan.notations
        @seen_ids      = {}
        @idrefs        = []
      end

      def validate
        unless @doc.is_a?(Nokogiri::XML::Document)
          raise TypeError, "expected Nokogiri::XML::Document, got #{@doc.class}"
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
        req_names = rule ? rule.required_names : nil
        return if (attrs.nil? || attrs.empty?) && req_names.nil?

        elem_attrs = rule ? rule.attrs : nil
        fixed_map  = rule ? rule.fixed_map : nil
        required_mask = 0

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

      def strip_if_needed(s)
        len = s.bytesize
        return s if len == 0
        b0 = s.getbyte(0)
        bl = s.getbyte(len - 1)
        (b0 > 32 && bl > 32) ? s : s.strip
      end

      def valid_ascii_xml_name?(s)
        len = s.bytesize
        return false if len == 0
        b0 = s.getbyte(0)
        return XsdDatatypes::RE_NAME.match?(s) if b0 >= 128
        return false unless (b0 >= 65 && b0 <= 90) || (b0 >= 97 && b0 <= 122) || b0 == 95 || b0 == 58
        i = 1
        while i < len
          b = s.getbyte(i)
          return XsdDatatypes::RE_NAME.match?(s) if b >= 128
          unless (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || b == 95 || b == 45 || b == 46 || b == 58
            return false
          end
          i += 1
        end
        true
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
          norm = strip_if_needed(aval)
          if !valid_ascii_xml_name?(norm)
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          elsif @seen_ids[norm]
            add_error("ID #{norm} already defined", elem._line, 513)
          else
            @seen_ids[norm] = true
          end
        elsif atype == Nokogiri::XML::AttributeDecl::ENUMERATION
          norm = strip_if_needed(aval)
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
          norm = strip_if_needed(aval)
          if valid_ascii_xml_name?(norm)
            @idrefs << [norm, elem._line]
          else
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::IDREFS
          tokens = strip_if_needed(aval).split(/[ \t\r\n]+/)
          if tokens.empty? || !tokens.all? { |t| valid_ascii_xml_name?(t) }
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          else
            tokens.each { |t| @idrefs << [t, elem._line] }
          end
        elsif atype == Nokogiri::XML::AttributeDecl::NMTOKEN
          unless XsdDatatypes::RE_NMTOKEN.match?(strip_if_needed(aval))
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::NMTOKENS
          tokens = strip_if_needed(aval).split(/[ \t\r\n]+/)
          if tokens.empty? || !tokens.all? { |t| XsdDatatypes::RE_NMTOKEN.match?(t) }
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::NOTATION
          norm = strip_if_needed(aval)
          if (!adecl.enumeration.empty? && !adecl.enumeration.include?(norm)) || !@notations.key?(norm)
            add_error("Value \"#{aval}\" for attribute #{aqname} of #{qname} is not a valid NOTATION", elem._line, 516)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::ENTITY
          ent = @entities[strip_if_needed(aval)]
          unless ent && ent.entity_type == Nokogiri::XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
            add_error("ENTITY attribute #{aqname} reference an unknown or parsed entity \"#{aval}\"", elem._line, 521)
          end
        elsif atype == Nokogiri::XML::AttributeDecl::ENTITIES
          tokens = strip_if_needed(aval).split(/[ \t\r\n]+/)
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
              elsif (nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE) &&
                    c._content && !blank_ws?(c._content)
                add_error("Element #{qname} content does not follow the DTD, Text not allowed", elem._line, 505)
                return
              end
              c = c._next_sibling
            end

            unless matcher.accepting?(states)
              add_error("Element #{qname} content does not follow the DTD", elem._line, 505)
            end
          end
        elsif etype == Nokogiri::XML::ElementDecl::MIXED
          allowed = rule.mixed_names
          if allowed && !allowed.empty?
            c = elem._first_child
            while c
              if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
                cn = element_qname(c)
                unless allowed[cn]
                  add_error("Element #{qname} content does not follow the DTD, Misplaced #{cn}", c._line, 505)
                  return
                end
              end
              c = c._next_sibling
            end
          else
            c = elem._first_child
            while c
              if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
                add_error("Element #{qname} content does not follow the DTD, Misplaced #{element_qname(c)}", c._line, 505)
                return
              end
              c = c._next_sibling
            end
          end
        elsif etype == Nokogiri::XML::ElementDecl::EMPTY
          c = elem._first_child
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE ||
               ((nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE) && c._content && !c._content.empty?)
              add_error("Element #{qname} was declared EMPTY this one has content", elem._line, 522)
              return
            end
            c = c._next_sibling
          end
        end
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
