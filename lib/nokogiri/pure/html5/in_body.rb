# frozen_string_literal: true

require_relative "constants"

module Nokogiri
  module Pure
    module Html5
      # WHATWG "in body" insertion mode, including active formatting elements.
      module InBody
        include Constants

        def in_scope?(tag_id)
          index = @open_tags.length - 1
          while index >= 0
            open_tag = @open_tags[index]
            ns = @open_ns[index]
            return true if ns == NS_HTML && open_tag == tag_id
            if ns == NS_HTML
              return false if (TAG_FLAGS[open_tag] & FLAG_SCOPE_BASE) != 0
            elsif ns == NS_MATHML
              return false if (TAG_FLAGS[open_tag] & FLAG_MATHML_TEXT_INT) != 0 || open_tag == TAG_ANNOTATION_XML
            elsif ns == NS_SVG
              return false if (TAG_FLAGS[open_tag] & FLAG_SVG_HTML_INT) != 0
            end
            index -= 1
          end
          false
        end

        def in_list_item_scope?(tag_id)
          index = @open_tags.length - 1
          while index >= 0
            open_tag = @open_tags[index]
            ns = @open_ns[index]
            return true if ns == NS_HTML && open_tag == tag_id
            if ns == NS_HTML
              return false if (TAG_FLAGS[open_tag] & FLAG_SCOPE_BASE) != 0 || open_tag == TAG_OL || open_tag == TAG_UL
            elsif ns == NS_MATHML
              return false if (TAG_FLAGS[open_tag] & FLAG_MATHML_TEXT_INT) != 0 || open_tag == TAG_ANNOTATION_XML
            elsif ns == NS_SVG
              return false if (TAG_FLAGS[open_tag] & FLAG_SVG_HTML_INT) != 0
            end
            index -= 1
          end
          false
        end

        def in_button_scope?(tag_id)
          index = @open_tags.length - 1
          while index >= 0
            open_tag = @open_tags[index]
            ns = @open_ns[index]
            return true if ns == NS_HTML && open_tag == tag_id
            if ns == NS_HTML
              return false if (TAG_FLAGS[open_tag] & FLAG_SCOPE_BASE) != 0 || open_tag == TAG_BUTTON
            elsif ns == NS_MATHML
              return false if (TAG_FLAGS[open_tag] & FLAG_MATHML_TEXT_INT) != 0 || open_tag == TAG_ANNOTATION_XML
            elsif ns == NS_SVG
              return false if (TAG_FLAGS[open_tag] & FLAG_SVG_HTML_INT) != 0
            end
            index -= 1
          end
          false
        end

        def in_table_scope?(tag_id)
          index = @open_tags.length - 1
          while index >= 0
            open_tag = @open_tags[index]
            ns = @open_ns[index]
            return true if ns == NS_HTML && open_tag == tag_id
            return false if ns == NS_HTML && (open_tag == TAG_HTML || open_tag == TAG_TABLE || open_tag == TAG_TEMPLATE)
            index -= 1
          end
          false
        end

        def in_select_scope?(tag_id)
          index = @open_tags.length - 1
          while index >= 0
            open_tag = @open_tags[index]
            ns = @open_ns[index]
            return true if ns == NS_HTML && open_tag == tag_id
            return false if ns != NS_HTML || (open_tag != TAG_OPTION && open_tag != TAG_OPTGROUP)
            index -= 1
          end
          false
        end

        def has_heading_in_scope?
          index = @open_tags.length - 1
          while index >= 0
            tag_id = @open_tags[index]
            ns = @open_ns[index]
            return true if ns == NS_HTML && (TAG_FLAGS[tag_id] & FLAG_HEADING) != 0
            if ns == NS_HTML
              return false if (TAG_FLAGS[tag_id] & FLAG_SCOPE_BASE) != 0
            elsif ns == NS_MATHML
              return false if (TAG_FLAGS[tag_id] & FLAG_MATHML_TEXT_INT) != 0 || tag_id == TAG_ANNOTATION_XML
            elsif ns == NS_SVG
              return false if (TAG_FLAGS[tag_id] & FLAG_SVG_HTML_INT) != 0
            end
            index -= 1
          end
          false
        end

        def has_open_tag?(tag_id)
          index = @open_tags.length - 1
          while index >= 0
            return true if @open_ns[index] == NS_HTML && @open_tags[index] == tag_id
            index -= 1
          end
          false
        end

        def generate_implied_end_tags(except_tag_id = -1)
          while @open_tags.length > 0
            index = @open_tags.length - 1
            tag_id = @open_tags[index]
            break unless @open_ns[index] == NS_HTML && tag_id != except_tag_id && (TAG_FLAGS[tag_id] & FLAG_IMPLIED_END) != 0
            pop_open_element
          end
        end

        def generate_implied_end_tags_thoroughly
          while @open_tags.length > 0
            index = @open_tags.length - 1
            tag_id = @open_tags[index]
            break unless @open_ns[index] == NS_HTML && (TAG_FLAGS[tag_id] & FLAG_IMPLIED_END_THOROUGH) != 0
            pop_open_element
          end
        end

        def close_p_element(line = 0, col = 0)
          generate_implied_end_tags(TAG_P)
          parse_error("Unclosed elements remain when closing p. #{open_tags_summary}", line, col) unless current_tag == TAG_P && current_ns == NS_HTML
          pop_until_tag(TAG_P)
        end

        def push_afe_marker
          @afe << :marker
        end

        def push_afe(node, tag_id, name, attrs, attr_len)
          saved_attrs = nil
          if attr_len > 0
            attr_slots = attr_len * 2
            saved_attrs = Array.new(attr_slots)
            index = 0
            while index < attr_slots
              saved_attrs[index] = attrs[index]
              index += 1
            end
          end

          matching = 0
          earliest = -1
          index = @afe.length - 1
          while index >= 0
            entry = @afe[index]
            break if afe_marker?(entry)
            if entry[1] == tag_id && entry[4] == NS_HTML && entry[3] == saved_attrs
              matching += 1
              earliest = index
            end
            index -= 1
          end
          @afe.delete_at(earliest) if matching >= 3
          @afe << [node, tag_id, name, saved_attrs, NS_HTML]
        end

        def clear_afe_to_last_marker
          while !@afe.empty?
            entry = @afe.pop
            break if afe_marker?(entry)
          end
        end

        def reconstruct_active_formatting_elements
          return if @afe.empty?

          index = @afe.length - 1
          return if afe_marker?(@afe[index]) || stack_has_node?(@afe[index][0])

          while index > 0
            previous = @afe[index - 1]
            break if afe_marker?(previous) || stack_has_node?(previous[0])
            index -= 1
          end
          while index < @afe.length
            entry = @afe[index]
            break if afe_marker?(entry)
            node = clone_afe_entry(entry, entry[0]._line)
            insert_element_node(node, entry[1], entry[4])
            replacement = [node, entry[1], entry[2], entry[3], entry[4]]
            @afe[index] = replacement
            index += 1
          end
        end

        def clone_afe_entry(entry, line)
          attrs = entry[3]
          create_element_for_token(entry[1], entry[2], attrs, attrs ? attrs.length / 2 : 0, entry[4], line)
        end

        def run_adoption_agency(tag_id, name, line, col)
          outer = 0
          while outer < 8
            afe_index = last_afe_index(tag_id, name)
            if afe_index < 0
              process_any_other_end_tag(tag_id, name, line, col)
              return
            end
            formatting_entry = @afe[afe_index]
            formatting_node = formatting_entry[0]
            stack_index = stack_index_for_node(formatting_node)
            if stack_index < 0
              @afe.delete_at(afe_index)
              parse_error("Formatting element '#{name}' is not open. #{open_tags_summary}", line, col)
              return
            end
            unless in_scope?(tag_id)
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            parse_error("Misnested formatting end tag '#{name}'. #{open_tags_summary}", line, col) unless current_node.equal?(formatting_node)

            furthest_index = -1
            index = stack_index + 1
            while index < @open_nodes.length
              node_tag_id = @open_tags[index]
              ns = @open_ns[index]
              if (ns == NS_HTML && (TAG_FLAGS[node_tag_id] & FLAG_SPECIAL) != 0) ||
                  (ns == NS_MATHML && ((TAG_FLAGS[node_tag_id] & FLAG_MATHML_TEXT_INT) != 0 || node_tag_id == TAG_ANNOTATION_XML)) ||
                  (ns == NS_SVG && (TAG_FLAGS[node_tag_id] & FLAG_SVG_HTML_INT) != 0)
                furthest_index = index
                break
              end
              index += 1
            end
            if furthest_index < 0
              while @open_nodes.length > stack_index
                pop_open_element
              end
              @afe.delete_at(afe_index)
              return
            end

            common_ancestor = @open_nodes[stack_index - 1]
            furthest_block = @open_nodes[furthest_index]
            bookmark = afe_index
            last_node = furthest_block
            inner = 0
            node_index = furthest_index - 1
            while node_index > stack_index
              node = @open_nodes[node_index]
              inner += 1
              node_afe_index = afe_index_for_node(node)
              if inner > 3 && node_afe_index >= 0
                @afe.delete_at(node_afe_index)
                if node_afe_index < bookmark
                  bookmark -= 1
                  afe_index -= 1
                end
                node_afe_index = -1
              end
              if node_afe_index < 0
                remove_stack_at(node_index)
                furthest_index -= 1 if node_index < furthest_index
                node_index -= 1
                next
              end

              replacement = clone_afe_entry(@afe[node_afe_index], line)
              entry = @afe[node_afe_index]
              replacement_entry = [replacement, entry[1], entry[2], entry[3], entry[4]]
              @afe[node_afe_index] = replacement_entry
              @open_nodes[node_index] = replacement
              @open_tags[node_index] = entry[1]
              @open_ns[node_index] = entry[4]
              if last_node.equal?(furthest_block)
                bookmark = node_afe_index + 1
              end
              reparent_node_into(last_node, replacement)
              last_node = replacement
              node_index -= 1
            end

            remove_stack_at(stack_index)
            furthest_index -= 1 if stack_index < furthest_index
            unlink_node_fast(last_node)
            if common_ancestor && (@open_ns[stack_index - 1] == NS_HTML) &&
                (TAG_FLAGS[@open_tags[stack_index - 1]] & FLAG_FOSTER_TABLE) != 0
              was_foster_parenting = @foster_parenting
              @foster_parenting = true
              insert_node_at_appropriate_location(last_node, common_ancestor)
              @foster_parenting = was_foster_parenting
            else
              insert_node_at_appropriate_location(last_node, common_ancestor)
            end

            new_formatting = clone_afe_entry(formatting_entry, line)
            child = furthest_block._first_child
            while child
              next_child = child._next_sibling
              reparent_node_into(child, new_formatting)
              child = next_child
            end
            furthest_block._append_child_fast(new_formatting)

            old_afe_index = afe_index_for_node(formatting_node)
            @afe.delete_at(old_afe_index) if old_afe_index >= 0
            bookmark -= 1 if old_afe_index >= 0 && old_afe_index < bookmark
            bookmark = 0 if bookmark < 0
            bookmark = @afe.length if bookmark > @afe.length
            @afe.insert(bookmark, [new_formatting, formatting_entry[1], formatting_entry[2], formatting_entry[3], formatting_entry[4]])

            formatting_stack_index = stack_index_for_node(formatting_node)
            remove_stack_at(formatting_stack_index) if formatting_stack_index >= 0
            furthest_stack_index = stack_index_for_node(furthest_block)
            insert_stack_at(furthest_stack_index + 1, new_formatting, formatting_entry[1], formatting_entry[4])
            outer += 1
          end
        end

        def in_body_chars(str, all_ws, line, _col)
          reconstruct_active_formatting_elements unless @afe.empty?
          insert_character_str(str, line)
          @frameset_ok = false unless all_ws
        end

        def in_body_null(line, col)
          parse_error("Null character in body", line, col)
        end

        def in_body_comment(data, line, _col)
          insert_comment(data, line)
        end

        def in_body_eof(line, col)
          if !@template_modes.empty?
            process_eof_in_mode(MODE_IN_TEMPLATE, line, col)
            return
          end
          index = 0
          while index < @open_nodes.length
            if @open_ns[index] != NS_HTML || !allowed_body_eof_tag?(@open_tags[index])
              parse_error("Unexpected open element at end of file. #{open_tags_summary}", line, col)
              break
            end
            index += 1
          end
          @stopped = true
        end

        def in_body_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
          if tag_id == TAG_HTML
            parse_error("Unexpected html start tag. #{open_tags_summary}", line, col)
            if !has_open_tag?(TAG_TEMPLATE) && !@open_nodes.empty?
              merge_missing_attributes(@open_nodes[0], attrs, attr_len)
            end
          elsif tag_id == TAG_BASE || tag_id == TAG_BASEFONT || tag_id == TAG_BGSOUND || tag_id == TAG_LINK || tag_id == TAG_META ||
              tag_id == TAG_NOFRAMES || tag_id == TAG_SCRIPT || tag_id == TAG_STYLE || tag_id == TAG_TEMPLATE || tag_id == TAG_TITLE
            process_start_tag_in_mode(MODE_IN_HEAD, tag_id, name, self_closing, attrs, attr_len, line, col)
          elsif tag_id == TAG_BODY
            parse_error("Unexpected body start tag. #{open_tags_summary}", line, col)
            if @open_nodes.length > 1 && !has_open_tag?(TAG_TEMPLATE)
              merge_missing_attributes(@open_nodes[1], attrs, attr_len)
              @frameset_ok = false
            end
          elsif tag_id == TAG_FRAMESET
            parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            if @frameset_ok
              in_body_frameset(line, col)
            end
          elsif tag_id == TAG_ADDRESS || tag_id == TAG_ARTICLE || tag_id == TAG_ASIDE || tag_id == TAG_BLOCKQUOTE ||
              tag_id == TAG_CENTER || tag_id == TAG_DETAILS || tag_id == TAG_DIALOG || tag_id == TAG_DIR || tag_id == TAG_DIV ||
              tag_id == TAG_DL || tag_id == TAG_FIELDSET || tag_id == TAG_FIGCAPTION || tag_id == TAG_FIGURE || tag_id == TAG_FOOTER ||
              tag_id == TAG_HEADER || tag_id == TAG_HGROUP || tag_id == TAG_MAIN || tag_id == TAG_MENU || tag_id == TAG_NAV ||
              tag_id == TAG_OL || tag_id == TAG_P || tag_id == TAG_SEARCH || tag_id == TAG_SECTION || tag_id == TAG_SUMMARY ||
              tag_id == TAG_UL
            close_p_element(line, col) if in_button_scope?(TAG_P)
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_H1 || tag_id == TAG_H2 || tag_id == TAG_H3 || tag_id == TAG_H4 || tag_id == TAG_H5 ||
              tag_id == TAG_H6
            close_p_element(line, col) if in_button_scope?(TAG_P)
            if current_ns == NS_HTML && current_tag >= TAG_H1 && current_tag <= TAG_H6
              parse_error("Nested heading start tag '#{name}'. #{open_tags_summary}", line, col)
              pop_open_element
            end
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_PRE || tag_id == TAG_LISTING
            close_p_element(line, col) if in_button_scope?(TAG_P)
            insert_html_element(tag_id, name, attrs, attr_len, line)
            @strip_leading_lf = true
            @frameset_ok = false
          elsif tag_id == TAG_FORM
            if @form_element && !has_open_tag?(TAG_TEMPLATE)
              parse_error("Form start tag isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            close_p_element(line, col) if in_button_scope?(TAG_P)
            form = insert_html_element(tag_id, name, attrs, attr_len, line)
            @form_element = form unless has_open_tag?(TAG_TEMPLATE)
          elsif tag_id == TAG_LI
            @frameset_ok = false
            close_list_item_start(TAG_LI, line, col)
            close_p_element(line, col) if in_button_scope?(TAG_P)
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_DD || tag_id == TAG_DT
            @frameset_ok = false
            close_list_item_start(tag_id, line, col)
            close_p_element(line, col) if in_button_scope?(TAG_P)
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_PLAINTEXT
            close_p_element(line, col) if in_button_scope?(TAG_P)
            insert_html_element(tag_id, name, attrs, attr_len, line)
            @frameset_ok = false
            @tokenizer.state = Tokenizer::STATE_PLAINTEXT
          elsif tag_id == TAG_BUTTON
            if in_scope?(TAG_BUTTON)
              parse_error("Nested button start tag. #{open_tags_summary}", line, col)
              generate_implied_end_tags
              pop_until_tag(TAG_BUTTON)
            end
            reconstruct_active_formatting_elements unless @afe.empty?
            insert_html_element(tag_id, name, attrs, attr_len, line)
            @frameset_ok = false
          elsif tag_id == TAG_A
            existing = last_afe_index(TAG_A, "a")
            if existing >= 0
              parse_error("Nested a start tag. #{open_tags_summary}", line, col)
              run_adoption_agency(TAG_A, "a", line, col)
              existing = last_afe_index(TAG_A, "a")
              if existing >= 0
                node = @afe[existing][0]
                @afe.delete_at(existing)
                stack_index = stack_index_for_node(node)
                remove_stack_at(stack_index) if stack_index >= 0
              end
            end
            reconstruct_active_formatting_elements unless @afe.empty?
            node = insert_html_element(tag_id, name, attrs, attr_len, line)
            push_afe(node, tag_id, name, attrs, attr_len)
          elsif tag_id == TAG_B || tag_id == TAG_BIG || tag_id == TAG_CODE || tag_id == TAG_EM || tag_id == TAG_FONT ||
              tag_id == TAG_I || tag_id == TAG_NOBR || tag_id == TAG_S || tag_id == TAG_SMALL || tag_id == TAG_STRIKE ||
              tag_id == TAG_STRONG || tag_id == TAG_TT || tag_id == TAG_U
            if tag_id == TAG_NOBR && in_scope?(TAG_NOBR)
              parse_error("Nested nobr start tag. #{open_tags_summary}", line, col)
              run_adoption_agency(TAG_NOBR, "nobr", line, col)
            end
            reconstruct_active_formatting_elements unless @afe.empty?
            node = insert_html_element(tag_id, name, attrs, attr_len, line)
            push_afe(node, tag_id, name, attrs, attr_len)
          elsif tag_id == TAG_APPLET || tag_id == TAG_MARQUEE || tag_id == TAG_OBJECT
            reconstruct_active_formatting_elements unless @afe.empty?
            insert_html_element(tag_id, name, attrs, attr_len, line)
            push_afe_marker
            @frameset_ok = false
          elsif tag_id == TAG_TABLE
            close_p_element(line, col) if @quirks_mode != QUIRKS && in_button_scope?(TAG_P)
            insert_html_element(tag_id, name, attrs, attr_len, line)
            @frameset_ok = false
            @mode = MODE_IN_TABLE
          elsif tag_id == TAG_AREA || tag_id == TAG_BR || tag_id == TAG_EMBED || tag_id == TAG_IMG || tag_id == TAG_KEYGEN ||
              tag_id == TAG_WBR
            reconstruct_active_formatting_elements unless @afe.empty?
            insert_html_element(tag_id, name, attrs, attr_len, line)
            pop_open_element
            acknowledge_self_closing!
            @frameset_ok = false
          elsif tag_id == TAG_INPUT
            reconstruct_active_formatting_elements unless @afe.empty?
            insert_html_element(tag_id, name, attrs, attr_len, line)
            pop_open_element
            acknowledge_self_closing!
            @frameset_ok = false unless input_type_hidden?(attrs, attr_len)
          elsif tag_id == TAG_PARAM || tag_id == TAG_SOURCE || tag_id == TAG_TRACK
            insert_html_element(tag_id, name, attrs, attr_len, line)
            pop_open_element
            acknowledge_self_closing!
          elsif tag_id == TAG_HR
            close_p_element(line, col) if in_button_scope?(TAG_P)
            insert_html_element(tag_id, name, attrs, attr_len, line)
            pop_open_element
            acknowledge_self_closing!
            @frameset_ok = false
          elsif tag_id == TAG_IMAGE
            parse_error("Start tag 'image' is an alias for img", line, col)
            in_body_start_tag(TAG_IMG, "img", self_closing, attrs, attr_len, line, col)
          elsif tag_id == TAG_TEXTAREA
            insert_html_element(tag_id, name, attrs, attr_len, line)
            @strip_leading_lf = true
            @tokenizer.state = Tokenizer::STATE_RCDATA
            @original_mode = @mode
            @frameset_ok = false
            @mode = MODE_TEXT
          elsif tag_id == TAG_XMP
            close_p_element(line, col) if in_button_scope?(TAG_P)
            reconstruct_active_formatting_elements unless @afe.empty?
            @frameset_ok = false
            parse_generic_rawtext(tag_id, name, attrs, attr_len, line, false)
          elsif tag_id == TAG_IFRAME
            @frameset_ok = false
            parse_generic_rawtext(tag_id, name, attrs, attr_len, line, false)
          elsif tag_id == TAG_NOEMBED || tag_id == TAG_NOFRAMES
            parse_generic_rawtext(tag_id, name, attrs, attr_len, line, false)
          elsif tag_id == TAG_NOSCRIPT
            if @scripting
              parse_generic_rawtext(tag_id, name, attrs, attr_len, line, false)
            else
              process_any_other_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
            end
          elsif tag_id == TAG_SELECT
            reconstruct_active_formatting_elements unless @afe.empty?
            insert_html_element(tag_id, name, attrs, attr_len, line)
            @frameset_ok = false
            @mode = select_in_table_context? ? MODE_IN_SELECT_IN_TABLE : MODE_IN_SELECT
          elsif tag_id == TAG_OPTGROUP
            pop_current_option_group if current_tag == TAG_OPTGROUP && current_ns == NS_HTML
            pop_current_option if current_tag == TAG_OPTION && current_ns == NS_HTML
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_OPTION
            pop_current_option if current_tag == TAG_OPTION && current_ns == NS_HTML
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_RB || tag_id == TAG_RTC
            if in_scope?(TAG_RUBY)
              generate_implied_end_tags
              parse_error("Unexpected open element before #{name}. #{open_tags_summary}", line, col) unless current_tag == TAG_RUBY && current_ns == NS_HTML
            end
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_RP || tag_id == TAG_RT
            if in_scope?(TAG_RUBY)
              generate_implied_end_tags(TAG_RTC)
              if current_ns != NS_HTML || (current_tag != TAG_RUBY && current_tag != TAG_RTC)
                parse_error("Unexpected open element before #{name}. #{open_tags_summary}", line, col)
              end
            end
            insert_html_element(tag_id, name, attrs, attr_len, line)
          elsif tag_id == TAG_MATH
            reconstruct_active_formatting_elements unless @afe.empty?
            node = create_element_for_token(tag_id, name, attrs, attr_len, NS_MATHML, line)
            insert_element_node(node, tag_id, NS_MATHML)
            if self_closing
              acknowledge_self_closing!
              pop_open_element
            end
          elsif tag_id == TAG_SVG
            reconstruct_active_formatting_elements unless @afe.empty?
            node = create_element_for_token(tag_id, name, attrs, attr_len, NS_SVG, line)
            insert_element_node(node, tag_id, NS_SVG)
            if self_closing
              acknowledge_self_closing!
              pop_open_element
            end
          elsif tag_id == TAG_CAPTION || tag_id == TAG_COL || tag_id == TAG_COLGROUP || tag_id == TAG_FRAME || tag_id == TAG_HEAD ||
              tag_id == TAG_TBODY || tag_id == TAG_TD || tag_id == TAG_TFOOT || tag_id == TAG_TH || tag_id == TAG_THEAD ||
              tag_id == TAG_TR
            parse_error("Start tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
          else
            process_any_other_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
          end
        end

        def in_body_end_tag(tag_id, name, line, col)
          if tag_id == TAG_TEMPLATE
            process_end_tag_in_mode(MODE_IN_HEAD, tag_id, name, line, col)
          elsif tag_id == TAG_BODY
            unless in_scope?(TAG_BODY)
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            check_body_end_stack(line, col)
            @mode = MODE_AFTER_BODY
          elsif tag_id == TAG_HTML
            if in_scope?(TAG_BODY)
              check_body_end_stack(line, col)
              @mode = MODE_AFTER_BODY
              on_end_tag(tag_id, name, line, col)
            else
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            end
          elsif tag_id == TAG_ADDRESS || tag_id == TAG_ARTICLE || tag_id == TAG_ASIDE || tag_id == TAG_BLOCKQUOTE ||
              tag_id == TAG_BUTTON || tag_id == TAG_CENTER || tag_id == TAG_DETAILS || tag_id == TAG_DIALOG || tag_id == TAG_DIR ||
              tag_id == TAG_DIV || tag_id == TAG_DL || tag_id == TAG_FIELDSET || tag_id == TAG_FIGCAPTION || tag_id == TAG_FIGURE ||
              tag_id == TAG_FOOTER || tag_id == TAG_HEADER || tag_id == TAG_HGROUP || tag_id == TAG_LISTING || tag_id == TAG_MAIN ||
              tag_id == TAG_MENU || tag_id == TAG_NAV || tag_id == TAG_OL || tag_id == TAG_PRE || tag_id == TAG_SEARCH ||
              tag_id == TAG_SECTION || tag_id == TAG_SUMMARY || tag_id == TAG_UL
            end_tag_in_scope(tag_id, name, line, col)
          elsif tag_id == TAG_FORM
            if has_open_tag?(TAG_TEMPLATE)
              end_tag_in_scope(TAG_FORM, name, line, col)
            else
              form = @form_element
              @form_element = nil
              if form.nil? || !in_scope_node?(form)
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
                return
              end
              generate_implied_end_tags
              unless current_node.equal?(form)
                parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              end
              index = stack_index_for_node(form)
              remove_stack_at(index) if index >= 0
            end
          elsif tag_id == TAG_P
            unless in_button_scope?(TAG_P)
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              insert_html_element(TAG_P, "p", nil, 0, line)
            end
            close_p_element(line, col)
          elsif tag_id == TAG_LI
            unless in_list_item_scope?(TAG_LI)
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            generate_implied_end_tags(TAG_LI)
            parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == TAG_LI && current_ns == NS_HTML
            pop_until_tag(TAG_LI)
          elsif tag_id == TAG_DD || tag_id == TAG_DT
            unless in_scope?(tag_id)
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            generate_implied_end_tags(tag_id)
            parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == tag_id && current_ns == NS_HTML
            pop_until_tag(tag_id)
          elsif tag_id == TAG_H1 || tag_id == TAG_H2 || tag_id == TAG_H3 || tag_id == TAG_H4 || tag_id == TAG_H5 ||
              tag_id == TAG_H6
            unless has_heading_in_scope?
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            generate_implied_end_tags
            unless current_tag == tag_id && current_ns == NS_HTML
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            end
            pop_open_heading
          elsif tag_id == TAG_A || tag_id == TAG_B || tag_id == TAG_BIG || tag_id == TAG_CODE || tag_id == TAG_EM ||
              tag_id == TAG_FONT || tag_id == TAG_I || tag_id == TAG_NOBR || tag_id == TAG_S || tag_id == TAG_SMALL ||
              tag_id == TAG_STRIKE || tag_id == TAG_STRONG || tag_id == TAG_TT || tag_id == TAG_U
            run_adoption_agency(tag_id, name, line, col)
          elsif tag_id == TAG_APPLET || tag_id == TAG_MARQUEE || tag_id == TAG_OBJECT
            end_tag_with_marker(tag_id, name, line, col)
          elsif tag_id == TAG_BR
            parse_error("End tag 'br' is treated as a start tag. #{open_tags_summary}", line, col)
            in_body_start_tag(TAG_BR, "br", false, nil, 0, line, col)
          else
            process_any_other_end_tag(tag_id, name, line, col)
          end
        end

        private

        def afe_marker?(entry)
          entry.nil? || entry == :marker
        end

        def stack_has_node?(node)
          stack_index_for_node(node) >= 0
        end

        def stack_index_for_node(node)
          index = @open_nodes.length - 1
          while index >= 0
            return index if @open_nodes[index].equal?(node)
            index -= 1
          end
          -1
        end

        def in_open_stack?(node)
          stack_index_for_node(node) >= 0
        end

        def afe_index_for_node(node)
          index = @afe.length - 1
          while index >= 0
            entry = @afe[index]
            return index if !afe_marker?(entry) && entry[0].equal?(node)
            index -= 1
          end
          -1
        end

        def last_afe_index(tag_id, name)
          index = @afe.length - 1
          while index >= 0
            entry = @afe[index]
            return -1 if afe_marker?(entry)
            return index if entry[1] == tag_id && entry[2] == name && entry[4] == NS_HTML
            index -= 1
          end
          -1
        end

        def remove_stack_at(index)
          return if index < 0
          @open_nodes.delete_at(index)
          @open_tags.delete_at(index)
          @open_ns.delete_at(index)
        end

        def insert_stack_at(index, node, tag_id, ns)
          @open_nodes.insert(index, node)
          @open_tags.insert(index, tag_id)
          @open_ns.insert(index, ns)
        end

        def process_any_other_end_tag(tag_id, name, line, col)
          index = @open_nodes.length - 1
          while index >= 0
            if @open_ns[index] == NS_HTML && @open_nodes[index]._name == name
              generate_implied_end_tags(tag_id)
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless index == @open_nodes.length - 1
              while @open_nodes.length > index
                pop_open_element
              end
              return
            end
            ns = @open_ns[index]
            open_tag = @open_tags[index]
            special = (ns == NS_HTML && (TAG_FLAGS[open_tag] & FLAG_SPECIAL) != 0) ||
              (ns == NS_MATHML && ((TAG_FLAGS[open_tag] & FLAG_MATHML_TEXT_INT) != 0 || open_tag == TAG_ANNOTATION_XML)) ||
              (ns == NS_SVG && (TAG_FLAGS[open_tag] & FLAG_SVG_HTML_INT) != 0)
            if special
              parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            index -= 1
          end
        end

        def end_tag_in_scope(tag_id, name, line, col)
          unless in_scope?(tag_id)
            parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            return
          end
          generate_implied_end_tags
          parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == tag_id && current_ns == NS_HTML
          pop_until_tag(tag_id)
        end

        def end_tag_with_marker(tag_id, name, line, col)
          unless in_scope?(tag_id)
            parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col)
            return
          end
          generate_implied_end_tags
          parse_error("End tag '#{name}' isn't allowed here. #{open_tags_summary}", line, col) unless current_tag == tag_id && current_ns == NS_HTML
          pop_until_tag(tag_id)
          clear_afe_to_last_marker
        end

        def process_any_other_start_tag(tag_id, name, self_closing, attrs, attr_len, line, col)
          reconstruct_active_formatting_elements unless @afe.empty?
          insert_html_element(tag_id, name, attrs, attr_len, line)
        end

        def merge_missing_attributes(node, attrs, attr_len)
          return unless attrs && attr_len > 0
          index = 0
          while index < attr_len
            slot = index * 2
            attr_name = attrs[slot]
            exists = false
            stored = node._attrs
            if stored
              attr_index = 0
              while attr_index < stored.length
                if stored[attr_index] == attr_name && stored[attr_index + 2].nil?
                  exists = true
                  break
                end
                attr_index += 4
              end
            end
            unless exists
              stored = [] unless stored
              stored << attr_name << attrs[slot + 1] << nil << nil
              node._attrs = stored
            end
            index += 1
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

        def close_list_item_start(tag_id, line = 1, col = 1)
          index = @open_nodes.length - 1
          while index >= 0
            if @open_ns[index] == NS_HTML &&
                (@open_tags[index] == tag_id || ((tag_id == TAG_DD || tag_id == TAG_DT) &&
                 (@open_tags[index] == TAG_DD || @open_tags[index] == TAG_DT)))
              found_tag = @open_tags[index]
              generate_implied_end_tags(found_tag)
              unless current_tag == found_tag && current_ns == NS_HTML
                parse_error("Start tag isn't allowed here. #{open_tags_summary}", line, col)
              end
              pop_until_tag(found_tag)
              return
            end
            tid = @open_tags[index]
            break if @open_ns[index] == NS_HTML && (TAG_FLAGS[tid] & FLAG_SPECIAL) != 0 &&
                     tid != TAG_ADDRESS && tid != TAG_DIV && tid != TAG_P
            index -= 1
          end
        end

        def in_body_frameset(line, col)
          body_index = -1
          index = @open_tags.length - 1
          while index > 0
            if @open_ns[index] == NS_HTML && @open_tags[index] == TAG_BODY
              body_index = index
              break
            end
            index -= 1
          end
          return if body_index < 0
          body = @open_nodes[body_index]
          parent = body._parent
          body.unlink if parent
          while @open_nodes.length > body_index
            pop_open_element
          end
          # The html element remains on the stack; frameset replaces body.
          insert_html_element(TAG_FRAMESET, "frameset", nil, 0, line)
          @mode = MODE_IN_FRAMESET
          @frameset_ok = false
        end

        def select_in_table_context?
          index = @open_tags.length - 2
          while index >= 0
            tag_id = @open_tags[index]
            return false if @open_ns[index] == NS_HTML && (tag_id == TAG_TEMPLATE || tag_id == TAG_SELECT)
            if @open_ns[index] == NS_HTML &&
                (tag_id == TAG_TABLE || tag_id == TAG_CAPTION || tag_id == TAG_TBODY || tag_id == TAG_TFOOT ||
                 tag_id == TAG_THEAD || tag_id == TAG_TR || tag_id == TAG_TD || tag_id == TAG_TH)
              return true
            end
            index -= 1
          end
          false
        end

        def pop_current_option
          pop_open_element
        end

        def pop_current_option_group
          pop_open_element
        end

        def pop_open_heading
          while @open_nodes.length > 0
            index = @open_nodes.length - 1
            tag_id = @open_tags[index]
            ns = @open_ns[index]
            pop_open_element
            break if ns == NS_HTML && (TAG_FLAGS[tag_id] & FLAG_HEADING) != 0
          end
        end

        def allowed_body_eof_tag?(tag_id)
          tag_id == TAG_DD || tag_id == TAG_DT || tag_id == TAG_LI || tag_id == TAG_OPTGROUP || tag_id == TAG_OPTION ||
            tag_id == TAG_P || tag_id == TAG_RB || tag_id == TAG_RP || tag_id == TAG_RT || tag_id == TAG_RTC ||
            tag_id == TAG_TBODY || tag_id == TAG_TD || tag_id == TAG_TFOOT || tag_id == TAG_TH || tag_id == TAG_THEAD ||
            tag_id == TAG_TR || tag_id == TAG_BODY || tag_id == TAG_HTML
        end

        def in_scope_node?(target_node)
          index = @open_nodes.length - 1
          while index >= 0
            return true if @open_nodes[index].equal?(target_node)
            tag_id = @open_tags[index]
            ns = @open_ns[index]
            if ns == NS_HTML
              return false if (TAG_FLAGS[tag_id] & FLAG_SCOPE_BASE) != 0
            elsif ns == NS_MATHML
              return false if (TAG_FLAGS[tag_id] & FLAG_MATHML_TEXT_INT) != 0 || tag_id == TAG_ANNOTATION_XML
            elsif ns == NS_SVG
              return false if (TAG_FLAGS[tag_id] & FLAG_SVG_HTML_INT) != 0
            end
            index -= 1
          end
          false
        end

        def check_body_end_stack(line, col)
          index = 0
          while index < @open_nodes.length
            tag_id = @open_tags[index]
            if @open_ns[index] != NS_HTML || !allowed_body_eof_tag?(tag_id)
              parse_error("End tag 'body' isn't allowed here. #{open_tags_summary}", line, col)
              return
            end
            index += 1
          end
        end
      end
    end
  end
end
