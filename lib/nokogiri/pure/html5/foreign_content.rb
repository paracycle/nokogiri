# frozen_string_literal: true

require_relative "constants"

module Nokogiri
  module Pure
    module Html5
      # The tree-construction rules used while the current node is in SVG or MathML.
      module ForeignContent
        include Constants

        def mathml_text_integration_point?(node, tag_id, ns)
          ns == NS_MATHML && tag_id && (TAG_FLAGS[tag_id] & FLAG_MATHML_TEXT_INT) != 0
        end

        def html_integration_point?(node, tag_id, ns)
          return false unless node

          if ns == NS_SVG
            return tag_id && (TAG_FLAGS[tag_id] & FLAG_SVG_HTML_INT) != 0
          end
          return false unless ns == NS_MATHML && tag_id == TAG_ANNOTATION_XML
          return true if @context_is_html_int && node.equal?(@context_node)

          encoding = node["encoding"] if node.respond_to?(:[])
          ascii_equal?(encoding, "text/html") || ascii_equal?(encoding, "application/xhtml+xml")
        end

        def foreign_start_tag(tag_id, name, attrs, attr_len, self_closing, line)
          breakout = tag_id && (TAG_FLAGS[tag_id] & FLAG_FOREIGN_BREAKOUT) != 0
          if tag_id == TAG_FONT
            breakout ||= foreign_attr_present?(attrs, attr_len, "color") ||
              foreign_attr_present?(attrs, attr_len, "face") || foreign_attr_present?(attrs, attr_len, "size")
          end
          if breakout
            parse_error("html start tag in foreign content", line, 1)
            pop_until_foreign_breakout_point
            return process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, 1)
          end

          ns = adjusted_current_ns
          node = create_element_for_token(tag_id, name, attrs, attr_len, ns, line)
          insert_element_node(node, tag_id, ns)
          if self_closing
            pop_open_element
            acknowledge_self_closing!
          end
          node
        end

        def foreign_end_tag(tag_id, name, line)
          if tag_id == TAG_BR || tag_id == TAG_P
            parse_error("html end tag in foreign content", line, 1)
            pop_until_foreign_breakout_point
            return process_end_tag_in_mode(@mode, tag_id, name, line)
          end

          index = @open_nodes.length - 1
          if index >= 0 && !ascii_equal?(@open_nodes[index]._name, name)
            parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, 1)
          end
          while index >= 0
            node = @open_nodes[index]
            node_ns = @open_ns[index]
            return nil if index == 0
            if ascii_equal?(node._name, name)
              if node_ns == NS_HTML
                return process_end_tag_in_mode(@mode, tag_id, name, line)
              end
              while @open_nodes.length > index
                pop_open_element
              end
              return nil
            end
            if node_ns == NS_HTML
              return process_end_tag_in_mode(@mode, tag_id, name, line)
            end

            index -= 1
          end
          nil
        end

        def foreign_chars(str, line)
          @frameset_ok = false unless ascii_whitespace?(str)
          insert_character_str(str, line)
        end

        def foreign_null(line)
          parse_error("unexpected-null-character", line, 1)
          insert_character_str("\uFFFD", line)
        end

        def foreign_cdata(str, line)
          @frameset_ok = false unless ascii_whitespace?(str)
          target = current_node
          last = target ? target._last_child : nil
          if last && last._node_type == 3
            content = last._content
            if content.frozen?
              last._content = (+content) << str
            else
              content << str
            end
            return last
          elsif last && last._node_type == 4
            content = last._content
            if content.frozen?
              last._content = (+content) << str
            else
              content << str
            end
            return last
          end
          node = Nokogiri::XML::CDATA._fast_new(@doc, str, line)
          insert_node_at_appropriate_location(node)
          node
        end

        def foreign_comment(data, line, target_parent = nil)
          insert_comment(data, line, target_parent)
        end

        def attach_foreign_namespaces(target_elem)
          defs = target_elem._ns_defs
          defs = [] unless defs
          namespaces = [@ns_svg, @ns_math, @ns_xmlns, @ns_xlink]
          index = 0
          while index < namespaces.length
            namespace = namespaces[index]
            if namespace
              present = false
              scan = 0
              while scan < defs.length
                current = defs[scan]
                if current.prefix == namespace.prefix && current.href == namespace.href
                  present = true
                  break
                end
                scan += 1
              end
              defs << namespace unless present
            end
            index += 1
          end
          target_elem._ns_defs = defs unless defs.empty?
          target_elem
        end

        def attach_used_foreign_namespaces(target_elem)
          used_svg = false
          used_math = false
          used_xmlns = false
          used_xlink = false
          stack = [target_elem]
          while (cur = stack.pop)
            if cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
              ns = cur._namespace
              if ns
                used_svg = true if ns.equal?(@ns_svg)
                used_math = true if ns.equal?(@ns_math)
              end
              attrs = cur._attrs
              if attrs
                i = 2
                alen = attrs.length
                while i < alen
                  ans = attrs[i]
                  if ans
                    used_xmlns = true if ans.equal?(@ns_xmlns)
                    used_xlink = true if ans.equal?(@ns_xlink)
                  end
                  i += 4
                end
              end
              ch = cur._first_child
              while ch
                stack << ch if ch._node_type == Nokogiri::XML::Node::ELEMENT_NODE
                ch = ch._next_sibling
              end
            end
          end
          return target_elem unless used_svg || used_math || used_xmlns || used_xlink

          defs = target_elem._ns_defs || []
          namespaces = [
            used_svg ? @ns_svg : nil,
            used_math ? @ns_math : nil,
            used_xmlns ? @ns_xmlns : nil,
            used_xlink ? @ns_xlink : nil,
          ]
          index = 0
          while index < namespaces.length
            namespace = namespaces[index]
            if namespace
              present = false
              scan = 0
              while scan < defs.length
                current = defs[scan]
                if current.prefix == namespace.prefix && current.href == namespace.href
                  present = true
                  break
                end
                scan += 1
              end
              defs << namespace unless present
            end
            index += 1
          end
          target_elem._ns_defs = defs unless defs.empty?
          target_elem
        end

        private

        def pop_until_foreign_breakout_point
          minimum = @in_fragment ? 1 : 0
          while @open_nodes.length > minimum
            node = current_node
            ns = current_ns
            tag_id = current_tag
            break if ns == NS_HTML || mathml_text_integration_point?(node, tag_id, ns) || html_integration_point?(node, tag_id, ns)

            pop_open_element
          end
        end

        def foreign_attr_present?(attrs, attr_len, expected)
          return false unless attrs

          count = attr_len || 0
          if attrs.is_a?(Hash)
            return attrs.key?(expected)
          elsif count <= 0
            count = attrs.length
          end
          if attrs[0].is_a?(Array)
            index = 0
            while index < count
              pair = attrs[index]
              return true if pair && ascii_equal?(pair[0].to_s, expected)
              index += 1
            end
          else
            index = 0
            while index + 1 < attrs.length && (attr_len.nil? || index / 2 < count)
              return true if ascii_equal?(attrs[index].to_s, expected)
              index += 2
            end
          end
          false
        end

        def ascii_equal?(left, right)
          return false unless left && left.bytesize == right.bytesize

          index = 0
          while index < left.bytesize
            byte = left.getbyte(index)
            byte += 32 if byte >= 65 && byte <= 90
            other = right.getbyte(index)
            other += 32 if other >= 65 && other <= 90
            return false unless byte == other
            index += 1
          end
          true
        end
      end
    end
  end
end
