# frozen_string_literal: true

require "uri"

module Nokogiri
  module Pure
    # Pure-Ruby W3C XInclude 1.0 processor (2001 and 2003 namespaces).
    module XInclude
      XI_NS_2001 = "http://www.w3.org/2001/XInclude"
      XI_NS_2003 = "http://www.w3.org/2003/XInclude"
      MAX_DEPTH  = 40

      class << self
        def process(target, options_int, safe_copy: true)
          if xinclude_element?(target) && target._parent.nil?
            raise RuntimeError, "cannot process xinclude on an unlinked node"
          end

          doc = target.document
          base_url = compute_base_url(target, doc)
          active_documents = {}
          if (key = document_key(doc.url))
            active_documents[key] = doc
          end

          process_node(
            target,
            doc,
            doc,
            options_int,
            safe_copy,
            base_url,
            active_documents,
            [],
            [],
            0,
            base_is_effective: target._node_type == XML::Node::ELEMENT_NODE,
            base_is_directory: xml_base_context?(target),
          )
          target
        end

        private

        def xinclude_element?(node)
          return false unless node && node._node_type == XML::Node::ELEMENT_NODE && node._name == "include"
          ns = node._namespace
          return false unless ns
          href = ns.href
          href == XI_NS_2001 || href == XI_NS_2003
        end

        def xinclude_fallback?(node)
          return false unless node && node._node_type == XML::Node::ELEMENT_NODE && node._name == "fallback"
          ns = node._namespace
          return false unless ns
          href = ns.href
          href == XI_NS_2001 || href == XI_NS_2003
        end

        def process_node(node, doc, context_document, options_int, safe_copy, current_base, active_documents, active_targets, active_includes, depth, base_is_effective: false, base_is_directory: false, emit_markers: true)
          if xinclude_element?(node)
            expand_include(node, doc, context_document, options_int, safe_copy, current_base, active_documents, active_targets, active_includes, depth, emit_markers: emit_markers)
            return
          end

          # Update base if element defines xml:base
          next_base = current_base
          next_base_is_directory = base_is_directory
          if node._node_type == XML::Node::ELEMENT_NODE && !base_is_effective
            if (xb = node._get_attr_with_ns_raw("base", XML::Node::XML_NS_URI))
              next_base = resolve_base_attribute(xb, current_base, base_is_directory)
              next_base_is_directory = xb.include?("/")
            end
          end

          # Collect current children first so mutations during substitution don't break iteration
          children = []
          c = node._first_child
          while c
            children << c
            c = c._next_sibling
          end

          children.each do |child|
            next unless child._node_type == XML::Node::ELEMENT_NODE
            process_node(child, doc, context_document, options_int, safe_copy, next_base, active_documents, active_targets, active_includes, depth, base_is_directory: next_base_is_directory, emit_markers: emit_markers)
          end
        end

        def expand_include(inc_node, doc, context_document, options_int, safe_copy, current_base, active_documents, active_targets, active_includes, depth, emit_markers:)
          unless inc_node._parent
            raise RuntimeError, "cannot process xinclude on an unlinked node"
          end

          if depth >= MAX_DEPTH - 1
            replace_node_with_list(inc_node, []) unless active_includes.empty?
            raise XML::SyntaxError.new("XInclude recursion depth exceeded", level: 3)
          end

          href = inc_node["href"]
          parse_mode = inc_node["parse"] || "xml"
          xpointer = inc_node["xpointer"]
          encoding = inc_node["encoding"]
          uri_part, uri_fragment = split_href(href)
          xi_namespace = inc_node._namespace&.href

          replacement_nodes = []
          selected_targets = []
          source_documents = active_documents
          error_msg = nil

          begin
            if uri_fragment && xi_namespace == XI_NS_2003
              ensure_include_namespace_definition(inc_node)
              error_msg = "Invalid fragment identifier in URI #{href}; use the xpointer attribute"
            elsif (options_int & XML::ParseOptions::NONET) != 0 && network_uri?(uri_part)
              error_msg = "XInclude: network access disabled for #{href}"
            elsif parse_mode == "text"
              if uri_part.nil? || uri_part.empty?
                error_msg = "XInclude: missing href attribute"
              else
                resolved_path = resolve_file_path(uri_part, current_base)
                if resolved_path.nil? || !File.file?(resolved_path)
                  error_msg = "could not load #{href}, and no fallback was found"
                else
                  enc = encoding ? (EncodingHandler.resolve_encoding(encoding) || Encoding::UTF_8) : Encoding::UTF_8
                  content = File.read(resolved_path, encoding: enc)
                  content = content.encode(Encoding::UTF_8) unless content.encoding == Encoding::UTF_8
                  if valid_xml_10_characters?(content)
                    txt = XML::Text._fast_new(doc, content, 0)
                    doc.decorate(txt) if doc._has_decorators?
                    replacement_nodes = [txt]
                  else
                    error_msg = "#{href} contains invalid char"
                  end
                end
              end
            elsif parse_mode == "xml"
              effective_xpointer = xpointer
              if (effective_xpointer.nil? || effective_xpointer.empty?) && uri_fragment && !uri_fragment.empty?
                effective_xpointer = normalize_uri_fragment(uri_fragment)
              end

              source_doc = nil
              resolved_path = nil
              if uri_part.nil? || uri_part.empty?
                source_doc = context_document if effective_xpointer && !effective_xpointer.empty?
                error_msg = "XInclude: missing href attribute" unless source_doc
              else
                resolved_path = resolve_file_path(uri_part, current_base)
                if resolved_path.nil? || !File.file?(resolved_path)
                  error_msg = "could not load #{href}, and no fallback was found"
                else
                  source_doc = active_documents[document_key(resolved_path)]
                  unless source_doc
                    child_opts = options_int & ~XML::ParseOptions::XINCLUDE
                    child_opts |= XML::ParseOptions::DTDLOAD if effective_xpointer && !effective_xpointer.empty?
                    raw = File.binread(resolved_path)
                    source_doc = XML::Document.parse(raw, resolved_path, encoding, child_opts)
                  end
                end
              end

              if source_doc && !error_msg
                selected_targets = if effective_xpointer && !effective_xpointer.empty?
                  select_xpointer(source_doc, effective_xpointer)
                elsif source_doc.root
                  [source_doc.root]
                else
                  []
                end

                if selected_targets.any? { |selected| active_targets.any? { |active| active.equal?(selected) } || contains_active_include?(selected, active_includes, active_targets, context_document) }
                  error_msg = "inclusion loop detected"
                else
                  copy_external_subset_for_xpointer(doc, source_doc, effective_xpointer)
                  replacement_nodes = selected_targets.map do |selected|
                    copy = adopt_copy(selected, doc)
                    fixup_base(selected, copy, current_base, options_int)
                    copy
                  end
                  if (key = document_key(resolved_path))
                    source_documents = active_documents.dup
                    source_documents[key] = source_doc
                  end
                end
              end
            else
              error_msg = "XInclude: invalid parse attribute value '#{parse_mode}'"
            end
          rescue StandardError => e
            error_msg = "XInclude error loading #{href}: #{e.message}"
          end

          if error_msg
            fallback = find_fallback(inc_node)
            if fallback
              fb_nodes = copy_fallback_children(fallback, inc_node, doc, current_base, options_int)
              replace_node_with_list(inc_node, include_markers(inc_node, fb_nodes, doc, options_int, emit_markers, fallback: true))
              fb_nodes.each do |n|
                if n._node_type == XML::Node::ELEMENT_NODE
                  base, base_directory = effective_node_base_context(n, current_base)
                  process_node(n, doc, context_document, options_int, safe_copy, base, active_documents, active_targets, active_includes + [inc_node], depth + 1, base_is_effective: true, base_is_directory: base_directory, emit_markers: false)
                end
              end
              return
            end
            if error_msg.include?("contains invalid char")
              replace_node_with_list(inc_node, include_markers(inc_node, [], doc, options_int, emit_markers))
            elsif error_msg.include?("inclusion loop detected") && !active_includes.empty?
              replace_node_with_list(inc_node, [])
            end
            raise XML::SyntaxError.new("XInclude: #{error_msg}", level: 3)
          end

          replace_node_with_list(inc_node, include_markers(inc_node, replacement_nodes, doc, options_int, emit_markers))

          if parse_mode == "xml" && !replacement_nodes.empty?
            next_targets = active_targets + selected_targets
            replacement_nodes.each_with_index do |node, index|
              next unless node._node_type == XML::Node::ELEMENT_NODE
              base, base_directory = effective_node_base_context(selected_targets[index], current_base)
              nested_emit_markers = !context_document.equal?(doc) || !source_doc.equal?(context_document)
              process_node(node, doc, source_doc, options_int, safe_copy, base, source_documents, next_targets, active_includes + [inc_node], depth + 1, base_is_effective: true, base_is_directory: base_directory, emit_markers: nested_emit_markers)
            end
          end
        end

        def split_href(href)
          return [nil, nil] if href.nil?
          return [href, nil] unless href.include?("#")

          href.split("#", 2)
        end

        def network_uri?(uri)
          uri && uri.match?(/\A(?:https?|ftp):\/\//i)
        end

        def normalize_uri_fragment(fragment)
          decoded = if fragment.include?("%")
            fragment.b.gsub(/%([0-9A-Fa-f]{2})/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8)
          else
            fragment
          end
          if decoded.start_with?("xpointer(") && decoded.end_with?("))")
            decoded = decoded[0...-1]
          end
          decoded
        end

        def valid_xml_10_characters?(string)
          return false unless string.valid_encoding?

          string.each_codepoint.all? do |codepoint|
            codepoint == 0x9 || codepoint == 0xA || codepoint == 0xD ||
              (0x20..0xD7FF).cover?(codepoint) || (0xE000..0xFFFD).cover?(codepoint) ||
              (0x10000..0x10FFFF).cover?(codepoint)
          end
        end

        def document_key(path)
          return nil if path.nil? || path.empty?
          return nil if path.match?(/\A[a-z][a-z0-9+.-]*:/i) && !path.start_with?("file://")

          local_path = path.start_with?("file://") ? resolve_file_path(path, nil) : path
          File.expand_path(local_path)
        end

        def contains_active_include?(node, active_includes, active_targets, context_document)
          if xinclude_element?(node) && active_includes.any? { |active| active.equal?(node) }
            return true
          end

          if node._name == "include" && node._namespace && (xpointer = node["xpointer"]) && !xpointer.empty?
            selected = select_xpointer(context_document, xpointer)
            return selected.any? { |candidate| active_targets.any? { |active| active.equal?(candidate) } }
          end

          child = node._first_child
          while child
            return true if contains_active_include?(child, active_includes, active_targets, context_document)
            child = child._next_sibling
          end
          false
        end

        def include_markers(inc_node, replacement_nodes, doc, options_int, emit_markers, fallback: false)
          return replacement_nodes unless emit_markers
          return replacement_nodes if (options_int & XML::ParseOptions::NOXINCNODE) != 0

          start = new_include_marker(inc_node, doc, XML::Node::XINCLUDE_START)
          start.remove_attribute("href") if fallback
          ending = new_include_marker(inc_node, doc, XML::Node::XINCLUDE_END)
          [start, *replacement_nodes, ending]
        end

        def new_include_marker(inc_node, doc, type)
          marker = XML::Node.allocate._init_node(doc, type, "include", nil, inc_node._line)
          marker.define_singleton_method(:content) { nil }
          marker._namespace = inc_node._namespace
          marker._ns_defs = inc_node._ns_defs&.dup
          if (attrs = inc_node._attrs)
            copied_attrs = attrs.dup
            i = 0
            while i < copied_attrs.length
              value = copied_attrs[i + 1]
              copied_attrs[i + 1] = value.dup unless value.nil? || value.frozen?
              copied_attrs[i + 3] = nil
              i += 4
            end
            marker._attrs = copied_attrs
          end
          doc.decorate(marker) if doc._has_decorators?
          marker
        end

        def ensure_include_namespace_definition(inc_node)
          namespace = inc_node._namespace
          return unless namespace

          definitions = inc_node._ns_defs
          return if definitions && definitions.any? { |ns| ns.prefix == namespace.prefix && ns.href == namespace.href }

          inc_node._ns_defs = definitions ? definitions + [namespace] : [namespace]
        end

        def copy_external_subset_for_xpointer(doc, source_doc, xpointer)
          return if xpointer.nil? || xpointer.empty? || doc.internal_subset
          return unless source_doc.internal_subset || source_doc.external_subset
          return unless doc.root

          doc.create_internal_subset(doc.root._name, nil, nil)
        end

        def fixup_base(source, copy, target_base, options_int)
          return unless source._node_type == XML::Node::ELEMENT_NODE
          return if (options_int & XML::ParseOptions::NOBASEFIX) != 0 || target_base.nil?

          source_base = compute_base_url(source, source._document)
          return unless source_base

          if source_base == target_base
            remove_xml_base(copy)
            return
          end

          relative_base = relative_base_uri(source_base, target_base)
          if relative_base && relative_base.include?("/")
            copy._set_attr_with_ns_raw("base", relative_base, copy._document._xml_namespace)
          else
            remove_xml_base(copy)
          end
        end

        def remove_xml_base(node)
          node.attribute_with_ns("base", XML::Node::XML_NS_URI)&.remove
        end

        def relative_base_uri(source_base, target_base)
          source_uri = base_uri(source_base)
          target_uri = base_uri(target_base)
          source_uri.route_from(target_uri).to_s
        rescue URI::Error, ArgumentError
          source_base
        end

        def base_uri(value)
          if value.match?(/\A[a-z][a-z0-9+.-]*:/i)
            URI.parse(value)
          else
            URI::File.build(path: File.expand_path(value))
          end
        end

        def effective_node_base_context(node, default_base)
          [compute_base_url(node, node._document) || default_base, xml_base_context?(node)]
        end

        def xml_base_context?(node)
          current = node
          while current && current._node_type == XML::Node::ELEMENT_NODE
            if (xml_base = current._get_attr_with_ns_raw("base", XML::Node::XML_NS_URI))
              return xml_base.include?("/")
            end
            current = current._parent
          end
          false
        end

        def find_fallback(inc_node)
          c = inc_node._first_child
          while c
            return c if xinclude_fallback?(c)
            c = c._next_sibling
          end
          nil
        end

        def copy_fallback_children(fallback, inc_node, doc, current_base, options_int)
          result = []
          c = fallback._first_child
          while c
            copy = adopt_copy(c, doc)
            reconcile_ancestor_namespaces(copy, c, inc_node, doc)
            fixup_base(c, copy, current_base, options_int)
            result << copy
            c = c._next_sibling
          end
          result
        end

        def reconcile_ancestor_namespaces(copy, orig, context_node, doc)
          return unless copy._node_type == XML::Node::ELEMENT_NODE

          if orig._namespace
            pref = orig._namespace.prefix
            href = orig._namespace.href
            # Check if copy already has a namespace matching pref/href
            unless copy._namespace && copy._namespace.href == href
              resolved = copy._lookup_namespace(pref) || context_node._lookup_namespace(pref)
              if resolved && resolved.href == href
                copy._namespace = resolved
              else
                ns = XML::Namespace.new(doc, pref, href)
                copy._ns_defs = (copy._ns_defs ? copy._ns_defs + [ns] : [ns])
                copy._namespace = ns
              end
            end
          end

          cc = copy._first_child
          oc = orig._first_child
          while cc && oc
            reconcile_ancestor_namespaces(cc, oc, context_node, doc) if cc._node_type == XML::Node::ELEMENT_NODE
            cc = cc._next_sibling
            oc = oc._next_sibling
          end
        end

        def adopt_copy(node, target_doc)
          copied = node.dup(1)
          copied._adopt_into_document(target_doc) unless copied._document.equal?(target_doc)
          restore_marker_content(copied)
          copied
        end

        def restore_marker_content(node)
          if node._node_type == XML::Node::XINCLUDE_START || node._node_type == XML::Node::XINCLUDE_END
            node.define_singleton_method(:content) { nil }
          end
          child = node._first_child
          while child
            restore_marker_content(child)
            child = child._next_sibling
          end
        end

        def replace_node_with_list(inc_node, new_nodes)
          parent = inc_node._parent
          prv = inc_node._prev_sibling
          nxt = inc_node._next_sibling

          # Detach inc_node cleanly without disturbing its children or namespace definitions
          inc_node._parent = nil
          inc_node._prev_sibling = nil
          inc_node._next_sibling = nil

          if new_nodes.nil? || new_nodes.empty?
            if prv
              prv._next_sibling = nxt
            else
              parent._first_child = nxt
            end
            if nxt
              nxt._prev_sibling = prv
            else
              parent._last_child = prv
            end
            return
          end

          # Link new_nodes chain in place of inc_node
          first_new = new_nodes.first
          last_new = new_nodes.last

          i = 0
          nlen = new_nodes.length
          while i < nlen
            cur = new_nodes[i]
            cur.unlink if cur._parent
            cur._parent = parent
            cur._prev_sibling = i == 0 ? prv : new_nodes[i - 1]
            cur._next_sibling = i == nlen - 1 ? nxt : new_nodes[i + 1]
            i += 1
          end

          if prv
            prv._next_sibling = first_new
          else
            parent._first_child = first_new
          end
          if nxt
            nxt._prev_sibling = last_new
          else
            parent._last_child = last_new
          end
        end

        def compute_base_url(node, doc)
          cur = node
          chain = []
          while cur && cur._node_type == XML::Node::ELEMENT_NODE
            if (xb = cur._get_attr_with_ns_raw("base", XML::Node::XML_NS_URI))
              chain << xb
            end
            cur = cur._parent
          end
          base = doc.url
          base_is_directory = false
          chain.reverse_each do |rel|
            base = resolve_base_attribute(rel, base, base_is_directory)
            base_is_directory = rel.include?("/")
          end
          base
        end

        def resolve_base_attribute(href, base, base_is_directory)
          return resolve_href(href, base) unless base_is_directory
          return href if base.nil? || base.empty? || href.start_with?("/", "file://", "http://", "https://")

          if href.start_with?("../../")
            if base.start_with?("file://", "http://", "https://")
              uri = URI.parse(base)
              uri.path = "#{uri.path}/" unless uri.path.end_with?("/")
              URI.join(uri.to_s, href).to_s
            else
              File.expand_path(href, base)
            end
          elsif href.start_with?("../")
            base_uri = base.start_with?("file://", "http://", "https://") ? URI.parse(base) : URI::File.build(path: File.expand_path(base))
            URI.join(base_uri.to_s, href).to_s.then { |resolved| base.start_with?("file://", "http://", "https://") ? resolved : URI.parse(resolved).path }
          else
            resolve_href(href, base)
          end
        rescue URI::Error, ArgumentError
          href
        end

        def resolve_href(href, base)
          return href if base.nil? || base.empty?
          return href if href.start_with?("/", "file://", "http://", "https://")

          if base.start_with?("file://", "http://", "https://")
            URI.join(base, href).to_s
          else
            File.expand_path(href, File.dirname(base))
          end
        rescue URI::InvalidURIError
          href
        end

        def resolve_file_path(href, base)
          if href.start_with?("file://")
            uri = URI.parse(href)
            path = URI.decode_www_form_component(uri.path)
            return path
          end

          return href if href.start_with?("/")

          if base && !base.empty?
            base_path = if base.start_with?("file://")
              URI.decode_www_form_component(URI.parse(base).path)
            else
              base
            end
            dir = File.directory?(base_path) ? base_path : File.dirname(base_path)
            return File.expand_path(href, dir)
          end

          File.expand_path(href)
        rescue URI::InvalidURIError
          href.sub(/\Afile:\/\/+/, "/")
        end

        def select_xpointer(doc, expr)
          expr = expr.strip
          if expr.start_with?("element(") && expr.end_with?(")")
            inner = expr[8..-2]
            if inner.start_with?("/")
              cur = doc
              inner.split("/").reject(&:empty?).each do |seg|
                idx = Integer(seg)
                elems = cur.element_children
                cur = elems[idx - 1]
                return [] unless cur
              end
              return [cur]
            end
          end
          if expr.start_with?("xpointer(") && expr.end_with?(")")
            xpath_expr = expr[9..-2]
            return doc.xpath(xpath_expr).to_a
          end
          # Barename ID lookup
          if (r = doc.root)
            found = find_by_id(r, expr)
            return found ? [found] : []
          end
          []
        end

        def find_by_id(node, target_id)
          return node if node["id"] == target_id || node._get_attr_with_ns_raw("id", XML::Node::XML_NS_URI) == target_id

          c = node._first_child
          while c
            if c._node_type == XML::Node::ELEMENT_NODE
              res = find_by_id(c, target_id)
              return res if res
            end
            c = c._next_sibling
          end
          nil
        end
      end
    end
  end
end
