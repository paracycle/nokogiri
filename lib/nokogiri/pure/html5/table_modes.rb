# frozen_string_literal: true

require_relative "constants"

module Nokogiri
  module Pure
    module Html5
      # Table insertion modes and the foster-parenting insertion rules.
      module TableModes
        include Constants

        ELEMENT_NODE = 1
        TEXT_NODE = 3
        TextClass = Nokogiri::XML::Text

        def insert_node_at_appropriate_location(node, override_target = nil)
          target = override_target || current_node
          unless @foster_parenting && target && target._node_type == ELEMENT_NODE &&
              target._namespace.nil? && target_tag_is_foster_table?(target)
            target._append_child_fast(node)
            return node
          end

          table_index = -1
          template_index = -1
          index = 0
          while index < @open_nodes.length
            if @open_ns[index] == NS_HTML
              tag_id = @open_tags[index]
              table_index = index if tag_id == TAG_TABLE
              template_index = index if tag_id == TAG_TEMPLATE
            end
            index += 1
          end

          if template_index > table_index
            @open_nodes[template_index]._append_child_fast(node)
          elsif table_index >= 0
            table = @open_nodes[table_index]
            parent = table._parent
            if parent
              insert_before_node(parent, table, node)
            elsif table_index > 0
              @open_nodes[table_index - 1]._append_child_fast(node)
            else
              target._append_child_fast(node)
            end
          else
            target._append_child_fast(node)
          end
          node
        end

        def insert_text_at_appropriate_location(str, line)
          target = current_node
          if @foster_parenting && target && target._node_type == ELEMENT_NODE &&
              target._namespace.nil? && target_foster_tag?(current_tag)
            table_index = -1
            template_index = -1
            index = 0
            while index < @open_nodes.length
              if @open_ns[index] == NS_HTML
                table_index = index if @open_tags[index] == TAG_TABLE
                template_index = index if @open_tags[index] == TAG_TEMPLATE
              end
              index += 1
            end

            if template_index > table_index
              append_or_merge_text(@open_nodes[template_index], str, line)
            elsif table_index >= 0
              table = @open_nodes[table_index]
              parent = table._parent
              if parent
                previous = table._prev_sibling
                if previous && previous._node_type == TEXT_NODE
                  content = previous._content
                  if content.frozen?
                    previous._content = (+content) << str
                  else
                    content << str
                  end
                else
                  insert_before_node(parent, table, TextClass._fast_new(@doc, str, line))
                end
              elsif table_index > 0
                append_or_merge_text(@open_nodes[table_index - 1], str, line)
              else
                append_or_merge_text(target, str, line)
              end
            else
              append_or_merge_text(target, str, line)
            end
          else
            append_or_merge_text(target, str, line)
          end
        end

        def insert_before_node(parent, ref_node, new_node)
          previous = ref_node._prev_sibling
          new_node._parent = parent
          new_node._next_sibling = ref_node
          new_node._prev_sibling = previous
          if previous
            previous._next_sibling = new_node
          else
            parent._first_child = new_node
          end
          ref_node._prev_sibling = new_node
          new_node
        end

        def unlink_node_fast(node)
          old_parent = node._parent
          return node unless old_parent

          previous = node._prev_sibling
          following = node._next_sibling
          if previous
            previous._next_sibling = following
          else
            old_parent._first_child = following
          end
          if following
            following._prev_sibling = previous
          else
            old_parent._last_child = previous
          end
          node._parent = nil
          node._prev_sibling = nil
          node._next_sibling = nil
          node
        end

        def reparent_node_into(node, new_parent)
          unlink_node_fast(node)
          new_parent._append_child_fast(node)
          node
        end

        def table_start_tag(mode, tag_id, name, self_closing, attrs, attr_len, line, col)
          if mode == MODE_IN_TABLE_TEXT
            flush_pending_table_text(line, col)
            mode = @mode
          end

          if mode == MODE_IN_TABLE
            if tag_id == TAG_HTML
              process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_CAPTION
              clear_stack_back_to_table_context
              push_afe_marker
              insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_IN_CAPTION
            elsif tag_id == TAG_COLGROUP
              clear_stack_back_to_table_context
              insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_IN_COLGROUP
            elsif tag_id == TAG_COL
              clear_stack_back_to_table_context
              insert_html_element(TAG_COLGROUP, "colgroup", nil, 0, line)
              @mode = MODE_IN_COLGROUP
              process_start_tag_in_mode(MODE_IN_COLGROUP, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_TBODY || tag_id == TAG_TFOOT || tag_id == TAG_THEAD
              clear_stack_back_to_table_context
              insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_IN_TABLE_BODY
            elsif tag_id == TAG_TD || tag_id == TAG_TH || tag_id == TAG_TR
              clear_stack_back_to_table_context
              insert_html_element(TAG_TBODY, "tbody", nil, 0, line)
              @mode = MODE_IN_TABLE_BODY
              process_start_tag_in_mode(MODE_IN_TABLE_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_TABLE
              parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              if in_table_scope?(TAG_TABLE)
                pop_until_tag(TAG_TABLE)
                reset_insertion_mode
                process_start_tag_in_mode(@mode, tag_id, name, self_closing, attrs, attr_len, line, col)
              end
            elsif tag_id == TAG_STYLE || tag_id == TAG_SCRIPT || tag_id == TAG_TEMPLATE
              process_start_tag_in_mode(MODE_IN_HEAD, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_INPUT
              if input_type_hidden?(attrs, attr_len)
                parse_error("Start tag 'input' isn't allowed here. #{open_tags_summary}", line, col)
                insert_html_element(tag_id, name, attrs, attr_len, line)
                pop_open_element
                acknowledge_self_closing!
              else
                foster_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
              end
            elsif tag_id == TAG_FORM
              if @form_element || has_open_tag?(TAG_TEMPLATE)
                parse_error("Start tag 'form' isn't allowed here. #{open_tags_summary}", line, col)
              else
                parse_error("Start tag 'form' isn't allowed here. #{open_tags_summary}", line, col)
                @form_element = insert_html_element(tag_id, name, attrs, attr_len, line)
                pop_open_element
              end
            else
              foster_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_IN_CAPTION
            if table_structure_start?(tag_id)
              if in_table_scope?(TAG_CAPTION)
                generate_implied_end_tags
                parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == TAG_CAPTION && current_ns == NS_HTML
                pop_until_tag(TAG_CAPTION)
                clear_afe_to_last_marker
                @mode = MODE_IN_TABLE
                process_start_tag_in_mode(MODE_IN_TABLE, tag_id, name, self_closing, attrs, attr_len, line, col)
              else
                parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            else
              process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_IN_COLGROUP
            if tag_id == TAG_HTML
              process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_COL
              insert_html_element(tag_id, name, attrs, attr_len, line)
              pop_open_element
              acknowledge_self_closing!
            elsif tag_id == TAG_TEMPLATE
              process_start_tag_in_mode(MODE_IN_HEAD, tag_id, name, self_closing, attrs, attr_len, line, col)
            else
              if current_tag == TAG_COLGROUP && current_ns == NS_HTML
                pop_open_element
                @mode = MODE_IN_TABLE
                process_start_tag_in_mode(MODE_IN_TABLE, tag_id, name, self_closing, attrs, attr_len, line, col)
              else
                parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            end
          elsif mode == MODE_IN_TABLE_BODY
            if tag_id == TAG_HTML
              process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_TR
              clear_stack_back_to_table_body_context
              insert_html_element(tag_id, name, attrs, attr_len, line)
              @mode = MODE_IN_ROW
            elsif tag_id == TAG_TD || tag_id == TAG_TH
              parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              clear_stack_back_to_table_body_context
              insert_html_element(TAG_TR, "tr", nil, 0, line)
              @mode = MODE_IN_ROW
              process_start_tag_in_mode(MODE_IN_ROW, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_TBODY || tag_id == TAG_TFOOT ||
                tag_id == TAG_THEAD
              section = section_tag_on_stack
              if section != TAG_UNKNOWN && in_table_scope?(section)
                clear_stack_back_to_table_body_context
                pop_open_element
                @mode = MODE_IN_TABLE
                process_start_tag_in_mode(MODE_IN_TABLE, tag_id, name, self_closing, attrs, attr_len, line, col)
              else
                parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            else
              process_start_tag_in_mode(MODE_IN_TABLE, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_IN_ROW
            if tag_id == TAG_HTML
              process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
            elsif tag_id == TAG_TD || tag_id == TAG_TH
              clear_stack_back_to_table_row_context
              insert_html_element(tag_id, name, attrs, attr_len, line)
              push_afe_marker
              @mode = MODE_IN_CELL
            elsif tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_TBODY || tag_id == TAG_TFOOT ||
                tag_id == TAG_THEAD || tag_id == TAG_TR
              if in_table_scope?(TAG_TR)
                clear_stack_back_to_table_row_context
                pop_open_element
                @mode = MODE_IN_TABLE_BODY
                process_start_tag_in_mode(MODE_IN_TABLE_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
              else
                parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            else
              process_start_tag_in_mode(MODE_IN_TABLE, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif mode == MODE_IN_CELL
            if table_structure_start?(tag_id)
              if in_table_scope?(TAG_TD) || in_table_scope?(TAG_TH)
                close_cell(line, col)
                process_start_tag_in_mode(MODE_IN_ROW, tag_id, name, self_closing, attrs, attr_len, line, col)
              else
                parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            else
              process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          else
            process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
          end
        end

        def table_end_tag(mode, tag_id, name, line, col)
          if mode == MODE_IN_TABLE_TEXT
            flush_pending_table_text(line, col)
            mode = @mode
          end

          if mode == MODE_IN_TABLE
            if tag_id == TAG_TABLE
              if in_table_scope?(TAG_TABLE)
                pop_until_tag(TAG_TABLE)
                reset_insertion_mode
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TEMPLATE
              process_end_tag_in_mode(MODE_IN_HEAD, tag_id, name, line, col)
            elsif tag_id == TAG_BODY || tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_HTML ||
                tag_id == TAG_TBODY || tag_id == TAG_TD || tag_id == TAG_TFOOT || tag_id == TAG_TH || tag_id == TAG_THEAD ||
                tag_id == TAG_TR
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            else
              foster_end_tag(tag_id, name, line, col)
            end
          elsif mode == MODE_IN_CAPTION
            if tag_id == TAG_CAPTION
              if in_table_scope?(TAG_CAPTION)
                generate_implied_end_tags
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == TAG_CAPTION && current_ns == NS_HTML
                pop_until_tag(TAG_CAPTION)
                clear_afe_to_last_marker
                @mode = MODE_IN_TABLE
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TABLE
              if in_table_scope?(TAG_CAPTION)
                generate_implied_end_tags
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == TAG_CAPTION && current_ns == NS_HTML
                pop_until_tag(TAG_CAPTION)
                clear_afe_to_last_marker
                @mode = MODE_IN_TABLE
                process_end_tag_in_mode(MODE_IN_TABLE, tag_id, name, line, col)
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TEMPLATE
              process_end_tag_in_mode(MODE_IN_HEAD, tag_id, name, line, col)
            elsif tag_id == TAG_BODY || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_HTML || tag_id == TAG_TBODY ||
                tag_id == TAG_TD || tag_id == TAG_TFOOT || tag_id == TAG_TH || tag_id == TAG_THEAD || tag_id == TAG_TR
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            else
              process_end_tag_in_mode(MODE_IN_BODY, tag_id, name, line, col)
            end
          elsif mode == MODE_IN_COLGROUP
            if tag_id == TAG_COLGROUP
              if current_tag == TAG_COLGROUP && current_ns == NS_HTML
                pop_open_element
                @mode = MODE_IN_TABLE
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_COL
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            elsif tag_id == TAG_TEMPLATE
              process_end_tag_in_mode(MODE_IN_HEAD, tag_id, name, line, col)
            else
              if current_tag == TAG_COLGROUP && current_ns == NS_HTML
                pop_open_element
                @mode = MODE_IN_TABLE
                process_end_tag_in_mode(MODE_IN_TABLE, tag_id, name, line, col)
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            end
          elsif mode == MODE_IN_TABLE_BODY
            if tag_id == TAG_TBODY || tag_id == TAG_TFOOT || tag_id == TAG_THEAD
              if in_table_scope?(tag_id)
                clear_stack_back_to_table_body_context
                pop_open_element
                @mode = MODE_IN_TABLE
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TABLE
              section = section_tag_on_stack
              if section != TAG_UNKNOWN && in_table_scope?(section)
                clear_stack_back_to_table_body_context
                pop_open_element
                @mode = MODE_IN_TABLE
                process_end_tag_in_mode(MODE_IN_TABLE, tag_id, name, line, col)
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TEMPLATE
              process_end_tag_in_mode(MODE_IN_HEAD, tag_id, name, line, col)
            elsif tag_id == TAG_BODY || tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_HTML ||
                tag_id == TAG_TD || tag_id == TAG_TH || tag_id == TAG_TR
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            else
              process_end_tag_in_mode(MODE_IN_TABLE, tag_id, name, line, col)
            end
          elsif mode == MODE_IN_ROW
            if tag_id == TAG_TR
              if in_table_scope?(TAG_TR)
                clear_stack_back_to_table_row_context
                pop_open_element
                @mode = MODE_IN_TABLE_BODY
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TABLE
              if in_table_scope?(TAG_TR)
                clear_stack_back_to_table_row_context
                pop_open_element
                @mode = MODE_IN_TABLE_BODY
                process_end_tag_in_mode(MODE_IN_TABLE_BODY, tag_id, name, line, col)
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TBODY || tag_id == TAG_TFOOT || tag_id == TAG_THEAD
              if in_table_scope?(tag_id)
                if in_table_scope?(TAG_TR)
                  clear_stack_back_to_table_row_context
                  pop_open_element
                  @mode = MODE_IN_TABLE_BODY
                  process_end_tag_in_mode(MODE_IN_TABLE_BODY, tag_id, name, line, col)
                else
                  parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
                end
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TEMPLATE
              process_end_tag_in_mode(MODE_IN_HEAD, tag_id, name, line, col)
            elsif tag_id == TAG_BODY || tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_HTML ||
                tag_id == TAG_TD || tag_id == TAG_TH
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            else
              process_end_tag_in_mode(MODE_IN_TABLE, tag_id, name, line, col)
            end
          elsif mode == MODE_IN_CELL
            if tag_id == TAG_TD || tag_id == TAG_TH
              if in_table_scope?(tag_id)
                generate_implied_end_tags
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == tag_id && current_ns == NS_HTML
                pop_until_tag(tag_id)
                clear_afe_to_last_marker
                @mode = MODE_IN_ROW
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TABLE || tag_id == TAG_TBODY || tag_id == TAG_TFOOT || tag_id == TAG_THEAD || tag_id == TAG_TR
              if in_table_scope?(tag_id)
                close_cell(line, col)
                process_end_tag_in_mode(MODE_IN_ROW, tag_id, name, line, col)
              else
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
            elsif tag_id == TAG_TEMPLATE
              process_end_tag_in_mode(MODE_IN_HEAD, tag_id, name, line, col)
            elsif tag_id == TAG_BODY || tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_HTML
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            else
              process_end_tag_in_mode(MODE_IN_BODY, tag_id, name, line, col)
            end
          else
            process_end_tag_in_mode(MODE_IN_BODY, tag_id, name, line, col)
          end
        end

        def table_chars(mode, str, all_ws, line, col)
          if mode == MODE_IN_TABLE_TEXT
            @pending_table_chars << str
            @pending_table_has_non_ws = true unless all_ws
            return
          end
          if mode == MODE_IN_COLGROUP
            if all_ws
              insert_character_str(str, line)
              return
            end
            leading, rest = split_leading_ws(str)
            insert_character_str(leading, line) unless leading.empty?
            unless rest.empty?
              rest_line = leading.empty? ? line : line + leading.count("\n")
              if current_tag == TAG_COLGROUP && current_ns == NS_HTML
                pop_open_element
                @mode = MODE_IN_TABLE
                process_chars_in_mode(MODE_IN_TABLE, rest, false, rest_line, col)
              else
                # Fragment case or template: parse error, ignore per char
                i = 0
                while i < rest.bytesize
                  b = rest.getbyte(i)
                  if b == 9 || b == 10 || b == 12 || b == 32
                    insert_character_str(rest.byteslice(i, 1), rest_line)
                  else
                    parse_error("Non-whitespace character in colgroup", rest_line, col)
                  end
                  i += 1
                end
              end
            end
            return
          end
          if mode == MODE_IN_CAPTION || mode == MODE_IN_CELL
            process_chars_in_mode(MODE_IN_BODY, str, all_ws, line, col)
          elsif current_node && current_ns == NS_HTML && ((TAG_FLAGS[current_tag] & FLAG_FOSTER_TABLE) != 0 || current_tag == TAG_TEMPLATE)
            @pending_table_chars = []
            @pending_table_has_non_ws = false
            @original_mode = @mode
            @mode = MODE_IN_TABLE_TEXT
            table_chars(MODE_IN_TABLE_TEXT, str, all_ws, line, col)
          else
            if @max_errors != 0
              str.each_char { parse_error("Character tokens aren't legal here", line, col) }
            end
            old_foster = @foster_parenting
            @foster_parenting = true
            process_chars_in_mode(MODE_IN_BODY, str, all_ws, line, col)
            @foster_parenting = old_foster
          end
        end

        def table_null(line, col)
          if @mode == MODE_IN_TABLE_TEXT
            parse_error("Null character isn't allowed in table text", line, col)
          else
            parse_error("Null character isn't allowed in a table", line, col)
          end
        end

        def table_comment(data, line, col)
          flush_pending_table_text(line, col) if @mode == MODE_IN_TABLE_TEXT
          insert_comment(data, line)
        end

        def table_eof(line, col)
          flush_pending_table_text(line, col) if @mode == MODE_IN_TABLE_TEXT
          if !@template_modes.empty?
            process_eof_in_mode(MODE_IN_TEMPLATE, line, col)
          else
            process_eof_in_mode(MODE_IN_BODY, line, col)
          end
        end

        def clear_stack_back_to_table_context
          while @open_nodes.length > 0
            index = @open_nodes.length - 1
            tag_id = @open_tags[index]
            break if @open_ns[index] == NS_HTML && (tag_id == TAG_TABLE || tag_id == TAG_TEMPLATE || tag_id == TAG_HTML)
            pop_open_element
          end
        end

        def clear_stack_back_to_table_body_context
          while @open_nodes.length > 0
            index = @open_nodes.length - 1
            tag_id = @open_tags[index]
            break if @open_ns[index] == NS_HTML &&
                (tag_id == TAG_TBODY || tag_id == TAG_TFOOT || tag_id == TAG_THEAD || tag_id == TAG_TEMPLATE || tag_id == TAG_HTML)
            pop_open_element
          end
        end

        def clear_stack_back_to_table_row_context
          while @open_nodes.length > 0
            index = @open_nodes.length - 1
            tag_id = @open_tags[index]
            break if @open_ns[index] == NS_HTML && (tag_id == TAG_TR || tag_id == TAG_TEMPLATE || tag_id == TAG_HTML)
            pop_open_element
          end
        end

        def close_cell(line = 0, col = 0)
          if in_table_scope?(TAG_TD)
            tag_id = TAG_TD
          elsif in_table_scope?(TAG_TH)
            tag_id = TAG_TH
          else
            parse_error("Table cell isn't in table scope. #{open_tags_summary}", line, col)
            return
          end
          generate_implied_end_tags
          parse_error("Table cell isn't current. #{open_tags_summary}", line, col) unless current_tag == tag_id && current_ns == NS_HTML
          pop_until_tag(tag_id)
          clear_afe_to_last_marker
          @mode = MODE_IN_ROW
        end

        private

        def target_foster_tag?(tag_id)
          tag_id == TAG_TABLE || tag_id == TAG_TBODY || tag_id == TAG_TFOOT || tag_id == TAG_THEAD || tag_id == TAG_TR
        end

        def target_tag_is_foster_table?(target)
          name = target._name
          name == "table" || name == "tbody" || name == "tfoot" || name == "thead" || name == "tr"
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
          else
            target._append_child_fast(TextClass._fast_new(@doc, str, line))
          end
        end

        def foster_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
          parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
          old_foster = @foster_parenting
          @foster_parenting = true
          process_start_tag_in_mode(MODE_IN_BODY, tag_id, name, self_closing, attrs, attr_len, line, col)
          @foster_parenting = old_foster
        end

        def foster_end_tag(tag_id, name, line, col)
          parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
          old_foster = @foster_parenting
          @foster_parenting = true
          process_end_tag_in_mode(MODE_IN_BODY, tag_id, name, line, col)
          @foster_parenting = old_foster
        end

        def flush_pending_table_text(line, col)
          return if !@pending_table_chars || @pending_table_chars.empty?
          text = @pending_table_chars.join
          has_non_ws = @pending_table_has_non_ws
          @pending_table_chars = []
          @pending_table_has_non_ws = false
          @mode = @original_mode
          if has_non_ws
            if @max_errors != 0
              text.each_char { parse_error("Non-whitespace character in table text", line, col) }
            end
            old_foster = @foster_parenting
            @foster_parenting = true
            process_chars_in_mode(MODE_IN_BODY, text, false, line, col)
            @foster_parenting = old_foster
          else
            insert_character_str(text, line)
          end
        end

        def input_type_hidden?(attrs, attr_len)
          return false unless attrs
          index = 0
          while index < attr_len
            slot = index * 2
            if attrs[slot] == "type"
              value = attrs[slot + 1]
              return ascii_equal?(value, "hidden") if value
              return false
            end
            index += 1
          end
          false
        end

        def ascii_equal?(left, right)
          return false unless left.bytesize == right.bytesize
          index = 0
          while index < left.bytesize
            byte = left.getbyte(index)
            byte += 32 if byte >= 65 && byte <= 90
            return false unless byte == right.getbyte(index)
            index += 1
          end
          true
        end

        def table_structure_start?(tag_id)
          tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_TBODY || tag_id == TAG_TFOOT ||
            tag_id == TAG_THEAD || tag_id == TAG_TR || tag_id == TAG_TD || tag_id == TAG_TH
        end

        def section_tag_on_stack
          index = @open_tags.length - 1
          while index >= 0
            if @open_ns[index] == NS_HTML &&
                (@open_tags[index] == TAG_TBODY || @open_tags[index] == TAG_TFOOT || @open_tags[index] == TAG_THEAD)
              return @open_tags[index]
            end
            return TAG_UNKNOWN if @open_ns[index] == NS_HTML && (@open_tags[index] == TAG_TABLE || @open_tags[index] == TAG_TEMPLATE || @open_tags[index] == TAG_HTML)
            index -= 1
          end
          TAG_UNKNOWN
        end
      end
    end
  end
end
