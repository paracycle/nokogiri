# frozen_string_literal: true

require "uri"

module Nokogiri
  module Pure
    # Pure-Ruby W3C Canonical XML (C14N 1.0, Exclusive C14N 1.0, and C14N 1.1).
    module C14N
      MODE_1_0           = XML::XML_C14N_1_0
      MODE_EXCLUSIVE_1_0 = XML::XML_C14N_EXCLUSIVE_1_0
      MODE_1_1           = XML::XML_C14N_1_1
      XML_NS_URI         = XML::Node::XML_NS_URI
      URI_SCHEME_RE      = /\A[A-Za-z][A-Za-z0-9+\-.]*:/

      class << self
        def canonicalize(doc, mode = MODE_1_0, inclusive_namespaces = nil, with_comments = false, &block)
          c_mode = if mode.nil?
            MODE_1_0
          elsif mode.is_a?(Integer)
            mode
          else
            raise TypeError, "wrong argument type #{mode.class} (expected Integer)"
          end

          unless c_mode == MODE_1_0 || c_mode == MODE_EXCLUSIVE_1_0 || c_mode == MODE_1_1
            raise RuntimeError, "Unknown canonicalization mode: #{c_mode}"
          end

          inc_set = nil
          unless inclusive_namespaces.nil?
            unless inclusive_namespaces.is_a?(Array)
              raise TypeError, "wrong argument type #{inclusive_namespaces.class} (expected Array)"
            end
            if c_mode == MODE_1_0 || c_mode == MODE_1_1
              raise RuntimeError, "This canonicalizer does not support this operation"
            end

            inc_set = {}
            inclusive_namespaces.each do |entry|
              unless entry.is_a?(String)
                unless entry.respond_to?(:to_str)
                  raise TypeError, "no implicit conversion of #{entry.class} into String"
                end
                entry = entry.to_str
              end
              key = (entry == "#default" || entry.empty?) ? nil : entry
              inc_set[key] = true
            end
          end

          Writer.new(doc, c_mode, inc_set, !!with_comments, block).run
        end
      end

      class Writer
        def initialize(doc, mode, inc_set, with_comments, filter)
          @doc           = doc
          @mode          = mode
          @exclusive     = (mode == MODE_EXCLUSIVE_1_0)
          @c14n_1_1      = (mode == MODE_1_1)
          @inc_set       = inc_set
          @with_comments = with_comments
          @filter        = filter
          @buf           = String.new(capacity: 4096, encoding: Encoding::UTF_8)
          @doc_pos       = :before_root # :before_root | :in_root | :after_root
        end

        def run
          rendered_ns = { nil => "" }
          c = @doc._first_child
          while c
            process_doc_child(c, rendered_ns)
            c = c._next_sibling
          end
          @buf
        end

        private

        def visible?(node, parent)
          return true unless @filter

          ret = @filter.call(node, parent)
          !(ret.equal?(false) || ret.nil?)
        end

        def process_doc_child(node, rendered_ns)
          t = node._node_type
          if t == XML::Node::ELEMENT_NODE
            @doc_pos = :in_root
            process_element(node, rendered_ns, false)
            @doc_pos = :after_root
          elsif t == XML::Node::COMMENT_NODE
            return unless @with_comments
            return unless visible?(node, @doc)

            @buf << "\n" if @doc_pos == :after_root
            @buf << "<!--"
            append_cr_escaped(node._content)
            @buf << "-->"
            @buf << "\n" if @doc_pos == :before_root
          elsif t == XML::Node::PI_NODE
            return unless visible?(node, @doc)

            @buf << "\n" if @doc_pos == :after_root
            @buf << "<?"
            @buf << node._name
            data = node._content
            if data && !data.empty?
              @buf << " "
              append_cr_escaped(data)
            end
            @buf << "?>"
            @buf << "\n" if @doc_pos == :before_root
          end
        end

        def process_element(elem, rendered_ns, _parent_already_checked)
          parent = elem._parent
          elem_vis = visible?(elem, parent)

          if elem_vis
            # Match libxml2's exact callback sequence: check parent visibility when elem is visible
            parent_vis = parent ? visible?(parent, parent._parent) : false

            # Collect visible attributes on elem
            attrs = collect_element_attrs(elem, parent_vis)

            # Determine namespaces to render
            ns_to_render, next_rendered_ns = collect_namespaces_to_render(elem, attrs, rendered_ns)

            # Emit start tag
            buf = @buf
            buf << "<"
            ens = elem._namespace
            eprefix = ens ? ens.prefix : nil
            ename = elem._name
            if eprefix
              buf << eprefix
              buf << ":"
            end
            buf << ename

            # Emit sorted namespaces
            i = 0
            nlen = ns_to_render.length
            while i < nlen
              pair = ns_to_render[i]
              np = pair[0]
              nh = pair[1]
              if np
                buf << " xmlns:"
                buf << np
                buf << '="'
              else
                buf << ' xmlns="'
              end
              append_attr_escaped(nh)
              buf << '"'
              i += 1
            end

            # Emit sorted attributes
            i = 0
            alen = attrs.length
            while i < alen
              a = attrs[i]
              buf << " "
              ap = a[2]
              if ap
                buf << ap
                buf << ":"
              end
              buf << a[1]
              buf << '="'
              append_attr_escaped(a[3])
              buf << '"'
              i += 1
            end

            buf << ">"

            # Process children
            c = elem._first_child
            while c
              process_child(c, elem, next_rendered_ns)
              c = c._next_sibling
            end

            # Emit explicit closing tag (C14N never self-closes)
            buf << "</"
            if eprefix
              buf << eprefix
              buf << ":"
            end
            buf << ename
            buf << ">"
          else
            # Element itself not visible, but descendants may be!
            c = elem._first_child
            while c
              process_child(c, elem, rendered_ns)
              c = c._next_sibling
            end
          end
        end

        def process_child(node, parent, rendered_ns)
          t = node._node_type
          if t == XML::Node::ELEMENT_NODE
            process_element(node, rendered_ns, false)
          elsif t == XML::Node::TEXT_NODE || t == XML::Node::CDATA_SECTION_NODE
            return unless visible?(node, parent)
            s = node._content
            append_text_escaped(s) if s && !s.empty?
          elsif t == XML::Node::COMMENT_NODE
            return unless @with_comments
            return unless visible?(node, parent)
            @buf << "<!--"
            append_cr_escaped(node._content)
            @buf << "-->"
          elsif t == XML::Node::PI_NODE
            return unless visible?(node, parent)
            @buf << "<?"
            @buf << node._name
            data = node._content
            if data && !data.empty?
              @buf << " "
              append_cr_escaped(data)
            end
            @buf << "?>"
          elsif t == XML::Node::ENTITY_REF_NODE
            return unless visible?(node, parent)
            s = node._content
            append_text_escaped(s) if s && !s.empty?
          end
        end

        # Returns array of [ns_uri, local_name, prefix, value] sorted by (ns_uri, local_name)
        def collect_element_attrs(elem, parent_vis)
          attrs = []
          seen_xml_attrs = nil

          raw = elem._attrs
          if raw && !raw.empty?
            attr_nodes = @filter ? elem.attribute_nodes : nil
            i = 0
            idx = 0
            rlen = raw.length
            while i < rlen
              if !attr_nodes || visible?(attr_nodes[idx], elem)
                aname = raw[i]
                aval  = raw[i + 1] || ""
                ans   = raw[i + 2]
                auri  = ans ? (ans.href || "") : ""
                apref = ans ? ans.prefix : nil
                attrs << [auri, aname, apref, aval]
                if auri == XML_NS_URI
                  (seen_xml_attrs ||= {})[aname] = aval
                end
              end
              i += 4
              idx += 1
            end
          end

          # C14N 1.0 & 1.1: inherit xml:* attributes from invisible ancestors when parent is not visible
          if !@exclusive && !parent_vis
            xml_bases = @c14n_1_1 ? [] : nil
            anc = elem._parent
            while anc && anc._node_type == XML::Node::ELEMENT_NODE
              break if visible?(anc, anc._parent) && anc._parent # stop at visible ancestor (already emitted!)

              araw = anc._attrs
              if araw && !araw.empty?
                i = 0
                alen = araw.length
                while i < alen
                  ans = araw[i + 2]
                  if ans && ans.href == XML_NS_URI
                    aname = araw[i]
                    aval  = araw[i + 1] || ""
                    if @c14n_1_1 && aname == "id"
                      # xml:id is NOT inherited in C14N 1.1
                    elsif @c14n_1_1 && aname == "base"
                      xml_bases << aval
                    else
                      seen_xml_attrs ||= {}
                      unless seen_xml_attrs.key?(aname)
                        seen_xml_attrs[aname] = aval
                        attrs << [XML_NS_URI, aname, "xml", aval]
                      end
                    end
                  end
                  i += 4
                end
              end
              anc = anc._parent
            end

            # C14N 1.1 xml:base fixup across invisible ancestors
            if xml_bases && !xml_bases.empty?
              own_base = seen_xml_attrs ? seen_xml_attrs["base"] : nil
              chain = xml_bases.reverse
              chain << own_base if own_base
              joined = chain.reduce do |acc, rel|
                begin
                  URI.join(acc, rel).to_s
                rescue URI::InvalidURIError
                  rel
                end
              end
              if own_base
                attrs.each { |a| a[3] = joined if a[0] == XML_NS_URI && a[1] == "base" }
              else
                attrs << [XML_NS_URI, "base", "xml", joined]
              end
            end
          end

          attrs.sort! do |a, b|
            cmp = a[0] <=> b[0]
            cmp == 0 ? (a[1] <=> b[1]) : cmp
          end
          attrs
        end

        def collect_namespaces_to_render(elem, attrs, rendered_ns)
          # Gather all in-scope namespaces for elem (nearest declaration wins)
          in_scope = {}
          cur = elem
          while cur && cur._node_type == XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              dlen = defs.length
              while i < dlen
                ns = defs[i]
                p = ns.prefix
                if p != "xml" && !in_scope.key?(p)
                  in_scope[p] = ns
                end
                i += 1
              end
            end
            cur = cur._parent
          end

          # Determine candidate prefixes
          candidates = if @exclusive
            needed = {}
            # Element's own prefix (or default ns nil)
            ens = elem._namespace
            needed[ens ? ens.prefix : nil] = true
            # Visible attributes' prefixes (except xml)
            i = 0
            alen = attrs.length
            while i < alen
              ap = attrs[i][2]
              needed[ap] = true if ap && ap != "xml"
              i += 1
            end
            # Inclusive namespace prefixes list
            if @inc_set
              @inc_set.each_key { |k| needed[k] = true }
            end
            needed.keys
          else
            in_scope.keys
          end

          to_render = []
          next_rendered = nil

          candidates.each do |prefix|
            ns_obj = in_scope[prefix]
            if ns_obj.nil?
              # Default namespace undeclaration when visible ancestor had non-empty default ns
              if prefix.nil? && rendered_ns[nil] && !rendered_ns[nil].empty?
                to_render << [nil, ""]
                next_rendered ||= rendered_ns.dup
                next_rendered[nil] = ""
              end
              next
            end

            href = ns_obj.href || ""
            # Validate non-relative URI per W3C C14N
            if !href.empty? && !URI_SCHEME_RE.match?(href)
              raise RuntimeError, "Relative namespace URI '#{href}' is not allowed in C14N"
            end

            next if @filter && !visible?(ns_obj, elem)

            if prefix.nil?
              prev = rendered_ns[nil] || ""
              if href != prev
                to_render << [nil, href]
                next_rendered ||= rendered_ns.dup
                next_rendered[nil] = href
              end
            else
              next if href.empty?
              if rendered_ns[prefix] != href
                to_render << [prefix, href]
                next_rendered ||= rendered_ns.dup
                next_rendered[prefix] = href
              end
            end
          end

          # Sort: default namespace (nil) first, then lexicographically by prefix
          to_render.sort! do |a, b|
            if a[0].nil?
              b[0].nil? ? 0 : -1
            elsif b[0].nil?
              1
            else
              a[0] <=> b[0]
            end
          end

          [to_render, next_rendered || rendered_ns]
        end

        def append_text_escaped(str)
          return if str.nil? || str.empty?
          buf = @buf
          len = str.bytesize
          seg = 0
          i = 0
          while i < len
            b = str.getbyte(i)
            if b == 38 || b == 60 || b == 62 || b == 13
              buf << str.byteslice(seg, i - seg) if i > seg
              if b == 38
                buf << "&amp;"
              elsif b == 60
                buf << "&lt;"
              elsif b == 62
                buf << "&gt;"
              else
                buf << "&#xD;"
              end
              seg = i + 1
            end
            i += 1
          end
          buf << str.byteslice(seg, len - seg) if seg < len
        end

        def append_attr_escaped(str)
          return if str.nil? || str.empty?
          buf = @buf
          len = str.bytesize
          seg = 0
          i = 0
          while i < len
            b = str.getbyte(i)
            if b == 38 || b == 60 || b == 34 || b == 9 || b == 10 || b == 13
              buf << str.byteslice(seg, i - seg) if i > seg
              if b == 38
                buf << "&amp;"
              elsif b == 60
                buf << "&lt;"
              elsif b == 34
                buf << "&quot;"
              elsif b == 9
                buf << "&#x9;"
              elsif b == 10
                buf << "&#xA;"
              else
                buf << "&#xD;"
              end
              seg = i + 1
            end
            i += 1
          end
          buf << str.byteslice(seg, len - seg) if seg < len
        end

        def append_cr_escaped(str)
          return if str.nil? || str.empty?
          if str.byteindex("\r")
            @buf << str.gsub("\r", "&#xD;")
          else
            @buf << str
          end
        end
      end
    end
  end
end
