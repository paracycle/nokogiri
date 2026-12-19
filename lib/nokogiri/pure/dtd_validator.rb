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

      def self.validate(dtd, document)
        new(dtd, document).validate
      end

      def initialize(dtd, document)
        @dtd           = dtd
        @doc           = document
        @file          = document.url
        @errors        = []
        @elements      = {}
        @attrs_by_elem = {}
        @required_by_e = {}
        @fixed_by_e    = {}
        @entities      = {}
        @notations     = {}
        @seen_ids      = {}
        @idrefs        = []
      end

      def validate
        unless @doc.is_a?(Nokogiri::XML::Document)
          raise TypeError, "expected Nokogiri::XML::Document, got #{@doc.class}"
        end

        collect_declarations(@doc.external_subset) if @doc.external_subset && !@doc.external_subset.equal?(@dtd)
        collect_declarations(@dtd)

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

      def collect_declarations(dtd)
        dtd.elements.each_value do |ed|
          qname = ed.prefix ? "#{ed.prefix}:#{ed.name}" : ed.name
          @elements[qname] ||= ed
        end

        dtd.entities.each do |k, v|
          @entities[k] ||= v
        end

        dtd.notations.each do |k, v|
          @notations[k] ||= v
        end

        # Scan ATTRIBUTE_DECL children so ATTLISTs declared before ELEMENTs are also indexed
        c = dtd._first_child
        while c
          if c._node_type == Nokogiri::XML::Node::ATTRIBUTE_DECL
            ename = c.instance_variable_get(:@elem_name)
            if ename
              by_e = (@attrs_by_elem[ename] ||= {})
              unless by_e.key?(c.name)
                by_e[c.name] = c
                raw = c.to_s
                if attr_default_mode(raw, c.name) == :required
                  (@required_by_e[ename] ||= []) << c
                elsif attr_default_mode(raw, c.name) == :fixed
                  (@fixed_by_e[ename] ||= {})[c.name] = c.default
                end
              end
            end
          end
          c = c._next_sibling
        end
      end

      def attr_default_mode(raw_decl, attr_name)
        return nil unless raw_decl.is_a?(String)

        # Look for the specific attribute declaration token inside <!ATTLIST elem ...>
        if raw_decl.match?(/\b#{Regexp.escape(attr_name)}\s+(?:\([^)]*\)|NOTATION\s*\([^)]*\)|\S+)\s+#REQUIRED\b/)
          :required
        elsif raw_decl.match?(/\b#{Regexp.escape(attr_name)}\s+(?:\([^)]*\)|NOTATION\s*\([^)]*\)|\S+)\s+#FIXED\b/)
          :fixed
        else
          :optional
        end
      end

      def validate_element(elem)
        qname = element_qname(elem)
        ed = @elements[qname]

        if ed.nil?
          add_error("No declaration for element #{qname}", elem._line, 534)
        else
          validate_content(elem, qname, ed)
        end

        validate_attributes(elem, qname)

        # Recurse into child elements
        c = elem._first_child
        while c
          validate_element(c) if c._node_type == Nokogiri::XML::Node::ELEMENT_NODE
          c = c._next_sibling
        end
      end

      def validate_attributes(elem, qname)
        elem_attrs = @attrs_by_elem[qname]
        attrs = elem._attrs
        seen = nil

        if attrs && !attrs.empty?
          seen = {}
          i = 0
          len = attrs.length
          while i < len
            aname   = attrs[i]
            aval    = attrs[i + 1]
            ans_obj = attrs[i + 2]
            aqname  = (ans_obj && ans_obj.prefix && !ans_obj.prefix.empty?) ? "#{ans_obj.prefix}:#{aname}" : aname

            # Skip xmlns declarations if present
            if aqname == "xmlns" || aqname.start_with?("xmlns:")
              i += 4
              next
            end

            seen[aqname] = true
            adecl = elem_attrs ? elem_attrs[aqname] : nil
            if adecl.nil?
              add_error("No declaration for attribute #{aqname} of element #{qname}", elem._line, 533)
            else
              validate_attribute_value(elem, qname, aqname, aval, adecl)
            end
            i += 4
          end
        end

        reqs = @required_by_e[qname]
        if reqs
          reqs.each do |req|
            if seen.nil? || !seen[req.name]
              add_error("Element #{qname} does not carry attribute #{req.name}", elem._line, 514)
            end
          end
        end
      end

      def validate_attribute_value(elem, qname, aqname, aval, adecl)
        fixed_map = @fixed_by_e[qname]
        if fixed_map && fixed_map.key?(aqname)
          expected = fixed_map[aqname]
          if aval != expected
            add_error("Value for attribute #{aqname} of #{qname} must be \"#{expected}\"", elem._line, 517)
          end
        end

        case adecl.attribute_type
        when Nokogiri::XML::AttributeDecl::ID
          norm = aval.strip
          if !XsdDatatypes::RE_NAME.match?(norm)
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          elsif @seen_ids[norm]
            add_error("ID #{norm} already defined", elem._line, 513)
          else
            @seen_ids[norm] = true
          end
        when Nokogiri::XML::AttributeDecl::IDREF
          norm = aval.strip
          if XsdDatatypes::RE_NAME.match?(norm)
            @idrefs << [norm, elem._line]
          else
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        when Nokogiri::XML::AttributeDecl::IDREFS
          tokens = aval.strip.split(/[ \t\r\n]+/)
          if tokens.empty? || !tokens.all? { |t| XsdDatatypes::RE_NAME.match?(t) }
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          else
            tokens.each { |t| @idrefs << [t, elem._line] }
          end
        when Nokogiri::XML::AttributeDecl::NMTOKEN
          unless XsdDatatypes::RE_NMTOKEN.match?(aval.strip)
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        when Nokogiri::XML::AttributeDecl::NMTOKENS
          tokens = aval.strip.split(/[ \t\r\n]+/)
          if tokens.empty? || !tokens.all? { |t| XsdDatatypes::RE_NMTOKEN.match?(t) }
            add_error("Syntax of value for attribute #{aqname} of #{qname} is not valid", elem._line, 520)
          end
        when Nokogiri::XML::AttributeDecl::ENUMERATION
          unless adecl.enumeration.include?(aval.strip)
            add_error("Value \"#{aval}\" for attribute #{aqname} of #{qname} is not among the enumerated set", elem._line, 516)
          end
        when Nokogiri::XML::AttributeDecl::NOTATION
          norm = aval.strip
          if (!adecl.enumeration.empty? && !adecl.enumeration.include?(norm)) || !@notations.key?(norm)
            add_error("Value \"#{aval}\" for attribute #{aqname} of #{qname} is not a valid NOTATION", elem._line, 516)
          end
        when Nokogiri::XML::AttributeDecl::ENTITY
          ent = @entities[aval.strip]
          unless ent && ent.entity_type == Nokogiri::XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
            add_error("ENTITY attribute #{aqname} reference an unknown or parsed entity \"#{aval}\"", elem._line, 521)
          end
        when Nokogiri::XML::AttributeDecl::ENTITIES
          tokens = aval.strip.split(/[ \t\r\n]+/)
          if tokens.empty? || !tokens.all? { |t| (e = @entities[t]) && e.entity_type == Nokogiri::XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED }
            add_error("ENTITIES attribute #{aqname} references an invalid entity", elem._line, 521)
          end
        end
      end

      def validate_content(elem, qname, ed)
        case ed.element_type
        when Nokogiri::XML::ElementDecl::EMPTY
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
        when Nokogiri::XML::ElementDecl::ANY
          nil
        when Nokogiri::XML::ElementDecl::MIXED
          allowed = {}
          collect_mixed_names(ed.content, allowed)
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
        when Nokogiri::XML::ElementDecl::ELEMENT
          child_names = []
          c = elem._first_child
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              child_names << element_qname(c)
            elsif (nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE) &&
                  c._content && !blank_ws?(c._content)
              add_error("Element #{qname} content does not follow the DTD, Text not allowed", elem._line, 505)
              return
            end
            c = c._next_sibling
          end

          cm = ed.content
          if cm && !match_element_content(cm, child_names, 0) { |i| i == child_names.length }
            add_error("Element #{qname} content does not follow the DTD", elem._line, 505)
          end
        end
      end

      def collect_mixed_names(cm, acc)
        return unless cm

        if cm.type == Nokogiri::XML::ElementContent::ELEMENT
          qn = cm.prefix ? "#{cm.prefix}:#{cm.name}" : cm.name
          acc[qn] = true
        else
          collect_mixed_names(cm.c1, acc) if cm.c1
          collect_mixed_names(cm.c2, acc) if cm.c2
        end
      end

      def match_element_content(cm, names, idx, &cont)
        min_o, max_o = case cm.occur
        when Nokogiri::XML::ElementContent::OPT  then [0, 1]
        when Nokogiri::XML::ElementContent::MULT then [0, -1]
        when Nokogiri::XML::ElementContent::PLUS then [1, -1]
        else [1, 1]
        end
        match_ec_occurs(cm, names, idx, 0, min_o, max_o, {}, &cont)
      end

      def match_ec_occurs(cm, names, idx, count, min_o, max_o, failed, &cont)
        can_more = (max_o == -1 || count < max_o)
        mkey = max_o == -1 ? (count >= min_o ? (idx << 1) | 1 : (idx << 16) | count | 0x40000000) : ((idx << 16) | count)
        return false if failed[mkey]

        if can_more
          res = match_ec_once(cm, names, idx) do |next_idx|
            if next_idx == idx && count >= min_o
              false
            else
              match_ec_occurs(cm, names, next_idx, count + 1, min_o, max_o, failed, &cont)
            end
          end
          return true if res
        end

        if count >= min_o && cont.call(idx)
          return true
        end

        failed[mkey] = true
        false
      end

      def match_ec_once(cm, names, idx, &cont)
        case cm.type
        when Nokogiri::XML::ElementContent::ELEMENT
          qn = cm.prefix ? "#{cm.prefix}:#{cm.name}" : cm.name
          idx < names.length && names[idx] == qn && cont.call(idx + 1)
        when Nokogiri::XML::ElementContent::SEQ
          match_element_content(cm.c1, names, idx) do |mid|
            match_element_content(cm.c2, names, mid, &cont)
          end
        when Nokogiri::XML::ElementContent::OR
          match_element_content(cm.c1, names, idx, &cont) ||
            match_element_content(cm.c2, names, idx, &cont)
        when Nokogiri::XML::ElementContent::PCDATA
          cont.call(idx)
        else
          false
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
