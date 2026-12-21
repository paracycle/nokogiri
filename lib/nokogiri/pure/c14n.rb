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
      TEXT_ESCAPE_RE     = /[&<>\r]/
      ATTR_ESCAPE_RE     = /[&<"\t\n\r]/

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
          src_sz         = doc._source_bytesize
          cap            = src_sz > 0 ? (src_sz > 16_777_216 ? 16_777_216 : src_sz + (src_sz >> 3) + 64) : 4096
          @buf           = Pure::BinaryBuffer.new(cap)
          @doc_pos       = :before_root # :before_root | :in_root | :after_root
          @default_attrs = build_default_attrs_index(doc)
        end

        def run
          rendered_ns = { nil => "" }
          c = @doc._first_child
          while c
            process_doc_child(c, rendered_ns)
            c = c._next_sibling
          end
          Pure::BinaryBuffer.to_utf8_string(@buf)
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
            @buf.append_as_bytes("<?", node._name)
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
          elem_vis = @filter ? visible?(elem, parent) : true

          if elem_vis
            # Match libxml2's exact callback sequence: check parent visibility when elem is visible
            parent_vis = @filter ? (parent ? visible?(parent, parent._parent) : false) : !parent.nil?

            # Fast path for standard inclusive C14N without filter when parent is visible:
            # - If elem has no _ns_defs, all ancestor namespaces are already rendered!
            # - If elem has 0 or 1 attr, zero temporary Array/Hash/sort allocations!
            fast_inclusive = !@exclusive && !@filter && parent_vis
            raw_attrs = elem._attrs

            buf = @buf
            ens = elem._namespace
            eprefix = ens ? ens.prefix : nil
            ename = elem._name

            if fast_inclusive && elem._ns_defs.nil? && (raw_attrs.nil? || raw_attrs.length <= 4) && (@default_attrs.nil? || !@default_attrs.key?(ename))
              if raw_attrs.nil? || raw_attrs.empty?
                if eprefix
                  buf.append_as_bytes("<", eprefix, ":", ename, ">")
                else
                  buf.append_as_bytes("<", ename, ">")
                end
              else
                aname = raw_attrs[0]
                aval  = raw_attrs[1] || ""
                ans   = raw_attrs[2]
                ap    = ans ? ans.prefix : nil
                eav   = escape_c14n_attr(aval)
                if eprefix
                  if ap
                    buf.append_as_bytes("<", eprefix, ":", ename, " ", ap, ":", aname, '="', eav, '">')
                  else
                    buf.append_as_bytes("<", eprefix, ":", ename, " ", aname, '="', eav, '">')
                  end
                elsif ap
                  buf.append_as_bytes("<", ename, " ", ap, ":", aname, '="', eav, '">')
                else
                  buf.append_as_bytes("<", ename, " ", aname, '="', eav, '">')
                end
              end

              c = elem._first_child
              while c
                process_child(c, elem, rendered_ns)
                c = c._next_sibling
              end

              if eprefix
                buf.append_as_bytes("</", eprefix, ":", ename, ">")
              else
                buf.append_as_bytes("</", ename, ">")
              end
              return
            end

            # Collect visible attributes on elem
            attrs = (raw_attrs.nil? && parent_vis && (@default_attrs.nil? || !@default_attrs.key?(ename))) ? nil : collect_element_attrs(elem, parent_vis)

            # Determine namespaces to render
            if fast_inclusive && elem._ns_defs.nil?
              ns_to_render = nil
              next_rendered_ns = rendered_ns
            else
              ns_to_render, next_rendered_ns = collect_namespaces_to_render(elem, attrs || EMPTY_ARR, rendered_ns)
            end

            # Emit start tag
            if eprefix
              buf.append_as_bytes("<", eprefix, ":", ename)
            else
              buf.append_as_bytes("<", ename)
            end

            # Emit sorted namespaces
            if ns_to_render
              i = 0
              nlen = ns_to_render.length
              while i < nlen
                pair = ns_to_render[i]
                np = pair[0]
                nh = pair[1]
                enh = escape_c14n_attr(nh)
                if np
                  buf.append_as_bytes(" xmlns:", np, '="', enh, '"')
                else
                  buf.append_as_bytes(' xmlns="', enh, '"')
                end
                i += 1
              end
            end

            # Emit sorted attributes
            if attrs
              i = 0
              alen = attrs.length
              while i < alen
                a = attrs[i]
                ap = a[2]
                eav = escape_c14n_attr(a[3])
                if ap
                  buf.append_as_bytes(" ", ap, ":", a[1], '="', eav, '"')
                else
                  buf.append_as_bytes(" ", a[1], '="', eav, '"')
                end
                i += 1
              end
            end

            buf << ">"

            # Process children
            c = elem._first_child
            while c
              process_child(c, elem, next_rendered_ns)
              c = c._next_sibling
            end

            # Emit explicit closing tag (C14N never self-closes)
            if eprefix
              buf.append_as_bytes("</", eprefix, ":", ename, ">")
            else
              buf.append_as_bytes("</", ename, ">")
            end
          else
            # Element itself not visible, but descendants may be!
            c = elem._first_child
            while c
              process_child(c, elem, rendered_ns)
              c = c._next_sibling
            end
          end
        end

        EMPTY_ARR = [].freeze

        def process_child(node, parent, rendered_ns)
          t = node._node_type
          if t == XML::Node::ELEMENT_NODE
            process_element(node, rendered_ns, false)
          elsif t == XML::Node::TEXT_NODE || t == XML::Node::CDATA_SECTION_NODE
            return if @filter && !visible?(node, parent)
            s = node._content
            append_text_escaped(s) if s && !s.empty?
          elsif t == XML::Node::COMMENT_NODE
            return unless @with_comments
            return if @filter && !visible?(node, parent)
            @buf << "<!--"
            append_cr_escaped(node._content)
            @buf << "-->"
          elsif t == XML::Node::PI_NODE
            return if @filter && !visible?(node, parent)
            @buf.append_as_bytes("<?", node._name)
            data = node._content
            if data && !data.empty?
              @buf << " "
              append_cr_escaped(data)
            end
            @buf << "?>"
          elsif t == XML::Node::ENTITY_REF_NODE
            return if @filter && !visible?(node, parent)
            raise RuntimeError, "canonicalization failed"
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
              aname = raw[i]
              aval  = raw[i + 1] || ""
              ans   = raw[i + 2]
              auri  = ans ? (ans.href || "") : ""
              if !attr_nodes || visible?(attr_nodes[idx], elem) || (@c14n_1_1 && auri == XML_NS_URI && aname == "base")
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

          _each_default_attribute(elem) do |name, local, prefix, uri, value|
            next if _has_raw_attribute?(elem, local, uri)

            attrs << [uri || "", local, prefix, value]
            (seen_xml_attrs ||= {})[local] = value if uri == XML_NS_URI
          end

          # C14N 1.0 & 1.1: inherit xml:* attributes from invisible ancestors when parent is not visible
          if !@exclusive && !parent_vis
            xml_bases = @c14n_1_1 ? [] : nil
            stop_xml_base = false
            anc = elem._parent
            while anc && anc._node_type == XML::Node::ELEMENT_NODE
              visible_ancestor = visible?(anc, anc._parent)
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
                      xml_bases << aval unless stop_xml_base || visible_ancestor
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
              _each_default_attribute(anc) do |_name, aname, _prefix, uri, aval|
                next unless uri == XML_NS_URI
                next if _has_raw_attribute?(anc, aname, uri)

                if @c14n_1_1 && aname == "id"
                  next
                elsif @c14n_1_1 && aname == "base"
                  xml_bases << aval unless stop_xml_base || visible_ancestor
                else
                  seen_xml_attrs ||= {}
                  unless seen_xml_attrs.key?(aname)
                    seen_xml_attrs[aname] = aval
                    attrs << [XML_NS_URI, aname, "xml", aval]
                  end
                end
              end
              stop_xml_base = true if visible_ancestor
              anc = anc._parent
            end

            # C14N 1.1 xml:base fixup across invisible ancestors
            if xml_bases && !xml_bases.empty?
              own_base = seen_xml_attrs ? seen_xml_attrs["base"] : nil
              chain = xml_bases.reverse.map do |base|
                base.bytesize > 1 && base.getbyte(base.bytesize - 2) == 46 ? "#{base}/" : base
              end
              chain << own_base if own_base
              joined = chain.reduce { |acc, rel| _xml_base_uri_join(acc, rel) }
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

        def build_default_attrs_index(doc)
          internal = doc.internal_subset
          external = doc.external_subset
          return nil if internal.nil? && external.nil?

          index = nil
          if internal
            decl = internal._first_child
            while decl
              if decl.is_a?(XML::AttributeDecl) && (value = decl.default)
                ename = decl.instance_variable_get(:@elem_name)
                if ename
                  index ||= {}
                  (index[ename] ||= []) << [decl._name, value]
                end
              end
              decl = decl._next_sibling
            end
          end
          if external
            decl = external._first_child
            while decl
              if decl.is_a?(XML::AttributeDecl) && (value = decl.default)
                ename = decl.instance_variable_get(:@elem_name)
                if ename
                  index ||= {}
                  (index[ename] ||= []) << [decl._name, value]
                end
              end
              decl = decl._next_sibling
            end
          end
          index
        end

        def _each_default_attribute(elem)
          return unless @default_attrs
          entries = @default_attrs[elem._name]
          return unless entries

          i = 0
          len = entries.length
          while i < len
            entry = entries[i]
            name = entry[0]
            value = entry[1]
            if name.start_with?("xml:")
              prefix = "xml"
              local = name.byteslice(4..)
              uri = XML_NS_URI
            elsif (colon = name.index(":"))
              prefix = name.byteslice(0, colon)
              local = name.byteslice(colon + 1..)
              ns = elem.namespace_scopes.find { |scope| scope.prefix == prefix }
              uri = ns && ns.href
            else
              prefix = nil
              local = name
              uri = nil
            end
            yield name, local, prefix, uri, value
            i += 1
          end
        end

        def _has_raw_attribute?(elem, local, uri)
          raw = elem._attrs
          return false unless raw

          i = 0
          while i < raw.length
            if raw[i] == local
              ns = raw[i + 2]
              return true if uri ? (ns && ns.href == uri) : ns.nil?
            end
            i += 4
          end
          false
        end

        def _xml_base_uri_join(base, reference)
          base_uri = URI.parse(base)
          ref_uri = URI.parse(reference)
          return ref_uri.to_s if ref_uri.scheme || ref_uri.host
          return URI.join(base, reference).to_s if base_uri.scheme

          path = if ref_uri.path.nil? || ref_uri.path.empty?
            base_uri.path
          elsif ref_uri.path.start_with?("/")
            ref_uri.path
          elsif base_uri.host && (base_uri.path.nil? || base_uri.path.empty?)
            "/#{ref_uri.path}"
          else
            base_path = base_uri.path || ""
            slash = base_path.rindex("/")
            (slash ? base_path.byteslice(0, slash + 1) : "") + ref_uri.path
          end
          path = _xml_base_remove_dot_segments(path)
          query = if ref_uri.path.nil? || ref_uri.path.empty?
            ref_uri.query || base_uri.query
          else
            ref_uri.query
          end
          URI::Generic.build(
            scheme: base_uri.scheme,
            userinfo: base_uri.userinfo,
            host: base_uri.host,
            port: base_uri.port,
            path: path,
            query: query,
            fragment: ref_uri.fragment,
          ).to_s
        end

        def _xml_base_remove_dot_segments(path)
          absolute = path.start_with?("/")
          trailing = path.end_with?("/") || path.end_with?("/.") || path.end_with?("/..") || path == "." || path == ".."
          segments = path.split("/", -1)
          segments.shift if absolute
          output = []
          segments.each do |segment|
            if segment == "."
              next
            elsif segment == ".."
              if !output.empty? && output[-1] != ".."
                output.pop
              elsif !absolute
                output << segment
              end
            else
              output << segment
            end
          end
          normalized = (absolute ? "/" : "") + output.join("/")
          normalized << "/" if trailing && !normalized.empty? && !normalized.end_with?("/")
          normalized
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
          len = str.bytesize
          if Serializer::HAS_ERB_ESCAPE && len > 16
            if str.byteindex("&").nil? && str.byteindex("<").nil? && str.byteindex(">").nil? && str.byteindex("\r").nil?
              @buf.append_as_bytes(str)
              return
            elsif str.byteindex('"').nil? && str.byteindex("'").nil? && str.byteindex("\r").nil?
              @buf.append_as_bytes(Serializer::ERB_ESCAPE.html_escape(str))
              return
            end
          end
          i = 0
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
              append_text_escaped_slow(str, i, len)
              return
            end
            i += 1
          end
          @buf.append_as_bytes(str)
        end

        def append_text_escaped_slow(str, first, len)
          buf = @buf
          buf.append_as_bytes(str.byteslice(0, first)) if first > 0
          seg = first
          i = first
          while i < len
            b = str.getbyte(i)
            if b == 38 || b == 60 || b == 62 || b == 13
              buf.append_as_bytes(str.byteslice(seg, i - seg)) if i > seg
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
          buf.append_as_bytes(str.byteslice(seg, len - seg)) if seg < len
        end

        def escape_c14n_attr(str)
          return "" if str.nil? || str.empty?
          len = str.bytesize
          if Serializer::HAS_ERB_ESCAPE && len > 16
            es = Serializer::ERB_ESCAPE.html_escape(str)
            if es.equal?(str)
              if str.byteindex("\n").nil? && str.byteindex("\t").nil? && str.byteindex("\r").nil?
                return str
              end
            elsif str.byteindex(">").nil? && str.byteindex("'").nil? && str.byteindex("\n").nil? && str.byteindex("\t").nil? && str.byteindex("\r").nil?
              return es
            end
          end
          i = 0
          while i < len
            b = str.getbyte(i)
            if b <= 60 && (b == 38 || b == 60 || b == 34 || b == 9 || b == 10 || b == 13)
              return escape_c14n_attr_slow(str, i, len)
            end
            i += 1
          end
          str
        end

        def escape_c14n_attr_slow(str, first, len)
          out = Pure::BinaryBuffer.new(len + 16)
          out.append_as_bytes(str.byteslice(0, first)) if first > 0
          seg = first
          i = first
          while i < len
            b = str.getbyte(i)
            if b == 38 || b == 60 || b == 34 || b == 9 || b == 10 || b == 13
              out.append_as_bytes(str.byteslice(seg, i - seg)) if i > seg
              if b == 38
                out << "&amp;"
              elsif b == 60
                out << "&lt;"
              elsif b == 34
                out << "&quot;"
              elsif b == 9
                out << "&#x9;"
              elsif b == 10
                out << "&#xA;"
              else
                out << "&#xD;"
              end
              seg = i + 1
            end
            i += 1
          end
          out.append_as_bytes(str.byteslice(seg, len - seg)) if seg < len
          out
        end

        def append_cr_escaped(str)
          return if str.nil? || str.empty?
          if str.byteindex("\r")
            @buf.append_as_bytes(str.gsub("\r", "&#xD;"))
          else
            @buf.append_as_bytes(str)
          end
        end
      end
    end
  end
end
