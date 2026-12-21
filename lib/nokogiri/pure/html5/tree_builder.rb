# frozen_string_literal: true

require_relative "constants"
require_relative "tokenizer"
require_relative "foreign_content"
require_relative "in_body"
require_relative "table_modes"

module Nokogiri
  module Pure
    module Html5
      class TreeBuilder
        include Constants
        include ForeignContent
        include InBody
        include TableModes

        ELEMENT_NODE = 1
        TEXT_NODE = 3
        ElementClass = Nokogiri::XML::Element
        TextClass = Nokogiri::XML::Text
        CommentClass = Nokogiri::XML::Comment
        DTDClass = Nokogiri::XML::DTD
        NamespaceClass = Nokogiri::XML::Namespace

        MODE_INITIAL = 0
        MODE_BEFORE_HTML = 1
        MODE_BEFORE_HEAD = 2
        MODE_IN_HEAD = 3
        MODE_IN_HEAD_NOSCRIPT = 4
        MODE_AFTER_HEAD = 5
        MODE_IN_BODY = 6
        MODE_TEXT = 7
        MODE_IN_TABLE = 8
        MODE_IN_TABLE_TEXT = 9
        MODE_IN_CAPTION = 10
        MODE_IN_COLGROUP = 11
        MODE_IN_TABLE_BODY = 12
        MODE_IN_ROW = 13
        MODE_IN_CELL = 14
        MODE_IN_SELECT = 15
        MODE_IN_SELECT_IN_TABLE = 16
        MODE_IN_TEMPLATE = 17
        MODE_AFTER_BODY = 18
        MODE_IN_FRAMESET = 19
        MODE_AFTER_FRAMESET = 20
        MODE_AFTER_AFTER_BODY = 21
        MODE_AFTER_AFTER_FRAMESET = 22

        [
          :MODE_INITIAL, :MODE_BEFORE_HTML, :MODE_BEFORE_HEAD, :MODE_IN_HEAD, :MODE_IN_HEAD_NOSCRIPT,
          :MODE_AFTER_HEAD, :MODE_IN_BODY, :MODE_TEXT, :MODE_IN_TABLE, :MODE_IN_TABLE_TEXT,
          :MODE_IN_CAPTION, :MODE_IN_COLGROUP, :MODE_IN_TABLE_BODY, :MODE_IN_ROW, :MODE_IN_CELL,
          :MODE_IN_SELECT, :MODE_IN_SELECT_IN_TABLE, :MODE_IN_TEMPLATE, :MODE_AFTER_BODY,
          :MODE_IN_FRAMESET, :MODE_AFTER_FRAMESET, :MODE_AFTER_AFTER_BODY, :MODE_AFTER_AFTER_FRAMESET,
        ].each do |mode_constant|
          Html5.const_set(mode_constant, const_get(mode_constant)) unless Html5.const_defined?(mode_constant, false)
        end

        class << self
          def parse_document(input, url, doc_class, max_attributes: 400, max_errors: 0, max_tree_depth: 400,
            parse_noscript_content_as_text: false)
            _parse_document_fast(input, url, doc_class, max_attributes, max_errors, max_tree_depth,
              parse_noscript_content_as_text)
          end

          def _parse_document_fast(input, url, doc_class, max_attributes, max_errors, max_tree_depth, scripting)
            doc = doc_class.allocate
            doc._init_document("1.0")
            doc._url = url if url
            doc.send(:initialize)
            builder = new(doc, nil, input, url, max_attributes, max_errors, max_tree_depth, scripting)
            builder.run
            if builder.has_foreign && (root = doc.root)
              builder.attach_foreign_namespaces(root)
            end
            doc._quirks_mode = builder.quirks_mode
            doc._decorate_children if doc._has_decorators?
            doc
          end

          def parse_fragment(fragment, input, context, max_attributes: 400, max_errors: 0, max_tree_depth: 400,
            parse_noscript_content_as_text: false)
            _parse_fragment_fast(fragment, input, context, max_attributes, max_errors, max_tree_depth,
              parse_noscript_content_as_text)
          end

          def _parse_fragment_fast(fragment, input, context, max_attributes, max_errors, max_tree_depth, scripting)
            doc = fragment.document
            builder = new(doc, fragment, input, nil, max_attributes, max_errors, max_tree_depth,
              scripting)
            builder.setup_fragment_context(context)
            builder.run

            root = builder.root_html
            child = root._first_child
            while child
              following = child._next_sibling
              child._parent = nil
              child._prev_sibling = nil
              child._next_sibling = nil
              fragment._append_child_fast(child)
              child = following
            end
            if builder.has_foreign
              child = fragment._first_child
              while child
                builder.attach_used_foreign_namespaces(child) if child._node_type == ELEMENT_NODE
                child = child._next_sibling
              end
            end
            if doc._has_decorators?
              child = fragment._first_child
              while child
                child.traverse { |n| doc.decorate(n) }
                child = child._next_sibling
              end
            end
            fragment._quirks_mode = builder.quirks_mode
            fragment.errors = builder.errors
            fragment
          end
        end

        attr_reader :quirks_mode, :errors, :root_html, :has_foreign

        def initialize(doc, fragment, input, url, max_attributes, max_errors, max_tree_depth, scripting)
          @doc = doc
          @fragment = fragment
          @in_fragment = !fragment.nil?
          @context_node = nil
          @context_tag_id = TAG_UNKNOWN
          @context_tag_name = nil
          @context_ns = NS_HTML
          @context_is_html_int = false
          @input = input || ""
          @url = url
          @max_errors = max_errors
          @max_tree_depth = max_tree_depth
          @max_attributes = max_attributes
          @scripting = !!scripting
          @errors = []
          @tokenizer = nil
          @mode = MODE_INITIAL
          @original_mode = MODE_INITIAL
          @template_modes = []
          @open_nodes = []
          @open_tags = []
          @open_ns = []
          @afe = []
          @head_element = nil
          @form_element = nil
          @frameset_ok = true
          @foster_parenting = false
          @quirks_mode = NO_QUIRKS
          @strip_leading_lf = false
          @pending_table_chars = nil
          @pending_table_has_non_ws = false
          @ack_self_closing = false
          @stopped = false
          @ns_svg = nil
          @ns_math = nil
          @ns_xlink = nil
          @ns_xmlns = nil
          @root_html = nil
          @has_foreign = false
        end

        def run
          @tokenizer = Tokenizer.new(@input, self, @max_attributes, @max_errors != 0)
          set_tokenizer_initial_state
          @tokenizer.run
          self
        end

        def setup_fragment_context(context)
          @quirks_mode = NO_QUIRKS
          if context.nil?
            @context_tag_name = "body"
            @context_tag_id = TAG_BODY
            @context_ns = NS_HTML
          elsif context.is_a?(String)
            prefix, local = context.split(":", 2)
            if local && (prefix == "svg" || prefix == "math")
              @context_tag_name = ascii_downcase(local)
              @context_tag_id = TAG_ID_BY_NAME[@context_tag_name] || TAG_UNKNOWN
              @context_ns = prefix == "svg" ? NS_SVG : NS_MATHML
            else
              @context_tag_name = ascii_downcase(context)
              @context_tag_id = TAG_ID_BY_NAME[@context_tag_name] || TAG_UNKNOWN
              @context_ns = NS_HTML
            end
          else
            @context_node = context
            cur = context
            form_ancestor = nil
            template_seen = false
            while cur
              if cur.respond_to?(:element?) && cur.element?
                name = cur.name
                raise TypeError, "element name must be a String" unless name.is_a?(String)

                ns_href = cur.respond_to?(:namespace) ? cur.namespace&.href : nil
                html_node = ns_href.nil? || ns_href == HTML_NS_URI
                if html_node && ascii_equal?(name, "template")
                  template_seen = true
                elsif html_node && !template_seen && ascii_equal?(name, "form")
                  form_ancestor ||= cur
                end
              end
              cur = cur.respond_to?(:parent) ? cur.parent : nil
            end
            context_name = context.respond_to?(:name) ? context.name : "body"
            context_name = "body" unless context_name.is_a?(String)
            @context_tag_name = ascii_downcase(context_name)
            @context_tag_id = TAG_ID_BY_NAME[@context_tag_name] || TAG_UNKNOWN
            href = context.respond_to?(:namespace) ? context.namespace&.href : nil
            @context_ns = href == SVG_NS_URI ? NS_SVG : (href == MATHML_NS_URI ? NS_MATHML : NS_HTML)
            if @context_ns == NS_MATHML && @context_tag_id == TAG_ANNOTATION_XML
              encoding = context["encoding"] if context.respond_to?(:[])
              @context_is_html_int = ascii_equal?(encoding, "text/html") ||
                ascii_equal?(encoding, "application/xhtml+xml")
            end
            if context.respond_to?(:document)
              document = context.document
              if defined?(Nokogiri::HTML5::Document) && document.is_a?(Nokogiri::HTML5::Document) && document.quirks_mode
                @quirks_mode = document.quirks_mode
              end
            end
            @form_element = form_ancestor
          end

          @has_foreign = true if @context_ns != NS_HTML
          @root_html = ElementClass._fast_new(@doc, "html", 0)
          @open_nodes << @root_html
          @open_tags << TAG_HTML
          @open_ns << NS_HTML
          if @context_ns == NS_HTML && @context_tag_id == TAG_TEMPLATE
            @template_modes << MODE_IN_TEMPLATE
          end
          set_tokenizer_initial_state
          reset_insertion_mode
          self
        end

        def stopped?
          @stopped
        end

        def current_node
          @open_nodes[-1]
        end

        def current_tag
          @open_tags[-1]
        end

        def current_ns
          @open_ns[-1]
        end

        def adjusted_current_node
          if @in_fragment && @open_nodes.length == 1
            @context_node || @root_html
          else
            current_node
          end
        end

        def adjusted_current_tag
          if @in_fragment && @open_nodes.length == 1
            @context_tag_id
          else
            current_tag
          end
        end

        def adjusted_current_ns
          if @in_fragment && @open_nodes.length == 1
            @context_ns
          else
            current_ns
          end
        end

        def in_foreign_content?
          !@open_nodes.empty? && adjusted_current_ns != NS_HTML
        end

        def record_error(code, message, line, col)
          return if @max_errors == 0
          return if @max_errors > 0 && @errors.length >= @max_errors

          source = source_line(line)
          column = col || 1
          rendered = message.to_s
          rendered = "#{rendered}\n#{source}\n#{' ' * [column - 1, 0].max}^" unless source.nil?
          @errors << Nokogiri::XML::SyntaxError.new(rendered, domain: 1, code: 1, level: 2, file: @url,
            line: line, column: col, str1: code)
          @doc.errors = @errors if @doc.respond_to?(:errors=)
        end

        def parse_error(message, line, col)
          record_error("generic-parser", message, line, col) if @max_errors != 0
        end

        def open_tags_summary
          "Currently open tags: #{@open_nodes.map(&:_name).join(', ')}."
        end

        def check_tree_depth!
          effective_depth = @open_nodes.length - (@in_fragment ? 1 : 0)
          if @max_tree_depth >= 0 && effective_depth >= @max_tree_depth
            raise ArgumentError, "Document tree depth limit exceeded"
          end
        end

        def create_element_for_token(tag_id, name, attrs, attr_len, ns, line)
          if ns == NS_HTML
            node = ElementClass._fast_new(@doc, name, line)
            if attr_len > 0
              if attr_len == 1
                node._attrs = [attrs[0], attrs[1], nil, nil]
              elsif attr_len == 2
                node._attrs = [attrs[0], attrs[1], nil, nil, attrs[2], attrs[3], nil, nil]
              elsif attr_len == 3
                node._attrs = [attrs[0], attrs[1], nil, nil, attrs[2], attrs[3], nil, nil,
                  attrs[4], attrs[5], nil, nil]
              else
                dst = Array.new(attr_len * 4)
                i = 0
                j = 0
                limit = attr_len * 2
                while i < limit
                  dst[j] = attrs[i]
                  dst[j + 1] = attrs[i + 1]
                  i += 2
                  j += 4
                end
                node._attrs = dst
              end
            end
            return node
          end

          @has_foreign = true
          final_name = name
          if ns == NS_SVG
            final_name = SVG_TAG_ADJUSTMENTS[name] || name
            @ns_svg ||= NamespaceClass.new(@doc, "svg", SVG_NS_URI)
          elsif ns == NS_MATHML
            @ns_math ||= NamespaceClass.new(@doc, "math", MATHML_NS_URI)
          end
          node = ElementClass._fast_new(@doc, final_name, line || 0)
          node._namespace = namespace_for(ns)
          return node unless attr_len && attr_len > 0

          index = 0
          while index < attr_len
            slot = index * 2
            raw_name = attrs[slot]
            value = attrs[slot + 1]
            if raw_name
              attr_name = raw_name
              if ns == NS_SVG
                attr_name = SVG_ATTR_ADJUSTMENTS[attr_name] || attr_name
              elsif ns == NS_MATHML
                attr_name = MATHML_ATTR_ADJUSTMENTS[attr_name] || attr_name
              end
              attr_ns = nil
              adjusted = FOREIGN_ATTR_ADJUSTMENTS[raw_name]
              if adjusted
                if adjusted[2] == :xml
                  attr_ns = @doc._xml_namespace
                  attr_name = adjusted[1]
                elsif adjusted[2] == :xlink
                  @ns_xlink ||= NamespaceClass.new(@doc, "xlink", XLINK_NS_URI)
                  attr_ns = @ns_xlink
                  attr_name = adjusted[1]
                elsif adjusted[2] == :xmlns
                  @ns_xmlns ||= NamespaceClass.new(@doc, "xmlns", XMLNS_NS_URI)
                  attr_ns = @ns_xmlns
                  attr_name = adjusted[1]
                end
              end
              unless attribute_already_present?(node._attrs, attr_name, attr_ns)
                node._add_attr_fast(attr_name, value, attr_ns)
              end
            end
            index += 1
          end
          node
        end

        def insert_html_element(tag_id, name, attrs, attr_len, line)
          open_nodes = @open_nodes
          depth = open_nodes.length
          if @max_tree_depth >= 0
            eff = @in_fragment ? depth - 1 : depth
            raise ArgumentError, "Document tree depth limit exceeded" if eff >= @max_tree_depth
          end
          node = ElementClass._fast_new(@doc, name, line)
          if attr_len > 0
            if attr_len == 1
              node._attrs = [attrs[0], attrs[1], nil, nil]
            elsif attr_len == 2
              node._attrs = [attrs[0], attrs[1], nil, nil, attrs[2], attrs[3], nil, nil]
            elsif attr_len == 3
              node._attrs = [attrs[0], attrs[1], nil, nil, attrs[2], attrs[3], nil, nil,
                attrs[4], attrs[5], nil, nil]
            else
              dst = Array.new(attr_len * 4)
              i = 0
              j = 0
              limit = attr_len * 2
              while i < limit
                dst[j] = attrs[i]
                dst[j + 1] = attrs[i + 1]
                i += 2
                j += 4
              end
              node._attrs = dst
            end
          end
          if depth == 0
            @doc._append_child_fast(node)
          elsif @foster_parenting
            insert_node_at_appropriate_location(node)
          else
            open_nodes[depth - 1]._append_child_fast(node)
          end
          open_nodes << node
          @open_tags << tag_id
          @open_ns << NS_HTML
          node
        end

        def insert_element_node(node, tag_id, ns)
          check_tree_depth!
          if ns != NS_HTML
            @has_foreign = true
            node._namespace = namespace_for(ns)
          end
          insert_node_at_appropriate_location(node)
          @open_nodes << node
          @open_tags << tag_id
          @open_ns << ns
          node
        end

        def insert_character_str(str, line)
          return if str.nil? || str.empty?

          if @foster_parenting
            insert_text_at_appropriate_location(str, line)
            return
          end
          open_nodes = @open_nodes
          target = open_nodes.empty? ? @doc : open_nodes[-1]
          last = target._last_child
          if last && last._node_type == TEXT_NODE
            content = last._content
            if content.frozen?
              last._content = (+content) << str
            else
              content << str
            end
          elsif @has_foreign && last && last._node_type == 4
            merged = (+(last._content || "")) << str
            lno = last.line
            unlink_node_fast(last)
            target._append_child_fast(TextClass._fast_new(@doc, merged, lno))
          else
            target._append_child_fast(TextClass._fast_new(@doc, str, line))
          end
        end

        def append_or_merge_text(target, str, line)
          last = target._last_child
          if last && last._node_type == TEXT_NODE
            content = last._content
            if content.frozen?
              last._content = (+content) << str
            else
              content << str
            end
          elsif @has_foreign && last && last._node_type == 4
            merged = (+(last._content || "")) << str
            lno = last.line
            unlink_node_fast(last)
            target._append_child_fast(TextClass._fast_new(@doc, merged, lno))
          else
            target._append_child_fast(TextClass._fast_new(@doc, str, line || 0))
          end
        end

        def insert_comment(data, line, target_parent = nil)
          node = CommentClass._fast_new(@doc, data, line || 0)
          parent = target_parent || current_node || @doc
          parent._append_child_fast(node)
          node
        end

        def pop_open_element
          @open_nodes.pop
          @open_tags.pop
          @open_ns.pop
        end

        def pop_until_tag(tag_id)
          while !@open_nodes.empty?
            ns = current_ns
            id = current_tag
            pop_open_element
            return if ns == NS_HTML && id == tag_id
          end
        end

        def parse_generic_rawtext(tag_id, name, attrs, attr_len, line, is_rcdata)
          node = insert_html_element(tag_id, name, attrs, attr_len, line)
          @original_mode = @mode
          @mode = MODE_TEXT
          @tokenizer.state = is_rcdata ? Tokenizer::STATE_RCDATA : Tokenizer::STATE_RAWTEXT if @tokenizer
          node
        end

        def acknowledge_self_closing!
          @ack_self_closing = true
        end

        def reset_insertion_mode
          index = @open_nodes.length - 1
          while index >= 0
            last = index == 0
            if @in_fragment && last
              tag_id = @context_tag_id
            else
              tag_id = @open_tags[index]
            end
            if tag_id == TAG_SELECT
              in_table = false
              scan = index - 1
              while scan >= 0
                scan_tag = @open_tags[scan]
                break if scan_tag == TAG_TEMPLATE || scan_tag == TAG_HTML
                if scan_tag == TAG_TABLE
                  in_table = true
                  break
                end
                scan -= 1
              end
              @mode = in_table ? MODE_IN_SELECT_IN_TABLE : MODE_IN_SELECT
              return @mode
            elsif tag_id == TAG_TD || tag_id == TAG_TH
              unless last
                @mode = MODE_IN_CELL
                return @mode
              end
            elsif tag_id == TAG_TR
              @mode = MODE_IN_ROW
              return @mode
            elsif tag_id == TAG_TBODY || tag_id == TAG_THEAD || tag_id == TAG_TFOOT
              @mode = MODE_IN_TABLE_BODY
              return @mode
            elsif tag_id == TAG_CAPTION
              @mode = MODE_IN_CAPTION
              return @mode
            elsif tag_id == TAG_COLGROUP
              @mode = MODE_IN_COLGROUP
              return @mode
            elsif tag_id == TAG_TABLE
              @mode = MODE_IN_TABLE
              return @mode
            elsif tag_id == TAG_TEMPLATE
              @mode = @template_modes.empty? ? MODE_IN_TEMPLATE : @template_modes[-1]
              return @mode
            elsif tag_id == TAG_HEAD && !last
              @mode = MODE_IN_HEAD
              return @mode
            elsif tag_id == TAG_BODY
              @mode = MODE_IN_BODY
              return @mode
            elsif tag_id == TAG_FRAMESET
              @mode = MODE_IN_FRAMESET
              return @mode
            elsif tag_id == TAG_HTML
              @mode = @head_element ? MODE_AFTER_HEAD : MODE_BEFORE_HEAD
              return @mode
            end
            index -= 1
          end
          @mode = MODE_IN_BODY
        end

        def split_leading_ws(str)
          return ["", str] if @mode == MODE_IN_BODY || str.nil? || str.empty?

          index = 0
          length = str.bytesize
          while index < length
            byte = str.getbyte(index)
            break unless byte == 9 || byte == 10 || byte == 12 || byte == 32
            index += 1
          end
          return [str, ""] if index == length
          return ["", str] if index == 0

          [str.byteslice(0, index), str.byteslice(index, length - index)]
        end

        def on_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
          return if @stopped
          @strip_leading_lf = false
          if !@has_foreign && @mode == MODE_IN_BODY && !self_closing
            in_body_start_tag(tag_id, name, false, attrs, attr_len, line, col)
            return
          end
          @ack_self_closing = false
          errors_before = @errors.length
          foreign_start = @has_foreign && !foreign_dispatch_start_tag?(tag_id)
          if foreign_start
            foreign_start_tag(tag_id, name, attrs, attr_len, self_closing, line)
          else
            process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
          end
          if self_closing && !@ack_self_closing && @max_errors != 0 && !in_foreign_content? && @errors.length == errors_before
            record_error("non-void-html-element-start-tag-with-trailing-solidus",
              "Start tag of nonvoid HTML element ends with '/>', use '>'.", line, col)
          end
        end

        def on_end_tag(tag_id, name, line = 1, col = 1)
          return if @stopped
          @strip_leading_lf = false
          if !@has_foreign && @mode == MODE_IN_BODY
            in_body_end_tag(tag_id, name, line, col)
            return
          end
          if !@has_foreign || foreign_dispatch_end_tag?
            process_end_tag_in_mode(@mode, tag_id, name, line, col)
          else
            foreign_end_tag(tag_id, name, line)
          end
        end

        def on_characters(str, all_ws, line, col)
          return if @stopped
          if @strip_leading_lf
            @strip_leading_lf = false
            if str && str.getbyte(0) == 10
              return if str.bytesize == 1
              str = str.byteslice(1, str.bytesize - 1)
            end
          end
          return if str.nil? || str.empty?
          if !@has_foreign && @mode == MODE_IN_BODY
            in_body_chars(str, all_ws, line, col)
            return
          end
          if !@has_foreign || foreign_dispatch_characters?
            process_characters_in_mode(@mode, str, line, col, all_ws)
          else
            foreign_chars(str, line)
          end
        end

        def on_null_char(line, col)
          return if @stopped
          @strip_leading_lf = false
          if foreign_dispatch_characters?
            process_null_in_mode(@mode, line, col)
          else
            foreign_null(line)
          end
        end

        def on_cdata(str, line = 1, col = 1)
          return if @stopped
          @strip_leading_lf = false
          if in_foreign_content?
            foreign_cdata(str, line)
          else
            parse_error("cdata-in-html-content", line, col)
            process_characters_in_mode(@mode, str, line)
          end
        end

        def on_comment(data, line = 1, col = 1)
          return if @stopped
          @strip_leading_lf = false
          if @mode == MODE_IN_BODY || @mode == MODE_IN_TEMPLATE
            in_body_comment(data, line, col)
          elsif @mode >= MODE_IN_TABLE && @mode <= MODE_IN_CELL
            table_comment(data, line, col)
          else
            target = if [MODE_INITIAL, MODE_BEFORE_HTML, MODE_AFTER_AFTER_BODY, MODE_AFTER_AFTER_FRAMESET].include?(@mode)
              @doc
            elsif @mode == MODE_AFTER_BODY || @mode == MODE_AFTER_FRAMESET
              @root_html
            end
            insert_comment(data, line, target)
          end
        end

        def on_doctype(name, public_id = nil, system_id = nil, force_quirks = false, line = 1, col = 1)
          return if @stopped
          @strip_leading_lf = false
          if @mode != MODE_INITIAL
            parse_error("unexpected-doctype", line, col)
            return
          end
          dtd = Nokogiri::XML::DTD._fast_new(@doc, name || "", public_id, system_id)
          @doc._internal_subset = dtd
          @doc._append_child_fast(dtd)
          @quirks_mode = Constants.doctype_quirks_mode(name, public_id, system_id, force_quirks)
          if force_quirks || name.nil? || !ascii_equal?(name, "html") || !public_id.nil? ||
             (!system_id.nil? && system_id != "about:legacy-compat")
            parse_error("bad-doctype", line, col)
          end
          @mode = MODE_BEFORE_HTML
        end

        def on_eof(line = 1, col = 1)
          return if @stopped
          @strip_leading_lf = false
          process_eof_in_mode(@mode, line, col)
        end

        protected

        def process_start_tag_in_mode(mode, tag_id, name, self_closing, attrs, attr_len, line, col = 1)
          if mode == MODE_INITIAL
            parse_error("missing-doctype", line, col)
            @quirks_mode = QUIRKS
            @mode = MODE_BEFORE_HTML
            process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
          elsif mode == MODE_BEFORE_HTML
            if tag_id == TAG_HTML
              @root_html = insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_BEFORE_HEAD
            else
              @root_html = insert_html_element(TAG_HTML, "html", nil, 0, line)
              @mode = MODE_BEFORE_HEAD
              process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_BEFORE_HEAD
            if tag_id == TAG_HTML
              in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_HEAD
              @head_element = insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_IN_HEAD
            else
              @head_element = insert_html_element(TAG_HEAD, "head", nil, 0, line)
              @mode = MODE_IN_HEAD
              process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_IN_HEAD
            process_in_head_start(tag_id, name, attrs, attr_len, self_closing, line)
          elsif mode == MODE_IN_HEAD_NOSCRIPT
            process_in_head_noscript_start(tag_id, name, attrs, attr_len, self_closing, line)
          elsif mode == MODE_AFTER_HEAD
            if tag_id == TAG_HTML
              in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_BODY
              insert_html_element(tag_id, name, attrs, attr_len, line)
              @frameset_ok = false
              @mode = MODE_IN_BODY
            elsif tag_id == TAG_FRAMESET
              insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_IN_FRAMESET
            elsif [TAG_BASE, TAG_BASEFONT, TAG_BGSOUND, TAG_LINK, TAG_META, TAG_NOFRAMES, TAG_SCRIPT, TAG_STYLE, TAG_TEMPLATE, TAG_TITLE].include?(tag_id)
              parse_error("unexpected-token-after-head", line, col)
              pushed_head = false
              if @head_element && !@open_nodes.include?(@head_element)
                @open_nodes << @head_element
                @open_tags << TAG_HEAD
                @open_ns << NS_HTML
                pushed_head = true
              end
              process_in_head_start(tag_id, name, attrs, attr_len, self_closing, line)
              if pushed_head
                hidx = @open_nodes.index(@head_element)
                if hidx
                  @open_nodes.delete_at(hidx)
                  @open_tags.delete_at(hidx)
                  @open_ns.delete_at(hidx)
                end
              end
            else
              insert_html_element(TAG_BODY, "body", nil, 0, line)
              @mode = MODE_IN_BODY
              process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_IN_BODY
            in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
          elsif mode == MODE_TEXT
            parse_error("unexpected-token-in-text-mode", line, col)
            insert_character_str("<#{name}>", line)
          elsif mode == MODE_IN_TABLE || mode == MODE_IN_TABLE_TEXT || mode == MODE_IN_CAPTION || mode == MODE_IN_COLGROUP ||
              mode == MODE_IN_TABLE_BODY || mode == MODE_IN_ROW || mode == MODE_IN_CELL
            table_start_tag(mode, tag_id, name, self_closing, attrs, attr_len, line, col)
          elsif mode == MODE_IN_SELECT
            process_select_start(tag_id, name, attrs, attr_len, self_closing, line)
          elsif mode == MODE_IN_SELECT_IN_TABLE
            if table_related_tag?(tag_id)
              parse_error("unexpected-table-element-in-select", line, col)
              pop_until_tag(TAG_SELECT)
              reset_insertion_mode
              process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
            else
              process_select_start(tag_id, name, attrs, attr_len, self_closing, line)
            end
          elsif mode == MODE_IN_TEMPLATE
            process_template_start(tag_id, name, attrs, attr_len, self_closing, line)
          elsif mode == MODE_AFTER_BODY
            if tag_id == TAG_HTML
              in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            else
              parse_error("unexpected-token-after-body", line, col)
              @mode = MODE_IN_BODY
              process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_IN_FRAMESET
            process_frameset_start(tag_id, name, attrs, attr_len, self_closing, line)
          elsif mode == MODE_AFTER_FRAMESET
            if tag_id == TAG_HTML
              in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_NOFRAMES
              process_in_head_start(tag_id, name, attrs, attr_len, self_closing, line)
            else
              parse_error("unexpected-token-after-frameset", line, col)
            end
          elsif mode == MODE_AFTER_AFTER_BODY
            if tag_id == TAG_HTML
              in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            else
              parse_error("unexpected-token-after-after-body", line, col)
              @mode = MODE_IN_BODY
              process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_AFTER_AFTER_FRAMESET
            if tag_id == TAG_HTML
              in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_NOFRAMES
              process_in_head_start(tag_id, name, attrs, attr_len, self_closing, line)
            else
              parse_error("unexpected-token-after-after-frameset", line, col)
            end
          end
        end

        def process_end_tag_in_mode(mode, tag_id, name, line, col = 1)
          if mode == MODE_INITIAL
            parse_error("missing-doctype", line, col)
            @quirks_mode = QUIRKS
            @mode = MODE_BEFORE_HTML
            process_end_tag_in_mode(@mode, tag_id, name, line, col)
          elsif mode == MODE_BEFORE_HTML
            if tag_id == TAG_HEAD || tag_id == TAG_BODY || tag_id == TAG_HTML || tag_id == TAG_BR
              @root_html = insert_html_element(TAG_HTML, "html", nil, 0, line)
              @mode = MODE_BEFORE_HEAD
              process_end_tag_in_mode(@mode, tag_id, name, line, col)
            else
              parse_error("unexpected-end-tag-before-html", line, col)
            end
          elsif mode == MODE_BEFORE_HEAD
            if tag_id == TAG_HEAD
              @head_element = insert_html_element(TAG_HEAD, "head", nil, 0, line)
              @mode = MODE_IN_HEAD
              pop_open_element
              @mode = MODE_AFTER_HEAD
            elsif [TAG_BODY, TAG_HTML, TAG_BR].include?(tag_id)
              @head_element = insert_html_element(TAG_HEAD, "head", nil, 0, line)
              @mode = MODE_IN_HEAD
              pop_open_element
              @mode = MODE_AFTER_HEAD
              process_end_tag_in_mode(@mode, tag_id, name, line)
            else
              parse_error("unexpected-end-tag-before-head", line, col)
            end
          elsif mode == MODE_IN_HEAD
            if tag_id == TAG_HEAD
              pop_open_element
              @mode = MODE_AFTER_HEAD
            elsif tag_id == TAG_TEMPLATE
              close_template(line)
            elsif tag_id == TAG_BODY || tag_id == TAG_HTML || tag_id == TAG_BR
              pop_open_element if current_tag == TAG_HEAD
              @mode = MODE_AFTER_HEAD
              process_end_tag_in_mode(@mode, tag_id, name, line, col)
            else
              parse_error("unexpected-end-tag-in-head", line, col)
            end
          elsif mode == MODE_IN_HEAD_NOSCRIPT
            if tag_id == TAG_NOSCRIPT
              pop_open_element
              @mode = MODE_IN_HEAD
            elsif tag_id == TAG_BR
              parse_error("unexpected-end-tag-in-head-noscript", line, col)
              pop_open_element if current_tag == TAG_NOSCRIPT
              @mode = MODE_IN_HEAD
              process_end_tag_in_mode(@mode, tag_id, name, line, col)
            else
              parse_error("unexpected-end-tag-in-head-noscript", line, col)
            end
          elsif mode == MODE_AFTER_HEAD
            if tag_id == TAG_TEMPLATE
              close_template(line)
            elsif tag_id == TAG_BODY || tag_id == TAG_HTML || tag_id == TAG_BR
              insert_html_element(TAG_BODY, "body", nil, 0, line)
              @mode = MODE_IN_BODY
              process_end_tag_in_mode(@mode, tag_id, name, line)
            else
              parse_error("unexpected-end-tag-after-head", line, col)
            end
          elsif mode == MODE_IN_BODY
            in_body_end_tag(tag_id, name, line, col)
          elsif mode == MODE_TEXT
            if current_tag == tag_id
              pop_open_element
              @mode = @original_mode
              @strip_leading_lf = false
            else
              parse_error("unexpected-end-tag-in-text-mode", line, col)
            end
          elsif mode == MODE_IN_TABLE || mode == MODE_IN_TABLE_TEXT || mode == MODE_IN_CAPTION || mode == MODE_IN_COLGROUP ||
              mode == MODE_IN_TABLE_BODY || mode == MODE_IN_ROW || mode == MODE_IN_CELL
            table_end_tag(mode, tag_id, name, line, col)
          elsif mode == MODE_IN_SELECT
            process_select_end(tag_id, name, line)
          elsif mode == MODE_IN_SELECT_IN_TABLE
            if table_related_tag?(tag_id)
              parse_error("unexpected-table-end-tag-in-select", line, col)
              pop_until_tag(TAG_SELECT)
              reset_insertion_mode
              process_end_tag_in_mode(@mode, tag_id, name, line)
            else
              process_select_end(tag_id, name, line)
            end
          elsif mode == MODE_IN_TEMPLATE
            if tag_id == TAG_TEMPLATE
              close_template(line)
            else
              parse_error("unexpected-end-tag-in-template", line, col)
            end
          elsif mode == MODE_AFTER_BODY
            if tag_id == TAG_HTML
              if @in_fragment
                parse_error("unexpected-end-tag-after-body", line, col)
              else
                @mode = MODE_AFTER_AFTER_BODY
              end
            else
              parse_error("unexpected-end-tag-after-body", line, col)
              @mode = MODE_IN_BODY
              process_end_tag_in_mode(@mode, tag_id, name, line)
            end
          elsif mode == MODE_IN_FRAMESET
            if tag_id == TAG_FRAMESET && current_tag != TAG_HTML
              pop_open_element
              @mode = MODE_AFTER_FRAMESET if current_tag == TAG_HTML && !@in_fragment
            elsif tag_id == TAG_FRAME
              parse_error("unexpected-end-tag-frame", line, col)
            else
              parse_error("unexpected-end-tag-in-frameset", line, col)
            end
          elsif mode == MODE_AFTER_FRAMESET
            if tag_id == TAG_HTML
              @mode = MODE_AFTER_AFTER_FRAMESET
            elsif tag_id == TAG_FRAMESET
              if current_tag == TAG_FRAMESET
                pop_open_element
                @mode = MODE_AFTER_FRAMESET if current_tag == TAG_HTML
              end
            else
              parse_error("unexpected-end-tag-after-frameset", line, col)
            end
          elsif mode == MODE_AFTER_AFTER_BODY
            if tag_id == TAG_HTML
              process_end_tag_in_mode(MODE_IN_BODY, tag_id, name, line)
            else
              parse_error("unexpected-end-tag-after-after-body", line, col)
              @mode = MODE_IN_BODY
              process_end_tag_in_mode(@mode, tag_id, name, line)
            end
          elsif mode == MODE_AFTER_AFTER_FRAMESET
            parse_error("unexpected-end-tag-after-after-frameset", line, col)
          end
        end

        def process_chars_in_mode(mode, str, all_ws, line, col)
          process_characters_in_mode(mode, str, line, col, all_ws)
        end

        def process_characters_in_mode(mode, str, line, col = 1, all_ws = nil)
          if mode == MODE_INITIAL
            return if all_ws
            leading, rest = split_leading_ws(str)
            unless rest.empty?
              rest_line = leading.empty? ? line : line + leading.count("\n")
              parse_error("missing-doctype", rest_line, col)
              @quirks_mode = QUIRKS
              @mode = MODE_BEFORE_HTML
              process_characters_in_mode(@mode, rest, rest_line, col, false)
            end
          elsif mode == MODE_BEFORE_HTML
            return if all_ws
            leading, rest = split_leading_ws(str)
            unless rest.empty?
              rest_line = leading.empty? ? line : line + leading.count("\n")
              @root_html = insert_html_element(TAG_HTML, "html", nil, 0, rest_line)
              @mode = MODE_BEFORE_HEAD
              process_characters_in_mode(@mode, rest, rest_line, col, false)
            end
          elsif mode == MODE_BEFORE_HEAD
            return if all_ws
            leading, rest = split_leading_ws(str)
            unless rest.empty?
              rest_line = leading.empty? ? line : line + leading.count("\n")
              @head_element = insert_html_element(TAG_HEAD, "head", nil, 0, rest_line)
              @mode = MODE_IN_HEAD
              pop_open_element
              @mode = MODE_AFTER_HEAD
              process_characters_in_mode(@mode, rest, rest_line, col, false)
            end
          elsif mode == MODE_IN_HEAD
            if all_ws
              insert_character_str(str, line)
              return
            end
            leading, rest = split_leading_ws(str)
            insert_character_str(leading, line) unless leading.empty?
            unless rest.empty?
              rest_line = leading.empty? ? line : line + leading.count("\n")
              pop_open_element if current_tag == TAG_HEAD
              @mode = MODE_AFTER_HEAD
              process_characters_in_mode(@mode, rest, rest_line, col, false)
            end
          elsif mode == MODE_IN_HEAD_NOSCRIPT
            if all_ws
              insert_character_str(str, line)
              return
            end
            leading, rest = split_leading_ws(str)
            insert_character_str(leading, line) unless leading.empty?
            unless rest.empty?
              rest_line = leading.empty? ? line : line + leading.count("\n")
              parse_error("text-in-head-noscript", rest_line, 1)
              pop_open_element if current_tag == TAG_NOSCRIPT
              @mode = MODE_IN_HEAD
              process_characters_in_mode(@mode, rest, rest_line, col, false)
            end
          elsif mode == MODE_AFTER_HEAD
            if all_ws
              insert_character_str(str, line)
              return
            end
            leading, rest = split_leading_ws(str)
            insert_character_str(leading, line) unless leading.empty?
            unless rest.empty?
              rest_line = leading.empty? ? line : line + leading.count("\n")
              insert_html_element(TAG_BODY, "body", nil, 0, rest_line)
              @mode = MODE_IN_BODY
              process_characters_in_mode(@mode, rest, rest_line, col, false)
            end
          elsif mode == MODE_IN_BODY
            in_body_chars(str, all_ws.nil? ? ascii_whitespace?(str) : all_ws, line, col)
          elsif mode == MODE_TEXT
            insert_character_str(str, line)
          elsif mode == MODE_IN_TABLE || mode == MODE_IN_TABLE_TEXT || mode == MODE_IN_CAPTION || mode == MODE_IN_COLGROUP ||
              mode == MODE_IN_TABLE_BODY || mode == MODE_IN_ROW || mode == MODE_IN_CELL
            table_chars(mode, str, all_ws.nil? ? ascii_whitespace?(str) : all_ws, line, col)
          elsif mode == MODE_IN_SELECT || mode == MODE_IN_SELECT_IN_TABLE
            insert_character_str(str, line)
          elsif mode == MODE_IN_TEMPLATE
            in_body_chars(str, all_ws.nil? ? ascii_whitespace?(str) : all_ws, line, col)
          elsif mode == MODE_AFTER_BODY
            if ascii_whitespace?(str)
              process_characters_in_mode(MODE_IN_BODY, str, line)
            else
              parse_error("unexpected-char-after-body", line, 1)
              @mode = MODE_IN_BODY
              process_characters_in_mode(@mode, str, line)
            end
          elsif mode == MODE_IN_FRAMESET || mode == MODE_AFTER_FRAMESET || mode == MODE_AFTER_AFTER_FRAMESET
            if all_ws || ascii_whitespace?(str)
              insert_character_str(str, line)
            else
              ws = +""
              i = 0
              len = str.bytesize
              c_line = line
              c_col = col
              while i < len
                b = str.getbyte(i)
                if b == 9 || b == 10 || b == 12 || b == 32
                  ws << b
                  if b == 10
                    c_line += 1
                    c_col = 1
                  else
                    c_col += 1
                  end
                else
                  parse_error("non-whitespace-in-frameset", c_line, c_col)
                  c_col += 1
                end
                i += 1
              end
              insert_character_str(ws, line) unless ws.empty?
            end
          elsif mode == MODE_AFTER_AFTER_BODY
            if ascii_whitespace?(str)
              process_characters_in_mode(MODE_IN_BODY, str, line)
            else
              parse_error("unexpected-char-after-after-body", line, 1)
              @mode = MODE_IN_BODY
              process_characters_in_mode(@mode, str, line)
            end
          end
        end

        def process_null_in_mode(mode, line, col = 1)
          if mode == MODE_INITIAL
            parse_error("missing-doctype", line, col)
            @quirks_mode = QUIRKS
            @mode = MODE_BEFORE_HTML
            process_null_in_mode(@mode, line, col)
          elsif mode == MODE_BEFORE_HTML
            @root_html = insert_html_element(TAG_HTML, "html", nil, 0, line)
            @mode = MODE_BEFORE_HEAD
            process_null_in_mode(@mode, line, col)
          elsif mode == MODE_BEFORE_HEAD
            @head_element = insert_html_element(TAG_HEAD, "head", nil, 0, line)
            @mode = MODE_IN_HEAD
            process_null_in_mode(@mode, line, col)
          elsif mode == MODE_IN_HEAD
            pop_open_element if current_tag == TAG_HEAD
            @mode = MODE_AFTER_HEAD
            process_null_in_mode(@mode, line, col)
          elsif mode == MODE_IN_HEAD_NOSCRIPT
            parse_error("unexpected-null-character", line, col)
            pop_open_element if current_tag == TAG_NOSCRIPT
            @mode = MODE_IN_HEAD
            process_null_in_mode(@mode, line, col)
          elsif mode == MODE_AFTER_HEAD
            insert_html_element(TAG_BODY, "body", nil, 0, line)
            @mode = MODE_IN_BODY
            process_null_in_mode(@mode, line, col)
          elsif mode == MODE_IN_BODY
            in_body_null(line, col)
          elsif mode == MODE_IN_TABLE || mode == MODE_IN_TABLE_TEXT || mode == MODE_IN_CAPTION || mode == MODE_IN_COLGROUP ||
              mode == MODE_IN_TABLE_BODY || mode == MODE_IN_ROW || mode == MODE_IN_CELL
            table_null(line, col)
          elsif mode == MODE_IN_SELECT || mode == MODE_IN_SELECT_IN_TABLE || mode == MODE_IN_FRAMESET || mode == MODE_AFTER_FRAMESET
            parse_error("unexpected-null-character", line, col)
          elsif mode == MODE_TEXT
            insert_character_str("\uFFFD", line)
          else
            parse_error("unexpected-null-character", line, col)
          end
        end

        def process_eof_in_mode(mode, line, col)
          if mode == MODE_INITIAL
            parse_error("missing-doctype", line, col)
            @quirks_mode = QUIRKS
            @mode = MODE_BEFORE_HTML
            process_eof_in_mode(@mode, line, col)
          elsif mode == MODE_BEFORE_HTML || mode == MODE_BEFORE_HEAD
            if mode == MODE_BEFORE_HTML
              @root_html = insert_html_element(TAG_HTML, "html", nil, 0, line)
              @mode = MODE_BEFORE_HEAD
              process_eof_in_mode(@mode, line, col)
            else
              @head_element = insert_html_element(TAG_HEAD, "head", nil, 0, line)
              @mode = MODE_IN_HEAD
              process_eof_in_mode(@mode, line, col)
            end
          elsif mode == MODE_IN_HEAD
            if @open_tags.include?(TAG_TEMPLATE)
              in_body_eof(line, 1)
            else
              pop_open_element if current_tag == TAG_HEAD
              @mode = MODE_AFTER_HEAD
              process_eof_in_mode(@mode, line, col)
            end
          elsif mode == MODE_IN_HEAD_NOSCRIPT
            parse_error("eof-in-head-noscript", line, col)
            pop_open_element if current_tag == TAG_NOSCRIPT
            @mode = MODE_IN_HEAD
            process_eof_in_mode(@mode, line, col)
          elsif mode == MODE_AFTER_HEAD
            insert_html_element(TAG_BODY, "body", nil, 0, line)
            @mode = MODE_IN_BODY
            process_eof_in_mode(@mode, line, col)
          elsif mode == MODE_IN_BODY
            in_body_eof(line, 1)
          elsif mode == MODE_TEXT
            parse_error("eof-in-text-mode", line, col)
            pop_open_element unless @open_nodes.empty?
            @mode = @original_mode
            process_eof_in_mode(@mode, line, col)
          elsif mode == MODE_IN_TABLE || mode == MODE_IN_TABLE_TEXT || mode == MODE_IN_CAPTION || mode == MODE_IN_COLGROUP ||
              mode == MODE_IN_TABLE_BODY || mode == MODE_IN_ROW || mode == MODE_IN_CELL
            table_eof(line, col)
          elsif mode == MODE_IN_SELECT || mode == MODE_IN_SELECT_IN_TABLE
            if @open_tags.include?(TAG_TEMPLATE)
              process_eof_in_mode(MODE_IN_TEMPLATE, line, col)
            else
              in_body_eof(line, col)
            end
          elsif mode == MODE_IN_TEMPLATE
            if @open_tags.include?(TAG_TEMPLATE)
              parse_error("eof-in-template", line, col)
              pop_until_tag(TAG_TEMPLATE)
              clear_afe_to_last_marker
              @template_modes.pop unless @template_modes.empty?
              reset_insertion_mode
              process_eof_in_mode(@mode, line, col)
            else
              @stopped = true
            end
          elsif mode == MODE_AFTER_BODY
            @stopped = true
          elsif mode == MODE_IN_FRAMESET
            parse_error("eof-in-frameset", line, col) if current_tag != TAG_HTML
            @stopped = true
          elsif mode == MODE_AFTER_FRAMESET || mode == MODE_AFTER_AFTER_BODY || mode == MODE_AFTER_AFTER_FRAMESET
            @stopped = true
          else
            @stopped = true
          end
        end

        private

        def process_in_head_start(tag_id, name, attrs, attr_len, self_closing, line)
          if [TAG_HTML, TAG_BASE, TAG_BASEFONT, TAG_BGSOUND, TAG_LINK, TAG_META].include?(tag_id)
            if tag_id == TAG_HTML
              in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, 1)
            else
              element = insert_html_element(tag_id, name, attrs, attr_len, line)
              pop_open_element
              acknowledge_self_closing! if self_closing
              element
            end
          elsif tag_id == TAG_TITLE
            parse_generic_rawtext(tag_id, name, attrs, attr_len, line, true)
          elsif tag_id == TAG_STYLE || tag_id == TAG_NOFRAMES
            parse_generic_rawtext(tag_id, name, attrs, attr_len, line, false)
          elsif tag_id == TAG_SCRIPT
            insert_html_element(tag_id, name, attrs, attr_len, line)
            @original_mode = @mode
            @mode = MODE_TEXT
            set_tokenizer_state(tokenizer_state(:STATE_SCRIPT_DATA))
          elsif tag_id == TAG_NOSCRIPT
            if @scripting
              parse_generic_rawtext(tag_id, name, attrs, attr_len, line, false)
            else
              insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_IN_HEAD_NOSCRIPT
            end
          elsif tag_id == TAG_TEMPLATE
            insert_html_element(tag_id, name, attrs, attr_len, line)
            push_afe_marker
            @template_modes << MODE_IN_TEMPLATE
            @frameset_ok = false
            @mode = MODE_IN_TEMPLATE
          elsif tag_id == TAG_HEAD
            parse_error("unexpected-head-start-tag", line, 1)
          else
            pop_open_element if current_tag == TAG_HEAD
            @mode = MODE_AFTER_HEAD
            process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, 1)
          end
        end

        def process_in_head_noscript_start(tag_id, name, attrs, attr_len, self_closing, line)
          if tag_id == TAG_HTML
            in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, 1)
          elsif tag_id == TAG_NOSCRIPT
            parse_error("unexpected-noscript-start-tag", line, 1)
          elsif [TAG_BASEFONT, TAG_BGSOUND, TAG_LINK, TAG_META, TAG_NOFRAMES, TAG_STYLE].include?(tag_id)
            if tag_id == TAG_STYLE || tag_id == TAG_NOFRAMES
              parse_generic_rawtext(tag_id, name, attrs, attr_len, line, false)
            else
              element = insert_html_element(tag_id, name, attrs, attr_len, line)
              pop_open_element
              acknowledge_self_closing! if self_closing
              element
            end
          elsif tag_id == TAG_HEAD
            parse_error("unexpected-head-start-tag", line, 1)
          else
            parse_error("unexpected-token-in-head-noscript", line, 1)
            pop_open_element if current_tag == TAG_NOSCRIPT
            @mode = MODE_IN_HEAD
            process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, 1)
          end
        end

        def process_select_start(tag_id, name, attrs, attr_len, self_closing, line)
          if tag_id == TAG_HTML
            in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, 1)
          elsif tag_id == TAG_OPTION
            pop_open_element if current_tag == TAG_OPTION
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_OPTGROUP
            if current_tag == TAG_OPTION
              pop_open_element
            end
            pop_open_element if current_tag == TAG_OPTGROUP
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_HR
            pop_open_element if current_tag == TAG_OPTION
            pop_open_element if current_tag == TAG_OPTGROUP
            insert_html_element(tag_id, name, attrs, attr_len, line)
            pop_open_element
            acknowledge_self_closing! if self_closing
          elsif tag_id == TAG_SELECT
            parse_error("nested-select", line, 1)
            pop_until_tag(TAG_SELECT)
            reset_insertion_mode
          elsif tag_id == TAG_INPUT || tag_id == TAG_KEYGEN || tag_id == TAG_TEXTAREA
            parse_error("input-in-select", line, 1)
            if @open_tags.include?(TAG_SELECT)
              pop_until_tag(TAG_SELECT)
              reset_insertion_mode
              process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, 1)
            end
          elsif tag_id == TAG_SCRIPT || tag_id == TAG_TEMPLATE
            process_start_tag_in_mode(MODE_IN_HEAD, tag_id, name, self_closing, attrs, attr_len, line, 1)
          else
            parse_error("unexpected-start-tag-in-select", line, 1)
          end
        end

        def process_select_end(tag_id, name, line)
          if tag_id == TAG_OPTGROUP
            if current_tag == TAG_OPTION && @open_tags.length > 1 && @open_tags[-2] == TAG_OPTGROUP
              pop_open_element
            end
            if current_tag == TAG_OPTGROUP
              pop_open_element
            else
              parse_error("unexpected-end-tag-in-select", line, 1)
            end
          elsif tag_id == TAG_OPTION
            if current_tag == TAG_OPTION
              pop_open_element
            else
              parse_error("unexpected-end-tag-in-select", line, 1)
            end
          elsif tag_id == TAG_SELECT
            if @open_tags.include?(TAG_SELECT)
              pop_until_tag(TAG_SELECT)
              reset_insertion_mode
            else
              parse_error("unexpected-end-tag-in-select", line, 1)
            end
          elsif tag_id == TAG_TEMPLATE
            close_template(line)
          else
            parse_error("unexpected-end-tag-in-select", line, 1)
          end
        end

        def process_template_start(tag_id, name, attrs, attr_len, self_closing, line)
          if [TAG_BASE, TAG_BASEFONT, TAG_BGSOUND, TAG_LINK, TAG_META, TAG_NOFRAMES, TAG_SCRIPT, TAG_STYLE, TAG_TEMPLATE, TAG_TITLE].include?(tag_id)
            process_in_head_start(tag_id, name, attrs, attr_len, self_closing, line)
          else
            new_mode = if [TAG_CAPTION, TAG_COLGROUP, TAG_TBODY, TAG_TFOOT, TAG_THEAD].include?(tag_id)
              MODE_IN_TABLE
            elsif tag_id == TAG_COL
              MODE_IN_COLGROUP
            elsif tag_id == TAG_TR
              MODE_IN_TABLE_BODY
            elsif tag_id == TAG_TD || tag_id == TAG_TH
              MODE_IN_ROW
            else
              MODE_IN_BODY
            end
            @template_modes[-1] = new_mode
            @mode = new_mode
            process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, 1)
          end
        end

        def close_template(line)
          unless @open_tags.include?(TAG_TEMPLATE)
            parse_error("template-not-in-scope", line, 1)
            return
          end
          generate_implied_end_tags_thoroughly
          parse_error("unexpected-open-elements", line, 1) if current_tag != TAG_TEMPLATE
          pop_until_tag(TAG_TEMPLATE)
          clear_afe_to_last_marker
          @template_modes.pop unless @template_modes.empty?
          reset_insertion_mode
        end

        def process_frameset_start(tag_id, name, attrs, attr_len, self_closing, line)
          if tag_id == TAG_HTML
            in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, 1)
          elsif tag_id == TAG_FRAMESET
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_FRAME
            element = insert_html_element(tag_id, name, attrs, attr_len, line)
            pop_open_element
            acknowledge_self_closing! if self_closing
            element
          elsif tag_id == TAG_NOFRAMES
            process_in_head_start(tag_id, name, attrs, attr_len, self_closing, line)
          else
            parse_error("unexpected-start-tag-in-frameset", line, 1)
          end
        end

        def foreign_dispatch_start_tag?(tag_id)
          return true unless in_foreign_content?

          node = adjusted_current_node
          ns = adjusted_current_ns
          if mathml_text_integration_point?(node, adjusted_current_tag, ns)
            return false if tag_id == TAG_MGLYPH || tag_id == TAG_MALIGNMARK
            return true
          end
          return true if html_integration_point?(node, adjusted_current_tag, ns)
          return true if ns == NS_MATHML && adjusted_current_tag == TAG_ANNOTATION_XML && tag_id == TAG_SVG

          false
        end

        def foreign_dispatch_end_tag?
          !in_foreign_content?
        end

        def foreign_dispatch_characters?
          return true unless in_foreign_content?

          node = adjusted_current_node
          ns = adjusted_current_ns
          mathml_text_integration_point?(node, adjusted_current_tag, ns) ||
            html_integration_point?(node, adjusted_current_tag, ns)
        end

        def token_attribute(attrs, index, attr_len)
          return nil unless attrs
          if attrs.is_a?(Hash)
            return nil if index >= attrs.length
            pair = attrs.to_a[index]
            return pair
          end
          if attrs.respond_to?(:empty?) && attrs.empty?
            return nil
          end
          if attrs[0].is_a?(Array)
            return nil if index >= (attr_len || attrs.length)
            return attrs[index]
          end
          pair_index = index * 2
          return nil if pair_index + 1 >= attrs.length
          return nil if attr_len && index >= attr_len

          [attrs[pair_index], attrs[pair_index + 1]]
        end

        def attribute_already_present?(attrs, name, namespace)
          return false unless attrs
          index = 0
          while index < attrs.length
            if attrs[index] == name
              existing = attrs[index + 2]
              return true if namespace.nil? ? existing.nil? : (existing && existing.href == namespace.href)
            end
            index += 4
          end
          false
        end

        def namespace_for(ns)
          if ns == NS_SVG
            @ns_svg ||= Nokogiri::XML::Namespace.new(@doc, "svg", SVG_NS_URI)
          elsif ns == NS_MATHML
            @ns_math ||= Nokogiri::XML::Namespace.new(@doc, "math", MATHML_NS_URI)
          end
        end

        def set_tokenizer_initial_state
          return unless @tokenizer
          return unless @in_fragment

          context_tag_id = @context_ns == NS_HTML ? @context_tag_id : TAG_UNKNOWN
          state = if context_tag_id == TAG_TITLE || context_tag_id == TAG_TEXTAREA
            Tokenizer::STATE_RCDATA
          elsif context_tag_id == TAG_STYLE || context_tag_id == TAG_XMP || context_tag_id == TAG_IFRAME ||
              context_tag_id == TAG_NOEMBED || context_tag_id == TAG_NOFRAMES
            Tokenizer::STATE_RAWTEXT
          elsif context_tag_id == TAG_SCRIPT
            Tokenizer::STATE_SCRIPT_DATA
          elsif context_tag_id == TAG_NOSCRIPT
            @scripting ? Tokenizer::STATE_RAWTEXT : Tokenizer::STATE_DATA
          elsif context_tag_id == TAG_PLAINTEXT
            Tokenizer::STATE_PLAINTEXT
          else
            Tokenizer::STATE_DATA
          end
          @tokenizer.state = state
        end

        def set_tokenizer_state(state)
          @tokenizer.state = state if @tokenizer
        end

        def tokenizer_state(name)
          Tokenizer.const_get(name)
        end

        def table_related_tag?(tag_id)
          tag_id == TAG_CAPTION || tag_id == TAG_TABLE || tag_id == TAG_TBODY || tag_id == TAG_TFOOT ||
            tag_id == TAG_THEAD || tag_id == TAG_TR || tag_id == TAG_TD || tag_id == TAG_TH
        end

        def ascii_whitespace?(str)
          return true if str.nil? || str.empty?

          index = 0
          while index < str.bytesize
            byte = str.getbyte(index)
            return false unless byte == 9 || byte == 10 || byte == 12 || byte == 32
            index += 1
          end
          true
        end

        def ascii_equal?(left, right)
          return false unless left && right && left.bytesize == right.bytesize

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

        def ascii_downcase(str)
          return str unless str

          result = String.new("", capacity: str.bytesize, encoding: Encoding::UTF_8)
          index = 0
          while index < str.bytesize
            byte = str.getbyte(index)
            byte += 32 if byte >= 65 && byte <= 90
            result << byte
            index += 1
          end
          result
        end

        def source_line(line)
          return nil unless line && line > 0

          current_line = 1
          start = 0
          index = 0
          length = @input.bytesize
          while index < length
            if @input.getbyte(index) == 10
              if current_line == line
                return @input.byteslice(start, index - start)
              end
              current_line += 1
              start = index + 1
            end
            index += 1
          end
          current_line == line ? @input.byteslice(start, length - start) : nil
        end
      end
    end
  end
end
