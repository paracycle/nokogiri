# frozen_string_literal: true

require_relative "tokenizer_helpers"

module Nokogiri
  module Pure
    module Html5
      # Byte-oriented WHATWG HTML tokenizer. The state and scratch fields are all
      # created in initialize so a tokenization run keeps one stable object shape.
      class Tokenizer
        include TokenizerHelpers

        TAG_UNKNOWN = Constants::TAG_UNKNOWN
        TAG_NAMES = Constants::TAG_NAMES
        TAG_ID_BY_NAME = Constants::TAG_ID_BY_NAME
        TAG_ID_PACKED_BE = Constants::TAG_ID_PACKED_BE
        ATTR_NAME_PACKED_BE = Constants::ATTR_NAME_PACKED_BE
        INDENT_STRINGS = Constants::INDENT_STRINGS
        MAX_ENTITY_LEN = Entities::MAX_ENTITY_LEN
        MAX_LEGACY_LEN = Entities::MAX_LEGACY_LEN
        SEMI_ENTITIES = Entities::SEMI_ENTITIES

        # Big-endian packed entity tables (Fixnum * 256 + byte: zero Integer#<< C calls!)
        SEMI_PACKED_BE = begin
          h = {}
          Entities::SEMI_ENTITIES.each do |k, v|
            len = k.bytesize
            if len <= 7
              pk = 0
              i = 0
              while i < len
                pk = pk * 256 + k.getbyte(i)
                i += 1
              end
              h[pk] = v
            end
          end
          h.freeze
        end

        LEGACY_PACKED_BE = begin
          h = {}
          Entities::LEGACY_ENTITIES.each do |k, v|
            len = k.bytesize
            pk = 0
            i = 0
            while i < len
              pk = pk * 256 + k.getbyte(i)
              i += 1
            end
            h[pk] = v
          end
          h.freeze
        end

        # Single-table byte class for scan_data:
        # 0 = normal, 1 = tab/ff, 2 = LF, 3 = space, 4 = special (NUL, CR, &)
        DATA_BYTE_CLASS = begin
          tbl = Array.new(256, 0)
          tbl[9] = 1
          tbl[12] = 1
          tbl[10] = 2
          tbl[32] = 3
          tbl[0] = 4
          tbl[13] = 4
          tbl[38] = 4
          tbl.freeze
        end

        # 256-entry ASCII alphanumeric predicate table for parse_named_reference
        ASCII_ALNUM_BYTE = begin
          tbl = Array.new(256, false)
          (48..57).each { |b| tbl[b] = true }
          (65..90).each { |b| tbl[b] = true }
          (97..122).each { |b| tbl[b] = true }
          tbl.freeze
        end

        # 256-entry fast ASCII lowercase table for tag names: 0 = delimiter, NUL, or non-ASCII
        TAG_LOWER = begin
          tbl = Array.new(256, 0)
          b = 1
          while b < 128
            if b != 9 && b != 10 && b != 12 && b != 13 && b != 32 && b != 47 && b != 62
              tbl[b] = (b >= 65 && b <= 90) ? (b + 32) : b
            end
            b += 1
          end
          tbl.freeze
        end

        # 256-entry fast ASCII lowercase table for attribute names: also stops at '=' (61)
        ATTR_LOWER = begin
          tbl = TAG_LOWER.dup
          tbl[61] = 0
          tbl.freeze
        end

        # Additional WHATWG tokenizer error messages beyond TokenizerHelpers::ERROR_MESSAGES
        EXTRA_ERROR_MESSAGES = {
          "abrupt-doctype-public-identifier" => "Abrupt doctype public identifier.",
          "abrupt-doctype-system-identifier" => "Abrupt doctype system identifier.",
          "unexpected-equals-sign-before-attribute-name" => "Unexpected '=' before an attribute name.",
        }.freeze

        attr_accessor :state

        def initialize(input, tree_builder, max_attributes = 400, recording_errors = false)
          @input = input
          @tree_builder = tree_builder
          @max_attributes = max_attributes
          @recording_errors = recording_errors
          @state = STATE_DATA
          @len = input.bytesize
          @pos = 0
          @tok_tag_line = 1
          @tok_tag_col = 1
          @line = 1
          @col = 1
          @tok_tag_pk = 0
          @tok_tag_len = 0
          @tok_tag_ascii = true
          @tok_tag_buf = nil
          @tok_tag_name = nil
          @tok_tag_id = TAG_UNKNOWN
          @tok_is_end_tag = false
          @tok_self_closing = false
          @tok_attrs = []
          @tok_attr_len = 0
          @tok_attr_seen = {}
          @tok_attr_seen_used = false
          @tok_attr_name_pk = 0
          @tok_attr_name_len = 0
          @tok_attr_name_ascii = true
          @tok_attr_name_buf = nil
          @tok_attr_name = nil
          @tok_attr_value = nil
          @tok_attr_duplicate = false
          @tok_tag_had_attributes = false
          @last_start_tag_name = nil
          @tok_comment = +""
          @tok_comment_line = 1
          @tok_comment_col = 1
          @tok_cdata = +""
          @tok_cdata_line = 1
          @tok_cdata_col = 1
          @tok_doctype_name = nil
          @tok_doctype_public_id = nil
          @tok_doctype_system_id = nil
          @tok_doctype_force_quirks = false
          @tok_doctype_quote = 0
          @tok_charref_return_state = STATE_DATA
          @tok_script_double_escaped = false
          @tok_done = false
        end

        def stop!
          @tok_done = true
        end

        def run
          while @pos < @len && !@tok_done
            run_chunk
          end

          return self if @tree_builder.stopped?
          return self if @tok_done

          finish_at_eof
          self
        end

        def run_chunk
          budget = 256
          while @pos < @len && !@tok_done && budget > 0
            budget -= 1
            if @state == STATE_DATA
              scan_data
            elsif @state == STATE_RCDATA
              scan_raw_text(true, false, false)
            elsif @state == STATE_RAWTEXT
              scan_raw_text(false, false, false)
            elsif @state == STATE_SCRIPT_DATA || @state == STATE_SCRIPT_DATA_ESCAPE_START || @state == STATE_SCRIPT_DATA_ESCAPE_START_DASH ||
                @state == STATE_SCRIPT_DATA_ESCAPED || @state == STATE_SCRIPT_DATA_ESCAPED_DASH || @state == STATE_SCRIPT_DATA_ESCAPED_DASH_DASH ||
                @state == STATE_SCRIPT_DATA_ESCAPED_LESS_THAN_SIGN || @state == STATE_SCRIPT_DATA_ESCAPED_END_TAG_OPEN ||
                @state == STATE_SCRIPT_DATA_ESCAPED_END_TAG_NAME || @state == STATE_SCRIPT_DATA_DOUBLE_ESCAPE_START ||
                @state == STATE_SCRIPT_DATA_DOUBLE_ESCAPED || @state == STATE_SCRIPT_DATA_DOUBLE_ESCAPED_DASH ||
                @state == STATE_SCRIPT_DATA_DOUBLE_ESCAPED_DASH_DASH || @state == STATE_SCRIPT_DATA_DOUBLE_ESCAPED_LESS_THAN_SIGN ||
                @state == STATE_SCRIPT_DATA_DOUBLE_ESCAPE_END
              scan_raw_text(false, true, false)
            elsif @state == STATE_PLAINTEXT
              scan_raw_text(false, false, true)
            elsif @state == STATE_CDATA_SECTION
              scan_cdata
            elsif @state == STATE_TAG_OPEN
              state_tag_open
            elsif @state == STATE_END_TAG_OPEN
              state_end_tag_open
            elsif @state == STATE_TAG_NAME
              state_tag_name
            elsif @state == STATE_BEFORE_ATTRIBUTE_NAME
              state_before_attribute_name
            elsif @state == STATE_ATTRIBUTE_NAME
              state_attribute_name
            elsif @state == STATE_AFTER_ATTRIBUTE_NAME
              state_after_attribute_name
            elsif @state == STATE_BEFORE_ATTRIBUTE_VALUE
              state_before_attribute_value
            elsif @state == STATE_ATTRIBUTE_VALUE_DOUBLE_QUOTED
              state_attribute_value(34)
            elsif @state == STATE_ATTRIBUTE_VALUE_SINGLE_QUOTED
              state_attribute_value(39)
            elsif @state == STATE_ATTRIBUTE_VALUE_UNQUOTED
              state_attribute_value_unquoted
            elsif @state == STATE_AFTER_ATTRIBUTE_VALUE_QUOTED
              state_after_attribute_value_quoted
            elsif @state == STATE_SELF_CLOSING_START_TAG
              state_self_closing_start_tag
            elsif @state == STATE_MARKUP_DECLARATION_OPEN
              state_markup_declaration_open
            elsif @state == STATE_BOGUS_COMMENT
              state_bogus_comment
            elsif @state == STATE_COMMENT_START || @state == STATE_COMMENT_START_DASH || @state == STATE_COMMENT ||
                @state == STATE_COMMENT_LESS_THAN_SIGN || @state == STATE_COMMENT_LESS_THAN_SIGN_BANG || @state == STATE_COMMENT_LESS_THAN_SIGN_BANG_DASH ||
                @state == STATE_COMMENT_LESS_THAN_SIGN_BANG_DASH_DASH || @state == STATE_COMMENT_END_DASH || @state == STATE_COMMENT_END ||
                @state == STATE_COMMENT_END_BANG
              state_comment
            elsif @state == STATE_DOCTYPE || @state == STATE_BEFORE_DOCTYPE_NAME || @state == STATE_DOCTYPE_NAME ||
                @state == STATE_AFTER_DOCTYPE_NAME || @state == STATE_AFTER_DOCTYPE_PUBLIC_KEYWORD || @state == STATE_BEFORE_DOCTYPE_PUBLIC_IDENTIFIER ||
                @state == STATE_DOCTYPE_PUBLIC_IDENTIFIER_DOUBLE_QUOTED || @state == STATE_DOCTYPE_PUBLIC_IDENTIFIER_SINGLE_QUOTED ||
                @state == STATE_AFTER_DOCTYPE_PUBLIC_IDENTIFIER || @state == STATE_BETWEEN_DOCTYPE_PUBLIC_AND_SYSTEM_IDENTIFIERS ||
                @state == STATE_AFTER_DOCTYPE_SYSTEM_KEYWORD || @state == STATE_BEFORE_DOCTYPE_SYSTEM_IDENTIFIER ||
                @state == STATE_DOCTYPE_SYSTEM_IDENTIFIER_DOUBLE_QUOTED || @state == STATE_DOCTYPE_SYSTEM_IDENTIFIER_SINGLE_QUOTED ||
                @state == STATE_AFTER_DOCTYPE_SYSTEM_IDENTIFIER || @state == STATE_BOGUS_DOCTYPE
              state_doctype
            elsif @state == STATE_CDATA_SECTION_BRACKET || @state == STATE_CDATA_SECTION_END
              scan_cdata
            else
              # Character-reference substates are consumed synchronously by the
              # reference scanner; this also makes externally set helper states safe.
              @state = STATE_DATA
            end
          end
        end

        private

        def scan_data
          return scan_data_with_errors if @recording_errors

          input = @input
          pos = @pos
          lt = input.byteindex("<", pos)
          stop = lt || @len
          cursor = pos
          line = @line
          all_ws = true
          indent = true
          cls_tbl = DATA_BYTE_CLASS
          while cursor < stop
            cls = cls_tbl[input.getbyte(cursor)]
            if cls == 0
              all_ws = false
              indent = false
            elsif cls == 4
              break
            elsif cls == 2
              indent = false if cursor > pos
              line += 1
            elsif cls == 3
              indent = false if cursor == pos
            else
              indent = false
            end
            cursor += 1
          end

          if cursor > pos
            length = cursor - pos
            string = if indent && length <= 25
              INDENT_STRINGS[length - 1]
            else
              input.byteslice(pos, length)
            end
            start_line = @line
            @line = line
            @pos = cursor
            @tree_builder.on_characters(string, all_ws, start_line, 1)
            if lt && cursor == lt && @state == STATE_DATA && !@tok_done
              @tok_tag_line = line
              @pos = cursor + 1
              @state = STATE_TAG_OPEN
            end
            return
          end

          byte = input.getbyte(pos)
          if byte == 60
            @tok_tag_line = line
            @pos = pos + 1
            @state = STATE_TAG_OPEN
          elsif byte == 38
            parse_character_reference(false, nil)
          elsif byte == 13
            @pos = pos + 1
            @pos += 1 if @pos < @len && input.getbyte(@pos) == 10
            emit_characters("\n", true, line, 1)
            @line = line + 1
          elsif byte == 0
            @tree_builder.on_null_char(line, 1)
            @pos = pos + 1
          end
        end

        def scan_data_with_errors
          input = @input
          len = @len
          pos = @pos
          lt = input.byteindex("<", pos)
          stop = lt || len
          cursor = pos
          line = @line
          col = @col
          all_ws = true
          indent = true
          special = DATA_SPECIAL_BYTE
          ws_tbl = ASCII_WS_BYTE
          while cursor < stop
            byte = input.getbyte(cursor)
            break if special[byte]
            all_ws = false unless ws_tbl[byte]
            indent = false if (cursor == pos && byte != 10) || (cursor > pos && byte != 32)
            if byte == 10
              line += 1
              col = 1
            elsif (byte & 0xC0) != 0x80
              col += 1
            end
            cursor += 1
          end

          if cursor > pos
            length = cursor - pos
            string = if indent && length <= 25
              INDENT_STRINGS[length - 1]
            else
              input.byteslice(pos, length)
            end
            start_line = @line
            start_col = @col
            @line = line
            @col = col
            @pos = cursor
            @tree_builder.on_characters(string, all_ws, start_line, start_col)
            if lt && cursor == lt && @state == STATE_DATA && !@tok_done
              @tok_tag_line = line
              @tok_tag_col = col
              @pos = cursor + 1
              @col = col + 1
              @state = STATE_TAG_OPEN
            end
            return
          end

          byte = input.getbyte(pos)
          if byte == 60
            @tok_tag_line = line
            @tok_tag_col = col
            @pos = pos + 1
            @col = col + 1
            @state = STATE_TAG_OPEN
          elsif byte == 0
            tokenizer_error("unexpected-null-character", line, col)
            @tree_builder.on_null_char(line, col)
            @pos = pos + 1
            @col = col + 1
          elsif byte == 13
            @pos = pos + 1
            if @pos < len && input.getbyte(@pos) == 10
              @pos += 1
            end
            emit_characters("\n", true, line, col)
            @line = line + 1
            @col = 1
          elsif byte == 38
            parse_character_reference(false, nil)
          end
        end

        def scan_raw_text(rcdata, script, plaintext)
          lt = plaintext ? nil : @input.byteindex("<", @pos)
          stop = lt || @len
          cursor = @pos
          while cursor < stop
            byte = @input.getbyte(cursor)
            break if byte == 0 || byte == 13 || (rcdata && byte == 38) || (script && byte == 45)
            cursor += 1
          end
          if cursor > @pos
            emit_input_slice(@pos, cursor, @line, @col)
            advance_range(@pos, cursor)
            @pos = cursor
            return
          end

          if @pos >= @len
            return
          end
          byte = @input.getbyte(@pos)
          if byte == 0
            line = @line
            col = @col
            tokenizer_error("unexpected-null-character", line, col)
            emit_characters("\uFFFD", false, line, col)
            @pos += 1
            @col += 1
          elsif byte == 13
            line = @line
            col = @col
            @pos += 1
            @pos += 1 if @pos < @len && @input.getbyte(@pos) == 10
            emit_characters("\n", true, line, col)
            @line += 1
            @col = 1
          elsif byte == 38 && rcdata
            parse_character_reference(false, nil)
          elsif byte == 45 && script
            if @state != STATE_SCRIPT_DATA && starts_with_at?("-->", @pos)
              emit_input_slice(@pos, @pos + 3, @line, @col)
              advance_range(@pos, @pos + 3)
              @pos += 3
              @state = STATE_SCRIPT_DATA
              @tok_script_double_escaped = false
            else
              emit_input_slice(@pos, @pos + 1, @line, @col)
              advance_range(@pos, @pos + 1)
              @pos += 1
            end
          elsif byte == 60 && !plaintext
            if script && @state == STATE_SCRIPT_DATA && starts_with_at?("<!--", @pos)
              emit_input_slice(@pos, @pos + 4, @line, @col)
              advance_range(@pos, @pos + 4)
              @pos += 4
              @state = STATE_SCRIPT_DATA_ESCAPED
              @tok_script_double_escaped = false
            elsif script && @tok_script_double_escaped && script_double_end_at?(@pos)
              count = @last_start_tag_name.bytesize + 2
              emit_input_slice(@pos, @pos + count, @line, @col)
              advance_range(@pos, @pos + count)
              @pos += count
              @tok_script_double_escaped = false
              @state = STATE_SCRIPT_DATA_ESCAPED
            elsif !@tok_script_double_escaped && raw_end_tag_at?(@pos)
              start_raw_end_tag
            elsif script && @state == STATE_SCRIPT_DATA_ESCAPED && script_double_start_at?(@pos)
              count = @last_start_tag_name.bytesize + 1
              emit_input_slice(@pos, @pos + count, @line, @col)
              advance_range(@pos, @pos + count)
              @pos += count
              @tok_script_double_escaped = true
              @state = STATE_SCRIPT_DATA_DOUBLE_ESCAPED
            else
              emit_input_slice(@pos, @pos + 1, @line, @col)
              advance_range(@pos, @pos + 1)
              @pos += 1
            end
          end
        end

        def scan_cdata
          close = @input.byteindex("]]>", @pos)
          stop = close || @len
          cursor = @pos
          while cursor < stop
            byte = @input.getbyte(cursor)
            break if byte == 0 || byte == 13
            cursor += 1
          end
          if cursor > @pos
            @tok_cdata << @input.byteslice(@pos, cursor - @pos)
            advance_range(@pos, cursor)
            @pos = cursor
            return
          end
          if @pos < @len
            byte = @input.getbyte(@pos)
            if byte == 0
              emit_cdata
              @tree_builder.on_null_char(@line, @col)
              @pos += 1
              @col += 1
              @tok_cdata_line = @line
              @tok_cdata_col = @col
            elsif byte == 13
              @pos += 1
              @pos += 1 if @pos < @len && @input.getbyte(@pos) == 10
              @tok_cdata << "\n"
              @line += 1
              @col = 1
            elsif close == @pos
              @pos += 3
              @col += 3
              emit_cdata
              @state = STATE_DATA
            end
          end
        end

        def state_tag_open
          if @pos >= @len
            tokenizer_error("eof-before-tag-name")
            emit_characters("<", false, @tok_tag_line, @tok_tag_col)
            @state = STATE_DATA
            return
          end
          byte = @input.getbyte(@pos)
          if (byte >= 97 && byte <= 122) || (byte >= 65 && byte <= 90)
            scan_tag_fast(false)
          elsif byte == 47
            @pos += 1
            @col += 1 if @recording_errors
            if @pos < @len
              nb = @input.getbyte(@pos)
              if (nb >= 97 && nb <= 122) || (nb >= 65 && nb <= 90)
                scan_tag_fast(true)
                return
              end
            end
            @state = STATE_END_TAG_OPEN
          elsif byte == 33
            consume_byte
            @state = STATE_MARKUP_DECLARATION_OPEN
          elsif byte == 63
            tokenizer_error("unexpected-question-mark-instead-of-tag-name")
            begin_comment(@tok_tag_line, @tok_tag_col)
            @state = STATE_BOGUS_COMMENT
          else
            tokenizer_error("invalid-first-character-of-tag-name")
            emit_characters("<", false, @tok_tag_line, @tok_tag_col)
            @state = STATE_DATA
          end
        end

        def state_end_tag_open
          if @pos >= @len
            tokenizer_error("eof-before-tag-name")
            emit_characters("</", false, @tok_tag_line, @tok_tag_col)
            @state = STATE_DATA
            return
          end
          byte = @input.getbyte(@pos)
          if (byte >= 97 && byte <= 122) || (byte >= 65 && byte <= 90)
            scan_tag_fast(true)
          elsif byte == 62
            tokenizer_error("missing-end-tag-name")
            consume_byte
            @state = STATE_DATA
          else
            tokenizer_error("invalid-first-character-of-tag-name")
            begin_comment(@tok_tag_line, @tok_tag_col)
            @state = STATE_BOGUS_COMMENT
          end
        end

        # Single-pass ASCII tag + attribute fast path (zero Integer#<<, zero String.new(capacity:), zero Hash#clear)
        def scan_tag_fast(is_end)
          input = @input
          len = @len
          start = @pos
          cursor = start
          tbl = TAG_LOWER
          pk = 0
          has_upper = false
          byte = 0
          while cursor < len
            byte = input.getbyte(cursor)
            lb = tbl[byte]
            break if lb == 0
            has_upper = true if lb != byte
            pk = pk * 256 + lb if cursor - start < 7
            cursor += 1
          end

          # Fallback to full state machine if EOF, NUL, or non-ASCII byte in tag name
          if cursor >= len || byte == 0 || byte >= 128
            initialize_tag(is_end)
            i = start
            while i < cursor
              add_tag_name_byte(input.getbyte(i))
              i += 1
            end
            @col += (cursor - start) if @recording_errors
            @pos = cursor
            @state = STATE_TAG_NAME
            return
          end

          tlen = cursor - start
          if tlen <= 7
            tag_id = TAG_ID_PACKED_BE[pk] || TAG_UNKNOWN
            tag_name = if tag_id != TAG_UNKNOWN
              TAG_NAMES[tag_id]
            elsif has_upper
              input.byteslice(start, tlen).downcase
            else
              input.byteslice(start, tlen)
            end
          else
            raw = has_upper ? input.byteslice(start, tlen).downcase : input.byteslice(start, tlen)
            tag_id = TAG_ID_BY_NAME[raw] || TAG_UNKNOWN
            tag_name = tag_id != TAG_UNKNOWN ? TAG_NAMES[tag_id] : raw
          end

          @col += tlen if @recording_errors

          # Most common case (~60% of tags): immediate '>' with zero attributes!
          if byte == 62
            @pos = cursor + 1
            @col += 1 if @recording_errors
            @state = STATE_DATA
            if is_end
              @tree_builder.on_end_tag(tag_id, tag_name, @tok_tag_line, @tok_tag_col)
            else
              @last_start_tag_name = tag_name
              @tree_builder.on_start_tag(tag_id, tag_name, false, @tok_attrs, 0, @tok_tag_line, @tok_tag_col)
            end
            return
          end

          # Prepare tag fields for attributes or self-closing
          @tok_tag_id = tag_id
          @tok_tag_name = tag_name
          @tok_is_end_tag = is_end
          @tok_self_closing = false
          @tok_attr_len = 0
          @tok_tag_had_attributes = false
          if @tok_attr_seen_used
            @tok_attr_seen.clear
            @tok_attr_seen_used = false
          end

          if byte == 47
            @pos = cursor + 1
            @col += 1 if @recording_errors
            if @pos < len && input.getbyte(@pos) == 62
              @tok_self_closing = true
              @pos += 1
              @col += 1 if @recording_errors
              emit_tag
              return
            end
            @state = STATE_SELF_CLOSING_START_TAG
            return
          end

          # Whitespace before attributes: scan attributes inline!
          @pos = cursor
          scan_attrs_fast
        end

        def scan_attrs_fast
          input = @input
          len = @len
          pos = @pos
          line = @line
          col = @col
          recording_errors = @recording_errors
          attr_tbl = ATTR_LOWER
          packed_attrs = ATTR_NAME_PACKED_BE
          tok_attrs = @tok_attrs
          attr_len = @tok_attr_len
          max_attrs = @max_attributes

          while pos < len
            # Skip ASCII whitespace
            byte = input.getbyte(pos)
            while byte == 32 || byte == 9 || byte == 10 || byte == 12 || byte == 13
              if byte == 10
                line += 1
                col = 1
                pos += 1
              elsif byte == 13
                line += 1
                col = 1
                pos += 1
                pos += 1 if pos < len && input.getbyte(pos) == 10
              else
                pos += 1
                col += 1 if recording_errors
              end
              if pos >= len
                @pos = pos
                @line = line
                @col = col
                @tok_attr_len = attr_len
                @state = STATE_BEFORE_ATTRIBUTE_NAME
                return
              end
              byte = input.getbyte(pos)
            end

            if byte == 62 # '>'
              @pos = pos + 1
              @line = line
              @col = col + 1
              @tok_attr_len = attr_len
              emit_tag
              return
            elsif byte == 47 # '/'
              @pos = pos + 1
              @line = line
              @col = col + 1
              @tok_attr_len = attr_len
              if @pos < len && input.getbyte(@pos) == 62
                @tok_self_closing = true
                @pos += 1
                @col += 1 if recording_errors
                emit_tag
              else
                @state = STATE_SELF_CLOSING_START_TAG
              end
              return
            end

            # Scan ASCII attribute name
            name_start = pos
            pk = 0
            has_upper = false
            lb = attr_tbl[byte]
            if lb == 0
              @pos = pos
              @line = line
              @col = col
              @tok_attr_len = attr_len
              @state = STATE_BEFORE_ATTRIBUTE_NAME
              return
            end
            while pos < len
              byte = input.getbyte(pos)
              lb = attr_tbl[byte]
              break if lb == 0
              has_upper = true if lb != byte
              pk = pk * 256 + lb if pos - name_start < 7
              pos += 1
            end

            # Fallback to slow path if EOF, NUL, or non-ASCII in attribute name
            if pos >= len || byte == 0 || byte >= 128
              @pos = name_start
              @line = line
              @col = col
              @tok_attr_len = attr_len
              @state = STATE_BEFORE_ATTRIBUTE_NAME
              return
            end

            if recording_errors
              si = name_start
              while si < pos
                sb = input.getbyte(si)
                if sb == 34 || sb == 39 || sb == 60
                  tokenizer_error("unexpected-character-in-attribute-name", line, col + (si - name_start))
                end
                si += 1
              end
            end

            nlen = pos - name_start
            col += nlen if recording_errors
            @tok_tag_had_attributes = true

            attr_name = if nlen <= 7
              packed_attrs[pk] || (has_upper ? input.byteslice(name_start, nlen).downcase : input.byteslice(name_start, nlen))
            else
              has_upper ? input.byteslice(name_start, nlen).downcase : input.byteslice(name_start, nlen)
            end
            attr_name = -attr_name if nlen <= 64

            # Duplicate check & max_attributes check
            duplicate = false
            if attr_len <= 8
              i = 0
              while i < attr_len
                existing_name = tok_attrs[i * 2]
                if existing_name.equal?(attr_name) || existing_name == attr_name
                  duplicate = true
                  break
                end
                i += 1
              end
              if !duplicate && attr_len == 8
                seen = @tok_attr_seen
                @tok_attr_seen_used = true
                i = 0
                while i < attr_len
                  seen[tok_attrs[i * 2]] = true
                  i += 1
                end
              end
            else
              duplicate = @tok_attr_seen.key?(attr_name)
            end

            if duplicate
              if recording_errors
                @line = line
                @col = col
                tokenizer_error("duplicate-attribute")
              end
              @tok_attr_duplicate = true
            else
              if max_attrs >= 0 && attr_len >= max_attrs
                raise ArgumentError, "Attributes per element limit exceeded"
              end
              tok_attrs[attr_len * 2] = attr_name
              tok_attrs[attr_len * 2 + 1] = ""
              if attr_len >= 8
                @tok_attr_seen[attr_name] = true
                @tok_attr_seen_used = true
              end
              attr_len += 1
              @tok_attr_duplicate = false
            end

            # Fast path: '=' followed immediately by '"' or "'"
            if byte == 61
              pos += 1
              col += 1 if recording_errors
              if pos < len
                qbyte = input.getbyte(pos)
                if qbyte == 34 || qbyte == 39
                  pos += 1
                  col += 1 if recording_errors
                  qstr = qbyte == 34 ? "\"" : "'"
                  qpos = input.byteindex(qstr, pos)
                  if qpos
                    # Quick scan for special bytes (\0, \r, &, \n)
                    c = pos
                    val_line = line
                    val_col = col
                    amp_pos = nil
                    clean = true
                    while c < qpos
                      vb = input.getbyte(c)
                      if vb == 38
                        amp_pos ||= c
                      elsif vb == 0 || vb == 13
                        clean = false
                      end
                      if vb == 10
                        val_line += 1
                        val_col = 1
                      elsif recording_errors && (vb & 0xC0) != 0x80
                        val_col += 1
                      end
                      c += 1
                    end
                    decoded_value = if clean
                      if amp_pos.nil?
                        (qpos == pos) ? "" : input.byteslice(pos, qpos - pos)
                      elsif recording_errors
                        nil
                      elsif duplicate
                        ""
                      else
                        decode_fast_attribute_entities(input, pos, qpos)
                      end
                    end
                    if clean && decoded_value
                      unless duplicate
                        tok_attrs[attr_len * 2 - 1] = decoded_value
                      end
                      pos = qpos + 1
                      line = val_line
                      col = recording_errors ? val_col + 1 : val_col
                      # Check byte immediately after closing quote
                      if pos < len
                        after = input.getbyte(pos)
                        if after == 32 || after == 9 || after == 10 || after == 12 || after == 13
                          next
                        elsif after == 62
                          @pos = pos + 1
                          @line = line
                          @col = col + 1
                          @tok_attr_len = attr_len
                          emit_tag
                          return
                        elsif after == 47
                          @pos = pos + 1
                          @line = line
                          @col = col + 1
                          @tok_attr_len = attr_len
                          if @pos < len && input.getbyte(@pos) == 62
                            @tok_self_closing = true
                            @pos += 1
                            @col += 1 if recording_errors
                            emit_tag
                          else
                            @state = STATE_SELF_CLOSING_START_TAG
                          end
                          return
                        end
                      end
                      @pos = pos
                      @line = line
                      @col = col
                      @tok_attr_len = attr_len
                      @state = STATE_AFTER_ATTRIBUTE_VALUE_QUOTED
                      return
                    end
                  end
                  # Contains '&', '\0', '\r', or EOF -> hand off to full quoted attr state
                  @pos = pos
                  @line = line
                  @col = col
                  @tok_attr_len = attr_len
                  @tok_attr_value = +""
                  @state = qbyte == 34 ? STATE_ATTRIBUTE_VALUE_DOUBLE_QUOTED : STATE_ATTRIBUTE_VALUE_SINGLE_QUOTED
                  return
                end
              end
              @pos = pos
              @line = line
              @col = col
              @tok_attr_len = attr_len
              @state = STATE_BEFORE_ATTRIBUTE_VALUE
              return
            elsif byte == 62
              @pos = pos + 1
              @line = line
              @col = col + 1
              @tok_attr_len = attr_len
              emit_tag
              return
            elsif byte == 47
              @pos = pos + 1
              @line = line
              @col = col + 1
              @tok_attr_len = attr_len
              if @pos < len && input.getbyte(@pos) == 62
                @tok_self_closing = true
                @pos += 1
                @col += 1 if recording_errors
                emit_tag
              else
                @state = STATE_SELF_CLOSING_START_TAG
              end
              return
            else
              # Whitespace after attribute name -> could be boolean attr or spaced '='
              @pos = pos
              @line = line
              @col = col
              @tok_attr_len = attr_len
              @state = STATE_AFTER_ATTRIBUTE_NAME
              return
            end
          end

          @pos = pos
          @line = line
          @col = col
          @tok_attr_len = attr_len
          @state = STATE_BEFORE_ATTRIBUTE_NAME
        end

        def state_tag_name
          while @pos < @len
            byte = @input.getbyte(@pos)
            if tokenizer_ascii_ws?(byte)
              finish_tag_name
              consume_byte
              @state = STATE_BEFORE_ATTRIBUTE_NAME
              return
            elsif byte == 47
              finish_tag_name
              consume_byte
              @state = STATE_SELF_CLOSING_START_TAG
              return
            elsif byte == 62
              finish_tag_name
              consume_byte
              emit_tag
              return
            else
              if byte == 0
                tokenizer_error("unexpected-null-character")
                append_tag_replacement
              else
                add_tag_name_byte(byte)
              end
              consume_byte
            end
          end
          tokenizer_error("eof-in-tag")
          @state = STATE_DATA
        end

        def state_before_attribute_name
          while @pos < @len
            byte = @input.getbyte(@pos)
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 47
              consume_byte
              @state = STATE_SELF_CLOSING_START_TAG
              return
            elsif byte == 62
              consume_byte
              emit_tag
              return
            else
              start_attribute_name
              if byte == 0
                tokenizer_error("unexpected-null-character")
                append_attr_replacement
              else
                if byte == 34 || byte == 39 || byte == 60
                  tokenizer_error("unexpected-character-in-attribute-name")
                elsif byte == 61
                  tokenizer_error("unexpected-equals-sign-before-attribute-name")
                end
                add_attribute_name_byte(byte)
              end
              consume_byte
              @state = STATE_ATTRIBUTE_NAME
              return
            end
          end
          tokenizer_error("eof-in-tag")
          @state = STATE_DATA
        end

        def state_attribute_name
          while @pos < @len
            byte = @input.getbyte(@pos)
            if tokenizer_ascii_ws?(byte)
              finish_attribute_name
              consume_byte
              @state = STATE_AFTER_ATTRIBUTE_NAME
              return
            elsif byte == 47 || byte == 62
              finish_attribute_name
              @state = STATE_BEFORE_ATTRIBUTE_NAME
              return
            elsif byte == 61
              finish_attribute_name
              consume_byte
              @state = STATE_BEFORE_ATTRIBUTE_VALUE
              return
            else
              if byte == 0
                tokenizer_error("unexpected-null-character")
                append_attr_replacement
              else
                if byte == 34 || byte == 39 || byte == 60
                  tokenizer_error("unexpected-character-in-attribute-name")
                end
                add_attribute_name_byte(byte)
              end
              consume_byte
            end
          end
          tokenizer_error("eof-in-tag")
          @state = STATE_DATA
        end

        def state_after_attribute_name
          while @pos < @len
            byte = @input.getbyte(@pos)
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 47
              consume_byte
              @state = STATE_SELF_CLOSING_START_TAG
              return
            elsif byte == 61
              consume_byte
              @state = STATE_BEFORE_ATTRIBUTE_VALUE
              return
            elsif byte == 62
              consume_byte
              emit_tag
              return
            else
              start_attribute_name
              if byte == 0
                tokenizer_error("unexpected-null-character")
                append_attr_replacement
              else
                if byte == 34 || byte == 39 || byte == 60
                  tokenizer_error("unexpected-character-in-attribute-name")
                end
                add_attribute_name_byte(byte)
              end
              consume_byte
              @state = STATE_ATTRIBUTE_NAME
              return
            end
          end
          tokenizer_error("eof-in-tag")
          @state = STATE_DATA
        end

        def state_before_attribute_value
          while @pos < @len
            byte = @input.getbyte(@pos)
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 34
              consume_byte
              reset_attribute_value
              @state = STATE_ATTRIBUTE_VALUE_DOUBLE_QUOTED
              return
            elsif byte == 39
              consume_byte
              reset_attribute_value
              @state = STATE_ATTRIBUTE_VALUE_SINGLE_QUOTED
              return
            elsif byte == 62
              tokenizer_error("missing-attribute-value")
              reset_attribute_value
              store_attribute_value
              consume_byte
              emit_tag
              return
            else
              reset_attribute_value
              @state = STATE_ATTRIBUTE_VALUE_UNQUOTED
              return
            end
          end
          tokenizer_error("eof-in-tag")
          @state = STATE_DATA
        end

        def state_attribute_value(quote)
          quote_string = quote == 34 ? "\"" : "'"
          qpos = @input.byteindex(quote_string, @pos) || @len
          cursor = @pos
          while cursor < qpos
            byte = @input.getbyte(cursor)
            break if byte == 0 || byte == 13 || byte == 38
            cursor += 1
          end
          if cursor > @pos
            @tok_attr_value << @input.byteslice(@pos, cursor - @pos)
            advance_range(@pos, cursor)
            @pos = cursor
            return
          end
          if @pos >= @len
            tokenizer_error("eof-in-tag")
            @state = STATE_DATA
            return
          end
          byte = @input.getbyte(@pos)
          if byte == quote && @pos == qpos
            store_attribute_value
            consume_byte
            @state = STATE_AFTER_ATTRIBUTE_VALUE_QUOTED
          elsif byte == 38
            parse_character_reference(true, quote)
          elsif byte == 0
            tokenizer_error("unexpected-null-character")
            @tok_attr_value << "\uFFFD"
            consume_byte
          elsif byte == 13
            consume_newline_into(@tok_attr_value)
          end
        end

        def state_attribute_value_unquoted
          while @pos < @len
            byte = @input.getbyte(@pos)
            if tokenizer_ascii_ws?(byte)
              store_attribute_value
              consume_byte
              @state = STATE_BEFORE_ATTRIBUTE_NAME
              return
            elsif byte == 62
              store_attribute_value
              consume_byte
              emit_tag
              return
            elsif byte == 38
              parse_character_reference(true, nil)
            elsif byte == 0
              tokenizer_error("unexpected-null-character")
              @tok_attr_value << "\uFFFD"
              consume_byte
            elsif byte == 13
              consume_newline_into(@tok_attr_value)
            else
              if byte == 34 || byte == 39 || byte == 60 || byte == 61 || byte == 96
                tokenizer_error("unexpected-character-in-unquoted-attribute-value")
              end
              @tok_attr_value << @input.byteslice(@pos, 1)
              consume_byte
            end
          end
          tokenizer_error("eof-in-tag")
          @state = STATE_DATA
        end

        def state_after_attribute_value_quoted
          if @pos >= @len
            tokenizer_error("eof-in-tag")
            @state = STATE_DATA
            return
          end
          byte = @input.getbyte(@pos)
          if tokenizer_ascii_ws?(byte)
            consume_byte
            @state = STATE_BEFORE_ATTRIBUTE_NAME
          elsif byte == 47
            consume_byte
            @state = STATE_SELF_CLOSING_START_TAG
          elsif byte == 62
            consume_byte
            emit_tag
          else
            tokenizer_error("missing-whitespace-between-attributes")
            @state = STATE_BEFORE_ATTRIBUTE_NAME
          end
        end

        def state_self_closing_start_tag
          if @pos >= @len
            tokenizer_error("eof-in-tag")
            @state = STATE_DATA
            return
          end
          if @input.getbyte(@pos) == 62
            @tok_self_closing = true
            consume_byte
            emit_tag
          else
            tokenizer_error("unexpected-solidus-in-tag")
            @state = STATE_BEFORE_ATTRIBUTE_NAME
          end
        end

        def state_markup_declaration_open
          if starts_with_at?("--", @pos)
            @pos += 2
            advance_range(@pos - 2, @pos)
            begin_comment(@tok_tag_line, @tok_tag_col)
            @state = STATE_COMMENT_START
          elsif ascii_word_at?("DOCTYPE", @pos)
            advance_ascii_word("DOCTYPE")
            @tok_doctype_name = nil
            @tok_doctype_public_id = nil
            @tok_doctype_system_id = nil
            @tok_doctype_force_quirks = false
            @state = STATE_DOCTYPE
          elsif starts_with_at?("[CDATA[", @pos)
            if @tree_builder.in_foreign_content?
              @pos += 7
              advance_range(@pos - 7, @pos)
              @tok_cdata.clear
              @tok_cdata_line = @line
              @tok_cdata_col = @col
              @state = STATE_CDATA_SECTION
            else
              tokenizer_error("cdata-in-html-content", @line, @col)
              @pos += 7
              advance_range(@pos - 7, @pos)
              begin_comment(@tok_tag_line, @tok_tag_col)
              @tok_comment << "[CDATA["
              @state = STATE_BOGUS_COMMENT
            end
          else
            tokenizer_error("incorrectly-opened-comment")
            begin_comment(@tok_tag_line, @tok_tag_col)
            @state = STATE_BOGUS_COMMENT
          end
        end

        def state_bogus_comment
          while @pos < @len
            byte = @input.getbyte(@pos)
            if byte == 62
              consume_byte
              emit_comment
              return
            elsif byte == 0
              tokenizer_error("unexpected-null-character")
              @tok_comment << "\uFFFD"
              consume_byte
            elsif byte == 13
              consume_newline_into(@tok_comment)
            else
              @tok_comment << @input.byteslice(@pos, 1)
              consume_byte
            end
          end
          emit_comment
        end

        def state_comment
          if @state == STATE_COMMENT_START
            if @pos < @len && @input.getbyte(@pos) == 45
              consume_byte
              @state = STATE_COMMENT_START_DASH
            elsif @pos < @len && @input.getbyte(@pos) == 62
              tokenizer_error("abrupt-closing-of-empty-comment")
              consume_byte
              emit_comment
            else
              @state = STATE_COMMENT
            end
            return
          elsif @state == STATE_COMMENT_START_DASH
            if @pos < @len && @input.getbyte(@pos) == 45
              consume_byte
              @state = STATE_COMMENT_END
            elsif @pos < @len && @input.getbyte(@pos) == 62
              tokenizer_error("abrupt-closing-of-empty-comment")
              consume_byte
              emit_comment
            else
              @tok_comment << "-"
              @state = STATE_COMMENT
            end
            return
          elsif @state >= STATE_COMMENT_LESS_THAN_SIGN && @state <= STATE_COMMENT_LESS_THAN_SIGN_BANG_DASH_DASH
            state_comment_less_than
            return
          elsif @state == STATE_COMMENT_END_DASH
            if @pos >= @len
              tokenizer_error("eof-in-comment")
              emit_comment
            elsif @input.getbyte(@pos) == 45
              consume_byte
              @state = STATE_COMMENT_END
            else
              @tok_comment << "-"
              @state = STATE_COMMENT
            end
            return
          elsif @state == STATE_COMMENT_END
            if @pos < @len && @input.getbyte(@pos) == 62
              consume_byte
              emit_comment
            elsif @pos < @len && @input.getbyte(@pos) == 33
              consume_byte
              @state = STATE_COMMENT_END_BANG
            elsif @pos < @len && @input.getbyte(@pos) == 45
              @tok_comment << "-"
              consume_byte
            else
              @tok_comment << "--"
              @state = STATE_COMMENT
            end
            return
          elsif @state == STATE_COMMENT_END_BANG
            if @pos < @len && @input.getbyte(@pos) == 62
              tokenizer_error("incorrectly-closed-comment")
              consume_byte
              emit_comment
            elsif @pos < @len && @input.getbyte(@pos) == 45
              @tok_comment << "--!"
              consume_byte
              @state = STATE_COMMENT_END_DASH
            else
              @tok_comment << "--!"
              @state = STATE_COMMENT
            end
            return
          end
          if @pos >= @len
            tokenizer_error("eof-in-comment")
            emit_comment
            return
          end
          if starts_with_at?("-->", @pos)
            if @tok_comment.empty?
              tokenizer_error("abrupt-closing-of-empty-comment")
            end
            @pos += 3
            advance_range(@pos - 3, @pos)
            emit_comment
          elsif starts_with_at?("--!>", @pos)
            tokenizer_error("incorrectly-closed-comment")
            @pos += 4
            advance_range(@pos - 4, @pos)
            emit_comment
          elsif starts_with_at?("--->", @pos)
            @tok_comment << "-"
            consume_byte
          else
            byte = @input.getbyte(@pos)
            if byte == 0
              tokenizer_error("unexpected-null-character")
              @tok_comment << "\uFFFD"
              consume_byte
            elsif byte == 13
              consume_newline_into(@tok_comment)
            elsif byte == 60
              @tok_comment << "<"
              consume_byte
              @state = STATE_COMMENT_LESS_THAN_SIGN
            elsif byte == 45
              if @pos + 1 < @len && @input.getbyte(@pos + 1) == 45
                @pos += 2
                advance_range(@pos - 2, @pos)
                @state = STATE_COMMENT_END
              else
                consume_byte
                @state = STATE_COMMENT_END_DASH
              end
            else
              @tok_comment << @input.byteslice(@pos, 1)
              consume_byte
            end
          end
        end

        def state_comment_less_than
          if @state == STATE_COMMENT_LESS_THAN_SIGN
            if @pos < @len && @input.getbyte(@pos) == 33
              @tok_comment << "!"
              consume_byte
              @state = STATE_COMMENT_LESS_THAN_SIGN_BANG
            elsif @pos < @len && @input.getbyte(@pos) == 60
              @tok_comment << "<"
              consume_byte
            else
              @state = STATE_COMMENT
            end
          elsif @state == STATE_COMMENT_LESS_THAN_SIGN_BANG
            if @pos < @len && @input.getbyte(@pos) == 45
              consume_byte
              @state = STATE_COMMENT_LESS_THAN_SIGN_BANG_DASH
            else
              @state = STATE_COMMENT
            end
          elsif @state == STATE_COMMENT_LESS_THAN_SIGN_BANG_DASH
            if @pos < @len && @input.getbyte(@pos) == 45
              consume_byte
              @state = STATE_COMMENT_LESS_THAN_SIGN_BANG_DASH_DASH
            else
              @state = STATE_COMMENT_END_DASH
            end
          elsif @pos >= @len || @input.getbyte(@pos) == 62
            @state = STATE_COMMENT_END
          else
            tokenizer_error("nested-comment")
            @state = STATE_COMMENT_END
          end
        end

        def state_doctype
          if @pos >= @len
            unless @state == STATE_BOGUS_DOCTYPE
              tokenizer_error("eof-in-doctype")
              @tok_doctype_force_quirks = true
            end
            emit_doctype
            return
          end
          byte = @input.getbyte(@pos)
          if @state == STATE_DOCTYPE
            if tokenizer_ascii_ws?(byte)
              consume_byte
              @state = STATE_BEFORE_DOCTYPE_NAME
            elsif byte == 62
              @state = STATE_BEFORE_DOCTYPE_NAME
            else
              tokenizer_error("missing-whitespace-before-doctype-name")
              @state = STATE_BEFORE_DOCTYPE_NAME
            end
          elsif @state == STATE_BEFORE_DOCTYPE_NAME
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 62
              tokenizer_error("missing-doctype-name")
              @tok_doctype_force_quirks = true
              consume_byte
              emit_doctype
            else
              @tok_doctype_name = String.new("", capacity: 16, encoding: Encoding::UTF_8)
              if byte == 0
                tokenizer_error("unexpected-null-character")
                @tok_doctype_name << "\uFFFD"
              else
                append_lowercase_input_byte(@tok_doctype_name, byte)
              end
              consume_byte
              @state = STATE_DOCTYPE_NAME
            end
          elsif @state == STATE_DOCTYPE_NAME
            if tokenizer_ascii_ws?(byte)
              consume_byte
              @state = STATE_AFTER_DOCTYPE_NAME
            elsif byte == 62
              consume_byte
              emit_doctype
            elsif byte == 0
              tokenizer_error("unexpected-null-character")
              @tok_doctype_name << "\uFFFD"
              consume_byte
            else
              append_lowercase_input_byte(@tok_doctype_name, byte)
              consume_byte
            end
          elsif @state == STATE_AFTER_DOCTYPE_NAME
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 62
              consume_byte
              emit_doctype
            elsif ascii_word_at?("PUBLIC", @pos)
              advance_ascii_word("PUBLIC")
              @state = STATE_AFTER_DOCTYPE_PUBLIC_KEYWORD
            elsif ascii_word_at?("SYSTEM", @pos)
              advance_ascii_word("SYSTEM")
              @state = STATE_AFTER_DOCTYPE_SYSTEM_KEYWORD
            else
              tokenizer_error("invalid-character-sequence-after-doctype-name")
              @tok_doctype_force_quirks = true
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_AFTER_DOCTYPE_PUBLIC_KEYWORD
            if tokenizer_ascii_ws?(byte)
              consume_byte
              @state = STATE_BEFORE_DOCTYPE_PUBLIC_IDENTIFIER
            elsif byte == 34 || byte == 39
              tokenizer_error("missing-whitespace-after-doctype-public-keyword")
              start_doctype_identifier(true, byte)
            elsif byte == 62
              tokenizer_error("missing-doctype-public-identifier")
              @tok_doctype_force_quirks = true
              consume_byte
              emit_doctype
            else
              tokenizer_error("missing-quote-before-doctype-public-identifier")
              @tok_doctype_force_quirks = true
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_BEFORE_DOCTYPE_PUBLIC_IDENTIFIER
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 34 || byte == 39
              start_doctype_identifier(true, byte)
            elsif byte == 62
              tokenizer_error("missing-doctype-public-identifier")
              @tok_doctype_force_quirks = true
              consume_byte
              emit_doctype
            else
              tokenizer_error("missing-quote-before-doctype-public-identifier")
              @tok_doctype_force_quirks = true
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_DOCTYPE_PUBLIC_IDENTIFIER_DOUBLE_QUOTED || @state == STATE_DOCTYPE_PUBLIC_IDENTIFIER_SINGLE_QUOTED
            scan_doctype_identifier(true, byte)
          elsif @state == STATE_AFTER_DOCTYPE_PUBLIC_IDENTIFIER
            if tokenizer_ascii_ws?(byte)
              consume_byte
              @state = STATE_BETWEEN_DOCTYPE_PUBLIC_AND_SYSTEM_IDENTIFIERS
            elsif byte == 62
              consume_byte
              emit_doctype
            elsif byte == 34 || byte == 39
              tokenizer_error("missing-whitespace-between-doctype-public-and-system-identifiers")
              start_doctype_identifier(false, byte)
            else
              tokenizer_error("missing-quote-before-doctype-system-identifier")
              @tok_doctype_force_quirks = true
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_BETWEEN_DOCTYPE_PUBLIC_AND_SYSTEM_IDENTIFIERS
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 62
              consume_byte
              emit_doctype
            elsif byte == 34 || byte == 39
              start_doctype_identifier(false, byte)
            else
              tokenizer_error("missing-quote-before-doctype-system-identifier")
              @tok_doctype_force_quirks = true
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_AFTER_DOCTYPE_SYSTEM_KEYWORD
            if tokenizer_ascii_ws?(byte)
              consume_byte
              @state = STATE_BEFORE_DOCTYPE_SYSTEM_IDENTIFIER
            elsif byte == 34 || byte == 39
              tokenizer_error("missing-whitespace-after-doctype-system-keyword")
              start_doctype_identifier(false, byte)
            elsif byte == 62
              tokenizer_error("missing-doctype-system-identifier")
              @tok_doctype_force_quirks = true
              consume_byte
              emit_doctype
            else
              tokenizer_error("missing-quote-before-doctype-system-identifier")
              @tok_doctype_force_quirks = true
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_BEFORE_DOCTYPE_SYSTEM_IDENTIFIER
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 34 || byte == 39
              start_doctype_identifier(false, byte)
            elsif byte == 62
              tokenizer_error("missing-doctype-system-identifier")
              @tok_doctype_force_quirks = true
              consume_byte
              emit_doctype
            else
              tokenizer_error("missing-quote-before-doctype-system-identifier")
              @tok_doctype_force_quirks = true
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_DOCTYPE_SYSTEM_IDENTIFIER_DOUBLE_QUOTED || @state == STATE_DOCTYPE_SYSTEM_IDENTIFIER_SINGLE_QUOTED
            scan_doctype_identifier(false, byte)
          elsif @state == STATE_AFTER_DOCTYPE_SYSTEM_IDENTIFIER
            if tokenizer_ascii_ws?(byte)
              consume_byte
            elsif byte == 62
              consume_byte
              emit_doctype
            else
              tokenizer_error("unexpected-character-after-doctype-system-identifier")
              @state = STATE_BOGUS_DOCTYPE
            end
          elsif @state == STATE_BOGUS_DOCTYPE
            if byte == 62
              consume_byte
              emit_doctype
            else
              tokenizer_error("unexpected-null-character") if byte == 0
              consume_byte
            end
          end
        end

        def initialize_tag(is_end)
          @tok_tag_pk = 0
          @tok_tag_len = 0
          @tok_tag_ascii = true
          @tok_tag_buf = nil
          @tok_tag_name = nil
          @tok_tag_id = TAG_UNKNOWN
          @tok_is_end_tag = is_end
          @tok_self_closing = false
          @tok_attr_len = 0
          if @tok_attr_seen_used
            @tok_attr_seen.clear
            @tok_attr_seen_used = false
          end
          @tok_tag_had_attributes = false
        end

        def add_tag_name_byte(byte)
          byte = tokenizer_ascii_lower(byte) if byte < 128
          if @tok_tag_len < 7 && byte < 128 && @tok_tag_buf.nil?
            @tok_tag_pk |= byte << (@tok_tag_len * 8)
          else
            if @tok_tag_buf.nil?
              @tok_tag_buf = +""
              i = 0
              while i < @tok_tag_len
                @tok_tag_buf << ((@tok_tag_pk >> (i * 8)) & 255)
                i += 1
              end
            end
            if byte < 128
              @tok_tag_buf << byte
            else
              @tok_tag_buf << @input.byteslice(@pos, 1)
              @tok_tag_ascii = false
            end
          end
          @tok_tag_len += 1
        end

        def append_tag_replacement
          @tok_tag_ascii = false
          if @tok_tag_buf.nil?
            @tok_tag_buf = +""
            i = 0
            while i < @tok_tag_len
              @tok_tag_buf << ((@tok_tag_pk >> (i * 8)) & 255)
              i += 1
            end
          end
          @tok_tag_buf << "\uFFFD"
          @tok_tag_len += 3
        end

        def finish_tag_name
          if @tok_tag_ascii && @tok_tag_len <= 7
            @tok_tag_id = Constants::TAG_ID_PACKED[@tok_tag_pk] || Constants::TAG_UNKNOWN
            @tok_tag_name = @tok_tag_id == Constants::TAG_UNKNOWN ? packed_name(@tok_tag_pk, @tok_tag_len) : Constants::TAG_NAMES[@tok_tag_id]
          else
            @tok_tag_name = @tok_tag_buf || ""
            @tok_tag_id = Constants::TAG_ID_BY_NAME[@tok_tag_name] || Constants::TAG_UNKNOWN
            @tok_tag_name = Constants::TAG_NAMES[@tok_tag_id] if @tok_tag_id != Constants::TAG_UNKNOWN
          end
          @tok_tag_name = -@tok_tag_name if @tok_tag_id == Constants::TAG_UNKNOWN && @tok_tag_len <= 64
        end

        def start_attribute_name
          @tok_attr_name_pk = 0
          @tok_attr_name_len = 0
          @tok_attr_name_ascii = true
          @tok_attr_name_buf = nil
          @tok_attr_name = nil
          @tok_attr_duplicate = false
          @tok_tag_had_attributes = true
        end

        def add_attribute_name_byte(byte)
          byte = tokenizer_ascii_lower(byte) if byte < 128
          if @tok_attr_name_len < 7 && byte < 128 && @tok_attr_name_buf.nil?
            @tok_attr_name_pk |= byte << (@tok_attr_name_len * 8)
          else
            if @tok_attr_name_buf.nil?
              @tok_attr_name_buf = +""
              i = 0
              while i < @tok_attr_name_len
                @tok_attr_name_buf << ((@tok_attr_name_pk >> (i * 8)) & 255)
                i += 1
              end
            end
            if byte < 128
              @tok_attr_name_buf << byte
            else
              @tok_attr_name_buf << @input.byteslice(@pos, 1)
              @tok_attr_name_ascii = false
            end
          end
          @tok_attr_name_len += 1
        end

        def append_attr_replacement
          @tok_attr_name_ascii = false
          if @tok_attr_name_buf.nil?
            @tok_attr_name_buf = +""
            i = 0
            while i < @tok_attr_name_len
              @tok_attr_name_buf << ((@tok_attr_name_pk >> (i * 8)) & 255)
              i += 1
            end
          end
          @tok_attr_name_buf << "\uFFFD"
          @tok_attr_name_len += 3
        end

        def finish_attribute_name
          if @tok_attr_name_ascii && @tok_attr_name_len <= 7
            @tok_attr_name = Constants::ATTR_NAME_PACKED[@tok_attr_name_pk]
            @tok_attr_name ||= packed_name(@tok_attr_name_pk, @tok_attr_name_len)
          else
            @tok_attr_name = @tok_attr_name_buf || ""
          end
          @tok_attr_name = -@tok_attr_name if @tok_attr_name_len <= 64

          duplicate = false
          if @tok_attr_len <= 8
            i = 0
            while i < @tok_attr_len
              existing_name = @tok_attrs[i * 2]
              if existing_name.equal?(@tok_attr_name) || existing_name == @tok_attr_name
                duplicate = true
                break
              end
              i += 1
            end
            if @tok_attr_len == 8
              @tok_attr_seen_used = true
              i = 0
              while i < @tok_attr_len
                @tok_attr_seen[@tok_attrs[i * 2]] = true
                i += 1
              end
            end
          else
            duplicate = @tok_attr_seen.key?(@tok_attr_name)
          end
          if duplicate
            tokenizer_error("duplicate-attribute")
            @tok_attr_duplicate = true
          else
            if @max_attributes >= 0 && @tok_attr_len >= @max_attributes
              raise ArgumentError, "Attributes per element limit exceeded"
            end
            @tok_attrs[@tok_attr_len * 2] = @tok_attr_name
            @tok_attrs[@tok_attr_len * 2 + 1] = ""
            if @tok_attr_len >= 8
              @tok_attr_seen[@tok_attr_name] = true
              @tok_attr_seen_used = true
            end
            @tok_attr_len += 1
          end
        end

        def reset_attribute_value
          @tok_attr_value = +""
        end

        def store_attribute_value
          unless @tok_attr_duplicate
            @tok_attrs[@tok_attr_len * 2 - 1] = @tok_attr_value
          end
        end

        def emit_tag
          if @tok_tag_name.nil?
            finish_tag_name
          end
          @state = STATE_DATA
          if @tok_is_end_tag
            tokenizer_error("end-tag-with-attributes", @tok_tag_line, @tok_tag_col) if @tok_tag_had_attributes
            tokenizer_error("end-tag-with-trailing-solidus", @tok_tag_line, @tok_tag_col) if @tok_self_closing
            @tree_builder.on_end_tag(@tok_tag_id, @tok_tag_name, @tok_tag_line, @tok_tag_col)
          else
            @last_start_tag_name = @tok_tag_name
            attr_len = @tok_attr_len
            @tok_attr_len = 0
            if @tok_attr_seen_used
              @tok_attr_seen.clear
              @tok_attr_seen_used = false
            end
            @tree_builder.on_start_tag(@tok_tag_id, @tok_tag_name, @tok_self_closing, @tok_attrs, attr_len, @tok_tag_line, @tok_tag_col)
          end
        end

        def emit_comment
          data = @tok_comment
          @tree_builder.on_comment(data, @tok_comment_line, @tok_comment_col)
          @tok_comment = +""
          @state = STATE_DATA
        end

        def begin_comment(line, col)
          @tok_comment = +""
          @tok_comment_line = line
          @tok_comment_col = col
        end

        def start_raw_end_tag
          line = @line
          col = @col
          tag_name = @last_start_tag_name
          initialize_tag(true)
          index = 0
          while index < tag_name.bytesize
            byte = tag_name.getbyte(index)
            add_tag_name_byte(byte)
            index += 1
          end
          finish_tag_name
          @pos += tag_name.bytesize + 2
          advance_range(@pos - tag_name.bytesize - 2, @pos)
          @tok_tag_line = line
          @tok_tag_col = col
          @state = STATE_BEFORE_ATTRIBUTE_NAME
          @tok_script_double_escaped = false
        end

        def raw_end_tag_at?(position)
          return false unless @last_start_tag_name
          return false unless position + 2 < @len
          return false unless @input.getbyte(position) == 60 && @input.getbyte(position + 1) == 47
          name = @last_start_tag_name
          return false unless ascii_equal_at?(name, position + 2)
          after = position + 2 + name.bytesize
          return false unless after < @len
          byte = @input.getbyte(after)
          tokenizer_ascii_ws?(byte) || byte == 47 || byte == 62
        end

        def script_double_start_at?(position)
          name = @last_start_tag_name
          return false unless name == "script" && ascii_equal_at?("script", position + 1)
          return false unless position + 7 < @len
          byte = @input.getbyte(position + 7)
          tokenizer_ascii_ws?(byte) || byte == 47 || byte == 62
        end

        def script_double_end_at?(position)
          name = @last_start_tag_name
          return false unless name == "script" && position + 8 < @len
          return false unless @input.getbyte(position) == 60 && @input.getbyte(position + 1) == 47
          return false unless ascii_equal_at?("script", position + 2)
          byte = @input.getbyte(position + 8)
          tokenizer_ascii_ws?(byte) || byte == 47 || byte == 62
        end

        def parse_character_reference(attribute, quote)
          amp_line = @line
          amp_col = @col
          @tok_charref_return_state = @state
          @state = STATE_CHARACTER_REFERENCE
          if @pos + 1 >= @len
            append_reference_result("&", attribute, amp_line, amp_col)
            consume_byte
            @state = @tok_charref_return_state
            return
          end
          first = @input.getbyte(@pos + 1)
          if first == 35
            parse_numeric_reference(attribute, amp_line, amp_col)
          elsif tokenizer_ascii_alnum?(first)
            parse_named_reference(attribute, amp_line, amp_col)
          else
            append_reference_result("&", attribute, amp_line, amp_col)
            consume_byte
          end
          @state = @tok_charref_return_state
        end

        def decode_fast_attribute_entities(input, start, finish)
          value = input.byteslice(start, finish - start)
          value.force_encoding(Encoding::ASCII_8BIT)
          index = 0
          size = value.bytesize
          alnum = ASCII_ALNUM_BYTE
          while index < size
            amp = value.byteindex("&", index)
            break unless amp
            cursor = amp + 1
            return nil if cursor < size && value.getbyte(cursor) == 35
            unless cursor < size && alnum[value.getbyte(cursor)]
              index = cursor
              next
            end

            pk = 0
            length = 0
            while cursor < size && length < MAX_ENTITY_LEN && alnum[value.getbyte(cursor)]
              byte = value.getbyte(cursor)
              length += 1
              return nil if length > 7
              pk = pk * 256 + byte
              cursor += 1
            end
            return nil unless cursor < size && value.getbyte(cursor) == 59

            replacement = SEMI_PACKED_BE[pk]
            return nil unless replacement
            rep_len = replacement.bytesize
            value.bytesplice(amp, cursor - amp + 1, replacement)
            size += rep_len - (cursor - amp + 1)
            index = amp + rep_len
          end
          value.force_encoding(Encoding::UTF_8)
          value
        end

        def parse_named_reference(attribute, amp_line, amp_col)
          input = @input
          len = @len
          pos = @pos
          cursor = pos + 1
          length = 0
          pk = 0
          legacy_value = nil
          legacy_length = 0
          alnum = ASCII_ALNUM_BYTE
          while cursor < len && length < MAX_ENTITY_LEN
            byte = input.getbyte(cursor)
            break unless alnum[byte]
            length += 1
            if length <= 7
              pk = pk * 256 + byte
            end
            cursor += 1
          end

          name_end = cursor
          semi_value = nil
          if cursor < len && input.getbyte(cursor) == 59 && length > 0
            semi_value = if length <= 7
              SEMI_PACKED_BE[pk]
            else
              SEMI_ENTITIES[input.byteslice(pos + 1, length)]
            end
          end

          if semi_value
            amount = length + 2
            @pos = pos + amount
            @col += amount if @recording_errors
            if attribute
              @tok_attr_value << semi_value
            else
              @tree_builder.on_characters(semi_value, false, amp_line, amp_col)
            end
            return
          end

          cursor = pos + 1
          pk = 0
          prefix_length = 0
          legacy_limit = length < MAX_LEGACY_LEN ? length : MAX_LEGACY_LEN
          legacy_tbl = LEGACY_PACKED_BE
          while prefix_length < legacy_limit
            byte = input.getbyte(cursor)
            pk = pk * 256 + byte
            prefix_length += 1
            value = legacy_tbl[pk]
            if value
              legacy_value = value
              legacy_length = prefix_length
            end
            cursor += 1
          end

          if legacy_value
            after = pos + legacy_length + 1
            if attribute && after < len
              byte = input.getbyte(after)
              if byte == 61 || alnum[byte]
                append_reference_result("&", attribute, amp_line, amp_col)
                consume_byte
                return
              end
            end
            tokenizer_error("missing-semicolon-after-character-reference", amp_line, amp_col)
            amount = legacy_length + 1
            @pos = pos + amount
            @col += amount if @recording_errors
            if attribute
              @tok_attr_value << legacy_value
            else
              @tree_builder.on_characters(legacy_value, false, amp_line, amp_col)
            end
          else
            if @recording_errors
              scan = name_end
              scan += 1 while scan < len && alnum[input.getbyte(scan)]
              if scan < len && input.getbyte(scan) == 59
                tokenizer_error("unknown-named-character-reference", amp_line, amp_col)
              end
            end
            append_reference_result("&", attribute, amp_line, amp_col)
            consume_byte
          end
        end

        def parse_numeric_reference(attribute, amp_line, amp_col)
          cursor = @pos + 2
          radix = 10
          if cursor < @len
            marker = @input.getbyte(cursor)
            if marker == 120 || marker == 88
              radix = 16
              cursor += 1
            end
          end
          digit_start = cursor
          value = 0
          while cursor < @len
            byte = @input.getbyte(cursor)
            digit = if byte >= 48 && byte <= 57
              byte - 48
            elsif radix == 16 && byte >= 65 && byte <= 70
              byte - 55
            elsif radix == 16 && byte >= 97 && byte <= 102
              byte - 87
            else
              -1
            end
            break if digit < 0 || digit >= radix
            value = value > 0x110000 ? 0x110001 : value * radix + digit
            cursor += 1
          end
          if cursor == digit_start
            tokenizer_error("absence-of-digits-in-numeric-character-reference", amp_line, amp_col)
            append_reference_result(@input.byteslice(@pos, cursor - @pos), attribute, amp_line, amp_col)
            advance_range(@pos, cursor)
            @pos = cursor
            return
          end
          has_semicolon = cursor < @len && @input.getbyte(cursor) == 59
          tokenizer_error("missing-semicolon-after-character-reference", amp_line, amp_col) unless has_semicolon
          cursor += 1 if has_semicolon
          result = numeric_reference_character(value)
          append_reference_result(result, attribute, amp_line, amp_col)
          advance_range(@pos, cursor)
          @pos = cursor
        end

        def numeric_reference_character(codepoint)
          if codepoint == 0
            tokenizer_error("null-character-reference")
            return "\uFFFD"
          end
          if codepoint > 0x10FFFF
            tokenizer_error("character-reference-outside-unicode-range")
            return "\uFFFD"
          end
          if codepoint >= 0xD800 && codepoint <= 0xDFFF
            tokenizer_error("surrogate-character-reference")
            return "\uFFFD"
          end
          if codepoint >= 0x80 && codepoint <= 0x9F
            tokenizer_error("control-character-reference")
            return Entities::WIN1252_REPLACEMENTS[codepoint - 0x80].chr(Encoding::UTF_8)
          end
          if Entities.noncharacter?(codepoint)
            tokenizer_error("noncharacter-character-reference")
          elsif codepoint == 0x0D || (Entities.control_char?(codepoint) && !tokenizer_ascii_ws?(codepoint))
            tokenizer_error("control-character-reference")
          end
          codepoint.chr(Encoding::UTF_8)
        end

        def append_reference_result(value, attribute, line, col)
          if attribute
            @tok_attr_value << value
          else
            emit_characters(value, characters_all_ws?(value), line, col)
          end
        end

        def packed_name_at(start, length)
          packed = 0
          index = 0
          while index < length && start + index < @len
            byte = @input.getbyte(start + index)
            packed |= byte << (index * 8)
            index += 1
          end
          packed
        end

        def entity_key(start, length)
          @input.byteslice(start, length)
        end

        def packed_name(packed, length)
          name = String.new("", capacity: length, encoding: Encoding::UTF_8)
          index = 0
          while index < length
            name << ((packed >> (index * 8)) & 255)
            index += 1
          end
          name
        end

        def append_lowercase_input_byte(buffer, byte)
          if byte < 128
            buffer << tokenizer_ascii_lower(byte)
          else
            buffer << @input.byteslice(@pos, 1)
          end
        end

        def start_doctype_identifier(public_id, quote)
          @tok_doctype_quote = quote
          if public_id
            @tok_doctype_public_id = String.new("", capacity: 32, encoding: Encoding::UTF_8)
            @state = quote == 34 ? STATE_DOCTYPE_PUBLIC_IDENTIFIER_DOUBLE_QUOTED : STATE_DOCTYPE_PUBLIC_IDENTIFIER_SINGLE_QUOTED
          else
            @tok_doctype_system_id = String.new("", capacity: 32, encoding: Encoding::UTF_8)
            @state = quote == 34 ? STATE_DOCTYPE_SYSTEM_IDENTIFIER_DOUBLE_QUOTED : STATE_DOCTYPE_SYSTEM_IDENTIFIER_SINGLE_QUOTED
          end
          consume_byte
        end

        def scan_doctype_identifier(public_id, byte)
          target = public_id ? @tok_doctype_public_id : @tok_doctype_system_id
          if byte == @tok_doctype_quote
            consume_byte
            @state = public_id ? STATE_AFTER_DOCTYPE_PUBLIC_IDENTIFIER : STATE_AFTER_DOCTYPE_SYSTEM_IDENTIFIER
          elsif byte == 62
            tokenizer_error(public_id ? "abrupt-doctype-public-identifier" : "abrupt-doctype-system-identifier")
            @tok_doctype_force_quirks = true
            consume_byte
            emit_doctype
          elsif byte == 0
            tokenizer_error("unexpected-null-character")
            target << "\uFFFD"
            consume_byte
          elsif byte == 13
            consume_newline_into(target)
          else
            target << @input.byteslice(@pos, 1)
            consume_byte
          end
        end

        def tokenizer_error(code, line = @line, col = @col)
          if @recording_errors
            @tree_builder.record_error(code, ERROR_MESSAGES[code] || EXTRA_ERROR_MESSAGES[code], line, col)
          end
          nil
        end

        def emit_doctype
          @tree_builder.on_doctype(
            @tok_doctype_name,
            @tok_doctype_public_id,
            @tok_doctype_system_id,
            @tok_doctype_force_quirks,
            @tok_tag_line,
            @tok_tag_col,
          )
          @state = STATE_DATA
        end

        def emit_characters(string, all_ws, line, col)
          return if string.empty?
          if string == "\n" && all_ws
            string = Constants::INDENT_STRINGS[0]
          end
          @tree_builder.on_characters(string, all_ws, line, col)
        end

        def emit_input_slice(start, finish, line, col)
          length = finish - start
          return if length <= 0
          all_ws = true
          indent = length <= 25 && @input.getbyte(start) == 10
          index = start
          while index < finish
            byte = @input.getbyte(index)
            all_ws = false unless ASCII_WS_BYTE[byte]
            indent = false if index > start && byte != 32
            index += 1
          end
          if indent
            string = Constants::INDENT_STRINGS[length - 1]
          else
            string = @input.byteslice(start, length)
          end
          @tree_builder.on_characters(string, all_ws, line, col)
        end

        def emit_cdata
          return if @tok_cdata.empty?
          @tree_builder.on_cdata(@tok_cdata, @tok_cdata_line, @tok_cdata_col)
          @tok_cdata = String.new("", capacity: 64, encoding: Encoding::UTF_8)
        end

        def characters_all_ws?(string)
          index = 0
          length = string.bytesize
          while index < length
            byte = string.getbyte(index)
            return false unless ASCII_WS_BYTE[byte]
            index += 1
          end
          true
        end

        def advance_range(start, finish)
          index = start
          while index < finish
            byte = @input.getbyte(index)
            if byte == 10
              @line += 1
              @col = 1
            elsif byte == 13
              @line += 1
              @col = 1
              if index + 1 < finish && @input.getbyte(index + 1) == 10
                index += 1
              end
            elsif (byte & 0xC0) != 0x80
              @col += 1
            end
            index += 1
          end
        end

        def consume_byte
          if @pos < @len
            byte = @input.getbyte(@pos)
            @pos += 1
            if byte == 10
              @line += 1
              @col = 1
            elsif byte == 13
              @line += 1
              @col = 1
              if @pos < @len && @input.getbyte(@pos) == 10
                @pos += 1
              end
            elsif (byte & 0xC0) != 0x80
              @col += 1
            end
          end
        end

        def consume_newline_into(buffer)
          line = @line
          @pos += 1
          @pos += 1 if @pos < @len && @input.getbyte(@pos) == 10
          buffer << "\n"
          @line = line + 1
          @col = 1
        end

        def ascii_word_at?(word, position)
          index = 0
          length = word.bytesize
          return false if position + length > @len
          while index < length
            byte = @input.getbyte(position + index)
            byte = tokenizer_ascii_lower(byte)
            expected = word.getbyte(index)
            expected = tokenizer_ascii_lower(expected)
            return false unless byte == expected
            index += 1
          end
          true
        end

        def advance_ascii_word(word)
          start = @pos
          @pos += word.bytesize
          advance_range(start, @pos)
        end

        def starts_with_at?(needle, position)
          length = needle.bytesize
          return false if position + length > @len
          index = 0
          while index < length
            return false unless @input.getbyte(position + index) == needle.getbyte(index)
            index += 1
          end
          true
        end

        def ascii_equal_at?(string, position)
          length = string.bytesize
          return false if position + length > @len
          index = 0
          while index < length
            byte = tokenizer_ascii_lower(@input.getbyte(position + index))
            return false unless byte == string.getbyte(index)
            index += 1
          end
          true
        end

        def finish_at_eof
          return if @tok_done
          if @state == STATE_BOGUS_COMMENT
            emit_comment
          elsif @state >= STATE_COMMENT_START && @state <= STATE_COMMENT_END_BANG
            tokenizer_error("eof-in-comment")
            emit_comment
          elsif @state == STATE_BOGUS_DOCTYPE
            emit_doctype
          elsif @state >= STATE_DOCTYPE && @state < STATE_BOGUS_DOCTYPE
            tokenizer_error("eof-in-doctype")
            @tok_doctype_force_quirks = true
            emit_doctype
          elsif @state == STATE_MARKUP_DECLARATION_OPEN
            tokenizer_error("incorrectly-opened-comment")
            begin_comment(@tok_tag_line, @tok_tag_col)
            emit_comment
          elsif @state == STATE_TAG_OPEN
            tokenizer_error("eof-before-tag-name")
            emit_characters("<", false, @tok_tag_line, @tok_tag_col)
          elsif @state == STATE_END_TAG_OPEN
            tokenizer_error("eof-before-tag-name")
            emit_characters("</", false, @tok_tag_line, @tok_tag_col)
          elsif @state == STATE_CDATA_SECTION || @state == STATE_CDATA_SECTION_BRACKET || @state == STATE_CDATA_SECTION_END
            tokenizer_error("eof-in-cdata")
            emit_cdata
          elsif @state >= STATE_SCRIPT_DATA_ESCAPED && @state <= STATE_SCRIPT_DATA_DOUBLE_ESCAPE_END
            tokenizer_error("eof-in-script-html-comment-like-text")
          elsif @state == STATE_TAG_NAME || @state == STATE_BEFORE_ATTRIBUTE_NAME || @state == STATE_ATTRIBUTE_NAME ||
                @state == STATE_AFTER_ATTRIBUTE_NAME || @state == STATE_BEFORE_ATTRIBUTE_VALUE ||
                @state == STATE_ATTRIBUTE_VALUE_DOUBLE_QUOTED || @state == STATE_ATTRIBUTE_VALUE_SINGLE_QUOTED ||
                @state == STATE_ATTRIBUTE_VALUE_UNQUOTED || @state == STATE_AFTER_ATTRIBUTE_VALUE_QUOTED ||
                @state == STATE_SELF_CLOSING_START_TAG
            tokenizer_error("eof-in-tag")
          end
          @tree_builder.on_eof(@line, @col)
          @tok_done = true
        end
      end
    end
  end
end
