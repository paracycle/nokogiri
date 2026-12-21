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
          seen = {}
          seen[File.expand_path(base_url)] = true if base_url && File.file?(base_url)

          process_node(target, doc, options_int, safe_copy, base_url, seen, 0)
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

        def process_node(node, doc, options_int, safe_copy, current_base, seen, depth)
          if xinclude_element?(node)
            expand_include(node, doc, options_int, safe_copy, current_base, seen, depth)
            return
          end

          # Update base if element defines xml:base
          next_base = current_base
          if node._node_type == XML::Node::ELEMENT_NODE
            if (xb = node._get_attr_with_ns_raw("base", XML::Node::XML_NS_URI))
              next_base = resolve_href(xb, current_base)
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
            process_node(child, doc, options_int, safe_copy, next_base, seen, depth)
          end
        end

        def expand_include(inc_node, doc, options_int, safe_copy, current_base, seen, depth)
          parent = inc_node._parent
          unless parent
            raise RuntimeError, "cannot process xinclude on an unlinked node"
          end

          if depth >= MAX_DEPTH
            raise XML::SyntaxError.new("XInclude recursion depth exceeded", level: 3)
          end

          href = inc_node["href"]
          parse_mode = inc_node["parse"] || "xml"
          xpointer = inc_node["xpointer"]
          encoding = inc_node["encoding"]

          replacement_nodes = nil
          error_msg = nil
          resolved_path = nil

          begin
            if href.nil? || href.empty?
              if parse_mode == "xml" && xpointer && !xpointer.empty?
                replacement_nodes = select_xpointer(doc, xpointer).map { |n| n.dup(1) }
              else
                error_msg = "XInclude: missing href attribute"
              end
            else
              if (options_int & XML::ParseOptions::NONET) != 0 && href.start_with?("http://", "https://", "ftp://")
                error_msg = "XInclude: network access disabled for #{href}"
              else
                resolved_path = resolve_file_path(href, current_base)
                if resolved_path.nil? || !File.file?(resolved_path)
                  error_msg = "could not load #{href}, and no fallback was found"
                elsif parse_mode == "text"
                  enc = encoding ? (EncodingHandler.resolve_encoding(encoding) || Encoding::UTF_8) : Encoding::UTF_8
                  content = File.read(resolved_path, encoding: enc)
                  content = content.encode(Encoding::UTF_8) unless content.encoding == Encoding::UTF_8
                  txt = XML::Text._fast_new(doc, content, 0)
                  doc.decorate(txt) if doc._has_decorators?
                  replacement_nodes = [txt]
                elsif parse_mode == "xml"
                  abs_path = File.expand_path(resolved_path)
                  if seen[abs_path] && (xpointer.nil? || xpointer.empty?)
                    error_msg = "XInclude: circular include detected for #{href}"
                  else
                    raw = File.binread(resolved_path)
                    child_opts = options_int & ~XML::ParseOptions::XINCLUDE
                    included_doc = XML::Document.parse(raw, resolved_path, encoding, child_opts)
                    if xpointer && !xpointer.empty?
                      selected = select_xpointer(included_doc, xpointer)
                      replacement_nodes = selected.map { |n| adopt_copy(n, doc) }
                    elsif included_doc.root
                      replacement_nodes = [adopt_copy(included_doc.root, doc)]
                    else
                      replacement_nodes = []
                    end
                  end
                else
                  error_msg = "XInclude: invalid parse attribute value '#{parse_mode}'"
                end
              end
            end
          rescue StandardError => e
            error_msg = "XInclude error loading #{href}: #{e.message}"
          end

          if error_msg
            fallback = find_fallback(inc_node)
            if fallback
              # Copy fallback children into doc, reconciling ancestor namespaces from inc_node's context!
              fb_nodes = copy_fallback_children(fallback, inc_node, doc)
              replace_node_with_list(inc_node, fb_nodes)
              # Recursively process any <xi:include> inside the fallback content!
              fb_nodes.each do |n|
                process_node(n, doc, options_int, safe_copy, current_base, seen, depth + 1) if n._node_type == XML::Node::ELEMENT_NODE
              end
              return
            else
              raise XML::SyntaxError.new(error_msg, level: 3)
            end
          end

          # Replace <xi:include> with included nodes (leaving inc_node intact & detached for safe_copy!)
          replace_node_with_list(inc_node, replacement_nodes)

          # Recursively expand any nested <xi:include> inside the newly included XML
          if parse_mode == "xml" && replacement_nodes && !replacement_nodes.empty?
            next_seen = seen.dup
            next_seen[File.expand_path(resolved_path)] = true if resolved_path
            next_base = resolved_path || current_base
            replacement_nodes.each do |n|
              process_node(n, doc, options_int, safe_copy, next_base, next_seen, depth + 1) if n._node_type == XML::Node::ELEMENT_NODE
            end
          end
        end

        def find_fallback(inc_node)
          c = inc_node._first_child
          while c
            return c if xinclude_fallback?(c)
            c = c._next_sibling
          end
          nil
        end

        def copy_fallback_children(fallback, inc_node, doc)
          result = []
          c = fallback._first_child
          while c
            copy = adopt_copy(c, doc)
            reconcile_ancestor_namespaces(copy, c, inc_node, doc)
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
          copied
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
          chain.reverse_each do |rel|
            base = resolve_href(rel, base)
          end
          base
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
